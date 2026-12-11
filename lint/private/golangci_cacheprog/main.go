// Command golangci_cacheprog is a GOLANGCI_LINT_CACHEPROG helper for Bazel.
//
// golangci-lint sends every cache get/put to this program. Entries live in
// plain directories, so Bazel can treat a package's fact cache as a declared
// tree artifact:
//
//	golangci_cacheprog -dir=<this package's cache> -import-file=<list of dep caches>
//
// Each Go package has one golangci-lint action. It reads the caches of its
// dependencies and writes its own cache, which is a declared Bazel output.
//
// A get that no cache can answer is a miss, so golangci-lint falls back to
// analyzing source. Missing facts are never treated as empty facts.
//
// This helper adds nothing random (no timestamps). But golangci-lint's own
// entries are not yet deterministic: it writes facts in Go map order, and some
// linters collect issues from parallel goroutines. So the same inputs can give
// a cache with a different digest. Results stay correct, but when a cache is
// computed again, the packages that depend on it run again too. We cannot sort
// the entries here: they are gob streams of golangci-lint's internal types.
//
// Protocol: newline-delimited JSON over stdin/stdout, the same as GOCACHEPROG.
// See golangci-lint internal/go/cacheprog/cacheprog.go.
package main

import (
	"bufio"
	"encoding/hex"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"log"
	"os"
	"path/filepath"
	"strings"
	"time"
)

// Cmd, Request and Response mirror the cacheprog protocol types.
// They are copied because the original package is internal.
type Cmd string

const (
	CmdGet   Cmd = "get"
	CmdPut   Cmd = "put"
	CmdClose Cmd = "close"
)

type Request struct {
	ID       int64
	Command  Cmd
	ActionID []byte `json:",omitempty"`
	OutputID []byte `json:",omitempty"`
	BodySize int64  `json:",omitempty"`
}

type Response struct {
	ID            int64      `json:"ID"`
	Err           string     `json:",omitempty"`
	KnownCommands []Cmd      `json:",omitempty"`
	Miss          bool       `json:",omitempty"`
	OutputID      []byte     `json:",omitempty"`
	Size          int64      `json:",omitempty"`
	Time          *time.Time `json:",omitempty"` // never set: golangci-lint then uses "now"
	DiskPath      string     `json:",omitempty"`
}

// meta is what we store for each ActionID.
// It has no timestamp, so cache contents depend only on inputs.
type meta struct {
	OutputID string `json:"output_id"` // hex
	Size     int64  `json:"size"`
}

type factCache struct {
	dir                         string   // this package's cache (read/write)
	imports                     []string // dependency caches (read-only)
	lookups, importedHits, puts int
}

func main() {
	dir := flag.String("dir", "", "this package's cache (read/write); required")
	importFile := flag.String("import-file", "", "file with one dependency cache (read-only) per line")
	stats := flag.Bool("stats", false, "log cache lookups, imported hits and writes to stderr on exit")
	flag.Parse()

	log.SetPrefix("golangci_cacheprog: ")
	log.SetFlags(0)

	// We need a place to write put bodies.
	if *dir == "" {
		log.Fatal("-dir is required")
	}

	s := &factCache{dir: *dir}

	var dirs []string
	if *importFile != "" {
		data, err := os.ReadFile(*importFile)
		if err != nil {
			log.Fatal(err)
		}
		dirs = strings.Split(string(data), "\n")
	}

	seen := map[string]bool{}
	for _, d := range dirs {
		if d = strings.TrimSpace(d); d == "" {
			continue
		}
		abs, err := filepath.Abs(d)
		if err != nil {
			log.Fatal(err)
		}
		if !seen[abs] {
			seen[abs] = true
			s.imports = append(s.imports, abs)
		}
	}

	abs, err := filepath.Abs(s.dir)
	if err != nil {
		log.Fatal(err)
	}
	s.dir = abs
	if err := os.MkdirAll(s.dir, 0o755); err != nil {
		log.Fatal(err)
	}

	known := []Cmd{CmdGet, CmdPut, CmdClose}

	err = s.serve(os.Stdin, os.Stdout, known)
	if *stats {
		log.Printf("imported_hits=%d lookups=%d puts=%d", s.importedHits, s.lookups, s.puts)
	}
	if err != nil {
		log.Fatal(err)
	}
}

func (s *factCache) serve(r io.Reader, w io.Writer, known []Cmd) error {
	bw := bufio.NewWriter(w)
	enc := json.NewEncoder(bw)

	send := func(res *Response) error {
		if err := enc.Encode(res); err != nil {
			return err
		}
		return bw.Flush()
	}

	// 1. Handshake: say which commands we support.
	if err := send(&Response{ID: 0, KnownCommands: known}); err != nil {
		return err
	}

	// A json.Decoder skips the blank lines golangci-lint writes between messages.
	dec := json.NewDecoder(bufio.NewReader(r))

	for {
		var req Request
		if err := dec.Decode(&req); err != nil {
			if errors.Is(err, io.EOF) {
				return nil
			}
			return fmt.Errorf("decode request: %w", err)
		}

		var res *Response

		switch req.Command {
		case CmdGet:
			res = s.get(&req)

		case CmdPut:
			// The body follows as one base64 JSON string.
			// Decoding a JSON string into []byte decodes base64 for us.
			var body []byte
			if req.BodySize > 0 {
				if err := dec.Decode(&body); err != nil {
					return fmt.Errorf("decode put body: %w", err)
				}
			}
			res = s.put(&req, body)

		case CmdClose:
			if err := send(&Response{ID: req.ID}); err != nil {
				return err
			}
			return nil

		default:
			res = &Response{ID: req.ID, Err: fmt.Sprintf("unknown command %q", req.Command)}
		}

		if err := send(res); err != nil {
			return err
		}
	}
}

func (s *factCache) get(req *Request) *Response {
	s.lookups++
	// Look in this package's cache first, then in the dependency caches.
	dirs := append([]string{s.dir}, s.imports...)

	name := hex.EncodeToString(req.ActionID)

	for _, d := range dirs {
		data, err := os.ReadFile(filepath.Join(d, "a-"+name+".json"))
		if err != nil {
			continue
		}

		var m meta
		if err := json.Unmarshal(data, &m); err != nil {
			continue
		}

		outID, err := hex.DecodeString(m.OutputID)
		if err != nil {
			continue
		}

		blob := filepath.Join(d, "o-"+m.OutputID)
		info, err := os.Stat(blob)
		if err != nil || !info.Mode().IsRegular() || info.Size() != m.Size {
			continue
		}
		if d != s.dir {
			s.importedHits++
		}

		return &Response{ID: req.ID, OutputID: outID, Size: m.Size, DiskPath: blob}
	}

	return &Response{ID: req.ID, Miss: true}
}

func (s *factCache) put(req *Request, body []byte) *Response {
	if int64(len(body)) != req.BodySize {
		return &Response{ID: req.ID, Err: fmt.Sprintf("body size %d, want %d", len(body), req.BodySize)}
	}

	outHex := hex.EncodeToString(req.OutputID)
	blob := filepath.Join(s.dir, "o-"+outHex)

	// Blobs are content-addressed: if it exists, it is the same content.
	if _, err := os.Stat(blob); err != nil {
		if err := writeAtomic(blob, body); err != nil {
			return &Response{ID: req.ID, Err: err.Error()}
		}
	}

	m, _ := json.Marshal(meta{OutputID: outHex, Size: req.BodySize})
	if err := writeAtomic(filepath.Join(s.dir, "a-"+hex.EncodeToString(req.ActionID)+".json"), m); err != nil {
		return &Response{ID: req.ID, Err: err.Error()}
	}

	s.puts++
	return &Response{ID: req.ID, DiskPath: blob}
}

// writeAtomic writes to a temp file and renames it, so readers never see a partial file.
func writeAtomic(path string, data []byte) error {
	tmp, err := os.CreateTemp(filepath.Dir(path), ".tmp-*")
	if err != nil {
		return err
	}
	if _, err := tmp.Write(data); err != nil {
		_ = tmp.Close()
		_ = os.Remove(tmp.Name())
		return err
	}
	if err := tmp.Close(); err != nil {
		_ = os.Remove(tmp.Name())
		return err
	}
	return os.Rename(tmp.Name(), path)
}

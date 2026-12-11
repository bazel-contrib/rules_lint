package main

import (
	"bytes"
	"encoding/hex"
	"encoding/json"
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func cache(t *testing.T) *factCache {
	t.Helper()
	return &factCache{dir: t.TempDir()}
}

func protocol(t *testing.T, c *factCache, messages ...any) ([]Response, error) {
	t.Helper()
	var in, out bytes.Buffer
	for _, m := range messages {
		if err := json.NewEncoder(&in).Encode(m); err != nil {
			t.Fatal(err)
		}
	}
	err := c.serve(&in, &out, []Cmd{CmdGet, CmdPut, CmdClose})
	dec := json.NewDecoder(&out)
	var responses []Response
	for {
		var r Response
		e := dec.Decode(&r)
		if e == io.EOF {
			break
		}
		if e != nil {
			t.Fatal(e)
		}
		responses = append(responses, r)
	}
	return responses, err
}

func TestProtocolRoundTrip(t *testing.T) {
	for _, body := range [][]byte{nil, []byte("analyzer facts\n")} {
		t.Run(string(body), func(t *testing.T) {
			c := cache(t)
			put := Request{ID: 1, Command: CmdPut, ActionID: []byte("action"), OutputID: []byte("output"), BodySize: int64(len(body))}
			messages := []any{put}
			if len(body) > 0 {
				messages = append(messages, body)
			}
			messages = append(messages, Request{ID: 2, Command: CmdGet, ActionID: put.ActionID}, Request{ID: 3, Command: CmdClose})
			rs, err := protocol(t, c, messages...)
			if err != nil {
				t.Fatal(err)
			}
			if len(rs) != 4 || rs[0].ID != 0 || len(rs[0].KnownCommands) != 3 || rs[1].Err != "" || rs[2].Miss || rs[2].ID != 2 || rs[2].Size != put.BodySize || !bytes.Equal(rs[2].OutputID, put.OutputID) || rs[3].ID != 3 {
				t.Fatalf("responses: %+v", rs)
			}
			got, err := os.ReadFile(rs[2].DiskPath)
			if err != nil || !bytes.Equal(got, body) {
				t.Fatalf("body=%q err=%v", got, err)
			}
		})
	}
}

func TestImportedCacheAndFallback(t *testing.T) {
	req := &Request{ID: 7, ActionID: []byte("key"), OutputID: []byte("value"), BodySize: 4}
	imported := cache(t)
	if r := imported.put(req, []byte("fact")); r.Err != "" {
		t.Fatal(r.Err)
	}
	for _, kind := range []string{"missing", "metadata", "output-id", "blob", "short-blob", "directory"} {
		t.Run(kind, func(t *testing.T) {
			local := cache(t)
			name := "a-" + hex.EncodeToString(req.ActionID) + ".json"
			blob := filepath.Join(local.dir, "o-"+hex.EncodeToString(req.OutputID))
			if kind != "missing" {
				if r := local.put(req, []byte("fact")); r.Err != "" {
					t.Fatal(r.Err)
				}
			}
			var err error
			switch kind {
			case "metadata":
				err = os.WriteFile(filepath.Join(local.dir, name), []byte("{"), 0600)
			case "output-id":
				err = os.WriteFile(filepath.Join(local.dir, name), []byte(`{"output_id":"not hex","size":4}`), 0600)
			case "blob":
				err = os.Remove(blob)
			case "short-blob":
				err = os.WriteFile(blob, []byte("x"), 0600)
			case "directory":
				if err = os.Remove(blob); err == nil {
					err = os.Mkdir(blob, 0700)
				}
			}
			if err != nil {
				t.Fatal(err)
			}
			if r := local.get(req); !r.Miss {
				t.Fatalf("corrupt/missing entry must miss: %+v", r)
			}
			local.imports = []string{t.TempDir(), imported.dir}
			r := local.get(req)
			if local.importedHits != 1 || r.Miss || r.Err != "" || r.Size != 4 || !strings.HasPrefix(r.DiskPath, imported.dir+string(os.PathSeparator)) {
				t.Fatalf("import hit: %+v", r)
			}
			if r := local.get(&Request{ActionID: []byte("unknown")}); !r.Miss {
				t.Fatalf("unknown key hit: %+v", r)
			}
		})
	}
}

func TestProtocolErrors(t *testing.T) {
	for _, input := range []string{`{`, `{"ID":1,"Command":"put","BodySize":4}`, "{\"Command\":\"put\",\"BodySize\":4}\n\"YQ", "{\"Command\":\"put\",\"BodySize\":4}\n\"not-base64\""} {
		t.Run(input, func(t *testing.T) {
			var out bytes.Buffer
			if err := cache(t).serve(strings.NewReader(input), &out, nil); err == nil {
				t.Fatal("malformed/truncated protocol accepted")
			}
		})
	}
	for _, size := range []int64{-1, 3} {
		c := cache(t)
		messages := []any{Request{ID: 1, Command: CmdPut, BodySize: size}}
		if size > 0 {
			messages = append(messages, []byte("x"))
		}
		rs, err := protocol(t, c, messages...)
		if err != nil || len(rs) != 2 || !strings.Contains(rs[1].Err, "body size") {
			t.Fatalf("size %d: %+v %v", size, rs, err)
		}
	}
	rs, err := protocol(t, cache(t), Request{ID: 9, Command: "invalid"})
	if err != nil || rs[1].ID != 9 || !strings.Contains(rs[1].Err, "unknown command") {
		t.Fatalf("unknown: %+v %v", rs, err)
	}
}

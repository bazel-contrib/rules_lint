# Go Formatting and Linting Example

This example demonstrates Go formatting and hermetic, per-package golangci-lint actions using `rules_lint`.

## Supported Tools

### Formatters

- **gofumpt** - Stricter version of gofmt with additional formatting rules

Note: You can also use standard `gofmt` instead of `gofumpt` if you prefer.

## Setup

1. Configure `MODULE.bazel` with the required dependencies
2. Configure the formatter

- See `tools/format/BUILD` for how to set up the formatter

3. Perform formatting using `aspect format`

## Example Code

See `src/hello.go` for a simple example Go program.

## golangci-lint

Requires rules_go 0.61.0 or newer so package metadata includes cgo outputs for
test archives. Run `bazel build --config=lint //src:all` to lint, or
`bazel test //test:all` to check both exit codes and diagnostic content.

Fact caching is enabled by default. Each Go package produces a Bazel-declared
cache of analyzer facts, reused by dependent lint actions. Dependency sources
remain available when entries are missing. Dependency findings do not fail a
selected clean package; selecting a violating package still fails in strict mode.

To opt out while this caching support matures, use the conventional Bazel bool
setting on any lint build or test:

```sh
bazel build --config=lint --@rules_lint//lint:golangci_lint_fact_cache=false //src:all
bazel test --@rules_lint//lint:golangci_lint_fact_cache=false //test:all
```

Disabled mode performs source-backed analysis without dependency cache producer
actions or the cache helper. Diagnostics and strict failure semantics are the
same in both modes. `--@rules_lint//lint:debug` logs cache lookup/import-hit/write
counts when caching is enabled. Run `bash test/fact_cache_test.sh` in a disposable
checkout to exercise both modes, real dependency hits, invalidation and failures.
Cache contents from upstream analyzers can be nondeterministic, limiting Bazel's
early cutoff; the cache is not a diagnostic-suppression mechanism.

Human output combines linter stdout and stderr, so configured stdout formats
are not a guaranteed standalone JSON channel. Machine consumers should use the
separately declared, normalized SARIF in `rules_lint_machine`.

The `test/analyzerfacts` fixture checks a format error through `relay.Relay`,
whose name does not identify it as a printf wrapper. The expected diagnostic
matches native golangci-lint 2.12.2, including its line and column. A deliberate
`bools` finding in the dependency checks that dependency diagnostics stay out of
the root report. The clean consumer checks the valid call too.

Published releases download checksummed static package-driver and SARIF parser
binaries for the execution platform. Development checkouts build these tools
from source. rules_go remains required for Go providers, package metadata, and
the SDK; Gazelle and the tools' Go module dependencies are development-only.

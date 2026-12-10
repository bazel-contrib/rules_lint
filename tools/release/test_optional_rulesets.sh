#!/usr/bin/env bash
# The root workspace configures neither language: adapters must remain inert.
# Called by the normal root CI jobs, alongside the real Rust/Scala example jobs.
set -euo pipefail
cd "$(dirname "$0")/../.."

graph="$(mktemp)"
trap 'rm -f "$graph"' EXIT
bazel "$@" mod graph > "$graph"
if grep -E 'rules_(rust|scala)@' "$graph"; then
  echo 'The language-free root must not depend on rules_rust or rules_scala' >&2
  exit 1
fi

bazel "$@" build @rules_lint_rulesets//:rust @rules_lint_rulesets//:scala
execution_root="$(bazel "$@" info execution_root)"
for language in rust scala; do
  adapter="$(bazel "$@" cquery --output=files "@rules_lint_rulesets//:${language}")"
  grep -x "rules_${language} = None" "$execution_root/$adapter"
done

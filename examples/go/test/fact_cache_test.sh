#!/usr/bin/env bash
# Run only in the disposable normal-CI checkout: temporary fixture edits are restored.
set -euo pipefail
cd "$(dirname "$0")/.."
python3 - <<'PY'
import json
import pathlib
import re
import subprocess

root = pathlib.Path.cwd()
relay_build = root / "test/analyzerfacts/relay/BUILD"
relay_source = root / "test/analyzerfacts/relay/relay.go"
config = root / "test/analyzerfacts/.golangci.yml"
originals = {p: p.read_bytes() for p in (relay_build, relay_source, config)}
aspect = "--aspects=//tools/lint:linters.bzl%golangci_lint_facts"
flag = "--@rules_lint//lint:golangci_lint_fact_cache="
consumer = "//test/analyzerfacts/consumer"
clean = "//test/analyzerfacts/clean"
expected = json.loads((root / "test/analyzer_facts.expected.json").read_text())


def run(args, success=True):
    print("+", " ".join(args), flush=True)
    result = subprocess.run(args, text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    print(result.stdout, flush=True)
    assert (result.returncode == 0) == success, (args, result.returncode)
    return result.stdout


def build(target, enabled, strict=False, success=True):
    return run([
        "bazel", "build", aspect,
        "--output_groups=rules_lint_human,rules_lint_machine",
        flag + str(enabled).lower(),
        "--@rules_lint//lint:debug", "--@rules_lint//lint:color=false",
        "--@rules_lint//lint:fail_on_violation=" + str(strict).lower(), target,
    ], success)


def diagnostics():
    report = bin_dir / "test/analyzerfacts/consumer/consumer.AspectRulesLintGolangciLintFacts.report"
    data = json.loads(report.read_text())
    return [{
        "rule": r["ruleId"], "message": r["message"]["text"],
        "uri": r["locations"][0]["physicalLocation"]["artifactLocation"]["uri"],
        "line": r["locations"][0]["physicalLocation"]["region"]["startLine"],
        "column": r["locations"][0]["physicalLocation"]["region"]["startColumn"],
    } for run in data["runs"] for r in run.get("results", [])]


try:
    run(["bazel", "run", "@rules_lint//lint:golangci_lint_bin", "--", "version"])
    # Resolve the real directory once; later builds use the same output configuration.
    bin_dir = pathlib.Path(subprocess.check_output(["bazel", "info", "bazel-bin"], text=True).strip())
    for enabled in (True, False):
        build(clean, enabled, strict=True)
        build(consumer, enabled)
        assert diagnostics() == expected, (enabled, diagnostics())
        if enabled:
            # A populated cache alone proves writes, not dependency reuse. Require
            # actual imported hits from the helper as well as declared artifacts.
            human = bin_dir / "test/analyzerfacts/consumer/consumer.AspectRulesLintGolangciLintFacts.out"
            stats = re.findall(r"imported_hits=(\d+) lookups=(\d+) puts=(\d+)", human.read_text())
            print("consumer helper statistics:", stats, flush=True)
            assert any(int(hits) > 0 for hits, _, _ in stats), "no dependency cache hit"
            caches = list((bin_dir / "test/analyzerfacts").rglob("*.facts.d"))
            assert caches and any(list(p.glob("a-*.json")) for p in caches), "cache not populated"
        # The action must retain its human report even if config selects another path.
        config.write_text(originals[config].decode() + "\noutput:\n  formats:\n    text:\n      path: discarded-by-action.txt\n")
        failure = build(consumer, enabled, strict=True, success=False)
        assert 'format %d has arg "not-an-integer" of wrong type string' in failure
        assert "Checking golangci-lint exit code" in failure
        config.write_bytes(originals[config])
        run(["bazel", "test", flag + str(enabled).lower(), "--test_output=errors", "//test:golangci_lint_embedded_go_source"])

        # no-lint suppresses only the dependency's own diagnostics, never facts.
        relay_build.write_text(originals[relay_build].decode().replace('    name = "relay",', '    name = "relay",\n    tags = ["no-lint"],'))
        build(clean, enabled, strict=True)
        build(consumer, enabled)
        assert diagnostics() == expected
        relay_build.write_bytes(originals[relay_build])

        # A changed dependency must invalidate facts. Relay is no longer a printf
        # wrapper, so the consumer no longer has that diagnostic.
        relay_source.write_text(originals[relay_source].decode().replace("fmt.Printf(format, args...)", "fmt.Print(format, args)"))
        build(consumer, enabled)
        assert diagnostics() == [], diagnostics()
        relay_source.write_bytes(originals[relay_source])
        build(consumer, enabled)
        assert diagnostics() == expected

        # Likewise a config change disabling printf must invalidate old results.
        config.write_text(originals[config].decode().replace("        - printf\n", ""))
        build(consumer, enabled)
        assert diagnostics() == []
        config.write_bytes(originals[config])

        # A broken tool/config must fail, rather than look like clean analysis.
        config.write_text("version: [invalid YAML\n")
        failure = build(clean, enabled, strict=True, success=False)
        assert "yaml" in failure.lower() and "config" in failure.lower(), failure
        config.write_bytes(originals[config])

    graph = run(["bazel", "aquery", aspect, "--output_groups=rules_lint_human,rules_lint_machine", flag + "false", "--output=jsonproto", 'mnemonic("AspectRulesLintGolangciLintFacts.*", ' + clean + ')'])
    assert "GOLANGCI_LINT_CACHEPROG" not in graph and "golangci_cacheprog" not in graph and ".facts.d" not in graph, "opt-out still schedules fact caching"
    print("fact-cache integration passed: strict failures, parity, actual imported hits, invalidation, no-lint, source-only embed, and tool failure")
finally:
    for path, contents in originals.items():
        path.write_bytes(contents)
PY

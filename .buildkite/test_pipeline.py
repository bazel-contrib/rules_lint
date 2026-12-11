"""Run with python3 -m unittest discover -s .buildkite -p 'test_*.py'."""

import contextlib
import io
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest
from unittest.mock import patch

import pipeline


# Real subprocesses exercise cloning, fixture resets, and nested tool wrappers.
TOOL = '''#!/usr/bin/env python3
import json, os, pathlib, sys
fixture = pathlib.Path('fixture')
assert fixture.read_text() == 'original', 'fixtures were not restored'
fixture.write_text('modified')
assert 'ASPECT_API_TOKEN' not in os.environ
assert 'ASPECT_WORKFLOWS_REMOTE_CACHE' not in os.environ
if '--bats-probe' in sys.argv:
    try:
        os.fstat(3)
    except OSError:
        pass
    else:
        raise AssertionError('tool inherited Bats TAP descriptor')
with open(os.environ['CALLS'], 'a') as log:
    log.write(json.dumps([sys.argv[1:], os.environ.get('USE_BAZEL_VERSION')]) + '\\n')
if sys.argv[1:2] == ['query']:
    if not os.environ.get('EMPTY_TEST_QUERY'):
        print('//test:machine_report_test')
    sys.exit(17 if os.environ.get('FAIL_TEST_QUERY') else 0)
if sys.argv[1:2] == ['test'] and os.environ.get('FAIL_BAZEL_TEST'):
    sys.exit(19)
sys.exit(1 if '--output_groups=rules_lint_human' in sys.argv else 0)
'''


class PipelineTest(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name) / "repo"
        self.root.mkdir()
        self.tools = Path(temporary.name) / "bin"
        self.tools.mkdir()
        self.log = Path(temporary.name) / "calls.jsonl"
        contexts = contextlib.ExitStack()
        self.addCleanup(contexts.close)
        contexts.enter_context(patch.dict(os.environ, {
            "PATH": str(self.tools) + os.pathsep + os.environ["PATH"],
            "CALLS": str(self.log), "FD3_PROBE": str(self.log.parent / "tap"),
            "ASPECT_API_TOKEN": "test-token", "ASPECT_WORKFLOWS_REMOTE_CACHE": "test-endpoint",
            "USE_BAZEL_VERSION": "7.x",
        }))
        contexts.enter_context(contextlib.redirect_stdout(io.StringIO()))

    def write(self, path, content="", executable=False):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(content)
        if executable:
            path.chmod(0o755)

    def commit(self):
        for args in (
            ["init", "--quiet"], ["add", "."],
            ["-c", "user.name=Test", "-c", "user.email=test@example.com",
             "commit", "--quiet", "-m", "fixture"],
        ):
            subprocess.run(["git", *args], cwd=self.root, check=True)

    def calls(self):
        return [json.loads(line) for line in self.log.read_text().splitlines()]

    def test_discovery_unions_checks_and_preserves_exclusions(self):
        for path in (
            "examples/ruby/MODULE.bazel", "examples/test-only/MODULE.bazel",
            "examples/ruby/tools/format/BUILD", "examples/ruby/tools/lint/BUILD",
            "examples/ruby/test/nested/lint.bats", "examples/python/test/lint.bats",
            "examples/new-language/tools/lint/BUILD",
        ):
            self.write(self.root / path)
        self.assertEqual(pipeline.discover(self.root), {
            "examples/ruby": ["test", "format", "lint", "integration"],
            "examples/test-only": ["test"],
            "examples/new-language": ["lint"],
            "format": ["integration"],
        })

    def test_only_nodejs_requires_the_medium_queue(self):
        for folder in ("nodejs", "yaml", "go"):
            self.write(self.root / "examples" / folder / "tools/lint/BUILD")
        jobs = [job for group in pipeline.pipeline(self.root)["steps"] for job in group["steps"]]
        nodejs = next(job for job in jobs if job["key"] == "examples-nodejs")
        self.assertEqual(nodejs["agents"], {"queue": "linux-medium"})
        self.assertTrue(all("agents" not in job for job in jobs if job is not nodejs))

    def test_runner_restores_fixtures_and_continues_after_failure(self):
        folder = self.root / "examples/nodejs"
        self.write(folder / "fixture", "original")
        self.write(folder / "MODULE.bazel")
        for path in ("test/lint.bats", "tools/format/BUILD", "tools/lint/BUILD"):
            self.write(folder / path)
        self.commit()
        for tool in ("bazel", "aspect"):
            self.write(self.tools / tool, TOOL, executable=True)
        # Simulate Bats opening its TAP descriptor after the runner starts it.
        self.write(self.tools / "bats",
                   "#!/usr/bin/env bash\nexec bazel build --bats-probe 3>\"$FD3_PROBE\"\n",
                   executable=True)
        self.assertEqual(pipeline.run(self.root, "examples/nodejs", ["test", "format", "lint", "integration"]), 1)
        calls = self.calls()
        self.assertEqual(len(calls), 10)  # Includes checks after the seeded failure.
        self.assertEqual(calls[1][0][0], "test")
        self.assertIn("--config=ci", calls[1][0])
        self.assertIn("--build_tests_only", calls[1][0])
        self.assertEqual(calls[2][0][-1], "//test:stylelint_no_violations")
        self.assertIn("--@rules_lint//lint:fix", calls[2][0])
        self.assertIn("--@rules_lint//lint:fail_on_violation", calls[2][0])
        self.assertTrue(all(version == "8.x" for _, version in calls))
        self.assertEqual((folder / "fixture").read_text(), "original")

    def test_example_tests_propagate_assertion_and_query_failures(self):
        folder = self.root / "examples/test-only"
        self.write(folder / "fixture", "original")
        self.write(folder / "MODULE.bazel")
        self.commit()
        self.write(self.tools / "bazel", TOOL, executable=True)
        for failure in ("FAIL_TEST_QUERY", "FAIL_BAZEL_TEST"):
            with self.subTest(failure=failure), patch.dict(os.environ, {failure: "1"}):
                self.assertEqual(pipeline.run(self.root, "examples/test-only", ["test"]), 1)
        calls = self.calls()
        self.assertEqual([args[0] for args, _ in calls], ["query", "query", "test"])
        self.assertIn("--@rules_lint//lint:fail_on_violation=false", calls[-1][0])
        self.assertNotIn("--config=ci", calls[-1][0])
        self.assertIn("--build_tests_only", calls[-1][0])

    def test_go_runs_fact_cache_regression_and_propagates_failure(self):
        folder = self.root / "examples/go"
        self.write(folder / "fixture", "original")
        self.write(folder / "MODULE.bazel")
        self.write(folder / "test/fact_cache_test.sh", "#!/usr/bin/env bash\nexit 23\n")
        self.commit()
        self.write(self.tools / "bazel", TOOL, executable=True)
        self.assertEqual(pipeline.run(self.root, "examples/go", ["test"]), 1)
        self.assertEqual([args[0] for args, _ in self.calls()], ["query", "test"])

    def test_example_without_tests_skips_only_after_successful_empty_query(self):
        folder = self.root / "examples/test-only"
        self.write(folder / "fixture", "original")
        self.write(folder / "MODULE.bazel")
        self.commit()
        self.write(self.tools / "bazel", TOOL, executable=True)
        original_which = shutil.which
        with patch.dict(os.environ, {"EMPTY_TEST_QUERY": "1"}), patch(
            "shutil.which", side_effect=lambda tool:
            None if tool in ("aspect", "bats") else original_which(tool)
        ):
            self.assertEqual(pipeline.run(self.root, "examples/test-only", ["test"]), 0)
        self.assertEqual([args for args, _ in self.calls()], [["query", "tests(//...)"]])

    def test_failed_test_xml_exposes_assertion_message(self):
        self.write(self.root / "bazel-testlogs/test/lint/test.xml",
                   '<testsuite><testcase><failure message="exit 2, expected 255"/></testcase></testsuite>')
        self.write(self.root / "bazel-testlogs/test/bad/test.xml", "invalid XML")
        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            pipeline.report_test_failures(self.root)
        self.assertIn("exit 2, expected 255", output.getvalue())
        self.assertIn("Could not read", output.getvalue())

    def test_root_tests_use_bazel_and_the_requested_version(self):
        self.write(self.root / "fixture", "original")
        self.write(self.root / "tools/release/test_optional_rulesets.sh",
                   "bazel optional-rulesets-probe\n")
        self.commit()
        self.write(self.tools / "bazel", TOOL, executable=True)
        original_which = shutil.which
        # Root tests must work without Aspect or Bats installed.
        with patch("shutil.which", side_effect=lambda tool:
                   None if tool in ("aspect", "bats") else original_which(tool)):
            for version in ("7.x", "8.x", "9.x"):
                with patch.dict(os.environ, {"USE_BAZEL_VERSION": version}):
                    self.assertEqual(pipeline.run(self.root, ".", ["test"]), 0)
        self.assertEqual([version for _, version in self.calls()],
                         ["7.x", "7.x", "8.x", "8.x", "9.x", "9.x"])
        self.assertEqual([args for args, _ in self.calls()[1::2]],
                         [["optional-rulesets-probe"]] * 3)
        for args, _ in self.calls():
            self.assertNotIn("--build_tests_only", args)
        self.assertEqual((self.root / "fixture").read_text(), "original")


if __name__ == "__main__":
    unittest.main()

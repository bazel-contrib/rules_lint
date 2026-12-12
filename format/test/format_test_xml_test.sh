#!/usr/bin/env bash
# --- begin runfiles.bash initialization v3 ---
# Copy-pasted from the Bazel Bash runfiles library v3.
set -uo pipefail; set +e; f=bazel_tools/tools/bash/runfiles/runfiles.bash
# shellcheck disable=SC1090
source "${RUNFILES_DIR:-/dev/null}/$f" 2>/dev/null || \
  source "$(grep -sm1 "^$f " "${RUNFILES_MANIFEST_FILE:-/dev/null}" | cut -f2- -d' ')" 2>/dev/null || \
  source "$0.runfiles/$f" 2>/dev/null || \
  source "$(grep -sm1 "^$f " "$0.runfiles_manifest" | cut -f2- -d' ')" 2>/dev/null || \
  source "$(grep -sm1 "^$f " "$0.exe.runfiles_manifest" | cut -f2- -d' ')" 2>/dev/null || \
  { echo>&2 "ERROR: cannot find $f"; exit 1; }; f=; set -e
# --- end runfiles.bash initialization v3 ---

# Tests that format.sh in check mode, as format_test runs it, writes JUnit XML
# with one testcase and the formatter's output in the <failure> body, rather
# than leaving Bazel to generate the XML in a second action.

set -o nounset -o errexit -o pipefail

format="$(rlocation "$1")"
src="$2"

tmp_dir=$(mktemp -d)
trap 'rm -rf "$tmp_dir"' EXIT
xml="$tmp_dir/test.xml"

function fail() {
    echo "FAIL: $1" >&2
    echo "--- test.xml:" >&2
    cat "$xml" >&2 || true
    exit 1
}

function assert_xml_contains() {
    grep -qF -- "$1" "$xml" || fail "test.xml does not contain: $1"
}

# Runs format.sh as format_test does, with the given formatter.
function run_format() {
    rm -f "$xml"
    status=0
    XML_OUTPUT_FILE="$xml" TEST_TARGET="//format/test:fake_format" \
        tool="$1" lang=Shell mode=check flags="" disable_git_attribute_checks=true \
        "$format" "$src" > "$tmp_dir/stdout" 2>&1 || status=$?
}

run_format "_main/format/test/mock_shfmt.sh"
[[ $status -eq 0 ]] || fail "expected a formatter that passes to exit 0, got $status"
grep -qF "+ shfmt" "$tmp_dir/stdout" || fail "the formatter output was not printed to the test log"
assert_xml_contains '<testsuite name="//format/test:fake_format" tests="1" failures="0" errors="0">'
assert_xml_contains '<testcase name="//format/test:fake_format" classname="//format/test:fake_format"/>'

# Without a report to write, the exit status is the one format.sh always gave.
unreported=0
tool="_main/format/test/mock_unformatted.sh" lang=Shell mode=check flags="" disable_git_attribute_checks=true \
    "$format" "$src" > /dev/null 2>&1 || unreported=$?
[[ $unreported -ne 0 ]] || fail "expected a formatter that fails to exit non-zero"

run_format "_main/format/test/mock_unformatted.sh"
[[ $status -eq $unreported ]] || fail "expected exit code $unreported, got $status"
grep -qF 'not formatted <&>' "$tmp_dir/stdout" || fail "the formatter output was not printed to the test log"
assert_xml_contains '<testsuite name="//format/test:fake_format" tests="1" failures="1" errors="0">'
assert_xml_contains "<testcase name=\"//format/test:fake_format\" classname=\"//format/test:fake_format\"><failure message=\"formatter exited with code ${unreported}\"><![CDATA["
assert_xml_contains 'not formatted <&> "quoted" ]]]]><![CDATA[> end'
assert_xml_contains "Try running 'bazel run"

if grep -q "$(printf '\033')" "$xml"; then
    fail "test.xml contains ANSI escape codes, which are not valid XML"
fi

echo "PASS"

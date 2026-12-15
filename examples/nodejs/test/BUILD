load("@jq.bzl//jq:jq.bzl", "jq_test")

# buildifier: disable=bzl-visibility
load("@rules_lint//lint/private:machine_report_testing.bzl", "report_test")
load("//test:machine_output.bzl", "STYLELINT_EXTERNAL_URI", "machine_eslint_report", "machine_oxlint_report", "machine_stylelint_report")
load("//tools/lint:linters.bzl", "eslint_test", "oxlint_test", "stylelint_test")

eslint_test(
    name = "eslint_empty_report",
    srcs = ["//src:ts_dep"],
)

stylelint_test(
    name = "stylelint_no_violations",
    srcs = ["//src:clean_css"],
)

machine_eslint_report(
    name = "machine_eslint_report",
    src = "//src:ts",
)

report_test(
    name = "eslint_machine_output_test",
    expected_tool = "ESLint",
    expected_uri = "src/file.ts",
    report = "machine_eslint_report",
)

oxlint_test(
    name = "oxlint_fixable",
    srcs = ["//src:oxlint_fixable"],
    expected_exit_code = 1,
)

machine_oxlint_report(
    name = "machine_oxlint_report",
    src = "//src:oxlint_fixable",
)

report_test(
    name = "oxlint_machine_output_test",
    expected_tool = "oxlint",
    expected_uri = "src/oxlint-fixable.ts",
    report = "machine_oxlint_report",
)

machine_stylelint_report(
    name = "machine_stylelint_report",
    src = "//src:css",
)

report_test(
    name = "stylelint_machine_output_test",
    expected_tool = "Stylelint",
    expected_uri = "src/hello.css",
    report = "machine_stylelint_report",
)

# Plain report mode must lint a genuinely generated CSS file through the normal
# rules_js launcher, including its bin-directory cwd.
stylelint_test(
    name = "stylelint_generated_violation",
    srcs = ["//src:generated_css"],
    expected_exit_code = 2,
)

machine_stylelint_report(
    name = "machine_stylelint_generated_report",
    src = "//src:generated_css",
)

report_test(
    name = "stylelint_generated_machine_output_test",
    expected_tool = "Stylelint",
    expected_uri = "src/generated-stylelint.css",
    report = ":machine_stylelint_generated_report",
)

jq_test(
    name = "stylelint_generated_diagnostic_test",
    file1 = ":machine_stylelint_generated_report",
    file2 = "stylelint_generated.expected.json",
    filter1 = """[.runs[].results[] | {
        message: .message.text,
        level: .level,
        uri: .locations[0].physicalLocation.artifactLocation.uri,
        line: .locations[0].physicalLocation.region.startLine
    }]""",
    filter2 = ".",
)

stylelint_test(
    name = "stylelint_external_violation",
    srcs = ["@stylelint_external_fixture//:css"],
    expected_exit_code = 2,
)

machine_stylelint_report(
    name = "machine_stylelint_external_report",
    src = "@stylelint_external_fixture//:css",
)

report_test(
    name = "stylelint_external_machine_output_test",
    expected_tool = "Stylelint",
    expected_uri = STYLELINT_EXTERNAL_URI,
    report = ":machine_stylelint_external_report",
)

jq_test(
    name = "stylelint_external_diagnostic_test",
    file1 = ":machine_stylelint_external_report",
    file2 = "stylelint_generated.expected.json",
    filter1 = """[.runs[].results[] | {
        message: .message.text,
        level: .level,
        line: .locations[0].physicalLocation.region.startLine
    }]""",
    filter2 = "map({message, level, line})",
)

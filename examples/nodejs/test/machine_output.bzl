"Extracts the machine-readable SARIF report from a target that has been linted with rules_lint."

# buildifier: disable=bzl-visibility
load("@rules_lint//lint/private:machine_report_testing.bzl", "machine_report_rule")
load("//tools/lint:linters.bzl", "eslint", "oxlint", "stylelint")

machine_eslint_report = machine_report_rule(eslint)
machine_oxlint_report = machine_report_rule(oxlint)
machine_stylelint_report = machine_report_rule(stylelint)

# Derive the expected path from Bazel's canonical repository identity.
STYLELINT_EXTERNAL_URI = Label("@stylelint_external_fixture//:css").workspace_root + "/external.css"

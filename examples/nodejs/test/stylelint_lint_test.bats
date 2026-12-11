bats_load_library "bats-support"
bats_load_library "bats-assert"

@test "Stylelint source fix mode preserves paired diagnostics and a patch" {
    run bazel build \
        --aspects=//tools/lint:linters.bzl%stylelint \
        --output_groups=rules_lint_human,rules_lint_patch \
        --@rules_lint//lint:fix \
        --@rules_lint//lint:fail_on_violation=false \
        //src:css
    assert_success

    run cat bazel-bin/src/css.AspectRulesLintStylelint.out.exit_code
    assert_output "2"
    run cat bazel-bin/src/css.AspectRulesLintStylelint.out
    assert_output --partial "Unexpected empty block"
    run cat bazel-bin/src/css.AspectRulesLintStylelint.patch.exit_code
    assert_output "2"
    run cat bazel-bin/src/css.AspectRulesLintStylelint.patch.out
    assert_output --partial "Unexpected empty block"
    run cat bazel-bin/src/css.AspectRulesLintStylelint.patch
    assert_output --partial -- "-  color: pink;"
}

@test "Stylelint strict source failures retain the actual diagnostic" {
    run bazel build \
        --aspects=//tools/lint:linters.bzl%stylelint \
        --output_groups=rules_lint_human,rules_lint_patch \
        --@rules_lint//lint:fix \
        --@rules_lint//lint:fail_on_violation \
        //src:css
    assert_failure
    assert_output --partial "Unexpected empty block"
}

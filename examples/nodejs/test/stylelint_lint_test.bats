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
    assert_output --partial "Empty block"
    run cat bazel-bin/src/css.AspectRulesLintStylelint.patch.exit_code
    assert_output "2"
    run cat bazel-bin/src/css.AspectRulesLintStylelint.patch.out
    assert_output --partial "Empty block"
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
    assert_output --partial "Empty block"
}

@test "Stylelint generated fix mode creates a valid patch and retains diagnostics" {
    run bazel build \
        --aspects=//tools/lint:linters.bzl%stylelint \
        --output_groups=rules_lint_human,rules_lint_patch \
        --@rules_lint//lint:fix \
        --@rules_lint//lint:fail_on_violation=false \
        //src:generated_css
    assert_success

    run cat bazel-bin/src/generated_css.AspectRulesLintStylelint.out.exit_code
    assert_output "2"
    run cat bazel-bin/src/generated_css.AspectRulesLintStylelint.out
    assert_output --partial "Empty block"
    run cat bazel-bin/src/generated_css.AspectRulesLintStylelint.patch.exit_code
    assert_output "2"
    run cat bazel-bin/src/generated_css.AspectRulesLintStylelint.patch.out
    assert_output --partial "Empty block"
    # Empty blocks cannot be auto-fixed, but the declared patch must exist.
    run cat bazel-bin/src/generated_css.AspectRulesLintStylelint.patch
    assert_success
    assert_output ""
}

@test "Stylelint external source remains lintable in fix mode" {
    run bazel test \
        --config=ci \
        --test_output=errors \
        --@rules_lint//lint:fix \
        --@rules_lint//lint:fail_on_violation=false \
        //test:stylelint_external_violation
    assert_success
}

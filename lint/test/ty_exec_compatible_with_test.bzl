"""Verify that lint_ty_aspect passes exec_compatible_with to aspect()."""

load("@bazel_skylib//lib:unittest.bzl", "analysistest", "asserts")
load("//lint:ty.bzl", "lint_ty_aspect")

# Every execution platform has the default value of the constraint_setting
# `//lint/test:lint_exec`. An aspect that requires a value that no platform has
# finds no execution platform, and Bazel stops before analysis, so no
# analysistest can assert that case.
_ty = lint_ty_aspect(
    binary = Label("//lint/test:ruff_failure"),
    config = Label("//lint/test:lint_test_xml_test.sh"),
    exec_compatible_with = [str(Label("//lint/test:lint_exec_default"))],
)

def _lints_test_impl(ctx):
    env = analysistest.begin(ctx)
    target = analysistest.target_under_test(env)
    asserts.true(env, hasattr(target[OutputGroupInfo], "rules_lint_human"))
    return analysistest.end(env)

ty_exec_compatible_with_test = analysistest.make(
    _lints_test_impl,
    extra_target_under_test_aspects = [_ty],
)

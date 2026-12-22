"""A Python rule with its own PyInfo-like provider, to test `py_info_providers` of the ty aspect."""

load("@rules_lint//lint:lint_test.bzl", "lint_test")
load("@rules_lint//lint:ty.bzl", "lint_ty_aspect")

ForeignPyInfo = provider(
    doc = "Stands in for a PyInfo that is not the one from rules_python.",
    fields = ["imports", "transitive_sources", "transitive_pyi_files"],
)

def _foreign_py_library_impl(ctx):
    package_root = ctx.workspace_name + "/" + ctx.label.package
    return [
        DefaultInfo(files = depset(ctx.files.srcs)),
        ForeignPyInfo(
            imports = depset(
                [package_root + "/" + path for path in ctx.attr.imports],
                transitive = [dep[ForeignPyInfo].imports for dep in ctx.attr.deps],
            ),
            transitive_sources = depset(
                ctx.files.srcs,
                transitive = [dep[ForeignPyInfo].transitive_sources for dep in ctx.attr.deps],
            ),
            transitive_pyi_files = depset(
                transitive = [dep[ForeignPyInfo].transitive_pyi_files for dep in ctx.attr.deps],
            ),
        ),
    ]

foreign_py_library = rule(
    implementation = _foreign_py_library_impl,
    attrs = {
        "deps": attr.label_list(providers = [ForeignPyInfo]),
        "imports": attr.string_list(),
        "srcs": attr.label_list(allow_files = [".py"]),
    },
)

_TY_CONFIG = Label("@//:pyproject.toml")
_TY_BINARY = Label("@rules_lint//lint:ty_bin")

ty_default_providers = lint_ty_aspect(
    binary = _TY_BINARY,
    config = _TY_CONFIG,
    rule_kinds = ["foreign_py_library"],
)

ty_foreign_providers = lint_ty_aspect(
    binary = _TY_BINARY,
    config = _TY_CONFIG,
    rule_kinds = ["foreign_py_library"],
    py_info_providers = [ForeignPyInfo],
)

ty_default_providers_test = lint_test(aspect = ty_default_providers)

ty_foreign_providers_test = lint_test(aspect = ty_foreign_providers)

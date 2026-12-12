load("@npm//:prettier/package_json.bzl", prettier = "bin")
load("@rules_lint//format:defs.bzl", "format_multirun")

package(default_visibility = ["//:__subpackages__"])

format_multirun(
    name = "format",
    visibility = ["//:__subpackages__"],
    yaml = "@rules_lint//format:yamlfmt",
)

# Opt-in alternative: format YAML with Prettier instead of yamlfmt.
prettier.prettier_binary(
    name = "prettier",
    env = {"BAZEL_BINDIR": "."},
)

format_multirun(
    name = "format_prettier",
    visibility = ["//:__subpackages__"],
    yaml = ":prettier",
    yaml_check_args = [
        "--check",
        "--log-level=warn",
    ],
    yaml_fix_args = [
        "--write",
        "--log-level=warn",
    ],
)

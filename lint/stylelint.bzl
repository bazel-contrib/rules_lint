"""Configures [Stylelint](https://stylelint.io/) to run as a Bazel aspect

First, all CSS sources must be the srcs of some Bazel rule.
You can use a `filegroup` with `lint-with-stylelint` in the `tags`:

```python
filegroup(
    name = "css",
    srcs = glob(["*.css"]),
    tags = ["lint-with-stylelint"],
)
```

See the `filegroup_tags` and `rule_kinds` attributes below to customize this behavior.

## Usage

Add `stylelint` as a `devDependency` in your `package.json`, and declare a binary target for Bazel to execute it.

For example in `tools/lint/BUILD.bazel`:

```starlark
load("@npm//:stylelint/package_json.bzl", stylelint_bin = "bin")
stylelint_bin.stylelint_binary(name = "stylelint")
```

Then declare the linter aspect, typically in `tools/lint/linters.bzl`:

```starlark
load("@rules_lint//lint:stylelint.bzl", "lint_stylelint_aspect")
stylelint = lint_stylelint_aspect(
    binary = Label("//tools/lint:stylelint"),
    config = Label("//:stylelintrc"),
)
```

Finally, register the aspect with your linting workflow, such as in `.aspect/cli/config.yaml` for `aspect lint`.
"""

load("@aspect_rules_js//js:libs.bzl", "js_lib_helpers")
load("@bazel_lib//lib:paths.bzl", "to_output_relative_path")
load("//lint/private:js_linter_inputs.bzl", "COPY_FILE_TO_BIN_TOOLCHAINS", "copy_or_reuse_bin_inputs")
load("//lint/private:lint_aspect.bzl", "LintOptionsInfo", "OPTIONAL_SARIF_PARSER_TOOLCHAIN", "OUTFILE_FORMAT", "filter_srcs", "output_files", "parse_to_sarif_action", "patch_and_output_files", "should_visit")
load("//lint/private:patcher_action.bzl", "patcher_attrs", "run_patcher")

_MNEMONIC = "AspectRulesLintStylelint"

def _gather_inputs(ctx, target, srcs, files = []):
    inputs = copy_or_reuse_bin_inputs(ctx, target, srcs)

    # Add the config file along with any deps it has on npm packages
    if "gather_files_from_js_providers" in dir(js_lib_helpers):
        # rules_js 1.x
        js_inputs = js_lib_helpers.gather_files_from_js_providers(
            [ctx.attr._config_file] + files,
            include_transitive_sources = True,
            include_declarations = False,
            include_npm_linked_packages = True,
        )
    else:
        # rules_js 2.x
        js_inputs = js_lib_helpers.gather_files_from_js_infos(
            [ctx.attr._config_file] + files,
            include_sources = True,
            include_transitive_sources = True,
            include_types = False,
            include_transitive_types = False,
            include_npm_sources = True,
        )
    return depset(inputs, transitive = [js_inputs])

def stylelint_action(ctx, executable, srcs, stderr, exit_code = None, env = {}, args = [], format = None, patch = None, target = None):
    """Spawn stylelint as a Bazel action

    Args:
        ctx: an action context OR aspect context
        executable: struct with an _stylelint field
        srcs: list of file objects to lint
        stderr: output file containing the stderr or --output-file of stylelint
        exit_code: output file containing the exit code of stylelint.
            If None, then fail the build when stylelint exits non-zero.
            Exit codes may be:
                1 - fatal error
                2 - lint problem
                64 - invalid CLI usage
                78 - invalid configuration file
        env: environment variables for stylelint
        args: additional command-line arguments
        format: a formatter to add as a command line argument
        patch: output file for patch (optional). If provided, uses run_patcher instead of run_shell.
        target: the aspect target, used to reuse bin-tree inputs already produced by the target
    """

    # copy_to_bin puts source inputs at bin/<execpath>, including external
    # repository names. Generated inputs already live in the output tree.
    source_paths = [src.path if src.is_source else to_output_relative_path(src) for src in srcs]
    file_inputs = []
    format_args = []
    if type(format) == "string":
        format_args = ["--formatter", format]
    elif format != None:
        format_args = ["--custom-formatter", "../../../" + format.files.to_list()[0].path]
        file_inputs.append(format)

    if patch != None:
        # Use run_patcher for fix mode
        args_list = list(args) + ["--fix"] + format_args + source_paths

        # rules_js copies the streams separately; sharing one destination would
        # let empty stdout overwrite stderr diagnostics. Strict mode leaves
        # streams uncaptured so launcher failures reach the action log.
        fix_stdout = ctx.actions.declare_file(stderr.basename + ".stdout", sibling = stderr) if stderr and exit_code else None
        fix_stderr = ctx.actions.declare_file(stderr.basename + ".stderr", sibling = stderr) if stderr and exit_code else None
        run_patcher(
            ctx,
            executable,
            inputs = _gather_inputs(ctx, target, srcs, file_inputs),
            args = args_list,
            # The patcher adds BAZEL_BINDIR before copying and diffing files.
            files_to_diff = source_paths,
            patch_out = patch,
            tools = [executable._stylelint],
            patch_cfg_env = {"BAZEL_BINDIR": ctx.bin_dir.path},
            stdout = fix_stdout,
            stderr = fix_stderr,
            exit_code = exit_code,
            mnemonic = _MNEMONIC,
            progress_message = "Linting %{label} with Stylelint",
        )
        if stderr:
            ctx.actions.run_shell(
                inputs = [fix_stdout, fix_stderr] if exit_code else [patch],
                outputs = [stderr],
                # Strict mode already fails on a nonzero fixer exit. Successful
                # formatter summaries are diagnostics, not lint violations.
                command = 'cat "$1" "$2" > "$3"' if exit_code else 'touch "$1"',
                arguments = [fix_stdout.path, fix_stderr.path, stderr.path] if exit_code else [stderr.path],
                mnemonic = "StylelintFixReport",
            )
    else:
        # Use run_shell for lint mode
        outputs = [stderr]
        action_args = ctx.actions.args()
        action_args.add_all(args)

        # rules_js runs from the bin tree; generated execpaths repeat that prefix.
        action_args.add_all(source_paths)

        if exit_code:
            command = "{stylelint} $@ 2>{stderr}; echo $? >" + exit_code.path
            outputs.append(exit_code)
        else:
            # Create empty file on success, as Bazel expects one
            command = "{stylelint} $@ && touch {stderr}"

        if type(format) == "string":
            action_args.add_all(["--formatter", format])
        elif format != None:
            action_args.add_all(["--custom-formatter", "../../../" + format.files.to_list()[0].path])
            file_inputs.append(format)

        ctx.actions.run_shell(
            inputs = _gather_inputs(ctx, target, srcs, file_inputs),
            outputs = outputs,
            command = command.format(stylelint = executable._stylelint.path, stderr = stderr.path),
            arguments = [action_args],
            mnemonic = _MNEMONIC,
            env = dict(env, **{
                "BAZEL_BINDIR": ctx.bin_dir.path,
            }),
            progress_message = "Linting %{label} with Stylelint",
            tools = [executable._stylelint],
        )

# buildifier: disable=function-docstring
def _stylelint_aspect_impl(target, ctx):
    if not should_visit(ctx.rule, ctx.attr._rule_kinds, ctx.attr._filegroup_tags):
        return []

    files_to_lint = filter_srcs(ctx.rule)
    if ctx.attr._options[LintOptionsInfo].fix:
        outputs, info = patch_and_output_files(_MNEMONIC, target, ctx)
    else:
        outputs, info = output_files(_MNEMONIC, target, ctx)

    # https://stylelint.io/user-guide/cli#--color---no-color
    color_options = ["--color"] if ctx.attr._options[LintOptionsInfo].color else ["--no-color"]

    stylelint_action(
        ctx,
        ctx.executable,
        files_to_lint,
        outputs.human.out,
        outputs.human.exit_code,
        args = color_options + ctx.attr._args,
        target = target,
    )
    patch_exit_code = None
    patch_output = None
    if ctx.attr._options[LintOptionsInfo].fix:
        patch_output = ctx.actions.declare_file(OUTFILE_FORMAT.format(
            label = target.label.name,
            mnemonic = _MNEMONIC,
            suffix = "patch.out",
        ))
        if outputs.human.exit_code:
            patch_exit_code = ctx.actions.declare_file(OUTFILE_FORMAT.format(
                label = target.label.name,
                mnemonic = _MNEMONIC,
                suffix = "patch.exit_code",
            ))
        stylelint_action(
            ctx,
            ctx.executable,
            files_to_lint,
            patch_output,
            patch_exit_code,
            args = color_options + ctx.attr._args,
            patch = outputs.patch,
            target = target,
        )

    raw_machine_report = ctx.actions.declare_file(OUTFILE_FORMAT.format(label = target.label.name, mnemonic = _MNEMONIC, suffix = "raw_machine_report"))

    # TODO(alex): if we run with --fix, this will report the issues that were fixed. Does a machine reader want to know about them?
    stylelint_action(ctx, ctx.executable, files_to_lint, raw_machine_report, outputs.machine.exit_code, args = ctx.attr._args, format = ctx.attr._compact_formatter, target = target)

    # We could probably use https://www.npmjs.com/package/stylelint-sarif-formatter instead.
    parse_to_sarif_action(ctx, _MNEMONIC, raw_machine_report, outputs.machine.out)

    if patch_output:
        # Strict mode propagates process failures directly and has no status files.
        # Captured mode pairs each report with its own status for lint_test.
        patch_reports = [patch_output] + ([patch_exit_code] if patch_exit_code else [])
        info = OutputGroupInfo(
            rules_lint_human = depset(patch_reports, transitive = [info.rules_lint_human]),
            rules_lint_machine = info.rules_lint_machine,
            rules_lint_patch = info.rules_lint_patch,
        )

    return [info]

def lint_stylelint_aspect(binary, config, rule_kinds = ["css_library"], filegroup_tags = ["lint-with-stylelint"], args = []):
    """A factory function to create a linter aspect.

    Args:
        binary: the stylelint binary, typically a rule like

            ```
            load("@npm//:stylelint/package_json.bzl", stylelint_bin = "bin")
            stylelint_bin.stylelint_binary(name = "stylelint")
            ```
        config: label(s) of the stylelint config file
        rule_kinds: which [kinds](https://bazel.build/query/language#kind) of rules should be visited by the aspect
        filegroup_tags: which tags on a `filegroup` indicate that it should be visited by the aspect
        args: additional command-line arguments to pass to stylelint
    """

    return aspect(
        implementation = _stylelint_aspect_impl,
        attrs = patcher_attrs | {
            "_options": attr.label(
                default = "//lint:options",
                providers = [LintOptionsInfo],
            ),
            "_stylelint": attr.label(
                default = binary,
                executable = True,
                cfg = "exec",
            ),
            "_config_file": attr.label(
                default = config,
                allow_files = True,
            ),
            "_compact_formatter": attr.label(
                default = "@rules_lint//lint/js:stylelint.compact-formatter",
                allow_single_file = True,
                cfg = "exec",
            ),
            "_filegroup_tags": attr.string_list(
                default = filegroup_tags,
            ),
            "_rule_kinds": attr.string_list(
                default = rule_kinds,
            ),
            "_args": attr.string_list(
                default = args,
            ),
        },
        toolchains = COPY_FILE_TO_BIN_TOOLCHAINS + [OPTIONAL_SARIF_PARSER_TOOLCHAIN],
    )

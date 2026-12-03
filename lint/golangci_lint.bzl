"""API for declaring a golangci-lint lint aspect that visits go_{library,binary,test} rules.

Typical usage in `tools/lint/linters.bzl`:

```starlark
load("@rules_lint//lint:golangci_lint.bzl", "lint_golangci_lint_aspect")

golangci_lint = lint_golangci_lint_aspect(
    binary = Label("@rules_lint//lint:golangci_lint_bin"),
    config = Label("//:.golangci.yml"),
)
```

The aspect lints one Go package per action. It does not call Bazel or the
network, so the results are safe to cache remotely.

rules_go's `go_pkg_info_aspect` already gives us, for each package:
- package metadata (`.pkg.json`),
- type info of dependencies (`.x`),
- the compiled standard library.

We run the real golangci-lint binary. We point `GOPACKAGESDRIVER` at our own
driver (`//lint/private/gopackagesdriver_static`), which only reads those files.

Requires rules_go >= 0.61.0 (for cgo test inputs).
"""

load("@io_bazel_rules_go//go/private:mode.bzl", "installsuffix")
load("@io_bazel_rules_go//go/private:providers.bzl", "GoConfigInfo", "GoStdLib")
load("@io_bazel_rules_go//go/tools/gopackagesdriver:aspect.bzl", "GoPkgInfo", "go_pkg_info_aspect")
load("//lint/private:lint_aspect.bzl", "LintOptionsInfo", "OUTFILE_FORMAT", "SARIF_PARSER_TOOLCHAIN", "output_files", "should_visit")

_MNEMONIC = "AspectRulesLintGolangciLint"

# Gives us the Go SDK (GOROOT and the `go` binary).
_GO_TOOLCHAIN = "@io_bazel_rules_go//go:toolchain"
_DRIVER_TOOLCHAIN = Label("//tools/toolchains:gopackagesdriver_toolchain_type")

def _stage_pkg_metadata(ctx, pkg_info, mnemonic):
    """Copy all package metadata files into one directory, so the driver can find them.

    Args:
        ctx: aspect evaluation context
        pkg_info: the GoPkgInfo provider from go_pkg_info_aspect
        mnemonic: action name

    Returns:
        the directory with all .pkg.json files.
    """

    # Package metadata (.pkg.json) for this package and all its dependencies.
    pkg_metadata_files = pkg_info.pkg_json_files

    # One metadata file that describes every standard library package.
    # Include it. Without it, the driver does not know any stdlib package
    # (fmt, encoding/xml, ...).
    stdlib_pkg_metadata_files = [pkg_info.stdlib_json_file] if pkg_info.stdlib_json_file else []

    all_pkg_metadata_files = depset(direct = stdlib_pkg_metadata_files, transitive = [pkg_metadata_files])
    pkg_metadata_dir = ctx.actions.declare_directory(OUTFILE_FORMAT.format(label = ctx.label.name, mnemonic = mnemonic, suffix = "pkgjson.d"))
    copy_args = ctx.actions.args()
    copy_args.add(pkg_metadata_dir.path)
    copy_args.add_all(all_pkg_metadata_files)
    ctx.actions.run_shell(
        inputs = all_pkg_metadata_files,
        outputs = [pkg_metadata_dir],
        command = 'dir="$1"; shift; mkdir -p "$dir"; for f in "$@"; do dest="$dir/$(basename "$f")"; cp -f "$f" "$dest"; chmod u+w "$dest"; done',
        arguments = [copy_args],
        mnemonic = mnemonic + "Stage",
        progress_message = "Staging Go package metadata for %{label}",
    )
    return pkg_metadata_dir

def _driver_env(ctx, driver, pkg_metadata_dir, stdlib_archive_dirs, mode):
    """Environment variables that tell the driver and Go where everything is.

    Args:
        ctx: aspect evaluation context
        driver: our GOPACKAGESDRIVER binary
        pkg_metadata_dir: the directory from _stage_pkg_metadata
        stdlib_archive_dirs: the compiled stdlib (a list with the "pkg" directory)
        mode: the rules_go GoConfigInfo of the linted target's configuration

    Returns:
        a dict of environment variables for the lint action.
    """
    action_env = {
        "GOPACKAGESDRIVER": driver.path,
        "GOPACKAGESDRIVER_JSON_DIR": pkg_metadata_dir.path,
        "GOPACKAGESDRIVER_ROOTS": str(ctx.label),
        # The metadata files contain Bazel path placeholders. The action runs
        # in the execroot, so all of them resolve to the current directory.
        "GOPACKAGESDRIVER_EXECROOT": ".",
        "GOPACKAGESDRIVER_WORKSPACE": ".",
        "GOPACKAGESDRIVER_OUTPUT_BASE": ".",
        "GOFLAGS": "-mod=mod",
        "GOPROXY": "off",
        # The Go type importer has a data race (golang/go #34895, #67725,
        # #70015). It can crash with "concurrent map read and map write".
        # One CPU thread stops this in practice, but it is not a full guarantee.
        # Each action lints only one package, so the speed cost is small.
        "GOMAXPROCS": "1",
        # Load and type-check for the target's platform and build tags, which
        # the compiled stdlib was built with.
        "GOOS": mode.goos,
        "GOARCH": mode.goarch,
        "GOTAGS": ",".join(mode.tags),
    }

    # Tell the driver where the compiled stdlib is. go install puts it under
    # rules_go's installsuffix for the build mode (<goos>_<goarch>, plus _race
    # or _msan). The driver adds "<importpath>.a" to this path, for example
    # ".../pkg/linux_amd64" + "/fmt.a".
    if stdlib_archive_dirs:
        action_env["GOPACKAGESDRIVER_STDLIB_PKG_DIR"] = stdlib_archive_dirs[0].path + "/" + installsuffix(mode)

    return action_env

def _lint_inputs(pkg_info, sdk, driver, config, pkg_metadata_dir, stdlib_archive_dirs):
    """Every file the lint action can see in the sandbox.

    Args:
        pkg_info: the GoPkgInfo provider from go_pkg_info_aspect
        sdk: the rules_go GoSDK provider
        driver: our GOPACKAGESDRIVER binary
        config: the .golangci.yml config file
        pkg_metadata_dir: the directory from _stage_pkg_metadata
        stdlib_archive_dirs: the compiled stdlib (a list with the "pkg" directory)

    Returns:
        a depset of input files.
    """

    # Type info (.x) for all dependencies. The linter reads these, so it does
    # not need to type-check dependency sources.
    pkg_type_info_files = pkg_info.export_files

    # Go files the compiler really reads, for this package and all its
    # dependencies. Includes generated files and cgo output.
    # Some analyzers (for example printf) must read dependency code to learn
    # "facts" about it. The cache starts empty on every run, so they need the
    # dependency sources each time.
    go_source_files = pkg_info.compiled_go_files

    # The metadata files come in only through pkg_metadata_dir: the driver
    # reads that directory, never the original files.
    return depset(
        direct = [pkg_metadata_dir, driver, config, sdk.root_file] + stdlib_archive_dirs,
        transitive = [pkg_type_info_files, go_source_files, pkg_info.stdlib_cache_dir, sdk.srcs, sdk.headers, sdk.tools, sdk.libs, depset([sdk.go])],
    )

def _lint_shell_command(goroot, stdout, sarif, exit_code):
    """Build the shell script: temp cache, Go path, run golangci-lint, copy SARIF.

    The script expects $1 to be the golangci-lint binary, and the rest of the
    arguments to be golangci-lint's own arguments.

    Args:
        goroot: GOROOT, relative to the execroot
        stdout: output file for the human-readable report
        sarif: output file for the raw SARIF report
        exit_code: optional output file for the exit code; if None, the script fails on findings

    Returns:
        the shell script as one string.
    """

    # Give each action its own new, empty cache and temp directory.
    # A shared /tmp would leak cache state between actions. golangci-lint also
    # locks a file in TMPDIR, so a shared TMPDIR would stop actions running in parallel.
    setup_temp_cache = """cache_dir="$(mktemp -d)" || exit 1; trap 'rm -rf "$cache_dir"' EXIT; """
    setup_temp_cache += 'export HOME="$cache_dir" GOCACHE="$cache_dir/go" GOLANGCI_LINT_CACHE="$cache_dir/golangci" TMPDIR="$cache_dir/tmp"; mkdir -p "$TMPDIR"; '

    # golangci-lint runs `go env`, so `go` must be on PATH.
    # The path must be absolute: Go will not run a binary found through a
    # relative path. So we add $PWD in front.
    setup_go_path = 'export GOROOT="$PWD/' + goroot + '"; export PATH="$GOROOT/bin:$PATH"; '

    # Use an absolute SARIF path. With a relative path, golangci-lint writes
    # outside the sandbox and fails. We copy the file to the Bazel output after.
    # The "./..." pattern is required by the CLI, but the driver ignores it:
    # it gets the package from GOPACKAGESDRIVER_ROOTS.
    set_sarif_path = 'gl_sarif="$PWD/rules_lint_golangci.sarif"; '
    run_golangci_lint = '"$bin" "$@" --output.sarif.path "$gl_sarif" ./... >' + stdout.path + " 2>&1"
    copy_sarif = 'cp "$gl_sarif" ' + sarif.path

    # $1 is the golangci-lint binary. After `shift`, "$@" is its arguments.
    # We do not use str.format, because its {} would clash with shell $@ and $?.
    if exit_code:
        # golangci-lint exits with 1 when it finds issues. Save the code; do not fail.
        return setup_temp_cache + setup_go_path + set_sarif_path + 'bin="$1"; shift; ' + run_golangci_lint + "; echo $? >" + exit_code.path + "; " + copy_sarif

    # Fail with golangci-lint's exit code, and print the findings.
    return setup_temp_cache + setup_go_path + set_sarif_path + 'bin="$1"; shift; ' + run_golangci_lint + "; status=$?; " + copy_sarif + '; if [ "$status" -ne 0 ]; then cat ' + stdout.path + ' >&2; fi; exit "$status"'

def golangci_lint_action(ctx, executable, driver, pkg_info, sdk, stdlib, mode, config, stdout, sarif, exit_code = None, options = [], mnemonic = _MNEMONIC):
    """Run golangci-lint on one Go package.

    Args:
        ctx: aspect evaluation context
        executable: the golangci-lint binary
        driver: our GOPACKAGESDRIVER binary
        pkg_info: the GoPkgInfo provider from go_pkg_info_aspect
        sdk: the rules_go GoSDK provider (gives GOROOT and the go binary)
        stdlib: the rules_go GoStdLib provider (the compiled standard library)
        mode: the rules_go GoConfigInfo of the linted target's configuration
        config: the .golangci.yml config file
        stdout: output file for the human-readable report
        sarif: output file for the raw SARIF report (before path cleanup)
        exit_code: optional output file for the exit code; if None, the action fails on findings
        options: extra golangci-lint flags
        mnemonic: action name; use a different one for each differently configured aspect.

    Returns:
        nothing; declares the lint action.
    """

    # The standard library that rules_go compiled. It has one item: the "pkg"
    # directory, laid out as pkg/<installsuffix>/<importpath>.a.
    # Each .a holds type info + machine code. The linter uses only the type info.
    # We cannot use sdk.libs: it is empty for Go >= 1.20.
    stdlib_archive_dirs = stdlib.libs.to_list()

    pkg_metadata_dir = _stage_pkg_metadata(ctx, pkg_info, mnemonic)

    golangci_args = ctx.actions.args()
    golangci_args.add("run")
    golangci_args.add("--config", config.path)
    golangci_args.add_all(options)

    binary_args = ctx.actions.args()
    binary_args.add(executable.path)

    lint_outputs = [stdout, sarif]
    if exit_code:
        lint_outputs.append(exit_code)

    ctx.actions.run_shell(
        inputs = _lint_inputs(pkg_info, sdk, driver, config, pkg_metadata_dir, stdlib_archive_dirs),
        outputs = lint_outputs,
        # GOROOT is the directory of the SDK root file.
        command = _lint_shell_command(sdk.root_file.dirname, stdout, sarif, exit_code),
        arguments = [binary_args, golangci_args],
        env = _driver_env(ctx, driver, pkg_metadata_dir, stdlib_archive_dirs, mode),
        mnemonic = mnemonic,
        progress_message = "Linting %{label} with golangci-lint",
        tools = [executable, driver],
        toolchain = _DRIVER_TOOLCHAIN,
    )

def _normalize_sarif_action(ctx, raw_sarif, normalized_sarif):
    """Change the file paths in golangci-lint's SARIF to workspace-relative paths.

    golangci-lint writes paths relative to the Bazel execroot, such as
    `../../../tools/sarif/sarif.go`. These paths differ on each machine, so the
    SARIF output could not be shared through a remote cache.

    This action keeps only the part after `/execroot/<repo>/`. For example:
    - a file in this repo becomes `tools/sarif/sarif.go`,
    - a file in a dependency becomes `external/...`.

    Args:
        ctx: aspect evaluation context
        raw_sarif: the SARIF file that golangci-lint wrote
        normalized_sarif: output file for the SARIF with fixed paths
    """
    parser_args = ctx.actions.args()
    parser_args.add("-in", raw_sarif.path)
    parser_args.add("-out", normalized_sarif.path)
    parser_args.add("-label", ctx.label)
    parser_args.add("-mnemonic", _MNEMONIC)
    ctx.actions.run(
        inputs = [raw_sarif],
        outputs = [normalized_sarif],
        executable = ctx.toolchains[SARIF_PARSER_TOOLCHAIN].sarif_parser_info.bin,
        toolchain = SARIF_PARSER_TOOLCHAIN,
        arguments = [parser_args],
        mnemonic = ctx.attr._mnemonic + "Sarif",
        progress_message = "Normalizing golangci-lint SARIF URIs for %{label}",
    )

# buildifier: disable=function-docstring
def _golangci_lint_aspect_impl(target, ctx):
    if not should_visit(ctx.rule, ctx.attr._rule_kinds):
        return []
    if GoPkgInfo not in target:
        return []

    pkg_info = target[GoPkgInfo]
    go_sdk = ctx.toolchains[_GO_TOOLCHAIN].sdk
    compiled_stdlib = ctx.attr._go_stdlib[GoStdLib]
    go_mode = ctx.attr._go_config[GoConfigInfo]

    lint_options = ctx.attr._options[LintOptionsInfo]
    report_files, lint_info = output_files(ctx.attr._mnemonic, target, ctx)

    extra_flags = []
    if lint_options.color:
        extra_flags.extend(["--color", "always"])

    # Fix mode is not supported. golangci-lint --fix edits the sources in place.
    # It does not print a diff (as shellcheck --format diff does).

    # golangci-lint writes SARIF here. We then fix its paths into the machine output.
    raw_sarif = ctx.actions.declare_file(OUTFILE_FORMAT.format(label = target.label.name, mnemonic = ctx.attr._mnemonic, suffix = "raw_sarif"))

    golangci_lint_action(
        ctx,
        ctx.executable._golangci_lint,
        ctx.toolchains[_DRIVER_TOOLCHAIN].gopackagesdriver_info.bin,
        pkg_info,
        go_sdk,
        compiled_stdlib,
        go_mode,
        ctx.file._config_file,
        report_files.human.out,
        raw_sarif,
        report_files.human.exit_code,
        extra_flags,
        mnemonic = ctx.attr._mnemonic,
    )

    _normalize_sarif_action(ctx, raw_sarif, report_files.machine.out)

    # One action makes both reports, so the machine exit code is the same file.
    if report_files.machine.exit_code:
        ctx.actions.symlink(output = report_files.machine.exit_code, target_file = report_files.human.exit_code)

    return [lint_info]

def lint_golangci_lint_aspect(binary, config, rule_kinds = ["go_library", "go_binary", "go_test"], mnemonic = _MNEMONIC):
    """A factory function to create a golangci-lint linter aspect.

    Attrs:
        binary: a golangci-lint executable, typically `@rules_lint//lint:golangci_lint_bin`.
        config: the `.golangci.yml` config file.
        rule_kinds: which rule kinds to visit; defaults to go_library, go_binary, go_test.
        mnemonic: action name; use a different one for each differently configured aspect.

    Returns:
        an aspect definition.
    """
    return aspect(
        implementation = _golangci_lint_aspect_impl,
        # Reuse rules_go's per-package files (.pkg.json, .x, stdlib).
        requires = [go_pkg_info_aspect],
        attrs = {
            "_mnemonic": attr.string(default = mnemonic),
            "_options": attr.label(
                default = "//lint:options",
                providers = [LintOptionsInfo],
            ),
            "_golangci_lint": attr.label(
                default = binary,
                executable = True,
                cfg = "exec",
            ),
            "_config_file": attr.label(
                default = config,
                allow_single_file = True,
            ),
            "_go_stdlib": attr.label(
                default = "@io_bazel_rules_go//:stdlib",
                providers = [GoStdLib],
            ),
            "_go_config": attr.label(
                default = "@io_bazel_rules_go//:go_config",
                providers = [GoConfigInfo],
            ),
            "_rule_kinds": attr.string_list(
                default = rule_kinds,
            ),
        },
        toolchains = [_GO_TOOLCHAIN, _DRIVER_TOOLCHAIN, SARIF_PARSER_TOOLCHAIN],
    )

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

load("@bazel_skylib//rules:common_settings.bzl", "BuildSettingInfo")
load("@io_bazel_rules_go//go/private:providers.bzl", "GoArchive", "GoStdLib")
load("@io_bazel_rules_go//go/tools/gopackagesdriver:aspect.bzl", "GoPkgInfo", "go_pkg_info_aspect")
load("//lint/private:lint_aspect.bzl", "LintOptionsInfo", "OUTFILE_FORMAT", "SARIF_PARSER_TOOLCHAIN", "output_files", "should_visit")

_MNEMONIC = "AspectRulesLintGolangciLint"

# Gives us the Go SDK (GOROOT and the `go` binary).
_GO_TOOLCHAIN = "@io_bazel_rules_go//go:toolchain"
_DRIVER_TOOLCHAIN = Label("//tools/toolchains:gopackagesdriver_toolchain_type")

# A fact cache is a directory with golangci-lint cache entries (analyzer facts
# and results) for one package. Packages pass their caches up to dependents.
GolangciFactsInfo = provider(
    doc = "Transitive golangci-lint fact caches for a Go package.",
    fields = {"caches": "depset of directories: this package's cache plus all dependency caches"},
)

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
        # Packages with the same target name (e.g. golang.org/x/text's language
        # and internal/language) share a basename. Number the later ones so
        # neither overwrites the other; unique basenames are kept as they are.
        command = 'dir="$1"; shift; mkdir -p "$dir"; for f in "$@"; do name="$(basename "$f")"; dest="$dir/$name"; i=1; while [ -e "$dest" ]; do i=$((i+1)); dest="$dir/$i-$name"; done; cp "$f" "$dest"; chmod u+w "$dest"; done',
        arguments = [copy_args],
        mnemonic = mnemonic + "Stage",
        progress_message = "Staging Go package metadata for %{label}",
    )
    return pkg_metadata_dir

def _action_env(ctx, driver, pkg_metadata_dir, stdlib_archive_dirs, fact_cache):
    """Environment variables that tell the driver, Go and the fact cache helper where everything is.

    Args:
        ctx: aspect evaluation context
        driver: our GOPACKAGESDRIVER binary
        pkg_metadata_dir: the directory from _stage_pkg_metadata
        stdlib_archive_dirs: the compiled stdlib (a list with the "pkg" directory)
        fact_cache: struct(tool, dep_cache_list, dep_caches, own_cache)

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
    }

    # Paths are execroot-relative; debug stats go to stderr, never the protocol.
    if fact_cache:
        action_env["GOLANGCI_LINT_CACHEPROG"] = fact_cache.tool.path + " -import-file=" + fact_cache.dep_cache_list.path + " -dir=" + fact_cache.own_cache.path + (" -stats" if getattr(fact_cache, "stats", False) else "")

    # Tell the driver where the compiled stdlib is.
    # The driver adds "<goos>_<goarch>/<importpath>.a" to this path, for example
    # ".../pkg" + "linux_amd64/fmt.a". So point at "pkg", not at pkg/<goos>_<goarch>.
    if stdlib_archive_dirs:
        action_env["GOPACKAGESDRIVER_STDLIB_PKG_DIR"] = stdlib_archive_dirs[0].path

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
    # "facts" about it. Usually the facts come from the dependency's fact
    # cache. If a cache has no entry, golangci-lint analyzes that dependency
    # from source, so the sources must be here.
    go_source_files = pkg_info.compiled_go_files

    # The metadata files come in only through pkg_metadata_dir: the driver
    # reads that directory, never the original files.
    return depset(
        direct = [pkg_metadata_dir, driver, config, sdk.root_file] + stdlib_archive_dirs,
        transitive = [pkg_type_info_files, go_source_files, pkg_info.stdlib_cache_dir, sdk.srcs, sdk.headers, sdk.tools, sdk.libs, depset([sdk.go])],
    )

def _lint_shell_command(goroot, stdout, sarif, exit_code, fact_cache):
    """Build the shell script: temp cache, Go path, fact cache, run golangci-lint, copy SARIF.

    The script expects $1 to be the golangci-lint binary, and the rest of the
    arguments to be golangci-lint's own arguments.

    Args:
        goroot: GOROOT, relative to the execroot
        stdout: output file for the human-readable report
        sarif: output file for the raw SARIF report
        exit_code: output file for the exit code
        fact_cache: struct(tool, dep_cache_list, dep_caches, own_cache)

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

    # Create this package's fact cache. Bazel needs the declared directory even
    # if golangci-lint stops before it starts the fact cache helper.
    setup_fact_cache = ('mkdir -p "' + fact_cache.own_cache.path + '"; ') if fact_cache else ""

    # Use an absolute SARIF path. With a relative path, golangci-lint writes
    # outside the sandbox and fails. We copy the file to the Bazel output after.
    # The "./..." pattern is required by the CLI, but the driver ignores it:
    # it gets the package from GOPACKAGESDRIVER_ROOTS.
    set_sarif_path = 'gl_sarif="$PWD/rules_lint_golangci.sarif"; '

    # Report destinations are owned by the action, overriding config/caller paths.
    run_golangci_lint = '"$bin" "$@" --output.text.path stdout --output.sarif.path "$gl_sarif" ./... >' + stdout.path + " 2>&1"
    copy_sarif = 'cp "$gl_sarif" ' + sarif.path + " || { cat " + stdout.path + " >&2; exit 1; }"

    # $1 is the golangci-lint binary. After `shift`, "$@" is its arguments.
    # We do not use str.format, because its {} would clash with shell $@ and $?.
    # golangci-lint exits with 1 when it finds issues. Save the code; never fail
    # here, or Bazel would throw away the fact cache (see _check_exit_code_action).
    return setup_temp_cache + setup_go_path + setup_fact_cache + set_sarif_path + 'bin="$1"; shift; ' + run_golangci_lint + "; echo $? >" + exit_code.path + "; " + copy_sarif

def _check_exit_code_action(ctx, unchecked_stdout, unchecked_sarif, unchecked_exit_code, stdout, sarif, mnemonic):
    """Fail the build if golangci-lint found issues (used with fail_on_violation).

    We use two actions for one package:
    1. The golangci-lint action. It never fails. It writes the reports and the
       exit code to "unchecked" files, and it writes the fact cache.
    2. This action. It copies the unchecked reports to the real report outputs,
       reads the exit code, and fails if the code is not 0.

    Bazel throws away all outputs of a failed action. Only this action can
    fail, so the fact cache of action 1 always stays. Packages that depend on
    this package can still use its facts, even when it has findings.

    This action copies the reports, so Bazel must run it to get them. If
    action 1 wrote the reports directly, nothing would need this action, and
    it would never run.

    Args:
        ctx: aspect evaluation context
        unchecked_stdout: the human-readable report from the golangci-lint action
        unchecked_sarif: the raw SARIF report from the golangci-lint action
        unchecked_exit_code: the exit code from the golangci-lint action
        stdout: output file for the human-readable report
        sarif: output file for the raw SARIF report
        mnemonic: action name
    """
    check_args = ctx.actions.args()
    check_args.add_all([unchecked_stdout, unchecked_sarif, unchecked_exit_code, stdout, sarif])
    ctx.actions.run_shell(
        inputs = [unchecked_stdout, unchecked_sarif, unchecked_exit_code],
        outputs = [stdout, sarif],
        # Print the findings on failure, so the failed action shows them.
        command = 'cp "$1" "$4"; cp "$2" "$5"; status="$(cat "$3")"; if [ "$status" -ne 0 ]; then cat "$4" >&2; fi; exit "$status"',
        arguments = [check_args],
        mnemonic = mnemonic + "CheckExitCode",
        progress_message = "Checking golangci-lint exit code for %{label}",
    )

def golangci_lint_action(ctx, executable, driver, pkg_info, sdk, stdlib, config, stdout, sarif, exit_code = None, options = [], mnemonic = _MNEMONIC, *, fact_cache = None):
    """Run golangci-lint on one Go package.

    Args:
        ctx: aspect evaluation context
        executable: the golangci-lint binary
        driver: our GOPACKAGESDRIVER binary
        pkg_info: the GoPkgInfo provider from go_pkg_info_aspect
        sdk: the rules_go GoSDK provider (gives GOROOT and the go binary)
        stdlib: the rules_go GoStdLib provider (the compiled standard library)
        config: the .golangci.yml config file
        stdout: output file for the human-readable report
        sarif: output file for the raw SARIF report (before path cleanup)
        exit_code: optional output file for the exit code; if None, the build fails on
            findings (through _check_exit_code_action)
        options: extra golangci-lint flags
        mnemonic: action name; use a different one for each differently configured aspect.
        fact_cache: optional struct(tool, dep_cache_list, dep_caches, own_cache).
            golangci-lint reads its cache from the dependency caches (dep_caches,
            listed one per line in dep_cache_list) and writes to own_cache.

    Returns:
        nothing; declares the lint action.
    """

    # The standard library that rules_go compiled. It has one item: the "pkg"
    # directory, laid out as pkg/<goos>_<goarch>/<importpath>.a.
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

    # Without exit_code, the build must fail on findings. golangci-lint writes
    # to "unchecked" files, and _check_exit_code_action copies them to the real
    # outputs, or fails.
    check_exit_code = not exit_code
    if check_exit_code:
        run_stdout = ctx.actions.declare_file(OUTFILE_FORMAT.format(label = ctx.label.name, mnemonic = mnemonic, suffix = "unchecked.out"))
        run_sarif = ctx.actions.declare_file(OUTFILE_FORMAT.format(label = ctx.label.name, mnemonic = mnemonic, suffix = "unchecked.sarif"))
        run_exit_code = ctx.actions.declare_file(OUTFILE_FORMAT.format(label = ctx.label.name, mnemonic = mnemonic, suffix = "unchecked.exit_code"))
    else:
        run_stdout, run_sarif, run_exit_code = stdout, sarif, exit_code

    ctx.actions.run_shell(
        # The dependency caches and their list, so the helper can read them.
        inputs = depset(
            direct = [fact_cache.dep_cache_list] if fact_cache else [],
            transitive = [
                _lint_inputs(pkg_info, sdk, driver, config, pkg_metadata_dir, stdlib_archive_dirs),
                fact_cache.dep_caches if fact_cache else depset(),
            ],
        ),
        # This package's cache is an output, so Bazel keeps it.
        outputs = [run_stdout, run_sarif, run_exit_code] + ([fact_cache.own_cache] if fact_cache else []),
        # GOROOT is the directory of the SDK root file.
        command = _lint_shell_command(sdk.root_file.dirname, run_stdout, run_sarif, run_exit_code, fact_cache),
        arguments = [binary_args, golangci_args],
        env = _action_env(ctx, driver, pkg_metadata_dir, stdlib_archive_dirs, fact_cache),
        mnemonic = mnemonic,
        progress_message = "Linting %{label} with golangci-lint",
        tools = [executable, driver] + ([fact_cache.tool] if fact_cache else []),
        toolchain = _DRIVER_TOOLCHAIN,
    )

    if check_exit_code:
        _check_exit_code_action(ctx, run_stdout, run_sarif, run_exit_code, stdout, sarif, mnemonic)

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

def _dep_fact_caches(ctx):
    """The fact caches of a target's Go dependencies, and of their dependencies.

    Args:
        ctx: aspect evaluation context

    Returns:
        a depset of fact cache directories.
    """
    dep_caches = []
    for attr_name in ("deps", "embed"):
        for dep in getattr(ctx.rule.attr, attr_name, None) or []:
            if GolangciFactsInfo in dep:
                dep_caches.append(dep[GolangciFactsInfo].caches)
    return depset(transitive = dep_caches)

def _write_fact_cache_list(ctx, output, fact_caches):
    """Write one fact cache path per line. The fact cache helper reads it (-import-file).

    Args:
        ctx: aspect evaluation context
        output: the file to write
        fact_caches: a depset of fact cache directories
    """
    cache_paths = ctx.actions.args()
    cache_paths.set_param_file_format("multiline")
    cache_paths.add_all(fact_caches, expand_directories = False)
    ctx.actions.write(output = output, content = cache_paths)

# buildifier: disable=function-docstring
def _golangci_lint_aspect_impl(target, ctx):
    if GoPkgInfo not in target:
        return []

    # Every Go package gets a fact cache, also when it is not linted itself
    # (other rule kinds, "no-lint" targets, external repos). Packages that
    # depend on it need its facts.
    lint_this_target = should_visit(ctx.rule, ctx.attr._rule_kinds)

    cache_enabled = ctx.attr._fact_cache[BuildSettingInfo].value
    if not cache_enabled and not lint_this_target:
        return []

    dep_fact_caches = _dep_fact_caches(ctx) if cache_enabled else depset()

    # Source-only go_source targets have no compiled package to lint. Their
    # sources remain covered by the embedding library in both modes.
    if GoArchive not in target:
        return [GolangciFactsInfo(caches = dep_fact_caches)] if cache_enabled else []

    fact_cache = None
    facts_info = None
    if cache_enabled:
        dep_fact_cache_list = ctx.actions.declare_file(OUTFILE_FORMAT.format(label = target.label.name, mnemonic = ctx.attr._mnemonic, suffix = "facts.imports"))
        _write_fact_cache_list(ctx, dep_fact_cache_list, dep_fact_caches)
        own_fact_cache = ctx.actions.declare_directory(OUTFILE_FORMAT.format(label = target.label.name, mnemonic = ctx.attr._mnemonic, suffix = "facts.d"))
        facts_info = GolangciFactsInfo(caches = depset(direct = [own_fact_cache], transitive = [dep_fact_caches]))
        fact_cache = struct(
            tool = ctx.executable._cacheprog,
            dep_cache_list = dep_fact_cache_list,
            dep_caches = dep_fact_caches,
            own_cache = own_fact_cache,
            stats = ctx.attr._options[LintOptionsInfo].debug,
        )

    pkg_info = target[GoPkgInfo]
    go_sdk = ctx.toolchains[_GO_TOOLCHAIN].sdk
    compiled_stdlib = ctx.attr._go_stdlib[GoStdLib]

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
        ctx.file._config_file,
        report_files.human.out,
        raw_sarif,
        report_files.human.exit_code,
        extra_flags,
        mnemonic = ctx.attr._mnemonic,
        fact_cache = fact_cache,
    )

    _normalize_sarif_action(ctx, raw_sarif, report_files.machine.out)

    # One action makes both reports, so the machine exit code is the same file.
    if report_files.machine.exit_code:
        ctx.actions.symlink(output = report_files.machine.exit_code, target_file = report_files.human.exit_code)

    # A target that is not linted returns no reports. Nobody asks for them, so
    # Bazel runs its golangci-lint action only when a dependent needs its cache.
    if not lint_this_target:
        return [facts_info]
    return [lint_info, facts_info] if cache_enabled else [lint_info]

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
        # Fact caches flow from dependencies to dependents.
        attr_aspects = ["deps", "embed"],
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
            "_fact_cache": attr.label(default = Label("//lint:golangci_lint_fact_cache")),
            "_cacheprog": attr.label(
                default = Label("//lint/private/golangci_cacheprog"),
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
            "_rule_kinds": attr.string_list(
                default = rule_kinds,
            ),
        },
        toolchains = [_GO_TOOLCHAIN, _DRIVER_TOOLCHAIN, SARIF_PARSER_TOOLCHAIN],
    )

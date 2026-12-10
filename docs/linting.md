# Linting

## Installation

You must declare your linters as Bazel aspects.

> This is needed because Bazel only allows aspect attributes of type
> `bool`, `int` or `string`.
> We want to accept label-typed attributes, so we follow the documentation from
> https://bazel.build/extending/aspects#aspect_definition_2

We suggest creating a `linters.bzl` file in whatever package contains most of your
custom Bazel configuration, commonly in `tools/lint`.
This `linters.bzl` should contain linter aspect declarations.

See the `/tools/lint/linters.bzl` file under each `/examples/[lang]` folder for a complete install example.
See the `docs/` folder for API docs of the "aspect factory functions" that declare your linters.
Some linter tools are built-in to rules_lint and may be installed by [multitool].
The aspect factory function docs in the `docs/` folder describe when these are available and how to use them.

Finally, register those linter aspects in the lint runner. See details below.

[multitool]: https://registry.bazel.build/modules/rules_multitool

## Rust and Scala

Rust and Scala lint integrations now ship in the single `rules_lint` module.
Remove the `rules_lint_rust` / `rules_lint_scala` dependencies and any overrides
for them. These sidecar modules no longer receive releases; existing BCR versions
remain available. Users of the older `aspect_rules_lint_*` names should migrate
in the same way.

The `rulesets` extension takes a label in the language repository your project
already uses. It generates a small adapter that loads that repository's exact
providers and helpers. It does not add a `bazel_dep` or choose a language ruleset
version. Omit a language's tag if you do not use it: its adapter contains no
language loads, and rules_lint does not fetch that language's ruleset.

### Rust (Clippy)

Keep your existing rules_rs and toolchain setup. Its extension provides the
rules_rust repository that implements your Rust targets:

```starlark
rules_rust = use_extension("@rules_rs//rs:rules_rust.bzl", "rules_rust")
use_repo(rules_rust, "rules_rust")

lint_rulesets = use_extension("@rules_lint//lint:extensions.bzl", "rulesets")
lint_rulesets.rust(rules_rust = "@rules_rust")
```

Change the Clippy load to:

```starlark
load("@rules_lint//lint:clippy.bzl", "lint_clippy_aspect")
```

Use the repository that actually builds your targets, including its local name
if renamed. Provider identities are specific to a repository; the aspect skips
targets built by a different Rust ruleset, and `lint_test` reports the missing
lint report. This integration still requires the rules_rs fork's
`rust_clippy_action(captured_exit_code_file = ...)` API. The extension does not
make upstream rules_rust API-compatible. The experimental `lint/rules_rust`
integration remains separate development code and is not a published module.

See [the Rust example](../examples/rust/MODULE.bazel) for full setup.

### Scala (Scalafix)

Keep your `rules_scala` dependency and Scala toolchain / Maven setup. Add:

```starlark
lint_rulesets = use_extension("@rules_lint//lint:extensions.bzl", "rulesets")
lint_rulesets.scala(rules_scala = "@rules_scala")
```

Change the Scalafix load to:

```starlark
load("@rules_lint//lint:scalafix.bzl", "lint_scalafix_aspect")
```

The adapter uses your rules_scala's `SemanticdbInfo` and toolchain type. Semantic
rules still require `enable_semanticdb = True` and
`semanticdb_bundle_in_jar = True` on your Scala toolchain. See
[the Scala example](../examples/scala/MODULE.bazel) and the
[Scalafix API](../lint/scalafix.bzl) for syntactic / semantic configuration.

### Reusable modules

Only the root module may select language repositories. In a reusable module
(for example one published to BCR), pass `dev_dependency = True` to
`use_extension` so its lint setup is ignored by consumers:

```starlark
lint_rulesets = use_extension(
    "@rules_lint//lint:extensions.bzl",
    "rulesets",
    dev_dependency = True,
)
lint_rulesets.scala(rules_scala = "@rules_scala")
```

Configure each language at most once in the root module. Missing configuration
fails with setup instructions when the corresponding aspect factory is called.

## Usage

### 1. Linter as Code Review Bot

[Aspect Workflows] includes a `lint` task, which wires the reports from `bazel-out` directly into your code review.
The fixes produced by the tool are shown as suggested edits, so you can just accept without a context-switch back to your development machine.

![lint suggestions in code review](./lint_workflow.png)

We recommend this workflow for several reasons:

1. Forcing engineers to fix lint violations on code they're still iterating is a waste of time.
   Code review is the right time to consider whether the code changes meet your team's quality bar.
2. Code review has at least two parties, which means that comments aren't simply ignored.
   The reviewer has to agree with the author whether a suggested lint violation should be corrected.
   Compare this with the usual complaint "developers just ignore warnings" - that's because the warnings were presented in their local build.
3. Adding a new linter (or adjusting its configuration to be stricter) doesn't require that you fix or suppress all existing warnings in the repository.
   This makes it more feasible for an enthusiastic volunteer to setup a linter, without having the burden of "making it green" on all existing code.
4. Linters shouldn't be required to have zero false-positives. Some lint checks are quite valuable when they detect a problem, but cannot always avoid overdetection.
   Since code review comments are always subject to human review, it's the right time to evaluate the suggestions and ignore those which don't make sense.
5. This is how Google does it, in the [Tricorder] tool that's integrated into code review (Critique) to present static analysis results.
   With [Aspect Workflows] we've provided a similar experience.

[Tricorder]: https://static.googleusercontent.com/media/research.google.com/en//pubs/archive/43322.pdf

### 2. Warnings in the terminal with `bazel lint`

[Aspect CLI] adds the missing 'lint' command, so users just type `bazel lint //path/to:targets`.

- Lint reports are written to the terminal.
- If a linter reports errors (by exiting non-zero), then `lint` exits 1.
- If suggested fixes are produced by linters, `lint` will offer to apply them.

To configure it,

1. Add the task to `MODULE.aspect` by running `aspect axl add gh:aspect-build/rules_lint`
1. Add the `lint` config to `.bazelrc`, see [aspects declared on the command-line](https://bazel.build/extending/aspects#invoking_the_aspect_using_the_command_line)

```
common:lint --aspects=//tools/lint:linters.bzl%linter1[,...]
```

[![asciicast](https://asciinema.org/a/xQWU1Wc1JINOubeguDDQbBqcq.svg)](https://asciinema.org/a/xQWU1Wc1JINOubeguDDQbBqcq)

### 3. Warnings in the terminal with a wrapper

If you don't use [Aspect CLI], you can use vanilla Bazel with some wrapper like a shell script that runs the linter aspects over the requested targets.

See the [lint.sh gist](https://gist.github.com/alexeagle/44fd5444b43707766f59a3be2422dc63) as an example, and pay attention to the comments at the top about fitting it into your repo.

[![asciicast](https://asciinema.org/a/gUUuQTCGIu85YMl6zz2GJIgD8.svg)](https://asciinema.org/a/gUUuQTCGIu85YMl6zz2GJIgD8)

Note that you can also pass `--fix` to apply fixes from linters that provide them.
This is the same flag many linters support.

[![asciicast](https://asciinema.org/a/r9JKJ8uKgAZTzlUPdDdHlY1CB.svg)](https://asciinema.org/a/r9JKJ8uKgAZTzlUPdDdHlY1CB)

### 4. Errors during `bazel build`

Add at least the following to the command-line or to your `.bazelrc` file to cause all linter aspects to honor the exit code of the lint tool:

```
--aspects=//tools/lint:linters.bzl%eslint  # replace with your linter
--@rules_lint//lint:fail_on_violation
```

This makes the build fail when any lint violations are present.
You may wish to use the `--keep_going` flag to continue linting even after the first failure.

### 5. Failures during `bazel test`

Call the [lint_test](https://registry.bazel.build/modules/aspect_rules_lint/latest/docs/lint/lint_test.bzl)
factory function in your `linters.bzl` file, then use the resulting rule in your BUILD files or in a wrapper macro.

See the `example/test/BUILD.bazel` file in this repo for some examples.

## Configuring linters

rules_lint doesn't provide any new way to configure linter tools.
Instead you simply use the same configuration files the documentation for the linter suggests.
Each linter aspect accepts the configuration file(s) as an argument.

To specify whether a certain lint rule should be a warning or error, follow the documentation for the linter.
rules_lint provides the exit code of the linter process to allow the desired developer experiences listed above.

## Ignoring targets

To ignore a specific target, you can use the `no-lint` tag. This will prevent the linter from visiting the target.

## Linting generated files

By default, we filter out generated files from linting.

To bypass this filter, add `tags=["lint-genfiles"]` to a target to force all the `srcs` to be linted.

## Debugging

Some linters honor the debug flag in this repo. To enable it, add a Bazel flag:
`--@rules_lint//lint:debug`

[Aspect Workflows]: https://docs.aspect.build/workflows
[Aspect CLI]: https://docs.aspect.build/cli

# Bazel Central Registry

This directory configures publication of the single `rules_lint` module from
`v*` tags. See [publish-to-bcr templates](https://github.com/bazel-contrib/publish-to-bcr/blob/main/templates/README.md).

Rust and Scala integrations ship in the root archive. The separate
`rules_lint_rust` and `rules_lint_scala` modules are retired: do not publish new
`rust-v*` or `scala-v*` releases. Existing registry versions remain unchanged.
See [migration instructions](../docs/linting.md#rust-and-scala).

`.github/workflows/release.yml` builds helpers, creates a draft release, uploads
BCR attestations, finalizes the release, then opens its BCR PR. The manual
`publish.yaml` retry accepts only root `vX.Y.Z` tags and publishes only `.`.

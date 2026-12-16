bats_load_library "bats-support"
bats_load_library "bats-assert"

setup() {
    fixture_dir="$(mktemp -d .format-test.XXXXXX)"
    cd "$fixture_dir"
    printf 'key:    value\nlist:\n    - a\n' > config.yaml
}

teardown() {
    cd ..
    rm -rf "$fixture_dir"
}

@test "prettier checks and fixes YAML when selected" {
    run bazel run //tools/format:format_prettier_YAML_with_yamlfmt.check -- config.yaml
    assert_failure
    assert_output --partial "config.yaml"
    [ "$(cat config.yaml)" = "$(printf 'key:    value\nlist:\n    - a')" ]

    run bazel run //tools/format:format_prettier_YAML_with_yamlfmt -- config.yaml
    assert_success
    [ "$(cat config.yaml)" = "$(printf 'key: value\nlist:\n  - a')" ]

    run bazel run //tools/format:format_prettier_YAML_with_yamlfmt.check -- config.yaml
    assert_success
}

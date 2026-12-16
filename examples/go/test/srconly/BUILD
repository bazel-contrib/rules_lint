load("@rules_go//go:def.bzl", "go_library", "go_source")

go_source(
    name = "shared",
    srcs = ["shared.go"],
)

go_library(
    name = "lib",
    srcs = ["lib.go"],
    embed = [":shared"],
    importpath = "example.com/srconly",
    visibility = ["//visibility:public"],
)

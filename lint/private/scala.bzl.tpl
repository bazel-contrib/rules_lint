"Re-exports the parts of the root module's rules_scala that rules_lint uses."

load("{rules_scala}//scala:semanticdb_provider.bzl", _SemanticdbInfo = "SemanticdbInfo")

rules_scala = struct(
    SemanticdbInfo = _SemanticdbInfo,
    toolchain_type = Label("{rules_scala}//scala:toolchain_type"),
)

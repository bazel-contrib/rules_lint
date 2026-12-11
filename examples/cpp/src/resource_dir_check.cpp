// Lint-clean source that checks clang-tidy honors -resource-dir from the
// compiler arguments. Hermetic toolchains pass -resource-dir to point Clang at
// their builtin headers. If clang-tidy ignores it and uses its own default,
// <stddef.h> comes from clang-tidy's resource directory instead of
// resource_dir/include, and the #error below fires.
#include <stddef.h>

#ifndef RULES_LINT_TEST_RESOURCE_DIR
#error "clang-tidy ignored -resource-dir from the compiler arguments"
#endif

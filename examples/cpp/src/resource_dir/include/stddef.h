// Stand-in for Clang's builtin <stddef.h>, used by //src:resource_dir_check.
// It is only found if clang-tidy uses the -resource-dir from the compiler
// arguments rather than its own default.
#ifndef RULES_LINT_TEST_RESOURCE_DIR_STDDEF_H
#define RULES_LINT_TEST_RESOURCE_DIR_STDDEF_H

#define RULES_LINT_TEST_RESOURCE_DIR 1

#endif  // RULES_LINT_TEST_RESOURCE_DIR_STDDEF_H

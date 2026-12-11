"""Make the flags of a C/C++ toolchain usable for clang-tidy."""

def update_flag(flag, msvc):
    """Translate one flag of the C/C++ toolchain for clang-tidy.

    Args:
        flag: one item of a compiler command line.
        msvc: whether the toolchain targets Windows, so the command line can
            have MSVC-style options.

    Returns:
        The items to pass to clang-tidy instead of the flag; empty to drop it.
    """
    if flag.startswith("/") and not msvc:
        # Not an MSVC option, but an absolute path, for example the directory
        # after `-isystem`.
        return [flag]

    # update from MSVC C++ standard to clang C++ standard
    unsupported_flags = [
        "-fno-canonical-system-headers",
        "-fstack-usage",
        "/nologo",
        "/COMPILER_MSVC",
        "/showIncludes",
        "/experimental:external",
    ]
    unsupported_prefixes = [
        "/wd",
        "-W",
        "/W",
        "/external",
    ]
    if (flag in unsupported_flags):
        return []
    for prefix in unsupported_prefixes:
        if flag.startswith(prefix):
            return []

    flags = [flag]

    # remap MSVC flags to clang-style
    if (flag.startswith("/std:")):
        # remap c++ standard to clang
        flags = ["-std=" + flag.removeprefix("/std:")]
    elif (flag.startswith("/D")):
        # remap defines
        flags = ["-" + flag[1:]]
    elif (flag.startswith("/FI")):
        flags = ["-include", flag.removeprefix("/FI")]
    elif (flag.startswith("/I")):
        flags = ["-iquote", flag.removeprefix("/I")]
    elif (flag in ["/MD", "/MDd", "/MT", "/MTd"]):
        # mimic microsoft's behaviour and add a define
        flags = ["-D_MT"]
    elif (flag.startswith("/")):
        # strip all other microsoft params
        return []
    return flags

def split_resource_dir_args(compiler_args):
    """Splits -resource-dir out of the compiler arguments.

    clang-tidy adds its own default -resource-dir unless it finds one among the
    compiler arguments on its command line. It doesn't look inside a --config
    file, which the Clang driver only reads later, and the default it adds then
    wins. With a hermetic toolchain that passes -resource-dir, Clang's builtin
    headers (stddef.h, ...) are then not found.

    Only top-level options are split out. An -X option (-Xclang, -Xpreprocessor,
    ...) and the argument it forwards stay together with the other arguments.

    Args:
        compiler_args: list of compiler arguments

    Returns:
        A tuple of the -resource-dir arguments and all other arguments.
    """
    resource_dir_args = []
    other_args = []
    is_resource_dir_value = False
    is_forwarded_value = False
    for arg in compiler_args:
        if is_resource_dir_value:
            resource_dir_args.append(arg)
            is_resource_dir_value = False
        elif is_forwarded_value:
            other_args.append(arg)
            is_forwarded_value = False
        elif arg == "-resource-dir":
            resource_dir_args.append(arg)
            is_resource_dir_value = True
        elif arg.startswith("-resource-dir="):
            resource_dir_args.append(arg)
        else:
            other_args.append(arg)
            is_forwarded_value = _forwards_next_arg(arg)
    return resource_dir_args, other_args

def _forwards_next_arg(arg):
    """Whether arg is an -X option that forwards the next argument.

    Most -X options (-Xclang, -Xarch_<arch>, ...) take the next argument, and so
    does -Xopenmp-target=<triple>. Joined forms such as -Xclang=<arg> and the
    -X, -Xparser and -Xcompiler flags don't.
    """
    if not arg.startswith("-X") or arg in ("-X", "-Xparser", "-Xcompiler"):
        return False
    return "=" not in arg or arg.startswith("-Xopenmp-target=")

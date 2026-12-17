"""Powershell utilities"""

def rlocationpath(ctx, file):
    """Compute the runfiles path (rlocationpath) of a file.

    Args:
        ctx (ctx): The rule's context object.
        file (File): The file to compute the path for.

    Returns:
        str: The rlocationpath, e.g. `_main/path/to/file.ps1`.
    """
    if file.short_path.startswith("../"):
        return file.short_path[len("../"):]

    return "{}/{}".format(ctx.workspace_name, file.short_path)

BashRunfilesInfo = provider(
    doc = "The provider for the `_bash_runfiles_finder` aspect.",
    fields = {
        "file": "File: The bash runfiles source file.",
    },
)

def _bash_runfiles_finder_impl(_target, ctx):
    for dep in getattr(ctx.rule.attr, "data", []):
        if BashRunfilesInfo in dep:
            return dep[BashRunfilesInfo]

    bash = None
    for dep in getattr(ctx.rule.attr, "root_symlinks", {}).keys():
        if BashRunfilesInfo in dep:
            return dep[BashRunfilesInfo]

        files = dep[DefaultInfo].files.to_list()
        if len(files) != 1:
            continue

        # Since rules_shell 0.10 runfiles.bash only sources the runfiles.sh next to it,
        # which is not there once the file is inlined, so inline runfiles.sh instead.
        if files[0].basename == "runfiles.sh":
            return BashRunfilesInfo(
                file = files[0],
            )
        if files[0].basename == "runfiles.bash":
            bash = files[0]

    if bash:
        return BashRunfilesInfo(
            file = bash,
        )

    return []

_bash_runfiles_finder = aspect(
    doc = """\
An aspect used to locate the `runfiles.bash` source file.

The way the `@rules_shell//shell/runfiles` library is configured is a bit complicated and atypical
of what I would expect from a standard `sh_library` and the actual source file which represents the
runfiles interface is generally not accessible. This aspect traverses the known path to the file
so we can access it at all. Ideally there would be some `ShInfo` provider that exposed this or
the source would be easily accessible from `DefaultInfo`. Unfortunately that is not the case today.
""",
    implementation = _bash_runfiles_finder_impl,
    attr_aspects = ["data", "root_symlinks"],
)

def _find_bash_runfiles(target):
    if BashRunfilesInfo in target:
        return target[BashRunfilesInfo].file

    files = {file.basename: file for file in target[DefaultInfo].files.to_list()}
    for name in ["runfiles.sh", "runfiles.bash"]:
        if name in files:
            return files[name]

    fail("Unable to find bash runfiles in: {}".format(target.label))

def _pwsh_entrypoint_impl(ctx):
    pwsh_toolchain = ctx.attr._pwsh_toolchain_exec[platform_common.ToolchainInfo]

    inputs = [ctx.file.entrypoint]

    substitutions = {}
    file_substitutions = {}

    is_windows = ctx.file.entrypoint.basename.endswith(".bat")
    if is_windows:
        output = ctx.actions.declare_file("{}.bat".format(ctx.label.name))
        batch_runfiles = ctx.file._batch_runfiles
        file_substitutions["@REM {RUNFILES_API}"] = batch_runfiles.path
        inputs.append(batch_runfiles)
    else:
        sh_toolchain = ctx.toolchains["@rules_shell//shell:toolchain_type"]
        if sh_toolchain:
            shebang = "#!{}".format(sh_toolchain.path)
            substitutions["#!/usr/bin/env bash"] = shebang

        output = ctx.actions.declare_file("{}.sh".format(ctx.label.name))
        bash_runfiles = _find_bash_runfiles(ctx.attr._bash_runfiles)
        file_substitutions["# {RUNFILES_API}"] = bash_runfiles.path
        inputs.append(bash_runfiles)

    substitutions_file = ctx.actions.declare_file(ctx.label.name + ".substitutions.json")
    inputs.append(substitutions_file)
    ctx.actions.write(
        output = substitutions_file,
        content = json.encode_indent(
            {
                "file_substitutions": file_substitutions,
                "substitutions": substitutions,
            },
            indent = " " * 4,
        ) + "\n",
    )

    args = ctx.actions.args()

    # Keep the build action hermetic: never load user profiles and never prompt.
    args.add("-NoProfile")
    args.add("-NonInteractive")
    args.add("-ExecutionPolicy", "Bypass")
    args.add("-File", ctx.file._maker)
    args.add("-OutputFile", output)
    args.add("-TemplateFile", ctx.file.entrypoint)
    args.add("-SubstitutionsFile", substitutions_file)

    ctx.actions.run(
        mnemonic = "PwshEntrypointTemplate",
        executable = pwsh_toolchain.pwsh,
        arguments = [args],
        inputs = inputs,
        tools = depset([ctx.file._maker], transitive = [pwsh_toolchain.all_files]),
        outputs = [output],
        toolchain = None,
    )

    return [DefaultInfo(
        files = depset([output]),
        executable = output,
    )]

pwsh_entrypoint = rule(
    doc = "Generates the entrypoint for `pwsh_*` executable rules.",
    implementation = _pwsh_entrypoint_impl,
    attrs = {
        "entrypoint": attr.label(
            doc = "The entrypoint template.",
            cfg = "target",
            allow_single_file = [".sh", ".bat"],
        ),
        "_bash_runfiles": attr.label(
            doc = "The runfiles library for bash.",
            cfg = "target",
            aspects = [_bash_runfiles_finder],
            default = Label("@rules_shell//shell/runfiles"),
        ),
        "_batch_runfiles": attr.label(
            doc = "The runfiles library for batch.",
            cfg = "target",
            allow_single_file = True,
            default = Label("@rules_batch//batch/runfiles:runfiles.bat"),
        ),
        "_maker": attr.label(
            doc = "The script used to render the entrypoint.",
            cfg = "exec",
            allow_single_file = True,
            default = Label("//powershell/private:entrypoint_maker.ps1"),
        ),
        "_pwsh_toolchain_exec": attr.label(
            cfg = "exec",
            default = Label("//powershell:current_pwsh_toolchain"),
            providers = [platform_common.ToolchainInfo],
        ),
    },
    toolchains = [
        config_common.toolchain_type("@rules_shell//shell:toolchain_type", mandatory = False),
    ],
    executable = True,
)

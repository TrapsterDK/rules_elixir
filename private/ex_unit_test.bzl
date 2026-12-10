load("@bazel_skylib//lib:shell.bzl", "shell")
load(
    "@rules_erlang//:erlang_app_info.bzl",
    "ErlangAppInfo",
    "flat_deps",
)
load(
    "@rules_erlang//:util.bzl",
    "path_join",
)
load(
    "@rules_erlang//private:util.bzl",
    "erl_libs_contents",
)
load(
    "//private:elixir_toolchain.bzl",
    "elixir_dirs",
    "erlang_dirs",
    "maybe_install_erlang",
)

def _package_relative_path(ctx, p):
    if ctx.label.package == "":
        return p
    return p.removeprefix(ctx.label.package + "/")

def _windows_dir(path):
    return path.replace("/", "\\")

def _windows_home(path):
    """Turns an Erlang or Elixir home from the toolchain into a cmd path.

    On Windows the external toolchains record their homes as MSYS2 paths,
    such as /c/otp for C:\\otp, which is what the bash actions want. cmd
    cannot use those. A relative home is relative to the runfiles dir,
    which is the working directory when the runner starts.
    """
    if len(path) >= 2 and path[0] == "/" and path[1].isalpha() and (len(path) == 2 or path[2] == "/"):
        return path[1].upper() + ":\\" + _windows_dir(path[3:])
    if _is_absolute(path):
        return _windows_dir(path)
    return "%CD%\\" + _windows_dir(path)

def _is_absolute(path):
    return path.startswith("/") or (len(path) > 1 and path[1] == ":")

# Options that elixir.bat turns into erl flags itself. The Windows runner
# starts erl.exe directly, and Kernel.CLI skips these without a word, so
# they would be silently dropped.
_LAUNCHER_ONLY_OPTS = [
    "+iex",
    "--boot",
    "--boot-var",
    "--cookie",
    "--erl",
    "--erl-config",
    "--hidden",
    "--logger-otp-reports",
    "--logger-sasl-reports",
    "--name",
    "--pipe-to",
    "--sname",
    "--vm-args",
]

def _cmd_quote(arg):
    """Quotes arg as one argument of an erl.exe command line in a .bat file.

    erl.exe splits its command line with the Microsoft C runtime rules: the
    argument goes in double quotes, an embedded quote becomes \\", and
    backslashes are doubled only where they precede a quote. cmd reads the
    line first. It expands %, even inside quotes, so % is doubled. Its
    quote state flips on every ", including the one in \\", so it would
    end up out of step with erl.exe and could swallow the redirection
    after the argument. Every " and every operator ^ & | < > ( ) is
    therefore escaped with ^, which keeps cmd out of quote mode for the
    whole argument.
    """
    if "\n" in arg or "\r" in arg:
        fail("ex_unit_test: a line break in elixir_opts cannot be passed on Windows: {}".format(repr(arg)))
    quoted = "\""
    backslashes = 0
    for c in arg.elems():
        if c == "\\":
            backslashes += 1
        elif c == "\"":
            quoted += "\\" * (2 * backslashes + 1) + c
            backslashes = 0
        else:
            quoted += "\\" * backslashes + c
            backslashes = 0
    quoted += "\\" * (2 * backslashes) + "\""

    escaped = ""
    for c in quoted.elems():
        if c == "%":
            escaped += "%%"
        elif c in "\"^&|<>()":
            escaped += "^" + c
        else:
            escaped += c
    return escaped

def _impl(ctx):
    # TEST_TMPDIR, not TEST_UNDECLARED_OUTPUTS_DIR.
    #
    # This is scratch space: every srcs and data file is copied here so the test runs against
    # a writable tree with the repo's directory layout. None of it is an OUTPUT.
    #
    # Upstream staged into TEST_UNDECLARED_OUTPUTS_DIR, which Bazel defines as "artifacts this
    # test produced" and therefore walks when the test finishes -- stat + `file --mime-type`
    # per entry to build TEST_UNDECLARED_OUTPUTS_MANIFEST, then uploads the lot. For
    # //elixir/serviceradar_core that tree is config/**, priv/repo/** and the whole :srcs glob,
    # so every Elixir test target was mime-typing and uploading a few thousand of its own
    # INPUTS on every run.
    #
    # On the RBE executor, which carries no file(1), that also produced ~2,150 lines of
    #   test-setup.sh: line 331: file: command not found
    # in each test log -- 2,197-line logs that were ~98% that one message. Non-fatal (Bazel's
    # test-setup.sh has a `|| echo` fallback) but it buried the real output.
    #
    # Nothing was collected from there deliberately: the only file the script itself writes is
    # test.log, and it `rm`s it after the pass/fail grep below. Switching to TEST_TMPDIR keeps
    # the same layout and writability, and leaves undeclared outputs meaning what Bazel says it
    # means -- whatever a test chooses to write there.
    copy_srcs_and_data_commands = [
        'mkdir -p $(dirname "{dst}") && cp "{src}" "{dst}"'.format(
            src = s.path,
            dst = path_join("${TEST_TMPDIR}", s.path),
        )
        for s in ctx.files.srcs + ctx.files.data
    ]

    erl_libs_dir = ctx.label.name + "_deps"

    erl_libs_files = erl_libs_contents(
        ctx,
        # target_info = None,
        headers = True,
        deps = flat_deps(ctx.attr.deps),
        ez_deps = ctx.files.ez_deps,
        dir = erl_libs_dir,
        expand_ezs = True,
    )

    package = ctx.label.package

    erl_libs_path = path_join(package, erl_libs_dir)

    (erlang_home, _, erlang_runfiles) = erlang_dirs(ctx)
    (elixir_home, elixir_runfiles) = elixir_dirs(ctx, short_path = True)

    if not ctx.attr.is_windows:
        env = "\n".join([
            "export {}={}".format(k, v)
            for k, v in ctx.attr.env.items()
        ])
        output = ctx.actions.declare_file(ctx.label.name)
        script = """\
#!/usr/bin/env bash
set -eo pipefail

{maybe_install_erlang}
if [[ "{elixir_home}" == /* ]]; then
    ABS_ELIXIR_HOME="{elixir_home}"
else
    ABS_ELIXIR_HOME=$PWD/{elixir_home}
fi
export PATH="$ABS_ELIXIR_HOME"/bin:"{erlang_home}"/bin:${{PATH}}

{copy_srcs_and_data_commands}

export ERL_LIBS="$TEST_SRCDIR/$TEST_WORKSPACE/{erl_libs_path}"

cd "${{TEST_TMPDIR}}/{package}"

export HOME=${{PWD}}

{env}

{setup}
set -x
${{ABS_ELIXIR_HOME}}/bin/elixir \\
    {elixir_opts} \\
    {srcs_args} \\
    | tee test.log
set +x
# A failing suite makes elixir exit non-zero, and the `set -eo pipefail` above
# carries that through the tee, so the failure path needs no assertion of its
# own. The one thing an exit code cannot express is a suite that executed no
# tests at all: ExUnit reports that as success, which lets a target whose
# sources silently stopped matching any test pass forever. Assert against it.
#
# Running nothing is only a defect when nothing was *meant* to run. A target
# that filters by tag and excludes everything it has is doing what it was asked
# to, and is a normal way to shard a suite, so an exclusion count means the
# summary is honest and the target passes.
#
#   Elixir 1.20   "Result: 0 tests"                vs "Result: 0 tests, 2 excluded"
#   earlier       "0 tests, 0 failures"            vs "0 tests, 0 failures (11 excluded)"
#
# Reading the summary text is only acceptable for this one condition; everything
# else defers to the exit code, which does not change between releases.
summary="$(tail -n 4 test.log)"
if printf '%s\n' "$summary" | grep -Eq "Result: 0 tests|(^|[^0-9])0 tests," &&
   ! printf '%s\n' "$summary" | grep -q "excluded"; then
    echo "ex_unit_test: the suite executed no tests, and excluded none" >&2
    exit 1
fi
rm test.log
""".format(
            maybe_install_erlang = maybe_install_erlang(ctx, short_path = True),
            erlang_home = erlang_home,
            elixir_home = elixir_home,
            copy_srcs_and_data_commands = "\n".join(copy_srcs_and_data_commands),
            erl_libs_path = erl_libs_path,
            package = package,
            env = env,
            setup = ctx.attr.setup,
            elixir_opts = " ".join([shell.quote(opt) for opt in ctx.attr.elixir_opts]),
            srcs_args = " \\\n    ".join([
                "-r {}".format(_package_relative_path(ctx, s.path))
                for s in ctx.files.srcs
            ]),
        )
    else:
        if maybe_install_erlang(ctx, short_path = True):
            fail("ex_unit_test on Windows needs an external Erlang")
        if ctx.attr.setup:
            fail("ex_unit_test: setup is a bash snippet and is not supported on Windows")
        for opt in ctx.attr.elixir_opts:
            if opt in _LAUNCHER_ONLY_OPTS:
                fail("ex_unit_test: {} is handled by the elixir launcher, which is not used on Windows; set ELIXIR_ERL_OPTIONS in env instead".format(opt))
        env = "\n".join([
            "set {}={}".format(k, v)
            for k, v in ctx.attr.env.items()
        ])
        output = ctx.actions.declare_file(ctx.label.name + ".bat")
        copy_srcs_and_data_commands = [
            'if not exist "%TEST_TMPDIR%\\{dir}" mkdir "%TEST_TMPDIR%\\{dir}"\r\ncopy /y "{src}" "%TEST_TMPDIR%\\{src}" >nul'.format(
                dir = _windows_dir(s.path.rpartition("/")[0]),
                src = _windows_dir(s.path),
            )
            for s in ctx.files.srcs + ctx.files.data
        ]

        # erl.exe is started directly, with the arguments elixir.bat would
        # give it. Going through elixir.bat means `call`, which doubles
        # carets, and a second round of cmd parsing over the arguments in
        # elixir.bat itself, so no single escaping survives both. Here
        # each argument is parsed once by cmd and once by erl.exe.
        script = """@echo off
setlocal
set ELIXIR_HOME={elixir_home}
set ERLANG_HOME={erlang_home}
set PATH=%ELIXIR_HOME%\\bin;%ERLANG_HOME%\\bin;%PATH%
set "TEST_TMPDIR=%TEST_TMPDIR:/=\\%"
set ERL_LIBS=%TEST_SRCDIR%\\%TEST_WORKSPACE%\\{erl_libs_path}

{copy_srcs_and_data_commands}

cd /d "%TEST_TMPDIR%{package}"
set HOME=%CD%

{env}

"%ERLANG_HOME%\\bin\\erl.exe" %ELIXIR_ERL_OPTIONS% -noshell -elixir_root "%ELIXIR_HOME%\\lib" -pa "%ELIXIR_HOME%\\lib\\elixir\\ebin" -s elixir start_cli -extra {elixir_opts} {srcs_args} > test.log 2>&1
set STATUS=%ERRORLEVEL%
type test.log
if not "%STATUS%"=="0" exit /b %STATUS%

rem The same check as on other platforms, on the same last 4 lines of the
rem log: fail a suite that executed no tests and excluded none. The tools
rem are named by path, because PATH can hold the GNU find and more of Git
rem for Windows, and GNU find would search the whole disk here.
set SYS=%SystemRoot%\\System32
set LINES=0
for /f %%n in ('%SYS%\\find.exe /c /v "" ^< test.log') do set LINES=%%n
set /a SKIP=LINES-4
if %SKIP% gtr 0 (
    %SYS%\\more.com +%SKIP% test.log > summary.log
) else (
    copy /y test.log summary.log >nul
)
%SYS%\\findstr.exe /c:"excluded" summary.log >nul && goto :done
%SYS%\\findstr.exe /r /c:"Result: 0 tests" /c:"[^0-9]0 tests," /c:"^0 tests," summary.log >nul
if not errorlevel 1 (
    echo ex_unit_test: the suite executed no tests, and excluded none 1>&2
    exit /b 1
)
:done
del test.log summary.log
""".format(
            elixir_home = _windows_home(elixir_home),
            erlang_home = _windows_home(erlang_home),
            erl_libs_path = _windows_dir(erl_libs_path),
            package = "\\" + _windows_dir(package) if package else "",
            copy_srcs_and_data_commands = "\r\n".join(copy_srcs_and_data_commands),
            env = env,
            elixir_opts = " ".join([_cmd_quote(opt) for opt in ctx.attr.elixir_opts]),
            srcs_args = " ".join([
                "-r " + _cmd_quote(_package_relative_path(ctx, s.path))
                for s in ctx.files.srcs
            ]),
        ).replace("\r\n", "\n").replace("\n", "\r\n")

    ctx.actions.write(
        output = output,
        content = script,
    )

    runfiles = erlang_runfiles.merge(elixir_runfiles)
    runfiles = runfiles.merge_all(
        [
            ctx.runfiles(ctx.files.srcs + ctx.files.data + erl_libs_files),
        ] + [
            tool[DefaultInfo].default_runfiles
            for tool in ctx.attr.tools
        ],
    )

    return [DefaultInfo(
        runfiles = runfiles,
        executable = output,
    )]

ex_unit_test = rule(
    implementation = _impl,
    attrs = {
        "srcs": attr.label_list(
            allow_files = [".exs"],
        ),
        "is_windows": attr.bool(mandatory = True),
        "data": attr.label_list(allow_files = True),
        "deps": attr.label_list(providers = [ErlangAppInfo]),
        "ez_deps": attr.label_list(
            allow_files = [".ez"],
        ),
        "tools": attr.label_list(cfg = "target"),
        "env": attr.string_dict(),
        "setup": attr.string(
            doc = "bash run before the suite. Not supported on Windows.",
        ),
        "elixir_opts": attr.string_list(
            doc = "Arguments for elixir, before the -r of each source. " +
                  "On Windows, the options that only the elixir launcher " +
                  "handles, such as --erl, are rejected; use " +
                  "ELIXIR_ERL_OPTIONS in env instead.",
        ),
    },
    toolchains = ["//:toolchain_type"],
    test = True,
)

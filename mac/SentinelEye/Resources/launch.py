"""Bootstrap for every Python process the Sentinel Eye Mac app starts (PLAN U-19, SPEC 1.1, AC-128).

Invoked as `python3.14 -I -B Resources/launch.py script <path relative to Resources> [args...]` or
`... module <name> [args...]`.

Why this file exists: `-I` (isolated mode) is what keeps PYTHON* variables, the user site and the current directory out
of the backend, but it also drops the script directory from sys.path. The backend imports its own modules flatly
(`import auth`, `import settings as cfg`), so we put `Resources/app` at sys.path[0] ourselves, then hand over to runpy.
That gives the same import behaviour as `uvicorn --app-dir app` without touching app/.

Failure policy: a refusal is exactly one fixed line on stderr and a non-zero exit. No traceback, and no echo of the
requested path, the resolved path or anything from the environment (the environment holds SENTINEL_APP_SECRET).
The target's own exit status, stdin and tracebacks pass through unchanged.
"""
import importlib.util
import os
import runpy
import sys

RESOURCES = os.path.dirname(os.path.realpath(__file__))
APP_DIR = os.path.join(RESOURCES, "app")


def refuse(why):
    sys.stderr.write("launch: refused: " + why + "\n")
    sys.stderr.flush()
    sys.exit(2)


def inside_resources(path):
    # realpath first, so a symlink under Resources that points out is judged by where it really lands.
    return os.path.commonpath([RESOURCES, path]) == RESOURCES


def main(argv):
    # Never write bytecode into the signed bundle, even if the interpreter was started without -B.
    sys.dont_write_bytecode = True
    if len(argv) < 2:
        refuse("usage: launch.py script <path> | module <name> [args...]")
    mode, target, rest = argv[0], argv[1], argv[2:]
    if mode not in ("script", "module") or not target or "\0" in target:
        refuse("unknown mode or empty target")

    # app/ goes on sys.path first: a module that lives there (flat, like `uvicorn --app-dir app`) must resolve in the
    # find_spec check below, and the lookup for flat imports must beat everything else (-I already removed cwd and PYTHON*).
    sys.path.insert(0, APP_DIR)
    if mode == "script":
        path = os.path.realpath(os.path.join(RESOURCES, target))
        if not inside_resources(path):
            refuse("script is outside the application resources")
        if not os.path.isfile(path):
            refuse("script not found")
    else:
        try:
            found = importlib.util.find_spec(target) is not None
        except Exception:      # find_spec imports parent packages, whose code can raise anything (RuntimeError, ...)
            found = False      # one fixed line, never a traceback or the exception text (it may name paths)
        if not found:
            refuse("module not found")

    if mode == "script":
        sys.argv = [path] + rest
        runpy.run_path(path, run_name="__main__")
    else:
        sys.argv = [target] + rest
        runpy.run_module(target, run_name="__main__", alter_sys=True)


if __name__ == "__main__":
    main(sys.argv[1:])

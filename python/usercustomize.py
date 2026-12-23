"""Coloured, easier-to-scan tracebacks for Python older than 3.13.

Python 3.13+ colours its own tracebacks, so this does nothing there. Older
versions import `usercustomize` from the user site-packages at startup;
bin/install.sh links this file into place. Virtualenvs turn user site-packages
off, so an old-Python venv stays plain: recreate it on 3.13+ instead.

Your own files stand out, library frames are dimmed, the error is bold red.
The text itself is unchanged. Only applies when stderr is a terminal, so logs
and pipes stay clean. NO_COLOR=1 or PYTHON_COLORS=0 turns it off.

Replaces Ubuntu's apport crash hook for terminal runs. Keep this file
dependency-free: it runs at the start of every python3 process.
"""
import sys


def _install():
    import os

    if sys.version_info >= (3, 13) or os.environ.get("NO_COLOR"):
        return
    if os.environ.get("PYTHON_COLORS") == "0" or os.environ.get("TERM") == "dumb":
        return

    # ANSI colour numbers, so these follow the terminal theme.
    red, bold_red = "\033[31m", "\033[1;31m"
    blue, yellow, dim, off = "\033[1;34m", "\033[33m", "\033[90m", "\033[0m"

    def paint_frame(chunk):
        import re

        lines = chunk.splitlines()
        head = re.match(r'  File "(.+)", line (\d+)(?:, in (.+))?$', lines[0])
        if not head:
            return chunk
        path, line, func = head.groups()
        if re.search(r"[\\/](site|dist)-packages[\\/]|[\\/]lib[\\/]python3|^<frozen", path):
            return "".join(dim + text + off + "\n" for text in lines)
        out = ['  File "' + blue + path + off + '", line ' + yellow + line + off]
        if func:
            out[0] += ", in " + yellow + func + off
        for text in lines[1:]:
            carets = text.strip() and not text.strip().strip("^~")
            out.append(red + text + off if carets else text)
        return "\n".join(out) + "\n"

    def paint(chunk):
        import re

        if chunk.startswith("  File "):
            return paint_frame(chunk)
        if chunk.startswith("    "):  # source and caret of a SyntaxError
            return chunk
        if chunk.startswith("Traceback (") or not chunk.strip():
            return dim + chunk.rstrip("\n") + off + "\n"
        if chunk.startswith("\n"):  # "During handling of the above..."
            return yellow + chunk.rstrip("\n") + off + "\n\n"
        name = re.match(r"[\w.]+(?=:|$)", chunk, re.M)
        if not name:
            return chunk
        return bold_red + name.group() + off + chunk[name.end():]

    def hook(kind, value, tb):
        try:
            if not sys.stderr.isatty():
                raise OSError
            import traceback

            text = "".join(map(paint, traceback.format_exception(kind, value, tb)))
        except Exception:
            return sys.__excepthook__(kind, value, tb)
        sys.stderr.write(text)

    sys.excepthook = hook


_install()

#!/usr/bin/env python3
"""Собирает install-nut.sh из src/. Запуск: python3 build.py [--check]"""
import pathlib
import re
import sys

root = pathlib.Path(__file__).parent


def build():
    template = (root / "src/install.sh.in").read_text(encoding="utf-8")
    return re.sub(r"(?m)^\{\{include:([\w.-]+)\}\}\n",
                  lambda m: (root / "src" / m[1]).read_text(encoding="utf-8"), template)


if __name__ == "__main__":
    target = root / "install-nut.sh"
    if "--check" in sys.argv:
        sys.exit(0 if target.read_text(encoding="utf-8") == build() else "install-nut.sh устарел: запустите python3 build.py")
    target.write_text(build(), encoding="utf-8", newline="\n")

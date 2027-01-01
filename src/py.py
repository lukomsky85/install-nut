import os
import sys
bad = False
for path in ("/etc/nut/webauth.json", "/etc/nut/telegram.conf", "/etc/nut/upsd.users"):
    try:
        mode = os.stat(path).st_mode & 0o777
    except OSError as exc:
        print(f"ОШИБКА: {path}: {exc}", file=sys.stderr)
        bad = True
        continue
    if mode & 0o027:
        print(f"ОШИБКА: {path}: небезопасные права {mode:03o}", file=sys.stderr)
        bad = True
    else:
        print(f"OK: права {path}: {mode:03o}")
sys.exit(1 if bad else 0)

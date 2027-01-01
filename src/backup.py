import json
import os
import shutil
import sqlite3
import sys
import tempfile

DB_NAMES = ("metrics.db", "events.db", "notifications.db")


def check_db(path):
    db = sqlite3.connect(f"file:{path}?mode=ro", uri=True)
    try:
        result = db.execute("PRAGMA integrity_check").fetchall()
        if result != [("ok",)]:
            raise RuntimeError(f"integrity_check {path}: {result}")
    finally:
        db.close()


def backup_list(source):
    manifest = os.path.join(source, "databases.json")
    if os.path.exists(manifest):
        with open(manifest, encoding="utf-8") as handle:
            names = json.load(handle)["databases"]
        if not isinstance(names, list) or any(name not in DB_NAMES for name in names):
            raise RuntimeError("Некорректный databases.json")
        return names
    names = [name for name in DB_NAMES if os.path.exists(os.path.join(source, name))]
    if not names:
        raise RuntimeError("В резервной копии нет SQLite-баз")
    return names


def backup(source, destination):
    os.makedirs(destination, mode=0o700, exist_ok=True)
    names = [name for name in DB_NAMES if os.path.exists(os.path.join(source, name))]
    for name in names:
        source_path = os.path.join(source, name)
        fd, temporary = tempfile.mkstemp(prefix=name + ".", dir=destination)
        os.close(fd)
        try:
            source_db = sqlite3.connect(f"file:{source_path}?mode=ro", uri=True, timeout=30)
            target_db = sqlite3.connect(temporary)
            try:
                source_db.execute("PRAGMA busy_timeout=30000")
                source_db.backup(target_db)
            finally:
                target_db.close()
                source_db.close()
            check_db(temporary)
            os.replace(temporary, os.path.join(destination, name))
            os.chmod(os.path.join(destination, name), 0o600)
        finally:
            if os.path.exists(temporary):
                os.unlink(temporary)
    manifest = os.path.join(destination, "databases.json")
    with open(manifest, "w", encoding="utf-8") as handle:
        json.dump({"format": 1, "databases": names}, handle)
    os.chmod(manifest, 0o600)


def restore(source, destination):
    names = backup_list(source)
    for name in names:
        check_db(os.path.join(source, name))
    os.makedirs(destination, exist_ok=True)
    temporary_files = []
    try:
        for name in names:
            fd, temporary = tempfile.mkstemp(prefix=name + ".", dir=destination)
            os.close(fd)
            temporary_files.append((temporary, name))
            shutil.copyfile(os.path.join(source, name), temporary)
            check_db(temporary)
        for name in DB_NAMES:
            for suffix in ("", "-wal", "-shm"):
                try:
                    os.unlink(os.path.join(destination, name + suffix))
                except FileNotFoundError:
                    pass
        for temporary, name in temporary_files:
            target = os.path.join(destination, name)
            os.replace(temporary, target)
            os.chmod(target, 0o660)
    finally:
        for temporary, _ in temporary_files:
            if os.path.exists(temporary):
                os.unlink(temporary)


def main():
    action, source, destination = sys.argv[1:4]
    if action == "backup":
        backup(source, destination)
    elif action == "restore":
        restore(source, destination)
    elif action == "verify":
        for db_name in backup_list(source):
            check_db(os.path.join(source, db_name))
    else:
        raise SystemExit("Допустимые действия: backup, restore, verify")


if __name__ == "__main__":
    main()

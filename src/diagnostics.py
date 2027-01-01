import os
import sqlite3
import subprocess
import sys
import time
from pathlib import Path


def inspect_history(base, now=None, poll_interval=30, metrics_grace=False, notify_grace=False):
    base = Path(base)
    now = int(time.time() if now is None else now)
    stale_after = max(90, poll_interval * 3)
    reports = []
    failed = False
    valid = set()

    def add(level, message):
        nonlocal failed
        reports.append((level, message))
        if level == "ОШИБКА":
            failed = True

    for name, required in (("metrics.db", True), ("notifications.db", False), ("events.db", False)):
        path = base / name
        if not path.is_file():
            starting = name == "metrics.db" and metrics_grace
            add("ОШИБКА" if required and not starting else "Предупреждение",
                f"{name}: база отсутствует" + ("; ожидание первого сбора" if starting else ""))
            continue
        try:
            db = sqlite3.connect(f"file:{path}?mode=ro", uri=True, timeout=5)
            try:
                db.execute("PRAGMA busy_timeout=5000")
                result = db.execute("PRAGMA quick_check").fetchall()
                if result != [("ok",)]:
                    raise RuntimeError(f"quick_check: {result}")
            finally:
                db.close()
            valid.add(name)
            add("OK", f"{name}: quick_check")
        except (OSError, sqlite3.Error, RuntimeError) as exc:
            add("ОШИБКА", f"{name}: {exc}")

    if "metrics.db" in valid:
        try:
            db = sqlite3.connect(f"file:{base / 'metrics.db'}?mode=ro", uri=True)
            latest = db.execute("SELECT MAX(ts) FROM samples").fetchone()[0]
            db.close()
            if latest is None:
                add("Предупреждение", "Метрики пока не записаны")
            elif now - latest > stale_after:
                add("Предупреждение" if metrics_grace else "ОШИБКА",
                    f"Последние метрики устарели: {now - latest} с назад"
                    + ("; ожидание нового сбора" if metrics_grace else ""))
            else:
                add("OK", f"Последняя метрика: {max(0, now - latest)} с назад")
        except sqlite3.Error as exc:
            add("ОШИБКА", f"metrics.db: не удалось прочитать samples: {exc}")

    if "notifications.db" in valid:
        try:
            db = sqlite3.connect(f"file:{base / 'notifications.db'}?mode=ro", uri=True)
            counts = dict(db.execute(
                "SELECT status, COUNT(*) FROM deliveries GROUP BY status"
            ).fetchall())
            stale_sending = db.execute(
                "SELECT COUNT(*) FROM deliveries WHERE status = 'sending' AND updated_ts <= ?",
                (now - 300,),
            ).fetchone()[0]
            recent_failed = db.execute(
                "SELECT COUNT(*) FROM deliveries WHERE status = 'failed' AND ts >= ?",
                (now - 86400,),
            ).fetchone()[0]
            db.close()
            add("OK", f"Очередь Telegram: pending={counts.get('pending', 0)}, sending={counts.get('sending', 0)}")
            if stale_sending:
                add("Предупреждение" if notify_grace else "ОШИБКА",
                    f"Зависших sending более 5 минут: {stale_sending}"
                    + ("; ожидание worker" if notify_grace else ""))
            if recent_failed:
                add("Предупреждение", f"Неудачных доставок Telegram за 24 часа: {recent_failed}")
        except sqlite3.Error as exc:
            add("ОШИБКА", f"notifications.db: не удалось прочитать очередь: {exc}")
    return reports, failed


def configured_poll_interval():
    try:
        for line in Path("/etc/nut/metrics.conf").read_text(encoding="utf-8").splitlines():
            if line.startswith("NUT_POLL_INTERVAL="):
                return max(5, int(line.split("=", 1)[1]))
    except (OSError, ValueError):
        pass
    return 30


def service_younger_than(service, seconds):
    """Даёт только что перезапущенной службе завершить первый рабочий цикл."""
    try:
        result = subprocess.run(
            ["systemctl", "show", service, "--property=ActiveEnterTimestampMonotonic", "--value"],
            capture_output=True, text=True, timeout=5, check=False,
        )
        started = int(result.stdout.strip())
        if result.returncode or started <= 0:
            return False
        with open("/proc/uptime", encoding="ascii") as handle:
            uptime = float(handle.read().split()[0])
        return 0 <= uptime - started / 1_000_000 < seconds
    except (OSError, ValueError, subprocess.TimeoutExpired):
        return False


if __name__ == "__main__":
    poll_interval = configured_poll_interval()
    messages, has_errors = inspect_history(
        os.environ.get("NUT_HISTORY_DIR", "/var/lib/nut-history"),
        poll_interval=poll_interval,
        metrics_grace=service_younger_than("nut-metrics", max(90, poll_interval * 3)),
        notify_grace=service_younger_than("nut-notify", 10),
    )
    for severity, text in messages:
        print(f"{severity}: {text}")
    sys.exit(1 if has_errors else 0)

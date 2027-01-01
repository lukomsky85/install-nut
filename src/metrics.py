#!/usr/bin/env python3
"""Сбор метрик всех ИБП из hosts.conf в SQLite."""
import concurrent.futures
import math
import os
import shlex
import sqlite3
import subprocess
import sys
import time

os.umask(0o007)
DB_PATH = os.environ.get("NUT_METRICS_DB", "/var/lib/nut-history/metrics.db")
EVENTS_DB = os.environ.get("NUT_EVENTS_DB", "/var/lib/nut-history/events.db")
NOTIFY_DB = os.environ.get("NUT_NOTIFY_DB", "/var/lib/nut-history/notifications.db")
HOSTS_CONF = os.environ.get("NUT_HOSTS_CONF", "/etc/nut/hosts.conf")
POLL_INTERVAL = int(os.environ.get("NUT_POLL_INTERVAL", "30"))
POLL_WORKERS = int(os.environ.get("NUT_POLL_WORKERS", "4"))
RETENTION_DAYS = int(os.environ.get("NUT_RETENTION_DAYS", "35"))
EVENTS_RETENTION_DAYS = int(os.environ.get("NUT_EVENTS_RETENTION_DAYS", "90"))
NOTIFY_RETENTION_DAYS = int(os.environ.get("NUT_NOTIFY_RETENTION_DAYS", "90"))
if POLL_INTERVAL < 5 or not 1 <= POLL_WORKERS <= 32 or min(RETENTION_DAYS, EVENTS_RETENTION_DAYS, NOTIFY_RETENTION_DAYS) < 1:
    raise SystemExit("NUT_POLL_INTERVAL >= 5, NUT_POLL_WORKERS 1..32; все сроки хранения >= 1")


def open_db(path=DB_PATH):
    db = sqlite3.connect(path, timeout=10)
    db.execute("PRAGMA journal_mode=WAL")
    db.execute("PRAGMA synchronous=NORMAL")
    db.execute("PRAGMA busy_timeout=5000")
    db.execute("PRAGMA wal_autocheckpoint=1000")
    db.execute("""
        CREATE TABLE IF NOT EXISTS samples (
            ts INTEGER NOT NULL,
            ups TEXT NOT NULL,
            load REAL,
            charge REAL,
            runtime REAL,
            input_voltage REAL,
            output_voltage REAL,
            temperature REAL,
            status TEXT,
            driver_state TEXT,
            PRIMARY KEY (ups, ts)
        ) WITHOUT ROWID
    """)
    db.execute("""
        CREATE TABLE IF NOT EXISTS nodes (
            host TEXT PRIMARY KEY,
            ts INTEGER NOT NULL,
            status TEXT NOT NULL,
            latency_ms REAL,
            ups_total INTEGER NOT NULL,
            ups_ok INTEGER NOT NULL,
            error TEXT
        )
    """)
    columns = {row[1] for row in db.execute("PRAGMA table_info(samples)")}
    if "runtime" not in columns:
        db.execute("ALTER TABLE samples ADD COLUMN runtime REAL")
    db.commit()
    return db


def normalize_target(value):
    value = value.strip()
    return value if "@" in value else value + "@localhost"


def read_ups_hosts(path=HOSTS_CONF):
    targets = []
    try:
        with open(path, encoding="utf-8") as source:
            for line in source:
                try:
                    fields = shlex.split(line, comments=True)
                except ValueError:
                    continue
                if len(fields) >= 2 and fields[0] == "MONITOR":
                    targets.append(normalize_target(fields[1]))
    except FileNotFoundError:
        pass
    if not targets:
        result = subprocess.run(
            ["upsc", "-l"], capture_output=True, text=True, timeout=10, check=False
        )
        if result.returncode == 0:
            targets = [normalize_target(line) for line in result.stdout.splitlines() if line.strip()]
    return sorted(set(targets))


def read_ups(target):
    try:
        result = subprocess.run(
            ["upsc", target], capture_output=True, text=True, timeout=10, check=False
        )
    except subprocess.TimeoutExpired as exc:
        raise RuntimeError("тайм-аут upsc") from exc
    if result.returncode != 0:
        raise RuntimeError(result.stderr.strip() or "upsc завершился с ошибкой")
    values = {}
    for line in result.stdout.splitlines():
        if ":" in line:
            key, value = line.split(":", 1)
            values[key.strip()] = value.strip()
    if not values:
        raise RuntimeError("upsc вернул пустой ответ")
    return values


def number(values, key):
    try:
        value = float(values[key])
        return value if math.isfinite(value) else None
    except (KeyError, TypeError, ValueError):
        return None


def communication_problem(values):
    flags = set(values.get("ups.status", "").upper().split())
    driver = values.get("driver.state", "").strip().lower()
    if driver.startswith("reconnect") or driver == "stopped":
        return "драйвер не передаёт актуальные данные"
    if flags.intersection({"DATASTALE", "STALE", "NOCOMM", "COMMBAD"}):
        return "NUT помечает данные как устаревшие или недоступные"
    return None


def node_name(target):
    return target.split("@", 1)[1] if "@" in target else "localhost"


def store_nodes(db, nodes, stamp):
    # В snapshot остаются только узлы из актуального hosts.conf.
    db.execute("DELETE FROM nodes")
    for host, data in nodes.items():
        if data["ok"] == data["total"]:
            status = "online"
        elif data["ok"]:
            status = "degraded"
        else:
            status = "offline"
        latencies = data["latencies"]
        latency = round(sum(latencies) / len(latencies), 1) if latencies else None
        db.execute("""
            INSERT INTO nodes (host, ts, status, latency_ms, ups_total, ups_ok, error)
            VALUES (?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(host) DO UPDATE SET
                ts = excluded.ts, status = excluded.status,
                latency_ms = excluded.latency_ms, ups_total = excluded.ups_total,
                ups_ok = excluded.ups_ok, error = excluded.error
        """, (host, stamp, status, latency, data["total"], data["ok"],
              "; ".join(data["errors"])[:500] or None))


def poll_node(host, targets):
    """Опрос одного узла последовательный; узлы выполняются параллельно."""
    results = []
    for target in targets:
        started = time.monotonic()
        try:
            values = read_ups(target)
            error = communication_problem(values)
        except (OSError, RuntimeError) as exc:
            values, error = None, str(exc)
        results.append({
            "target": target,
            "values": values,
            "error": f"{target}: {error}" if error else None,
            "latency": round((time.monotonic() - started) * 1000, 1),
        })
    return host, results


def collect_all(db, targets, now=None):
    stamp = int(time.time() if now is None else now)
    saved = 0
    nodes = {}
    groups = {}
    for target in sorted(targets):
        groups.setdefault(node_name(target), []).append(target)
    if not groups:
        store_nodes(db, nodes, stamp)
        db.commit()
        return 0
    workers = min(POLL_WORKERS, len(groups))
    with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as executor:
        polled = executor.map(lambda item: poll_node(*item), groups.items())
        for host, results in polled:
            node = {"total": len(results), "ok": 0, "latencies": [], "errors": []}
            nodes[host] = node
            for result in results:
                target, values, error = result["target"], result["values"], result["error"]
                node["latencies"].append(result["latency"])
                if error:
                    node["errors"].append(error)
                    if target not in collect_all.failures:
                        print(error, file=sys.stderr, flush=True)
                        collect_all.failures.add(target)
                    continue
                if target in collect_all.failures:
                    print(f"{target}: сбор метрик восстановлен", file=sys.stderr, flush=True)
                    collect_all.failures.discard(target)
                node["ok"] += 1
                db.execute("""
                    INSERT OR REPLACE INTO samples (
                        ts, ups, load, charge, runtime, input_voltage, output_voltage,
                        temperature, status, driver_state
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """, (
                    stamp, target, number(values, "ups.load"), number(values, "battery.charge"),
                    number(values, "battery.runtime"), number(values, "input.voltage"),
                    number(values, "output.voltage"),
                    number(values, "ups.temperature"), values.get("ups.status"),
                    values.get("driver.state"),
                ))
                saved += 1
    store_nodes(db, nodes, stamp)
    db.commit()
    return saved


collect_all.failures = set()


def retain(db, now=None, days=RETENTION_DAYS):
    current = int(time.time() if now is None else now)
    cursor = db.execute("DELETE FROM samples WHERE ts < ?", (current - days * 86400,))
    db.commit()
    db.execute("PRAGMA wal_checkpoint(TRUNCATE)")
    return cursor.rowcount


def retain_related(path, table, now=None, days=90):
    """Очищает журнал событий или доставок, сохраняя состояние дедупликации."""
    if table not in ("events", "deliveries"):
        raise ValueError("Недопустимая таблица retention")
    if not os.path.exists(path):
        return 0
    current = int(time.time() if now is None else now)
    db = sqlite3.connect(path, timeout=10)
    try:
        db.execute("PRAGMA busy_timeout=5000")
        exists = db.execute(
            "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?", (table,)
        ).fetchone()
        if not exists:
            return 0
        cursor = db.execute(
            f"DELETE FROM {table} WHERE ts < ?", (current - days * 86400,)
        )
        db.commit()
        db.execute("PRAGMA wal_checkpoint(TRUNCATE)")
        return cursor.rowcount
    finally:
        db.close()


def main():
    once = "--once" in sys.argv
    db = open_db()
    next_cleanup = 0
    try:
        while True:
            started = time.monotonic()
            saved = collect_all(db, read_ups_hosts())
            if once:
                print(f"OK: сохранено метрик ИБП: {saved}")
            now = time.time()
            if now >= next_cleanup:
                retain(db, now)
                for path, table, days in (
                    (EVENTS_DB, "events", EVENTS_RETENTION_DAYS),
                    (NOTIFY_DB, "deliveries", NOTIFY_RETENTION_DAYS),
                ):
                    try:
                        retain_related(path, table, now, days)
                    except (OSError, sqlite3.Error) as exc:
                        print(f"Очистка {path} отложена: {exc}", file=sys.stderr, flush=True)
                next_cleanup = now + 3600
            if once:
                break
            time.sleep(max(1, POLL_INTERVAL - (time.monotonic() - started)))
    finally:
        db.close()


if __name__ == "__main__":
    main()

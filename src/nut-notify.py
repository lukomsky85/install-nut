#!/usr/bin/env python3
"""Telegram-уведомления с дедупликацией и журналом доставки."""
import json
import os
import shlex
import sqlite3
import subprocess
import sys
import time

os.umask(0o007)
DB_PATH = os.environ.get("NUT_NOTIFY_DB", "/var/lib/nut-history/notifications.db")
CONF = os.environ.get("NUT_TELEGRAM_CONF", "/etc/nut/telegram.conf")
PENDING_TIMEOUT = 300
MAX_ATTEMPTS = int(os.environ.get("NUT_NOTIFY_MAX_ATTEMPTS", "5"))
RETRY_BASE = int(os.environ.get("NUT_NOTIFY_RETRY_BASE", "30"))
if MAX_ATTEMPTS < 1 or RETRY_BASE < 1:
    raise SystemExit("NUT_NOTIFY_MAX_ATTEMPTS и NUT_NOTIFY_RETRY_BASE должны быть >= 1")
CATEGORIES = {
    "ONBATT": "power", "ONLINE": "power", "LOWBATT": "battery",
    "COMMBAD": "communication", "NOCOMM": "communication",
    "COMMOK": "communication", "REPLBATT": "replace_battery",
}
TITLES = {
    "ONBATT": "⚠️ Нет 220 В, работа от батареи",
    "ONLINE": "✅ Питание 220 В восстановлено",
    "LOWBATT": "🪫 Батарея почти разряжена",
    "COMMBAD": "❌ Потеряна связь с ИБП",
    "COMMOK": "🔌 Связь с ИБП восстановлена",
    "NOCOMM": "❌ ИБП недоступен",
    "REPLBATT": "🔋 Пора заменить батарею",
}


def open_db(path=DB_PATH):
    db = sqlite3.connect(path, timeout=10)
    db.execute("PRAGMA journal_mode=WAL")
    db.execute("PRAGMA synchronous=NORMAL")
    db.execute("PRAGMA busy_timeout=5000")
    db.execute("""
        CREATE TABLE IF NOT EXISTS deliveries (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            ts INTEGER NOT NULL,
            updated_ts INTEGER,
            ups TEXT NOT NULL,
            event_type TEXT NOT NULL,
            category TEXT NOT NULL,
            title TEXT NOT NULL,
            text TEXT NOT NULL,
            status TEXT NOT NULL,
            http_code INTEGER,
            error TEXT,
            duplicates INTEGER NOT NULL DEFAULT 0,
            attempts INTEGER NOT NULL DEFAULT 0,
            next_attempt_ts INTEGER
        )
    """)
    db.execute("""
        CREATE TABLE IF NOT EXISTS notification_state (
            ups TEXT NOT NULL,
            category TEXT NOT NULL,
            last_type TEXT NOT NULL,
            last_ts INTEGER NOT NULL,
            PRIMARY KEY (ups, category)
        ) WITHOUT ROWID
    """)
    columns = {row[1] for row in db.execute("PRAGMA table_info(deliveries)")}
    if "attempts" not in columns:
        db.execute("ALTER TABLE deliveries ADD COLUMN attempts INTEGER NOT NULL DEFAULT 0")
    if "next_attempt_ts" not in columns:
        db.execute("ALTER TABLE deliveries ADD COLUMN next_attempt_ts INTEGER")
    db.execute("CREATE INDEX IF NOT EXISTS deliveries_ups_id ON deliveries(ups, id)")
    db.execute("DROP INDEX IF EXISTS one_pending_delivery")
    db.execute("""
        CREATE UNIQUE INDEX IF NOT EXISTS one_active_delivery
        ON deliveries(ups, event_type)
        WHERE status IN ('pending', 'sending') AND event_type <> 'MANUAL'
    """)
    db.execute("""
        CREATE INDEX IF NOT EXISTS deliveries_worker_queue
        ON deliveries(status, next_attempt_ts, id)
    """)
    db.commit()
    return db


def claim_delivery(db, ups, event_type, title, text, now=None, dedup=True):
    stamp = int(time.time() if now is None else now)
    category = CATEGORIES.get(event_type, event_type.lower() or "manual")
    db.execute("BEGIN IMMEDIATE")
    try:
        if dedup:
            state = db.execute("""
                SELECT last_type FROM notification_state WHERE ups = ? AND category = ?
            """, (ups, category)).fetchone()
            if state and state[0] == event_type:
                row = db.execute("""
                    SELECT id FROM deliveries
                    WHERE ups = ? AND event_type = ? AND status = 'sent'
                    ORDER BY id DESC LIMIT 1
                """, (ups, event_type)).fetchone()
                if row:
                    db.execute("UPDATE deliveries SET duplicates = duplicates + 1 WHERE id = ?", row)
                db.commit()
                return None
            active = db.execute("""
                SELECT id, status, updated_ts FROM deliveries
                WHERE ups = ? AND event_type = ? AND status IN ('pending', 'sending')
            """, (ups, event_type)).fetchone()
            if active and active[1] == "pending" and state and state[0] != event_type:
                db.execute("""
                    UPDATE deliveries SET status = 'skipped', updated_ts = ?, next_attempt_ts = NULL,
                        error = 'Устаревшее событие заменено новым состоянием' WHERE id = ?
                """, (stamp, active[0]))
                active = None
            if active and not (active[1] == "sending" and stamp - active[2] >= PENDING_TIMEOUT):
                db.execute("UPDATE deliveries SET duplicates = duplicates + 1 WHERE id = ?", (active[0],))
                db.commit()
                return None
            if active:
                db.execute("""
                    UPDATE deliveries SET status = 'failed', updated_ts = ?, next_attempt_ts = NULL,
                        error = 'Превышено время ожидания отправки' WHERE id = ?
                """, (stamp, active[0]))
        cursor = db.execute("""
            INSERT INTO deliveries (ts, updated_ts, ups, event_type, category,
                                    title, text, status, next_attempt_ts)
            VALUES (?, ?, ?, ?, ?, ?, ?, 'pending', ?)
        """, (stamp, stamp, ups, event_type, category, title, text, stamp))
        db.commit()
        return cursor.lastrowid
    except Exception:
        db.rollback()
        raise


def finalize_delivery(db, delivery_id, status, http_code=None, error="", now=None):
    stamp = int(time.time() if now is None else now)
    row = db.execute(
        "SELECT ups, event_type, category FROM deliveries WHERE id = ?", (delivery_id,)
    ).fetchone()
    if not row:
        raise ValueError("Запись доставки не найдена")
    with db:
        db.execute("""
            UPDATE deliveries SET status = ?, http_code = ?, error = ?, updated_ts = ?,
                next_attempt_ts = NULL WHERE id = ?
        """, (status, http_code, error[:500] or None, stamp, delivery_id))
        if status == "sent":
            db.execute("""
                INSERT INTO notification_state (ups, category, last_type, last_ts)
                VALUES (?, ?, ?, ?)
                ON CONFLICT(ups, category) DO UPDATE SET
                    last_type = excluded.last_type, last_ts = excluded.last_ts
            """, (row[0], row[2], row[1], stamp))


def recover_stale_sending(db, now=None):
    stamp = int(time.time() if now is None else now)
    with db:
        db.execute("""
            UPDATE deliveries SET status = 'failed', updated_ts = ?, next_attempt_ts = NULL,
                error = 'Worker прерван во время отправки'
            WHERE status = 'sending' AND updated_ts <= ?
        """, (stamp, stamp - PENDING_TIMEOUT))


def claim_next_delivery(db, now=None):
    """Атомарно берёт одно задание; сетевая операция выполняется вне транзакции."""
    stamp = int(time.time() if now is None else now)
    recover_stale_sending(db, stamp)
    db.execute("BEGIN IMMEDIATE")
    try:
        row = db.execute("""
            SELECT id, text, attempts, ups, category FROM deliveries
            WHERE status = 'pending' AND COALESCE(next_attempt_ts, 0) <= ?
            ORDER BY id LIMIT 1
        """, (stamp,)).fetchone()
        if not row:
            db.commit()
            return None
        db.execute("""
            UPDATE deliveries SET status = 'sending', updated_ts = ?,
                attempts = attempts + 1, error = NULL WHERE id = ?
        """, (stamp, row[0]))
        db.commit()
        return {"id": row[0], "text": row[1], "attempts": row[2] + 1,
                "ups": row[3], "category": row[4]}
    except Exception:
        db.rollback()
        raise


def finish_worker_delivery(db, delivery, status, http_code=None, error="", now=None):
    stamp = int(time.time() if now is None else now)
    if status in ("sent", "skipped"):
        finalize_delivery(db, delivery["id"], status, http_code, error, stamp)
        return status
    attempts = delivery["attempts"]
    if attempts >= MAX_ATTEMPTS:
        finalize_delivery(db, delivery["id"], "failed", http_code, error, stamp)
        return "failed"
    multipliers = (1, 2, 4, 10)
    delay = min(300, RETRY_BASE * multipliers[min(attempts - 1, len(multipliers) - 1)])
    message = f"Попытка {attempts}/{MAX_ATTEMPTS}: {error}; повтор через {delay} с"
    with db:
        db.execute("""
            UPDATE deliveries SET status = 'pending', http_code = ?, error = ?,
                updated_ts = ?, next_attempt_ts = ? WHERE id = ?
        """, (http_code, message[:500], stamp, stamp + delay, delivery["id"]))
    return "pending"


def process_one_delivery(db, now=None):
    delivery = claim_next_delivery(db, now)
    if not delivery:
        return None
    newer_sent = db.execute("""
        SELECT 1 FROM deliveries
        WHERE ups = ? AND category = ? AND id > ? AND status = 'sent' LIMIT 1
    """, (delivery["ups"], delivery["category"], delivery["id"])).fetchone()
    if newer_sent:
        finalize_delivery(
            db, delivery["id"], "skipped", None,
            "Событие устарело: более новое состояние уже доставлено", time.time() if now is None else now,
        )
        return "skipped"
    try:
        config = load_config()
        status, http_code, error = send_telegram(config, delivery["text"])
    except Exception as exc:
        status, http_code, error = "failed", None, str(exc)
    return finish_worker_delivery(db, delivery, status, http_code, error, now)


def load_config(path=CONF):
    values = {}
    with open(path, encoding="utf-8") as source:
        for line in source:
            line = line.strip()
            if not line or line.startswith("#"):
                continue
            if line.startswith("export "):
                line = line[7:].strip()
            fields = shlex.split(line, comments=True)
            if fields and "=" in fields[0]:
                key, value = fields[0].split("=", 1)
                values[key] = value
    return values


def read_metric(ups, name):
    try:
        result = subprocess.run(
            ["upsc", ups, name], capture_output=True, text=True, timeout=5, check=False
        )
        return result.stdout.strip() if result.returncode == 0 else ""
    except (OSError, subprocess.TimeoutExpired):
        return ""


def build_message(ups, event_type, custom_title=None):
    title = TITLES.get(event_type, custom_title or "Проверка")
    lines = [title]
    if ups:
        try:
            with open("/etc/nut/display-names.json", encoding="utf-8") as handle:
                names = json.load(handle)
        except (OSError, ValueError):
            names = {}
        label = names.get("ups", {}).get(ups)
        node = names.get("node", {}).get(ups.partition("@")[2])
        lines.append(f"ИБП: {label} ({ups})" if label else "ИБП: " + ups)
        if node:
            lines.append("Узел: " + node)
        if event_type not in ("COMMBAD", "NOCOMM"):
            for key, label, suffix in (
                ("battery.charge", "Заряд", "%"),
                ("ups.load", "Нагрузка", "%"),
                ("input.voltage", "Вход", " В"),
            ):
                value = read_metric(ups, key)
                if value:
                    lines.append(f"{label}: {value}{suffix}")
            runtime = read_metric(ups, "battery.runtime").split(".")[0]
            if runtime.isdigit() and int(runtime) > 0:
                lines.append(f"Осталось: около {int(runtime) // 60} мин")
    lines.append(time.strftime("%d.%m.%Y %H:%M:%S"))
    return title, "\n".join(lines)


def send_telegram(config, text):
    token, chat_id = config.get("TOKEN", ""), config.get("CHAT_ID", "")
    if not token or not chat_id:
        return "skipped", None, "TOKEN или CHAT_ID не настроен"
    command = [
        "curl", "-sS", "-K", "-", "--connect-timeout", "10", "--max-time", "20",
        "--write-out", "\n%{http_code}", "--data-urlencode", "chat_id=" + chat_id,
        "--data-urlencode", "text=" + text,
    ]
    if config.get("PROXY"):
        command[1:1] = ["--proxy", config["PROXY"]]
    url_config = f'url = "https://api.telegram.org/bot{token}/sendMessage"\n'
    try:
        result = subprocess.run(
            command, input=url_config, capture_output=True, text=True, timeout=30, check=False
        )
    except (OSError, subprocess.TimeoutExpired) as exc:
        return "failed", None, str(exc)
    body, separator, code_text = result.stdout.rpartition("\n")
    if not separator:
        body, code_text = result.stdout, ""
    try:
        http_code = int(code_text) if code_text else None
    except ValueError:
        http_code = None
    if result.returncode != 0:
        return "failed", http_code, result.stderr.strip() or "Ошибка curl"
    try:
        response = json.loads(body)
    except json.JSONDecodeError:
        response = {}
    if http_code == 200 and response.get("ok") is True:
        return "sent", http_code, ""
    return "failed", http_code, response.get("description") or f"Telegram HTTP {http_code}"


def wait_manual_delivery(db, delivery_id, timeout=35):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        row = db.execute(
            "SELECT status, error FROM deliveries WHERE id = ?", (delivery_id,)
        ).fetchone()
        if row and row[0] == "sent":
            print("manual: Telegram доставлено")
            return 0
        if row and row[0] == "skipped":
            print(row[1], file=sys.stderr)
            return 0
        if row and row[0] == "failed":
            print(f"Telegram: {row[1]}", file=sys.stderr)
            return 1
        time.sleep(0.25)
    print("Проверка остаётся в очереди; результат смотрите в журнале панели", file=sys.stderr)
    return 1


def main():
    if "--worker" in sys.argv:
        db = open_db()
        try:
            while True:
                if process_one_delivery(db) is None:
                    time.sleep(1)
        finally:
            db.close()
    if "--once" in sys.argv:
        db = open_db()
        try:
            process_one_delivery(db)
            return 0
        finally:
            db.close()
    ups = os.environ.get("UPSNAME", "")
    event_type = os.environ.get("NOTIFYTYPE", "")
    title, text = build_message(ups, event_type, sys.argv[1] if len(sys.argv) > 1 else None)
    db = open_db()
    try:
        delivery_id = claim_delivery(
            db, ups, event_type or "MANUAL", title, text, dedup=bool(ups and event_type)
        )
        if delivery_id is None:
            print(f"{ups}: повторное {event_type} подавлено", file=sys.stderr)
            return 0
        if ups and event_type:
            subprocess.run(
                ["/usr/local/bin/nut-log.py", event_type, ups],
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False,
            )
            return 0
        return wait_manual_delivery(db, delivery_id)
    finally:
        db.close()


if __name__ == "__main__":
    sys.exit(main())

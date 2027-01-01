#!/usr/bin/env python3
import os
import sqlite3
import sys
import time

os.umask(0o007)
DB_PATH = os.environ.get("NUT_EVENTS_DB", "/var/lib/nut-history/events.db")
CATEGORIES = {
    "ONBATT": "power", "ONLINE": "power", "LOWBATT": "battery",
    "COMMBAD": "communication", "NOCOMM": "communication",
    "COMMOK": "communication", "REPLBATT": "replace_battery",
}


def open_db(path=DB_PATH):
    db = sqlite3.connect(path, timeout=10)
    db.execute("PRAGMA journal_mode=WAL")
    db.execute("PRAGMA busy_timeout=5000")
    db.execute("CREATE TABLE IF NOT EXISTS events(ts INTEGER, ups TEXT, type TEXT)")
    db.execute("CREATE INDEX IF NOT EXISTS events_ups_ts ON events(ups, ts)")
    db.execute("""
        CREATE TABLE IF NOT EXISTS event_state (
            ups TEXT PRIMARY KEY, last_type TEXT NOT NULL, last_ts INTEGER NOT NULL
        )
    """)
    db.execute("""
        CREATE TABLE IF NOT EXISTS event_state_categories (
            ups TEXT NOT NULL, category TEXT NOT NULL,
            last_type TEXT NOT NULL, last_ts INTEGER NOT NULL,
            PRIMARY KEY (ups, category)
        ) WITHOUT ROWID
    """)
    db.commit()
    return db


def log_event(event_type, ups, db_path=DB_PATH, now=None):
    stamp = int(time.time() if now is None else now)
    db = open_db(db_path)
    try:
        category = CATEGORIES.get(event_type, event_type.lower())
        db.execute("BEGIN IMMEDIATE")
        row = db.execute("""
            SELECT last_type FROM event_state_categories WHERE ups = ? AND category = ?
        """, (ups, category)).fetchone()
        if row is None:
            # При обновлении 0.4 учитываем последнее событие всей категории,
            # а не последнее одноимённое событие за всю историю.
            category_types = [kind for kind, value in CATEGORIES.items() if value == category]
            if category_types:
                placeholders = ",".join("?" for _ in category_types)
                previous = db.execute(f"""
                    SELECT type FROM events WHERE ups = ? AND type IN ({placeholders})
                    ORDER BY rowid DESC LIMIT 1
                """, [ups, *category_types]).fetchone()
            else:
                previous = db.execute("""
                    SELECT type FROM events WHERE ups = ? AND type = ? ORDER BY rowid DESC LIMIT 1
                """, (ups, event_type)).fetchone()
            last_type = previous[0] if previous else None
        else:
            last_type = row[0]
        if last_type == event_type:
            db.commit()
            return False
        db.execute("INSERT INTO events VALUES (?, ?, ?)", (stamp, ups, event_type))
        db.execute("""
            INSERT INTO event_state_categories (ups, category, last_type, last_ts)
            VALUES (?, ?, ?, ?)
            ON CONFLICT(ups, category) DO UPDATE SET
                last_type = excluded.last_type, last_ts = excluded.last_ts
        """, (ups, category, event_type, stamp))
        db.commit()
        return True
    except Exception:
        db.rollback()
        raise
    finally:
        db.close()


if __name__ == "__main__" and len(sys.argv) == 3:
    log_event(sys.argv[1], sys.argv[2])

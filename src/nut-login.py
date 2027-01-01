#!/usr/bin/env python3
import base64, getpass, hashlib, hmac, json, os, secrets, sqlite3, subprocess, sys, tempfile, threading, time
from http.cookies import SimpleCookie
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs

CONF = os.environ.get("NUT_AUTH", "/etc/nut/webauth.json")
METRICS_DB = os.environ.get("NUT_METRICS_DB", "/var/lib/nut-history/metrics.db")
NOTIFY_DB = os.environ.get("NUT_NOTIFY_DB", "/var/lib/nut-history/notifications.db")
EVENTS_DB = os.environ.get("NUT_EVENTS_DB", "/var/lib/nut-history/events.db")
TTL = 12 * 3600
STALE_AFTER = max(90, int(os.environ.get("NUT_POLL_INTERVAL", "30")) * 3)
LOGIN_WINDOW = 600
LOGIN_MAX_FAILURES = 5
LOGIN_FAILURES = {}
LOGIN_LOCK = threading.Lock()
RANGES = {
    "2h": (2 * 3600, 30),
    "24h": (24 * 3600, 6 * 60),
    "7d": (7 * 86400, 42 * 60),
    "30d": (30 * 86400, 3 * 3600),
}


def digest(pw, salt):
    return hashlib.pbkdf2_hmac("sha256", pw.encode(), bytes.fromhex(salt), 300000).hex()


def login_throttled(ip, now=None):
    """Возвращает Retry-After только после пяти неудачных паролей за 10 минут."""
    current = time.time() if now is None else now
    with LOGIN_LOCK:
        attempts = [ts for ts in LOGIN_FAILURES.get(ip, []) if current - ts < LOGIN_WINDOW]
        if attempts:
            LOGIN_FAILURES[ip] = attempts
        else:
            LOGIN_FAILURES.pop(ip, None)
        if len(attempts) < LOGIN_MAX_FAILURES:
            return 0
        return max(1, int(LOGIN_WINDOW - (current - attempts[0])) + 1)


def record_login_failure(ip, now=None):
    current = time.time() if now is None else now
    with LOGIN_LOCK:
        attempts = [ts for ts in LOGIN_FAILURES.get(ip, []) if current - ts < LOGIN_WINDOW]
        attempts.append(current)
        LOGIN_FAILURES[ip] = attempts


def clear_login_failures(ip):
    with LOGIN_LOCK:
        LOGIN_FAILURES.pop(ip, None)


def metrics_payload(ups, range_name, db_path=METRICS_DB, now=None):
    if not ups or len(ups) > 255 or any(ord(char) < 32 for char in ups):
        raise ValueError("Некорректный идентификатор ИБП")
    if range_name not in RANGES:
        raise ValueError("Допустимые периоды: 2h, 24h, 7d, 30d")
    seconds, bucket = RANGES[range_name]
    end = int(time.time() if now is None else now)
    start = end - seconds
    payload = {"ups": ups, "range": range_name, "start": start, "end": end,
               "bucket": bucket, "samples": []}
    if not os.path.exists(db_path):
        return payload
    db = sqlite3.connect("file:" + db_path + "?mode=ro", uri=True)
    try:
        db.execute("PRAGMA busy_timeout=5000")
        rows = db.execute("""
            SELECT (ts / ?) * ? AS bucket,
                   ROUND(AVG(load), 2), ROUND(AVG(charge), 2),
                   ROUND(AVG(input_voltage), 2), ROUND(AVG(output_voltage), 2),
                   ROUND(AVG(temperature), 2)
            FROM samples
            WHERE ups = ? AND ts >= ? AND ts <= ?
            GROUP BY bucket
            ORDER BY bucket
        """, (bucket, bucket, ups, start, end)).fetchall()
        payload["samples"] = [list(row) for row in rows]
    finally:
        db.close()
    return payload


def current_payload(db_path=METRICS_DB, now=None):
    payload = {"server_time": int(time.time() if now is None else now),
               "stale_after": STALE_AFTER, "samples": [], "nodes": []}
    if not os.path.exists(db_path):
        return payload
    db = sqlite3.connect("file:" + db_path + "?mode=ro", uri=True)
    try:
        db.execute("PRAGMA busy_timeout=5000")
        rows = db.execute("""
            SELECT s.ups, s.ts, s.load, s.charge, s.runtime,
                   s.input_voltage, s.output_voltage, s.temperature,
                   s.status, s.driver_state
            FROM samples s
            JOIN (SELECT ups, MAX(ts) AS ts FROM samples GROUP BY ups) latest
              ON latest.ups = s.ups AND latest.ts = s.ts
            ORDER BY s.ups
        """).fetchall()
        keys = ("ups", "ts", "load", "charge", "runtime", "input_voltage",
                "output_voltage", "temperature", "status", "driver_state")
        payload["samples"] = [dict(zip(keys, row)) for row in rows]
        try:
            node_rows = db.execute("""
                SELECT host, ts, status, latency_ms, ups_total, ups_ok, error
                FROM nodes ORDER BY host
            """).fetchall()
        except sqlite3.OperationalError as exc:
            # Во время обновления 0.4 → 0.5 сборщик создаст таблицу первым опросом.
            if "no such table" not in str(exc).lower():
                raise
            node_rows = []
        node_keys = ("host", "ts", "status", "latency_ms", "ups_total", "ups_ok", "error")
        payload["nodes"] = [dict(zip(node_keys, row)) for row in node_rows]
    finally:
        db.close()
    return payload


def journal_payload(ups="", node="", limit=100, db_path=EVENTS_DB):
    for value in (ups, node):
        if value and (len(value) > 255 or any(ord(char) < 32 for char in value)):
            raise ValueError("Некорректный фильтр журнала")
    try:
        limit = int(limit)
    except (TypeError, ValueError) as exc:
        raise ValueError("Некорректный limit") from exc
    if limit < 1 or limit > 200:
        raise ValueError("limit должен быть от 1 до 200")
    payload = {"events": []}
    if not os.path.exists(db_path):
        return payload
    where, params = [], []
    if ups:
        where.append("ups = ?")
        params.append(ups)
    if node:
        where.append("substr(ups, instr(ups, '@') + 1) = ?")
        params.append(node)
    params.append(limit)
    db = sqlite3.connect("file:" + db_path + "?mode=ro", uri=True)
    try:
        db.execute("PRAGMA busy_timeout=5000")
        sql = "SELECT ts, ups, type FROM events"
        if where:
            sql += " WHERE " + " AND ".join(where)
        sql += " ORDER BY ts DESC, rowid DESC LIMIT ?"
        rows = db.execute(sql, params).fetchall()
        payload["events"] = [
            {"ts": ts, "ups": target, "node": target.split("@", 1)[1] if "@" in target else "localhost",
             "type": event_type}
            for ts, target, event_type in rows
        ]
    finally:
        db.close()
    return payload


def telegram_payload(ups="", limit=50, db_path=NOTIFY_DB):
    if ups and (len(ups) > 255 or any(ord(char) < 32 for char in ups)):
        raise ValueError("Некорректный идентификатор ИБП")
    try:
        limit = int(limit)
    except (TypeError, ValueError) as exc:
        raise ValueError("Некорректный limit") from exc
    if limit < 1 or limit > 200:
        raise ValueError("limit должен быть от 1 до 200")
    payload = {"notifications": []}
    if not os.path.exists(db_path):
        return payload
    db = sqlite3.connect("file:" + db_path + "?mode=ro", uri=True)
    try:
        db.execute("PRAGMA busy_timeout=5000")
        if ups:
            rows = db.execute("""
                SELECT id, ts, ups, event_type, title, status, http_code,
                       error, duplicates, attempts, next_attempt_ts FROM deliveries
                WHERE ups = ? ORDER BY id DESC LIMIT ?
            """, (ups, limit)).fetchall()
        else:
            rows = db.execute("""
                SELECT id, ts, ups, event_type, title, status, http_code,
                       error, duplicates, attempts, next_attempt_ts FROM deliveries
                ORDER BY id DESC LIMIT ?
            """, (limit,)).fetchall()
        keys = ("id", "ts", "ups", "event_type", "title", "status",
                "http_code", "error", "duplicates", "attempts", "next_attempt_ts")
        payload["notifications"] = [dict(zip(keys, row)) for row in rows]
    finally:
        db.close()
    return payload


def set_password():
    user = input("Логин [admin]: ") or "admin"
    pw = getpass.getpass("Пароль: ")
    if len(pw) < 8 or pw != getpass.getpass("Ещё раз: "):
        sys.exit("Пароли не совпали или короче 8 символов")
    salt = secrets.token_hex(16)
    with open(CONF, "w") as f:
        json.dump({"user": user, "salt": salt, "hash": digest(pw, salt), "key": secrets.token_hex(32)}, f)


C = None

def sign(exp):
    return hmac.new(bytes.fromhex(C["key"]), str(exp).encode(), "sha256").hexdigest()

PAGE = """<!DOCTYPE html><html lang="ru"><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1"><title>Вход</title><link rel="icon" href="data:image/svg+xml,<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 32 32'><rect width='32' height='32' rx='8' fill='%230e2233'/><path d='M18 3 7 18h8l-2 11 12-16h-8z' fill='%233df5b0'/></svg>">
<style>
body{margin:0;min-height:100vh;display:grid;place-items:center;font:16px system-ui,sans-serif;color:#eaf6ff;background:radial-gradient(circle at 50% 0,#17405c,#07131f 65%)}
form{width:min(340px,88vw);padding:32px;background:#0e2233;border:1px solid #1d3b52;border-top:3px solid #3df5b0;border-radius:24px;box-shadow:0 24px 60px #0007}
h1{font-weight:300;margin:0 0 20px;text-align:center}
label{display:block;color:#86a6bd;font-size:14px;margin-top:14px}
input,button{box-sizing:border-box;width:100%;padding:12px;margin-top:6px;border-radius:10px;font:inherit}
input{background:#07131f;color:#eaf6ff;border:1px solid #1d3b52}
input:focus{outline:2px solid #3df5b0}
button{margin-top:22px;border:0;background:#3df5b0;color:#07131f;font-weight:600;cursor:pointer}
p{color:#ff5d6c;text-align:center;margin:14px 0 0}
</style>
<form method="post" action="/nut-login"><h1>Мониторинг ИБП</h1>
<label>Логин<input name="user" autocomplete="username" required autofocus></label>
<label>Пароль<input name="password" type="password" autocomplete="current-password" required></label>
<button>Войти</button>ERR</form></html>"""

UPS_LOCK = __import__("threading").Lock()

class H(BaseHTTPRequestHandler):
    def send(self, code, body="", headers=(), content_type="text/html; charset=utf-8"):
        data = body if isinstance(body, bytes) else body.encode()
        self.send_response(code)
        for k, v in headers:
            self.send_header(k, v)
        self.send_header("Content-Type", content_type)
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def valid(self):
        try:
            exp, sig = SimpleCookie(self.headers.get("Cookie", ""))["nut"].value.split(".")
            return int(exp) > time.time() and hmac.compare_digest(sig, sign(exp))
        except Exception:
            return False

    def csrf_token(self):
        if not self.valid():
            return None
        exp = SimpleCookie(self.headers.get("Cookie", ""))["nut"].value.split(".")[0]
        return hmac.new(bytes.fromhex(C["key"]), ("maintenance:" + exp).encode(), "sha256").hexdigest()

    def maintenance_authorized(self):
        token = self.csrf_token()
        supplied = self.headers.get("X-NUT-CSRF", "")
        return bool(token and supplied and hmac.compare_digest(token, supplied))

    def maintenance_state(self):
        try:
            with open("/var/lib/nut-maintenance/status.json", encoding="utf-8") as handle:
                state = json.load(handle)
            if isinstance(state, dict) and state.get("state") in ("running", "success", "error"):
                return state
        except (OSError, ValueError, TypeError):
            pass
        return {"state": "idle"}

    def backup_archive(self):
        if not self.maintenance_authorized():
            return self.send(403, json.dumps({"error": "Недействительный CSRF-токен"}), content_type="application/json; charset=utf-8")
        try:
            # Отдельная служба: root-helper не наследует ProtectSystem от nut-login.
            result = subprocess.run(
                ["sudo", "-n", "/usr/bin/systemd-run", "--unit=nut-web-backup",
                 "--service-type=oneshot", "--collect", "--wait",
                 "/usr/local/sbin/nut-web-maintenance.py", "backup"],
                capture_output=True, text=True, timeout=180,
            )
            if result.returncode:
                raise RuntimeError(result.stderr[-1000:])
            path = "/var/lib/nut-maintenance/nut-backup.nutbackup"
            with open(path, "rb") as handle:
                data = handle.read()
            os.unlink(path)
        except (OSError, subprocess.SubprocessError, RuntimeError) as exc:
            print(f"Backup через панель не выполнен: {exc}", file=sys.stderr, flush=True)
            return self.send(500, json.dumps({"error": "Не удалось создать архив"}), content_type="application/json; charset=utf-8")
        filename = time.strftime("nut-backup-%Y%m%d-%H%M%S.nutbackup")
        self.send(200, data, headers=[("Content-Disposition", f'attachment; filename="{filename}"')], content_type="application/octet-stream")

    def restore_archive(self):
        if not self.maintenance_authorized():
            return self.send(403, json.dumps({"error": "Недействительный CSRF-токен"}), content_type="application/json; charset=utf-8")
        try:
            size = int(self.headers.get("Content-Length", "0"))
        except ValueError:
            size = 0
        if size < 80 or size > 128 * 1024 * 1024:
            return self.send(413, json.dumps({"error": "Размер архива должен быть от 80 байт до 128 МиБ"}), content_type="application/json; charset=utf-8")
        work = "/var/lib/nut-maintenance"
        target = os.path.join(work, "restore-upload.nutbackup")
        temporary = None
        try:
            remaining = size
            with tempfile.NamedTemporaryFile(dir=work, prefix=".restore-", delete=False) as handle:
                temporary = handle.name
                while remaining:
                    chunk = self.rfile.read(min(65536, remaining))
                    if not chunk:
                        raise OSError("Загрузка архива оборвалась")
                    handle.write(chunk)
                    remaining -= len(chunk)
            os.chmod(temporary, 0o600)
            os.replace(temporary, target)
            temporary = None
            # Не позволяем опросу увидеть success от предыдущей операции до запуска helper.
            try:
                os.unlink(os.path.join(work, "status.json"))
            except FileNotFoundError:
                pass
            result = subprocess.run([
                "sudo", "-n", "/usr/bin/systemd-run", "--unit=nut-web-restore",
                "--service-type=oneshot", "--collect", "--no-block", "/usr/local/sbin/nut-web-maintenance.py", "restore",
            ], capture_output=True, text=True, timeout=15)
            if result.returncode:
                raise RuntimeError(result.stderr[-1000:])
        except (OSError, subprocess.SubprocessError, RuntimeError) as exc:
            print(f"Restore через панель не запущен: {exc}", file=sys.stderr, flush=True)
            for path in (temporary, target):
                if path:
                    try:
                        os.unlink(path)
                    except OSError:
                        pass
            return self.send(500, json.dumps({"error": "Не удалось запустить восстановление"}), content_type="application/json; charset=utf-8")
        self.send(202, json.dumps({"status": "started"}), content_type="application/json; charset=utf-8")

    def do_GET(self):
        if self.path == "/nut-names":
            if not self.valid():
                return self.send(401)
            try:
                with open("/etc/nut/display-names.json", encoding="utf-8") as handle:
                    body = handle.read()
            except OSError:
                body = "{}"
            return self.send(200, body, content_type="application/json; charset=utf-8")
        if self.path == "/healthz":
            self.send(200, json.dumps({"status": "ok", "time": int(time.time())}),
                      content_type="application/json; charset=utf-8")
        elif self.path == "/auth":
            self.send(200 if self.valid() else 401)
        elif self.path == "/nut-maintenance":
            if not self.valid():
                return self.send(401)
            self.send(200, json.dumps({"csrf": self.csrf_token(), "status": self.maintenance_state()}), content_type="application/json; charset=utf-8")
        elif self.path == "/nut-logout":
            self.send(303, headers=[("Location", "/nut-login"), ("Set-Cookie", "nut=; Max-Age=0; Path=/; HttpOnly; SameSite=Strict; Secure")])
        elif self.path.startswith("/nut-history?"):
            if not self.valid():
                return self.send(401)
            query = parse_qs(self.path.split("?", 1)[1])
            ups = query.get("ups", [""])[0]
            if "journal" in query:
                try:
                    payload = journal_payload(ups, query.get("node", [""])[0], query.get("limit", [100])[0])
                except ValueError as exc:
                    return self.send(400, json.dumps({"error": str(exc)}, ensure_ascii=False),
                                     content_type="application/json; charset=utf-8")
                except (OSError, sqlite3.Error):
                    return self.send(503, json.dumps({"error": "Журнал событий временно недоступен"}, ensure_ascii=False),
                                     content_type="application/json; charset=utf-8")
                return self.send(200, json.dumps(payload, ensure_ascii=False),
                                 content_type="application/json; charset=utf-8")
            if "current" in query:
                try:
                    payload = current_payload()
                except (OSError, sqlite3.Error):
                    return self.send(503, json.dumps({"error": "База метрик временно недоступна"}, ensure_ascii=False),
                                     content_type="application/json; charset=utf-8")
                return self.send(200, json.dumps(payload, ensure_ascii=False),
                                 content_type="application/json; charset=utf-8")
            if "telegram" in query:
                try:
                    payload = telegram_payload(ups, query.get("limit", [50])[0])
                except ValueError as exc:
                    return self.send(400, json.dumps({"error": str(exc)}, ensure_ascii=False),
                                     content_type="application/json; charset=utf-8")
                except (OSError, sqlite3.Error):
                    return self.send(503, json.dumps({"error": "Журнал Telegram временно недоступен"}, ensure_ascii=False),
                                     content_type="application/json; charset=utf-8")
                return self.send(200, json.dumps(payload, ensure_ascii=False),
                                 content_type="application/json; charset=utf-8")
            if "range" in query:
                try:
                    payload = metrics_payload(ups, query["range"][0])
                except ValueError as exc:
                    return self.send(400, json.dumps({"error": str(exc)}, ensure_ascii=False),
                                     content_type="application/json; charset=utf-8")
                except (OSError, sqlite3.Error):
                    return self.send(503, json.dumps({"error": "База метрик временно недоступна"}, ensure_ascii=False),
                                     content_type="application/json; charset=utf-8")
                return self.send(200, json.dumps(payload, ensure_ascii=False),
                                 content_type="application/json; charset=utf-8")
            out, start = [], None
            try:
                db = sqlite3.connect("file:/var/lib/nut-history/events.db?mode=ro", uri=True)
                for ts, kind in db.execute("SELECT ts, type FROM events WHERE ups=? ORDER BY ts, rowid", (ups,)):
                    if kind == "ONBATT" and start is None:
                        start = ts
                    elif kind == "ONLINE" and start is not None:
                        out.append([start, ts])
                        start = None
                db.close()
            except sqlite3.OperationalError:
                pass
            if start is not None:
                out.append([start, None])
            self.send(200, json.dumps(out[::-1][:50]), content_type="application/json; charset=utf-8")
        else:
            self.send(200, PAGE.replace("ERR", ""))

    def manage_ups(self):
        def reply(code, payload):
            self.send(code, json.dumps(payload, ensure_ascii=False), content_type="application/json; charset=utf-8")
        if not self.maintenance_authorized():
            return reply(403, {"error": "Недействительный CSRF-токен"})
        try:
            size = int(self.headers.get("Content-Length", "0"))
            if not 0 < size <= 4096:
                raise ValueError
            request = json.loads(self.rfile.read(size))
            action = request.get("action")
        except (ValueError, AttributeError):
            return reply(400, {"error": "Некорректный запрос"})
        ip = self.headers.get("X-Real-IP", self.client_address[0]).strip()[:100]
        admin = str(request.pop("admin_password", ""))
        if action in ("add", "remove", "add_local", "remove_local", "tg_save", "tg_test"):
            if login_throttled(ip):
                return reply(429, {"error": "Слишком много попыток, повторите позже"})
            if not hmac.compare_digest(digest(admin, C["salt"]), C["hash"]):
                record_login_failure(ip)
                time.sleep(2)
                return reply(403, {"error": "Неверный пароль администратора"})
            clear_login_failures(ip)
        request["ip"] = ip
        work = "/var/lib/nut-maintenance"
        with UPS_LOCK:
            try:
                fd, temporary = tempfile.mkstemp(dir=work, prefix=".ups-request-")
                with os.fdopen(fd, "w", encoding="utf-8") as handle:
                    json.dump(request, handle)
                os.replace(temporary, os.path.join(work, "ups-request.json"))
                try:
                    os.unlink(os.path.join(work, "ups-result.json"))
                except FileNotFoundError:
                    pass
                subprocess.run(["sudo", "-n", "/usr/bin/systemd-run", "--unit=nut-web-ups",
                                "--service-type=oneshot", "--collect", "--wait",
                                "/usr/local/sbin/nut-web-maintenance.py", "ups"],
                               capture_output=True, timeout=150, check=True)
                with open(os.path.join(work, "ups-result.json"), encoding="utf-8") as handle:
                    result = json.load(handle)
            except (OSError, ValueError, subprocess.SubprocessError) as exc:
                print(f"Управление ИБП не выполнено: {exc}", file=sys.stderr, flush=True)
                return reply(500, {"error": "Операция не выполнена"})
        reply(200 if result.get("ok") else 400, result)

    def do_POST(self):
        if self.path == "/nut-ups":
            return self.manage_ups()
        if self.path == "/nut-backup":
            return self.backup_archive()
        if self.path == "/nut-restore":
            return self.restore_archive()
        if self.path != "/nut-login":
            return self.send(404, "Not found", content_type="text/plain; charset=utf-8")
        ip = self.headers.get("X-Real-IP", self.client_address[0]).strip()[:100]
        retry = login_throttled(ip)
        if retry:
            message = f"<p>Слишком много неудачных попыток. Повторите через {retry} с.</p>"
            return self.send(429, PAGE.replace("ERR", message), headers=[("Retry-After", str(retry))])
        size = min(int(self.headers.get("Content-Length", 0)), 4096)
        q = parse_qs(self.rfile.read(size).decode(errors="ignore"))
        user, pw = q.get("user", [""])[0], q.get("password", [""])[0]
        ok = hmac.compare_digest(user.encode(), C["user"].encode()) & hmac.compare_digest(digest(pw, C["salt"]), C["hash"])
        if not ok:
            record_login_failure(ip)
            time.sleep(2)
        if not ok:
            return self.send(200, PAGE.replace("ERR", "<p>Неверный логин или пароль</p>"))
        clear_login_failures(ip)
        exp = int(time.time()) + TTL
        cookie = f"nut={exp}.{sign(exp)}; Max-Age={TTL}; Path=/; HttpOnly; SameSite=Strict; Secure"
        self.send(303, headers=[("Location", "/"), ("Set-Cookie", cookie)])

def main():
    global C
    if "--setpass" in sys.argv:
        set_password()
        return
    C = json.load(open(CONF))
    ThreadingHTTPServer(("127.0.0.1", 8099), H).serve_forever()


if __name__ == "__main__":
    main()

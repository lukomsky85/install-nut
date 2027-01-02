#!/bin/bash
# Полная установка веб-мониторинга NUT (nginx). Запуск: sudo bash install-nut.sh
set -euo pipefail
[ "$EUID" -eq 0 ] || { echo "Запустите через sudo"; exit 1; }

VERSION="0.17.0"
VERSION_FILE=/etc/nut/web-dashboard-version

usage() {
  cat <<EOF
NUT Web Dashboard $VERSION
Использование:
  sudo bash install-nut.sh                 Установка или безопасное обновление
  sudo PORT=9090 bash install-nut.sh       Установка на другой порт
  sudo bash install-nut.sh check           Проверка без изменения файлов
  sudo bash install-nut.sh ssl             Включить HTTPS
  sudo bash install-nut.sh backup [DIR]    Согласованная резервная копия
  sudo bash install-nut.sh restore DIR     Восстановление из резервной копии
  sudo bash install-nut.sh node IP         Настроить удалённый узел NUT
  sudo bash install-nut.sh add UPS@IP      Добавить ИБП на главном сервере
EOF
}

check_dashboard() {
  local failed=0 service
  echo "NUT Web Dashboard: проверка установки"
  if [ -f "$VERSION_FILE" ]; then
    echo "Версия: $(cat "$VERSION_FILE")"
  else
    echo "Предупреждение: версия панели не записана"
  fi
  for service in nginx nut-login nut-metrics fcgiwrap.socket; do
    if systemctl is-active --quiet "$service"; then
      echo "OK: служба $service"
    else
      echo "ОШИБКА: служба $service не активна"
      failed=1
    fi
  done
  if grep -q 'def process_one_delivery' /usr/local/bin/nut-notify.py 2>/dev/null; then
    if systemctl is-active --quiet nut-notify; then
      echo "OK: служба nut-notify"
    else
      echo "ОШИБКА: служба nut-notify не активна"
      failed=1
    fi
  fi
  local health=1 attempt
  for attempt in 1 2 3 4 5; do
    if command -v curl >/dev/null && curl -fsS --max-time 5 http://127.0.0.1:8099/healthz | grep -q '"status": "ok"'; then
      health=0
      break
    fi
    sleep 1
  done
  if [ "$health" -eq 0 ]; then
    echo "OK: healthcheck nut-login"
  else
    echo "ОШИБКА: healthcheck nut-login"
    failed=1
  fi
  if nginx -t; then echo "OK: конфигурация nginx"; else failed=1; fi
  if python3 - <<'PY'
import ast
from pathlib import Path
for path in ("/usr/local/bin/nut-login.py", "/usr/local/bin/nut-log.py", "/usr/local/bin/nut-metrics.py", "/usr/local/bin/nut-notify.py", "/usr/local/sbin/nut-web-maintenance.py"):
    ast.parse(Path(path).read_text(), filename=path)
PY
  then
    echo "OK: Python-компоненты"
  else
    echo "ОШИБКА: Python-компоненты"
    failed=1
  fi
  if python3 - <<'PY'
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
PY
  then
    echo "OK: права секретных конфигураций"
  else
    echo "ОШИБКА: проверьте права секретных конфигураций"
    failed=1
  fi
  if python3 - <<'DIAGNOSTICS_PY'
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
DIAGNOSTICS_PY
  then
    echo "OK: диагностика SQLite и очереди"
  else
    echo "ОШИБКА: диагностика SQLite и очереди"
    failed=1
  fi
  if command -v upsc >/dev/null && upsc -l >/dev/null 2>&1; then
    echo "ИБП, видимые NUT:"
    upsc -l || true
  else
    echo "Предупреждение: NUT не возвращает список ИБП; проверьте ups.conf и драйверы"
  fi
  return "$failed"
}

if [ "${1:-}" = help ] || [ "${1:-}" = --help ] || [ "${1:-}" = -h ]; then
  usage
  exit 0
fi
if [ "${1:-}" = check ]; then
  check_dashboard
  exit
fi

# ---- HTTPS ----
enable_ssl() {
  local N=/etc/nginx/sites-available/nut D=/etc/nginx/nut-ssl SAN ip
  [ -f "$N" ] || { echo "Нет $N, сначала выполните установку"; return 1; }
  command -v openssl >/dev/null || apt-get install -y openssl
  if [ ! -f "$D/nut.crt" ]; then
    install -d -m 700 "$D"
    SAN="DNS:$(hostname)"
    for ip in $(hostname -I); do SAN="$SAN,IP:$ip"; done
    openssl req -x509 -newkey rsa:2048 -nodes -days 825 -subj "/CN=$(hostname)" \
      -addext "subjectAltName=$SAN" -addext "extendedKeyUsage=serverAuth" \
      -keyout "$D/nut.key" -out "$D/nut.crt"
    chmod 600 "$D/nut.key"
  fi
  if ! grep -q "ssl_certificate " "$N"; then
    cp "$N" /root/nginx-nut-before-ssl
    sed -i -E "s#^([[:space:]]*)listen ([0-9]+);#\1listen \2 ssl;\n\1ssl_certificate $D/nut.crt;\n\1ssl_certificate_key $D/nut.key;\n\1ssl_protocols TLSv1.2 TLSv1.3;\n\1error_page 497 =301 https://\$http_host\$request_uri;#" "$N"
    if ! nginx -t; then cp /root/nginx-nut-before-ssl "$N"; echo "Ошибка, конфиг возвращён"; return 1; fi
  fi
  sed -i 's/SameSite=Strict"/SameSite=Strict; Secure"/' /usr/local/bin/nut-login.py
  systemctl restart nut-login
  systemctl reload nginx
  echo "HTTPS включён"
}
if [ "${1:-}" = ssl ]; then enable_ssl; exit 0; fi

# ---- объединение серверов ----
setkv() { grep -qxF "$2" "$1" || { [ -z "$(tail -c1 "$1")" ] || echo >> "$1"; echo "$2" >> "$1"; }; }

# Единый SQLite online backup/restore; службы перед restore останавливаются.
history_db_tool() {
  local action="$1" source_dir="$2" destination_dir="$3"
  python3 - "$action" "$source_dir" "$destination_dir" <<'BACKUP_PY'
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
BACKUP_PY
}

create_backup() {
  local destination="$1"
  [ ! -e "$destination" ] || { echo "Каталог уже существует: $destination" >&2; return 1; }
  mkdir -p "$destination"
  chmod 700 "$destination"
  printf 'version=%s\ncreated=%s\nbackup_format=sqlite-online-v1\n' \
    "$VERSION" "$(date --iso-8601=seconds)" > "$destination/manifest.txt"
  for p in /etc/nut /etc/nginx /usr/local/bin/nut-*; do
    [ -e "$p" ] && cp -a "$p" "$destination/"
  done
  install -d -m 700 "$destination/sbin" "$destination/systemd" "$destination/sudoers.d"
  for p in /usr/local/sbin/nut-dashboard-installer /usr/local/sbin/nut-web-maintenance.py; do
    [ ! -f "$p" ] || cp -a "$p" "$destination/sbin/"
  done
  for p in /etc/systemd/system/nut-login.service /etc/systemd/system/nut-metrics.service /etc/systemd/system/nut-notify.service; do
    [ ! -f "$p" ] || cp -a "$p" "$destination/systemd/"
  done
  [ ! -f /etc/sudoers.d/nut-web-maintenance ] || cp -a /etc/sudoers.d/nut-web-maintenance "$destination/sudoers.d/"
  history_db_tool backup /var/lib/nut-history "$destination/nut-history"
}

restart_notify_worker() {
  if grep -q 'def process_one_delivery' /usr/local/bin/nut-notify.py 2>/dev/null; then
    systemctl restart nut-notify
  else
    systemctl stop nut-notify 2>/dev/null || true
  fi
}

if [ "${1:-}" = backup ]; then
  DEST="${2:-/root/nut-manual-backup-$(date +%Y%m%d-%H%M%S)-$$}"
  create_backup "$DEST"
  echo "Резервная копия создана и проверена: $DEST"
  exit 0
fi

prune_tree() {
  local source="$1" destination="$2" path relative
  [ -d "$source" ] && [ -d "$destination" ] || return 0
  while IFS= read -r -d '' path; do
    relative="${path#"$destination"/}"
    if [ ! -e "$source/$relative" ] && [ ! -L "$source/$relative" ]; then
      rm -rf -- "$path" || return
    fi
  done < <(find "$destination" -mindepth 1 -depth -print0)
}

prune_top_level() {
  local source="$1" destination="$2" pattern="$3" path name
  [ -d "$source" ] && [ -d "$destination" ] || return 0
  while IFS= read -r -d '' path; do
    name="$(basename "$path")"
    if [ ! -e "$source/$name" ] && [ ! -L "$source/$name" ]; then
      rm -rf -- "$path" || return
    fi
  done < <(find "$destination" -mindepth 1 -maxdepth 1 -name "$pattern" -print0)
}

snapshot_file() {
  local source="$1" destination="$2" temporary="${2}.restore.$$"
  [ -f "$source" ] || return 0
  if ! cp -a "$source" "$temporary"; then
    rm -f "$temporary"
    return 1
  fi
  if ! mv -f "$temporary" "$destination"; then
    rm -f "$temporary"
    return 1
  fi
}

restore_snapshot() {
  local source="$1" p
  if [ -d "$source/nut" ]; then
    install -d -m 755 /etc/nut || return
    cp -a "$source/nut/." /etc/nut/ || return
  fi
  if [ -d "$source/nginx" ]; then
    install -d -m 755 /etc/nginx || return
    cp -a "$source/nginx/." /etc/nginx/ || return
  fi
  for p in "$source"/nut-*; do
    [ ! -f "$p" ] || snapshot_file "$p" "/usr/local/bin/$(basename "$p")" || return
  done
  if [ -d "$source/sbin" ]; then
    for p in "$source/sbin"/nut-*; do
      [ ! -f "$p" ] || snapshot_file "$p" "/usr/local/sbin/$(basename "$p")" || return
    done
  fi
  if [ -d "$source/systemd" ]; then
    for p in "$source/systemd"/nut-*.service; do
      [ ! -f "$p" ] || snapshot_file "$p" "/etc/systemd/system/$(basename "$p")" || return
    done
  fi
  [ ! -f "$source/sudoers.d/nut-web-maintenance" ] || \
    snapshot_file "$source/sudoers.d/nut-web-maintenance" /etc/sudoers.d/nut-web-maintenance || return
  if [ "${2:-}" = "--prune" ]; then
    prune_tree "$source/nut" /etc/nut || return
    prune_tree "$source/nginx" /etc/nginx || return
    prune_top_level "$source" /usr/local/bin 'nut-*' || return
    prune_top_level "$source/sbin" /usr/local/sbin 'nut-*' || return
    for p in nut-login.service nut-metrics.service nut-notify.service; do
      [ -e "$source/systemd/$p" ] || rm -f "/etc/systemd/system/$p" || return
    done
    [ -e "$source/sudoers.d/nut-web-maintenance" ] || rm -f /etc/sudoers.d/nut-web-maintenance || return
  fi
  install -d -o nut -g www-data -m 2750 /var/lib/nut-history || return
  history_db_tool restore "$source/nut-history" /var/lib/nut-history || return
  for p in /var/lib/nut-history/*.db; do
    [ ! -e "$p" ] || { chown nut:www-data "$p" && chmod 660 "$p"; } || return
  done
}

validate_restored_configuration() {
  nginx -t || return
  if [ -f /etc/sudoers.d/nut-web-maintenance ]; then
    visudo -cf /etc/sudoers.d/nut-web-maintenance || return
  fi
}

stop_dashboard_services() {
  systemctl stop nut-monitor nut-metrics nut-notify nut-login fcgiwrap.service fcgiwrap.socket 2>/dev/null || true
}

activate_restored_dashboard() {
  systemctl daemon-reload || return
  systemctl start fcgiwrap.socket || return
  systemctl restart nut-driver-enumerator nut-server nut-monitor nut-login nut-metrics || return
  restart_notify_worker || return
  systemctl reload-or-restart nginx || return
}

rollback_restore() {
  local original_rc="$1" rollback_rc=0
  trap - ERR
  set +e
  echo "Восстановление прервано (код $original_rc), возвращаю состояние из $PRE" >&2
  stop_dashboard_services
  restore_snapshot "$PRE" --prune || rollback_rc=$?
  if [ "$rollback_rc" -eq 0 ]; then validate_restored_configuration || rollback_rc=$?; fi
  if [ "$rollback_rc" -eq 0 ]; then activate_restored_dashboard || rollback_rc=$?; fi
  if [ "$rollback_rc" -eq 0 ]; then check_dashboard || rollback_rc=$?; fi
  if [ "$rollback_rc" -eq 0 ]; then
    echo "Автоматический откат завершён и проверен. Pre-restore-копия: $PRE" >&2
  else
    echo "ОШИБКА автоматического отката (код $rollback_rc). Восстановите вручную: $PRE" >&2
  fi
  exit "$original_rc"
}

if [ "${1:-}" = restore ]; then
  SRC="${2:?Укажите каталог резервной копии}"
  [ -d "$SRC" ] && [ -f "$SRC/manifest.txt" ] && [ -d "$SRC/nut-history" ] || {
    echo "Некорректный каталог резервной копии: $SRC" >&2; exit 1;
  }
  for cmd in python3 systemctl nginx; do command -v "$cmd" >/dev/null || { echo "Не найдено: $cmd"; exit 1; }; done
  history_db_tool verify "$SRC/nut-history" /var/lib/nut-history
  PRE="/root/nut-pre-restore-$(date +%Y%m%d-%H%M%S)-$$"
  create_backup "$PRE"
  echo "Текущее состояние сохранено: $PRE"
  stop_dashboard_services
  trap 'rollback_restore $?' ERR
  restore_snapshot "$SRC"
  validate_restored_configuration
  activate_restored_dashboard
  check_dashboard
  trap - ERR
  echo "Восстановление завершено и проверено. Pre-restore-копия: $PRE"
  exit 0
fi

if [ "${1:-}" = node ]; then
  # на удалённом сервере: sudo bash install-nut.sh node IP_ГЛАВНОГО
  MAIN="${2:?Укажите IP главного сервера}"
  for cmd in apt-get ip systemctl upsc; do command -v "$cmd" >/dev/null || { echo "Не найдена команда: $cmd"; exit 1; }; done
  [ -d /etc/nut ] || { echo "Сначала установите и настройте NUT: /etc/nut отсутствует"; exit 1; }
  MYIP="$(ip -4 route get "$MAIN" | sed -n 's/.* src \([0-9.]*\).*/\1/p')"
  [ -n "$MYIP" ] || { echo "Не удалось определить свой IP"; exit 1; }
  NODE_BK="/root/nut-node-backup-$(date +%Y%m%d-%H%M%S)-$$"
  mkdir -p "$NODE_BK"
  cp -a /etc/nut "$NODE_BK/"
  printf 'version=%s\ncreated=%s\nmain=%s\nnode_ip=%s\n' \
    "$VERSION" "$(date --iso-8601=seconds)" "$MAIN" "$MYIP" > "$NODE_BK/manifest.txt"
  NODE_UFW_ADDED=0
  node_rollback() {
    rc=$?
    echo "Обновление узла прервано (код $rc), восстанавливаю конфигурацию из $NODE_BK" >&2
    cp -a "$NODE_BK/nut/." /etc/nut/
    if [ "$NODE_UFW_ADDED" = 1 ]; then
      ufw --force delete allow from "$MAIN" to any port 3493 proto tcp || true
    fi
    systemctl restart nut-server 2>/dev/null || true
    exit "$rc"
  }
  trap node_rollback ERR
  apt-get update
  apt-get install -y nut
  sed -i '/^\s*MODE=/d' /etc/nut/nut.conf; setkv /etc/nut/nut.conf "MODE=netserver"
  setkv /etc/nut/upsd.conf "LISTEN 127.0.0.1 3493"
  setkv /etc/nut/upsd.conf "LISTEN $MYIP 3493"
  if ! grep -qE '^\s*\[monuser\]' /etc/nut/upsd.users; then
    read -rsp "Пароль для monuser (без пробелов и кавычек): " PW; echo
    [[ "$PW" =~ ^[A-Za-z0-9._-]{8,}$ ]] || { echo "Нужно 8+ символов: A-Z a-z 0-9 . _ -"; exit 1; }
    printf '\n[monuser]\n    password = %s\n    upsmon secondary\n' "$PW" >> /etc/nut/upsd.users
  fi
  if command -v ufw >/dev/null && ufw status | grep -q "Status: active"; then
    if ! ufw status | grep -F "$MAIN" | grep -qF "3493"; then
      ufw allow from "$MAIN" to any port 3493 proto tcp
      NODE_UFW_ADDED=1
    fi
  else
    echo "ufw не активен: ограничьте порт 3493 своим файрволом"
  fi
  systemctl restart nut-server
  systemctl is-active --quiet nut-server
  trap - ERR
  echo "Узел обновлён безопасно. Резервная копия: $NODE_BK"
  echo "ИБП этого сервера:"; upsc -l || echo "Сначала настройте /etc/nut/ups.conf"
  echo "На главном: sudo bash install-nut.sh add ИМЯ@$MYIP \"Название\""
  exit 0
fi

if [ "${1:-}" = add ]; then
  # на главном сервере: sudo bash install-nut.sh add ups1@192.168.16.20 "Название"
  UPS="${2:?Укажите имя@IP}"; DESC="${3:-$UPS}"
  [[ "$UPS" =~ ^[A-Za-z0-9._-]+@[A-Za-z0-9.-]+$ ]] || { echo "Формат: имя@IP"; exit 1; }
  upsc "$UPS" ups.status >/dev/null || { echo "Нет связи с $UPS"; exit 1; }
  grep -qF "MONITOR $UPS " /etc/nut/hosts.conf || setkv /etc/nut/hosts.conf "MONITOR $UPS \"${DESC//\"/}\""
  if ! grep -qF "MONITOR $UPS " /etc/nut/upsmon.conf; then
    read -rsp "Пароль monuser на удалённом сервере: " PW; echo
    setkv /etc/nut/upsmon.conf "MONITOR $UPS 0 monuser $PW secondary"
  fi
  systemctl restart nut-monitor
  echo "Добавлен $UPS"
  exit 0
fi
[ -z "${1:-}" ] || { usage; exit 1; }

for cmd in apt-get systemctl ss runuser; do
  command -v "$cmd" >/dev/null || { echo "Не найдена команда: $cmd"; exit 1; }
done

PORT="${PORT:-8080}"
[[ "$PORT" =~ ^[0-9]+$ ]] && (( PORT >= 1 && PORT <= 65535 )) || {
  echo "PORT должен быть числом от 1 до 65535"; exit 1;
}

N=/etc/nginx/sites-available/nut
panel_on_port=0
if [ -f "$N" ] && grep -qE "^[[:space:]]*listen[[:space:]]+$PORT([[:space:]]|;)" "$N"; then
  panel_on_port=1
fi

busy="$(ss -ltnpH "sport = :$PORT")"
if [ -n "$busy" ]; then
  if ! grep -q nginx <<<"$busy"; then
    echo "Порт $PORT занят не nginx, ничего не меняю:"; echo "$busy"; exit 1
  fi
  if [ "$panel_on_port" -ne 1 ]; then
    echo "Порт $PORT уже занят nginx другим сайтом. Выберите другой PORT:"; echo "$busy"; exit 1
  fi
  echo "Обнаружена существующая установка панели: выполняется обновление"
fi
if [ -f "$N" ] && [ "$panel_on_port" -ne 1 ]; then
  echo "Конфиг $N уже существует, но не слушает порт $PORT."
  echo "Ничего не меняю. Укажите текущий PORT панели или измените конфигурацию вручную."
  exit 1
fi

BK="/root/nut-backup-$(date +%Y%m%d-%H%M%S)-$$"
create_backup "$BK"
trap 'rc=$?; echo "Установка прервана (код $rc). Резервная копия: $BK" >&2; exit "$rc"' ERR

apt-get update
apt-get install -y nut nut-cgi nginx fcgiwrap curl python3

cat > /etc/nut/upsstats.html <<'HTML_MAIN'
<!-- upsstats: шаблон "энергоячейка". Внимание: в CSS/JS нельзя использовать символ "собака" -->
@TEMPC@
@UPSSTATSPATH upsstats.cgi@
@UPSIMAGEPATH upsimage.cgi@
<!DOCTYPE html>
<html lang="ru">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Мониторинг ИБП</title><link rel="icon" href="data:image/svg+xml,<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 32 32'><rect width='32' height='32' rx='8' fill='%230e2233'/><path d='M18 3 7 18h8l-2 11 12-16h-8z' fill='%233df5b0'/></svg>">
<style>
:root{--bg:var(--t-bg);--panel:var(--t-panel);--line:var(--t-line);--text:var(--t-text);--muted:var(--t-muted);--c:var(--t-ok)}
*{box-sizing:border-box;margin:0;padding:0}
[hidden]{display:none!important}
body{font:16px/1.5 "Segoe UI",system-ui,Roboto,sans-serif;color:var(--text);min-height:100vh;padding:clamp(16px,4vw,48px);
 background:radial-gradient(circle at 50% -10%,var(--t-glow),transparent 60%),var(--bg)}
main{max-width:980px;margin:auto}
header{display:flex;flex-wrap:wrap;gap:8px;justify-content:space-between;align-items:end;margin-bottom:28px}
h1{font-size:clamp(24px,4vw,36px);font-weight:300;letter-spacing:-.02em}
.date{color:var(--muted);font-variant-numeric:tabular-nums}
.ups{--c:var(--t-ok);background:linear-gradient(160deg,var(--t-panel2),var(--panel) 55%);border:1px solid var(--line);border-top:3px solid var(--c);
 border-radius:24px;padding:clamp(18px,3vw,32px);margin-bottom:24px;box-shadow:0 24px 60px #0007}
.top{display:flex;flex-wrap:wrap;gap:12px;justify-content:space-between;align-items:center}
.name a{color:var(--text);font-size:22px;font-weight:600;text-decoration:none}
.name a:hover,.name a:focus-visible,footer a:hover{color:var(--c);text-decoration:underline}
.model{color:var(--muted);font-size:14px}
.badge{display:flex;align-items:center;gap:10px;color:var(--c);border:1px solid var(--c);border-radius:99px;padding:6px 16px;font-weight:600}
.dot{width:9px;height:9px;border-radius:50%;background:var(--c);box-shadow:0 0 12px 3px var(--c)}
.body{display:flex;flex-wrap:wrap;gap:32px;align-items:center;margin-top:28px}
.ring{--p:0;width:220px;height:220px;margin:auto;border-radius:50%;display:grid;place-items:center;
 background:radial-gradient(closest-side,var(--panel) 80%,transparent 81% 99%,var(--panel)),conic-gradient(var(--c) calc(var(--p)*1%),var(--t-track) 0);
 filter:drop-shadow(0 0 18px #0008)}
.ring div{text-align:center;color:var(--muted);font-size:14px}
.ring b{display:block;color:var(--text);font-size:56px;font-weight:200;line-height:1.1;font-variant-numeric:tabular-nums}
.stats{flex:1;min-width:250px;display:grid;grid-template-columns:repeat(auto-fit,minmax(160px,1fr));column-gap:28px}
.s{padding:14px 0;border-bottom:1px solid var(--line)}
.s span{display:block;color:var(--muted);font-size:14px}
.s b{font-size:28px;font-weight:400;font-variant-numeric:tabular-nums}
.s small{font-size:15px;color:var(--muted);margin-left:4px}
.bar{height:5px;background:var(--t-track);border-radius:9px;overflow:hidden;margin-top:6px}
.bar i{display:block;height:100%;width:0;background:var(--c)}
footer{text-align:center;color:var(--muted);font-size:13px}
footer a{color:var(--muted)}
.charts{display:grid;grid-template-columns:repeat(auto-fit,minmax(260px,1fr));gap:16px;margin-top:24px}
.chart{color:var(--muted);font-size:13px}
.chart svg{display:block;width:100%;height:80px;margin-top:4px;background:var(--t-chart);border-radius:8px}
.chart path{fill:none;stroke:var(--c);stroke-width:2;stroke-linecap:round;vector-effect:non-scaling-stroke}
.history{margin-top:24px}
.history-head{display:flex;flex-wrap:wrap;gap:12px;justify-content:space-between;align-items:center;margin-bottom:12px;color:var(--muted);font-size:14px}
.range-switch{display:flex;flex-wrap:wrap;gap:6px}
.range-switch button{border:1px solid var(--line);border-radius:99px;padding:5px 12px;background:var(--t-chart);color:var(--muted);font:inherit;cursor:pointer}
.range-switch button:hover,.range-switch button:focus-visible{border-color:var(--c);color:var(--text);outline:none}
.range-switch button[aria-pressed="true"]{border-color:var(--c);color:var(--c)}
.chart-status{margin:10px 0;color:var(--muted);font-size:13px}
.section-title{display:flex;flex-wrap:wrap;gap:8px;justify-content:space-between;align-items:center;margin:0 0 14px;color:var(--muted);font-size:13px}
.section-title h2{margin:0;color:var(--text);font-size:20px;font-weight:500}
.fleet-summary{display:grid;grid-template-columns:repeat(4,minmax(0,1fr));padding:0;overflow:hidden}
.summary-item{padding:18px 20px;border-right:1px solid var(--line)}
.summary-item:last-child{border-right:0}
.summary-item span{display:block;color:var(--muted);font-size:13px}
.summary-item b{display:block;margin-top:4px;font-size:28px;font-weight:400;font-variant-numeric:tabular-nums}
.node-row{display:grid;grid-template-columns:minmax(0,1fr) auto auto auto;gap:16px;align-items:center;padding:12px 0;border-bottom:1px solid var(--line)}
.node-row:last-child{border-bottom:0}
.node-host{font-weight:600;overflow-wrap:anywhere}
.node-meta{color:var(--muted);font-size:13px;white-space:nowrap}
.node-state{font-weight:600;white-space:nowrap}
.node-state.online{color:var(--t-ok)}.node-state.degraded,.node-state.stale{color:var(--t-warn)}.node-state.offline{color:var(--t-bad)}
.compact{padding:16px 20px;margin-bottom:12px}
.compact-main{display:flex;flex-wrap:wrap;gap:12px;justify-content:space-between;align-items:center}
.compact-metrics{display:flex;gap:36px;margin-top:12px}
.compact-metrics>div{min-width:100px}
.compact-metrics span{display:block;color:var(--muted);font-size:12px}
.compact-metrics b{font-size:24px;font-weight:400;font-variant-numeric:tabular-nums}
.compact-metrics small{margin-left:4px;color:var(--muted)}
.compact-bar{margin-top:10px}
.ups.is-stale .compact-metrics{opacity:.62}
.panel{background:linear-gradient(160deg,var(--t-panel2),var(--panel) 55%);border:1px solid var(--line);border-radius:24px;padding:clamp(18px,3vw,32px);margin-bottom:24px}
.journal-tabs{margin-bottom:16px}
.telegram-log h2{font-size:20px;font-weight:500}
.telegram-log label{display:flex;align-items:center;gap:8px}
.telegram-log select{border:1px solid var(--line);border-radius:9px;padding:7px 10px;background:var(--t-chart);color:var(--text);font:inherit}
.delivery-list{overflow-x:auto}
.delivery-table{width:100%;border-collapse:collapse;text-align:left;font-size:13px}
.delivery-table th,.delivery-table td{padding:10px 8px;border-bottom:1px solid var(--line);vertical-align:top}
.delivery-table th{color:var(--muted);font-weight:500}
.delivery-table td:last-child{max-width:260px;overflow-wrap:anywhere}
.delivery-status{font-weight:600}
.delivery-status.sent{color:var(--t-ok)}.delivery-status.failed{color:var(--t-bad)}.delivery-status.pending,.delivery-status.sending{color:var(--t-warn)}.delivery-status.skipped{color:var(--t-muted)}
#live-status{display:block;margin-top:6px}
.maintenance-note{color:var(--muted);font-size:13px;max-width:760px}
.maintenance-actions{display:flex;flex-wrap:wrap;gap:10px;margin-top:16px}
.maintenance-button{border:1px solid var(--line);border-radius:10px;padding:10px 16px;background:var(--t-chart);color:var(--text);font:inherit;cursor:pointer}
.maintenance-button:hover,.maintenance-button:focus-visible{border-color:var(--c);outline:none}
.maintenance-button:disabled{opacity:.55;cursor:wait}
.maintenance-button.restore{border-color:var(--t-warnline)}
.maintenance-status{min-height:20px;margin-top:12px;color:var(--muted);font-size:13px;overflow-wrap:anywhere}
.maintenance-status.error{color:var(--t-bad)}.maintenance-status.success{color:var(--t-ok)}

.freshness{margin-top:18px;padding:12px 14px;border:1px solid var(--line);border-radius:12px;color:var(--muted);background:var(--t-chart)}
.ups.is-stale .stats,.ups.is-stale .ring{opacity:.62}
</style>
<style media="(max-width:600px)">
 body{padding:12px}
 main{width:100%}
 header{align-items:flex-start;margin-bottom:18px}
 .fleet-summary{grid-template-columns:repeat(2,minmax(0,1fr))}
 .summary-item{padding:14px}
 .summary-item:nth-child(2){border-right:0}
 .summary-item:nth-child(-n+2){border-bottom:1px solid var(--line)}
 .summary-item b{font-size:24px}
 .node-row{grid-template-columns:minmax(0,1fr) auto;gap:6px 12px}
 .compact-metrics{gap:20px}
 .compact-metrics>div{min-width:0;flex:1}
 .ups,.panel{padding:16px;border-radius:18px}
 .top{align-items:flex-start}
 .name a{font-size:18px}
 .badge{max-width:100%;padding:6px 10px;font-size:12px;gap:7px}
 .body{gap:20px;margin-top:20px}
 .ring{width:180px;height:180px}
 .ring b{font-size:46px}
 .stats{flex:1 0 100%;width:100%;min-width:0;grid-template-columns:repeat(2,minmax(0,1fr));column-gap:14px}
 .s{padding:11px 0;min-width:0}
 .s b{font-size:22px;overflow-wrap:anywhere}
 .s small{font-size:13px}
 .history-head{align-items:flex-start}
 .range-switch{display:grid;grid-template-columns:repeat(2,minmax(0,1fr));width:100%}
 .range-switch button{min-height:38px;padding:7px 10px}
 .charts{grid-template-columns:1fr}
 .telegram-log .history-head{display:block}
 .telegram-log label{margin-top:12px;justify-content:space-between}
 .delivery-list{overflow:visible}
 .delivery-table,.delivery-table tbody,.delivery-table tr,.delivery-table td{display:block;width:100%}
 .delivery-table{min-width:0}
 .delivery-table thead{display:none}
 .delivery-table tr{padding:10px 0;border-bottom:1px solid var(--line)}
 .delivery-table td{padding:4px 0;border:0;max-width:none}
 .delivery-table td[data-label]::before{content:attr(data-label);display:block;color:var(--muted);font-size:11px;margin-bottom:2px}
 .freshness{font-size:14px}
</style>
<style>
:root{--t-ok:#5fd06a;--t-bad:#ec6a6a;--t-line:#243442;--t-text:#f5f5f5;--t-warn:#f0b64e;--t-chart:#1d2a39;--t-bg:#0e1621;--t-muted:#8a9bab;--t-panel:#17212b;--t-track:#242f3d;--t-panel2:#17212b;--t-glow:#0e1621;--t-warnline:#7a6230;--t-bar:#0e1621;--t-link:#6ab2f2;--t-button:#2b5278;color-scheme:dark}
html[data-theme="light"]{--t-ok:#2e8b3e;--t-bad:#cc3d3d;--t-line:#dfe5ea;--t-text:#111b21;--t-warn:#a86400;--t-chart:#f3f6f9;--t-bg:#eef1f4;--t-muted:#6d7f8f;--t-panel:#ffffff;--t-track:#e4e9ee;--t-panel2:#ffffff;--t-glow:#eef1f4;--t-warnline:#e6c27a;--t-bar:#eef1f4;--t-link:#1c75c9;--t-button:#2481cc;color-scheme:light}
html body{background:var(--t-bg);font-family:-apple-system,Roboto,"Segoe UI",sans-serif}
html .panel,html .ups,html .fleet-summary,html form{border:0;border-radius:12px;box-shadow:none;background:var(--t-panel)}
html .ups{border-left:4px solid var(--c)}
html button{border-radius:10px;border-color:var(--t-button);background:var(--t-button);color:#fff}
html .bar-ux button{background:transparent;border-color:transparent;color:var(--t-muted)}
html .bar-ux button[aria-pressed="true"]{background:var(--t-button);color:#fff}
html a{color:var(--t-link)}
html #theme-toggle{display:inline-grid;place-items:center;width:40px;height:40px;padding:0;border-radius:50%;cursor:pointer;border:1px solid var(--t-line);background:var(--t-panel);color:var(--t-text)}
</style>
<script>
(function(){
  var root=document.documentElement,theme='dark';
  try{theme=localStorage.getItem('nut-theme')||theme}catch(e){}
  root.dataset.theme=theme==='light'?'light':'dark';
  document.addEventListener('DOMContentLoaded',function(){
    var header=document.querySelector('header');
    if(!header)return;
    var button=document.createElement('button');
    button.type='button';button.id='theme-toggle';
    var svg='<svg width="20" height="20" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" aria-hidden="true">';
    var sun=svg+'<circle cx="12" cy="12" r="4"/><path d="M12 2v2M12 20v2M4 12H2M22 12h-2M5 5l1.5 1.5M17.5 17.5 19 19M19 5l-1.5 1.5M6.5 17.5 5 19"/></svg>';
    var moon=svg+'<path d="M21 13A9 9 0 1 1 11 3a7 7 0 0 0 10 10z"/></svg>';
    function draw(){
      var light=root.dataset.theme==='light';
      button.innerHTML=light?moon:sun;
      button.title=light?'Тёмная тема':'Светлая тема';
      button.setAttribute('aria-label',button.title);
    }
    button.addEventListener('click',function(){
      root.dataset.theme=root.dataset.theme==='light'?'dark':'light';
      try{localStorage.setItem('nut-theme',root.dataset.theme)}catch(e){}
      draw();
    });
    draw();
    header.appendChild(button);
  });
})();
</script>
</head>
<body>
<main>
<header>
  <h1>Мониторинг ИБП</h1>
  <div class="date">@DATE %d.%m.%Y %H:%M:%S@</div>
  <a href="/nut-logout" style="color:var(--t-text);border:1px solid var(--t-line);border-radius:99px;padding:6px 18px;text-decoration:none">Выйти</a>
</header>

<section class="panel fleet-summary" aria-label="Сводка">
  <div class="summary-item"><span>Онлайн</span><b id="summary-online">—</b></div>
  <div class="summary-item"><span>От батареи</span><b id="summary-battery">—</b></div>
  <div class="summary-item"><span>Требуют внимания</span><b id="summary-attention">—</b></div>
  <div class="summary-item"><span>Узлы онлайн</span><b id="summary-nodes">—</b></div>
</section>
<section class="panel nodes-panel">
  <div class="section-title"><h2>Узлы</h2><span>Состояние и время ответа</span></div>
  <div id="node-list" class="node-list"><div class="chart-status" role="status">Загрузка…</div></div>
</section>
<div class="section-title"><h2>ИБП</h2><span>Нажмите на устройство для подробностей</span></div>
@FOREACHUPS@
<section class="ups compact" data-ups="@HOST@">
  <div class="compact-main">
    <div>
      <div class="name">@HOSTLINK@</div>
      <div class="model">@VAR ups.model@</div>
    </div>
    <div class="badge" data-status="@VAR ups.status@" data-driver-state="@VAR driver.state@"><i class="dot"></i><span>@STATUS@</span></div>
  </div>
  <div class="compact-metrics">
    <div><span>Заряд</span><b class="charge">@IFSUPP battery.charge@@VAR battery.charge@@ELSE@—@ENDIF@</b><small>%</small></div>
    <div><span>Нагрузка</span><b class="load">@IFSUPP ups.load@@VAR ups.load@@ELSE@—@ENDIF@</b><small>%</small></div>
  </div>
  <div class="bar compact-bar"><i></i></div>
  <div class="freshness" role="status" aria-live="polite" hidden></div>
</section>
@ENDFOR@
<footer>Network UPS Tools @VERSION@<br>Автообновление через <span id="t">10</span> с. <a href="upsstats.cgi" id="refresh-now">Обновить сейчас</a> <span id="live-status" aria-live="polite"></span></footer>
</main>
<script>
function nutClassify(rawStatus,driverState,charge){
  var raw=String(rawStatus||'').trim(),upper=raw.toUpperCase();
  var driver=String(driverState||'').trim().toLowerCase();
  var flags=upper?upper.split(/\s+/):[],has=function(f){return flags.indexOf(f)>-1};
  var value=Number(charge),hasCharge=isFinite(value);
  function result(kind,label,color,note){return {kind:kind,label:label,color:color,note:note||'',stale:!!note}}
  if(driver.indexOf('reconnect')!==-1||has('DATASTALE')||has('STALE'))
    return result('stale','УСТАРЕВШИЕ ДАННЫЕ','var(--t-warn)','NUT сообщает, что данные устарели. Последние значения показаны только для справки.');
  if(driver==='stopped'||has('NOCOMM')||has('COMMBAD')||!flags.length||/NOT SUPPORTED|NOT AVAILABLE|DRIVER NOT CONNECTED|ERROR|UNKNOWN/.test(upper))
    return result('nocomm','НЕТ СВЯЗИ','var(--t-muted)','Нет связи с драйвером ИБП. Проверьте службу NUT и подключение устройства.');
  if(has('OFF'))return result('off','ВЫКЛЮЧЕН','var(--t-bad)');
  if(has('RB'))return result('replace','ЗАМЕНИТЕ БАТАРЕЮ','var(--t-bad)');
  if(has('FSD')||has('LB')||(hasCharge&&value<20))return result('low','НИЗКИЙ ЗАРЯД','var(--t-bad)');
  if(has('OVER'))return result('overload','ПЕРЕГРУЗКА','var(--t-bad)');
  if(has('OB')||has('DISCHRG'))return result('onbattery','ОТ БАТАРЕИ','var(--t-warn)');
  if(has('OL'))return result('online','ONLINE','var(--t-ok)');
  return result('unknown','НЕТ ДАННЫХ','var(--t-muted)','NUT вернул неизвестное состояние: '+raw);
}
function renderUps(u,state){
  var badge=u.querySelector('.badge');
  u.style.setProperty('--c',state.color);
  u.classList.toggle('is-stale',state.stale);
  badge.dataset.kind=state.kind;
  badge.querySelector('span').textContent=state.label;
  badge.title='ups.status: '+(badge.dataset.status||'—')+'\ndriver.state: '+(badge.dataset.driverState||'—');
  var note=u.querySelector('.freshness');
  if(note){note.hidden=!state.note;note.textContent=state.note}
}
document.querySelectorAll('.ups[data-ups]').forEach(function(u){
  var badge=u.querySelector('.badge');
  var charge=parseFloat(u.querySelector('.charge').textContent);
  var load=parseFloat(u.querySelector('.load').textContent);
  var state=nutClassify(badge.dataset.status,badge.dataset.driverState,charge);
  renderUps(u,state);
  u.querySelectorAll('.s').forEach(function(s){
    var v=s.querySelector('b').textContent.trim();
    if(v==='—'||v==='00:00:00'||v==='Not supported')s.style.display='none';
  });
  var m=u.querySelector('.model');
  if(m&&m.textContent.trim()==='Not supported')m.style.display='none';
  var ring=u.querySelector('.ring');if(ring)ring.style.setProperty('--p',charge||0);
  var bar=u.querySelector('.bar i');if(bar)bar.style.width=Math.min(load||0,100)+'%';
  if(state.kind==='onbattery'&&!window.matchMedia('(prefers-reduced-motion: reduce)').matches)
    u.querySelector('.dot').animate([{opacity:1},{opacity:.2},{opacity:1}],{duration:1200,iterations:Infinity});
});
function chart(box,title,unit,samples,i,start,end,bucket){
  var pts=samples.filter(function(r){return typeof r[i]==='number'&&isFinite(r[i])});
  if(!pts.length)return false;
  var vals=pts.map(function(r){return r[i]});
  var lo=Math.min.apply(null,vals),hi=Math.max.apply(null,vals),pad=(hi-lo)*0.1||1;
  var span=Math.max(1,end-start),prev=null,d='';
  pts.forEach(function(r){
    var x=Math.max(0,Math.min(300,(r[0]-start)/span*300));
    var y=80-(r[i]-lo+pad)/(hi-lo+2*pad)*80;
    d+=(prev===null||r[0]-prev>bucket*2.5?'M':'L')+x.toFixed(1)+' '+y.toFixed(1)+'h0.1';
    prev=r[0];
  });
  var el=document.createElement('div'),label=document.createElement('div');
  el.className='chart';
  label.textContent=title+': от '+Number(lo.toFixed(2))+' до '+Number(hi.toFixed(2))+' '+unit;
  var svg=document.createElementNS('http://www.w3.org/2000/svg','svg');
  svg.setAttribute('viewBox','0 0 300 80');svg.setAttribute('preserveAspectRatio','none');
  var path=document.createElementNS('http://www.w3.org/2000/svg','path');
  path.setAttribute('d',d);svg.appendChild(path);
  el.appendChild(label);el.appendChild(svg);box.appendChild(el);
  return true;
}
function setupHistory(u){
  var ups=u.dataset.ups;
  if(!ups)return;
  var ranges={'2h':'2 часа','24h':'Сутки','7d':'Неделя','30d':'Месяц'};
  var wrap=document.createElement('div');wrap.className='history';
  wrap.innerHTML='<div class="history-head"><span>Серверная история</span><div class="range-switch" role="group" aria-label="Период графиков">'+
    Object.keys(ranges).map(function(r){return '<button type="button" data-range="'+r+'" aria-pressed="false">'+ranges[r]+'</button>'}).join('')+
    '</div></div><div class="chart-status" role="status">Загрузка…</div><div class="charts"></div>';
  u.appendChild(wrap);
  var box=wrap.querySelector('.charts'),status=wrap.querySelector('.chart-status'),serial=0,selected='2h';
  var buttons=Array.prototype.slice.call(wrap.querySelectorAll('[data-range]'));
  function load(range){
    if(!range)range=selected;
    if(!ranges[range])range='2h';
    selected=range;
    try{sessionStorage.setItem('nut-chart-range:'+ups,range)}catch(e){}
    buttons.forEach(function(b){b.setAttribute('aria-pressed',String(b.dataset.range===range))});
    var ticket=++serial;box.textContent='';status.hidden=false;status.textContent='Загрузка…';
    fetch('/nut-history?ups='+encodeURIComponent(ups)+'&range='+encodeURIComponent(range)).then(function(r){
      if(!r.ok)throw new Error('HTTP '+r.status);
      return r.json();
    }).then(function(payload){
      if(ticket!==serial)return;
      var samples=payload.samples||[],start=Number(payload.start),end=Number(payload.end),bucket=Number(payload.bucket);
      if(!samples.length){status.textContent='Нет серверных данных за выбранный период';return}
      var drawn=0;
      [['Нагрузка','%'],['Заряд','%'],['Вход','В'],['Выход','В'],['Температура','°C']].forEach(function(m,k){
        if(chart(box,m[0],m[1],samples,k+1,start,end,bucket))drawn++;
      });
      if(!drawn){status.textContent='В выбранном периоде нет числовых метрик';return}
      status.hidden=true;
    }).catch(function(){
      if(ticket===serial)status.textContent='Не удалось загрузить серверную историю';
    });
  }
  buttons.forEach(function(b){b.addEventListener('click',function(){load(b.dataset.range)})});
  var initial='2h';
  try{initial=sessionStorage.getItem('nut-chart-range:'+ups)||initial}catch(e){}
  load(initial);
  u.historyReload=function(){load(selected)};
}
document.querySelectorAll('.ups[data-ups]:not(.compact)').forEach(setupHistory);
function metricText(value,digits){
  if(value===null||value===undefined||!isFinite(Number(value)))return '—';
  return String(Number(Number(value).toFixed(digits)));
}
function setStat(u,label,value,digits){
  u.querySelectorAll('.s').forEach(function(s){
    if(s.querySelector('span').textContent!==label)return;
    var text=metricText(value,digits);s.querySelector('b').textContent=text;
    s.style.display=text==='—'?'none':'';
  });
}
function runtimeText(value){
  var seconds=Number(value);
  if(!isFinite(seconds)||seconds<0)return '—';
  seconds=Math.floor(seconds);
  var h=String(Math.floor(seconds/3600)).padStart(2,'0');
  var m=String(Math.floor(seconds%3600/60)).padStart(2,'0');
  var s=String(seconds%60).padStart(2,'0');
  return h+':'+m+':'+s;
}
function updateFleetSummary(nodes,serverTime,staleAfter){
  var online=0,battery=0,attention=0;
  document.querySelectorAll('.ups[data-ups]').forEach(function(u){
    var kind=u.querySelector('.badge').dataset.kind;
    if(kind==='online')online++;
    else if(kind==='onbattery')battery++;
    else attention++;
  });
  var set=function(id,value){var el=document.getElementById(id);if(el)el.textContent=value};
  set('summary-online',online);set('summary-battery',battery);set('summary-attention',attention);
  if(nodes===null){set('summary-nodes','—');return}
  var reference=Number(serverTime)||0,limit=Number(staleAfter)||90,healthy=0;
  nodes.forEach(function(node){if(node.status==='online'&&reference-node.ts<=limit)healthy++});
  set('summary-nodes',healthy+' / '+nodes.length);
}
function renderNodes(nodes,serverTime,staleAfter){
  var list=document.getElementById('node-list');
  if(list){
    list.textContent='';
    if(!nodes.length){var empty=document.createElement('div');empty.className='chart-status';empty.textContent='Узлы ещё не передали данные';list.appendChild(empty)}
    var labels={online:'ОНЛАЙН',degraded:'ЧАСТИЧНО',offline:'НЕТ СВЯЗИ',stale:'УСТАРЕЛО'};
    var reference=Number(serverTime)||0,limit=Number(staleAfter)||90;
    nodes.forEach(function(node){
      var status=reference-node.ts>limit?'stale':node.status;
      var row=document.createElement('div');row.className='node-row';
      if(node.error)row.title=node.error;
      var host=document.createElement('div');host.className='node-host';host.textContent=node.host;
      var state=document.createElement('div');state.className='node-state '+status;state.textContent=labels[status]||status;
      var count=document.createElement('div');count.className='node-meta';count.textContent='ИБП: '+node.ups_ok+' / '+node.ups_total;
      var latency=document.createElement('div');latency.className='node-meta';
      latency.textContent=node.latency_ms===null?'Задержка: —':'Задержка: '+Number(node.latency_ms).toFixed(1)+' мс';
      row.appendChild(host);row.appendChild(state);row.appendChild(count);row.appendChild(latency);list.appendChild(row);
    });
  }
  updateFleetSummary(nodes,serverTime,staleAfter);
}
function applySample(sample,serverTime,staleAfter){
  var target=null;
  document.querySelectorAll('.ups[data-ups]').forEach(function(u){if(u.dataset.ups===sample.ups)target=u});
  if(!target)return;
  var charge=parseFloat(sample.charge),load=parseFloat(sample.load);
  target.querySelector('.charge').textContent=metricText(sample.charge,1);
  target.querySelector('.load').textContent=metricText(sample.load,1);
  var ring=target.querySelector('.ring');if(ring)ring.style.setProperty('--p',isFinite(charge)?charge:0);
  var bar=target.querySelector('.bar i');if(bar)bar.style.width=Math.min(isFinite(load)?load:0,100)+'%';
  setStat(target,'Нагрузка',sample.load,1);
  setStat(target,'Входное напряжение',sample.input_voltage,1);
  setStat(target,'Выходное напряжение',sample.output_voltage,1);
  setStat(target,'Температура',sample.temperature,1);
  target.querySelectorAll('.s').forEach(function(s){
    if(s.querySelector('span').textContent!=='Время от батареи')return;
    var text=runtimeText(sample.runtime);s.querySelector('b').textContent=text;
    s.style.display=text==='—'?'none':'';
  });
  var badge=target.querySelector('.badge');
  badge.dataset.status=sample.status||'';badge.dataset.driverState=sample.driver_state||'';
  var reference=Number(serverTime)||Date.now()/1000;
  var age=Math.max(0,reference-Number(sample.ts)),limit=Number(staleAfter)||90;
  var state=nutClassify(badge.dataset.status,badge.dataset.driverState,charge);
  if(age>limit){
    state=nutClassify('OL DATASTALE','reconnect.wait',charge);
    state.note='Нет свежих серверных данных более '+limit+' секунд. Показаны последние сохранённые значения.';
  }
  renderUps(target,state);
}
var currentSerial=0,currentFailures=0,lastCurrentSuccess=0;
function markCurrentUnavailable(){
  currentFailures++;
  var live=document.getElementById('live-status');
  var when=lastCurrentSuccess?new Date(lastCurrentSuccess).toLocaleTimeString('ru-RU'):'время последнего успешного обновления неизвестно';
  if(live)live.textContent=currentFailures<2?'Ошибка автообновления; будет выполнен повтор':'Нет связи с API; данные на '+when+' могут быть устаревшими';
  if(currentFailures<2)return;
  document.querySelectorAll('.ups[data-ups]').forEach(function(u){
    var state=nutClassify('OL DATASTALE','reconnect.wait',parseFloat(u.querySelector('.charge').textContent));
    state.note='Не удалось обновить данные через API. Последнее успешное обновление: '+when+'. Показания могут быть устаревшими.';
    renderUps(u,state);
  });
  document.querySelectorAll('.node-state').forEach(function(el){el.className='node-state stale';el.textContent='НЕТ ОБНОВЛЕНИЯ'});
  updateFleetSummary(null);
}
function refreshCurrent(){
  var ticket=++currentSerial;
  return fetch('/nut-history?current=1').then(function(r){
    if(!r.ok)throw new Error('HTTP '+r.status);return r.json();
  }).then(function(payload){
    if(ticket!==currentSerial)return;
    currentFailures=0;lastCurrentSuccess=Date.now();
    (payload.samples||[]).forEach(function(sample){applySample(sample,payload.server_time,payload.stale_after)});
    renderNodes(payload.nodes||[],payload.server_time,payload.stale_after);
    var date=document.querySelector('.date');if(date)date.textContent=new Date().toLocaleString('ru-RU');
    var live=document.getElementById('live-status');
    if(live)live.textContent='Обновлено '+new Date().toLocaleTimeString('ru-RU');
  }).catch(function(){if(ticket===currentSerial)markCurrentUnavailable()});
}
function setupJournal(){
  var main=document.querySelector('main');if(!main)return null;
  var currentUps=new URLSearchParams(location.search).get('host')||'';
  var suffix=currentUps?'&ups='+encodeURIComponent(currentUps):'';
  var section=document.createElement('section');section.className='panel telegram-log journal-panel';
  section.innerHTML='<div class="history-head"><h2>Журнал</h2><label id="delivery-filter-wrap" hidden>Статус <select id="delivery-filter"><option value="">Все</option><option value="sent">Доставлено</option><option value="failed">Ошибка</option><option value="pending">В очереди</option><option value="sending">Отправляется</option><option value="skipped">Пропущено</option></select></label></div>'+
    '<div class="range-switch journal-tabs" role="group" aria-label="Тип журнала"><button type="button" data-tab="events" aria-pressed="true">События</button><button type="button" data-tab="telegram" aria-pressed="false">Telegram</button></div>'+
    '<div id="events-view"><div class="chart-status" role="status">Загрузка…</div><div class="delivery-list"><table class="delivery-table events-table"><thead><tr><th>Время</th><th>Узел</th><th>ИБП</th><th>Событие</th></tr></thead><tbody class="events-body"></tbody></table></div></div>'+
    '<div id="telegram-view" hidden><div class="chart-status" role="status">Загрузка…</div><div class="delivery-list"><table class="delivery-table"><thead><tr><th>Время</th><th>ИБП</th><th>Событие</th><th>Сообщение</th><th>Статус</th><th>Дубли</th><th>Результат</th></tr></thead><tbody class="delivery-body"></tbody></table></div></div>';
  main.insertBefore(section,document.querySelector('footer'));
  var eventsBody=section.querySelector('.events-body'),deliveryBody=section.querySelector('.delivery-body');
  var eventsStatus=section.querySelector('#events-view .chart-status'),deliveryStatus=section.querySelector('#telegram-view .chart-status');
  var filter=section.querySelector('#delivery-filter'),filterWrap=section.querySelector('#delivery-filter-wrap'),latest=[];
  var eventsSerial=0,deliveriesSerial=0;
  var labels={sent:'Доставлено',failed:'Ошибка',pending:'В очереди',sending:'Отправляется',skipped:'Пропущено'};
  function cell(row,label,value,css){
    var td=row.insertCell();td.dataset.label=label;td.textContent=value;
    if(css)td.className=css;return td;
  }
  function empty(body,columns){
    var row=body.insertRow(),td=row.insertCell();td.colSpan=columns;td.textContent='Записей пока нет';
  }
  function drawDeliveries(){
    var list=latest.filter(function(item){return !filter.value||item.status===filter.value});
    deliveryBody.textContent='';
    if(!list.length){empty(deliveryBody,7);return}
    list.forEach(function(item){
      var row=deliveryBody.insertRow();row.className='delivery-'+item.status;
      cell(row,'Время',new Date(item.ts*1000).toLocaleString('ru-RU'));
      cell(row,'ИБП',item.ups||'Ручная проверка');cell(row,'Событие',item.event_type);
      cell(row,'Сообщение',item.title);cell(row,'Статус',labels[item.status]||item.status,'delivery-status '+item.status);
      cell(row,'Дубли',item.duplicates?'подавлено: '+item.duplicates:'—');
      cell(row,'Результат',item.error||(item.http_code?'HTTP '+item.http_code:'—'));
    });
  }
  function loadEvents(){
    var ticket=++eventsSerial;
    return fetch('/nut-history?journal=1&limit=100'+suffix,{cache:'no-store'}).then(function(r){
      if(!r.ok)throw new Error('HTTP '+r.status);return r.json();
    }).then(function(payload){
      if(ticket!==eventsSerial)return;
      var events=payload.events||[];eventsBody.textContent='';
      if(!events.length)empty(eventsBody,4);
      events.forEach(function(item){
        var row=eventsBody.insertRow();cell(row,'Время',new Date(item.ts*1000).toLocaleString('ru-RU'));
        cell(row,'Узел',item.node);cell(row,'ИБП',item.ups);cell(row,'Событие',item.type);
      });
      eventsStatus.hidden=true;
    }).catch(function(){if(ticket===eventsSerial){eventsStatus.hidden=false;eventsStatus.textContent='Не удалось загрузить журнал событий'}});
  }
  function loadDeliveries(){
    var ticket=++deliveriesSerial;
    return fetch('/nut-history?telegram=1&limit=50'+suffix,{cache:'no-store'}).then(function(r){
      if(!r.ok)throw new Error('HTTP '+r.status);return r.json();
    }).then(function(payload){if(ticket!==deliveriesSerial)return;latest=payload.notifications||[];deliveryStatus.hidden=true;drawDeliveries()})
      .catch(function(){if(ticket===deliveriesSerial){deliveryStatus.hidden=false;deliveryStatus.textContent='Не удалось загрузить журнал Telegram'}});
  }
  function load(){return Promise.all([loadEvents(),loadDeliveries()])}
  section.querySelectorAll('[data-tab]').forEach(function(button){
    button.addEventListener('click',function(){
      var telegram=button.dataset.tab==='telegram';
      section.querySelector('#events-view').hidden=telegram;section.querySelector('#telegram-view').hidden=!telegram;
      filterWrap.hidden=!telegram;
      section.querySelectorAll('[data-tab]').forEach(function(b){b.setAttribute('aria-pressed',String(b===button))});
    });
  });
  filter.addEventListener('change',drawDeliveries);load();
  return load;
}
function setupMaintenance(){
  if(!document.getElementById('node-list'))return;
  var section=document.createElement('section');section.className='panel maintenance-panel';section.id='maintenance';
  section.innerHTML='<div class="section-title"><h2>Резервное копирование</h2><span>Конфигурация и история</span></div>'+
    '<p class="maintenance-note">Архив содержит пароли и токены — храните его как секрет. Восстановление возможно только из подписанного архива этого сервера и перезапустит службы панели.</p>'+
    '<div class="maintenance-actions"><button type="button" class="maintenance-button" id="backup-now">Скачать резервную копию</button><button type="button" class="maintenance-button restore" id="restore-now">Восстановить из архива</button><input id="restore-file" type="file" accept=".nutbackup,application/octet-stream" hidden></div>'+
    '<div class="maintenance-status" id="maintenance-status" role="status" aria-live="polite"></div>';
  document.querySelector('main').insertBefore(section,document.querySelector('footer'));
  var backup=section.querySelector('#backup-now'),restore=section.querySelector('#restore-now'),file=section.querySelector('#restore-file'),status=section.querySelector('#maintenance-status');
  function busy(value){backup.disabled=value;restore.disabled=value}
  function show(text,kind){status.textContent=text;status.className='maintenance-status '+(kind||'')}
  function token(){return fetch('/nut-maintenance',{cache:'no-store'}).then(function(r){if(!r.ok)throw new Error('HTTP '+r.status);return r.json()}).then(function(p){return p.csrf})}
  function responseError(r){return r.json().then(function(p){throw new Error(p&&p.error?p.error:'HTTP '+r.status)},function(){throw new Error('HTTP '+r.status)})}
  function error(err){console.error(err);show((err&&err.message?err.message:'Операция не выполнена')+'. Проверьте журнал nut-login и состояние служб.','error');busy(false)}
  backup.addEventListener('click',function(){
    busy(true);show('Создаю согласованный архив…');
    token().then(function(csrf){return fetch('/nut-backup',{method:'POST',headers:{'X-NUT-CSRF':csrf}})}).then(function(r){
      if(!r.ok)return responseError(r);
      var disposition=r.headers.get('Content-Disposition')||'',match=disposition.match(/filename="([^"]+)"/);
      return r.blob().then(function(blob){return {blob:blob,name:match?match[1]:'nut-backup.nutbackup'}});
    }).then(function(result){
      var url=URL.createObjectURL(result.blob),link=document.createElement('a');link.href=url;link.download=result.name;document.body.appendChild(link);link.click();link.remove();
      setTimeout(function(){URL.revokeObjectURL(url)},1000);show('Архив создан и передан браузеру. Сохраните его в защищённом месте.','success');busy(false);
    }).catch(error);
  });
  restore.addEventListener('click',function(){file.click()});
  file.addEventListener('change',function(){
    var selected=file.files[0];if(!selected)return;
    if(!window.confirm('Восстановить конфигурацию и историю из «'+selected.name+'»? Текущее состояние будет сохранено в pre-restore-копии, а службы перезапущены.')){file.value='';return}
    busy(true);show('Загружаю и проверяю архив…');
    token().then(function(csrf){return fetch('/nut-restore',{method:'POST',headers:{'X-NUT-CSRF':csrf,'Content-Type':'application/octet-stream'},body:selected})}).then(function(r){
      if(!r.ok)return responseError(r);return r.json();
    }).then(function(){
      var attempts=0;show('Восстановление запущено. Панель временно может быть недоступна…');
      function poll(){
        attempts++;
        fetch('/nut-maintenance',{cache:'no-store'}).then(function(r){
          if(r.status===401){location.assign('/');return null}
          if(!r.ok)throw new Error('HTTP '+r.status);return r.json();
        }).then(function(payload){
          if(!payload)return;
          var state=payload.status||{};
          if(state.state==='error'){show('Ошибка восстановления: '+(state.message||'подробности в журнале'),'error');busy(false);return}
          if(state.state==='success'){show('Восстановление завершено. Открываю панель…','success');setTimeout(function(){location.assign('/')},1500);return}
          if(attempts>=100){show('Восстановление выполняется дольше обычного. Проверьте systemctl status nut-web-restore.','error');busy(false);return}
          setTimeout(poll,3000);
        }).catch(function(){
          if(attempts>=100){show('Нет ответа от панели. Проверьте systemctl status nut-web-restore.','error');busy(false);return}
          setTimeout(poll,3000);
        });
      }
      setTimeout(poll,2000);
    }).catch(error);
    file.value='';
  });
}
var journalReload=setupJournal();
setupMaintenance();
function setupUps(){
  var box=document.createElement('section');box.className='panel';
  var field=function(n,label,type){return '<label style="display:block;font-size:13px">'+label+'<input name="'+n+'" type="'+(type||'text')+'" autocomplete="'+(type?'new-password':'off')+'" style="display:block;width:100%;margin-top:4px;padding:10px;border-radius:8px;border:1px solid var(--t-line);background:var(--t-bg);color:var(--t-text)"></label>'};
  box.innerHTML='<details><summary style="cursor:pointer;font-size:20px">Добавить ИБП</summary>'+
    '<p class="maintenance-note">Только удалённые серверы NUT, подготовленные командой <code>install-nut.sh node</code>.</p>'+
    '<div style="display:grid;grid-template-columns:repeat(auto-fit,minmax(220px,1fr));gap:12px">'+
    field('host','Адрес сервера')+field('name','Имя ИБП')+field('title','Название в панели')+field('user','Пользователь NUT')+
    field('password','Пароль NUT','password')+field('admin_password','Ваш пароль от панели','password')+'</div>'+
    '<div class="maintenance-actions"><button type="button" class="maintenance-button" data-a="test">Проверить связь</button><button type="button" class="maintenance-button" data-a="add">Добавить</button></div>'+
    '<div class="maintenance-status" role="status"></div><div class="ups-list"></div></details>';
  document.querySelector('main').insertBefore(box,document.getElementById('maintenance'));
  var status=box.querySelector('.maintenance-status'),list=box.querySelector('.ups-list');
  var input=function(n){return box.querySelector('[name="'+n+'"]')};
  input('user').value='monuser';
  function send(data){
    return fetch('/nut-maintenance',{cache:'no-store'}).then(function(r){if(!r.ok)throw new Error('HTTP '+r.status);return r.json()}).then(function(p){
      return fetch('/nut-ups',{method:'POST',headers:{'X-NUT-CSRF':p.csrf,'Content-Type':'application/json'},body:JSON.stringify(data)});
    }).then(function(r){return r.json().then(function(p){if(!r.ok)throw new Error(p.error||'HTTP '+r.status);return p})});
  }
  function show(text,kind){status.textContent=text;status.className='maintenance-status '+kind}
  function run(data){
    show('Выполняю…','');
    send(data).then(function(p){
      show(p.message,'success');
      if(data.action!=='test')setTimeout(function(){location.reload()},1500);
    }).catch(function(e){show(e.message,'error')});
  }
  box.querySelectorAll('[data-a]').forEach(function(b){b.addEventListener('click',function(){
    var data={action:b.dataset.a};
    ['host','name','title','user','password','admin_password'].forEach(function(n){data[n]=input(n).value.trim()});
    run(data);
  })});
  box.querySelector('details').addEventListener('toggle',function(){
    if(!this.open)return;
    send({action:'list'}).then(function(p){
      list.textContent='';
      p.items.forEach(function(t){
        var row=document.createElement('p'),b=document.createElement('button');
        row.textContent=t+' ';b.type='button';b.className='maintenance-button';b.textContent='Удалить';
        b.addEventListener('click',function(){
          if(!input('admin_password').value){show('Введите пароль от панели','error');return}
          if(window.confirm('Удалить '+t+' из мониторинга?'))run({action:'remove',name:t.split('\x40')[0],host:t.split('\x40')[1],admin_password:input('admin_password').value});
        });
        row.appendChild(b);list.appendChild(row);
      });
    }).catch(function(e){show(e.message,'error')});
  });
}
function setupLocal(){
  var box=document.createElement('section');box.className='panel';
  var css='padding:10px;border-radius:8px;border:1px solid var(--t-line);background:var(--t-bg);color:var(--t-text)';
  box.innerHTML='<h2 style="font-weight:400">USB-ИБП этого сервера</h2><p class="maintenance-note">Во время подключения службы NUT кратко перезапустятся.</p>'+
    '<input type="password" class="pw" placeholder="Ваш пароль от панели" autocomplete="new-password" style="'+css+'"> <button type="button" class="maintenance-button">Найти устройства</button>'+
    '<div class="maintenance-status" role="status"></div><div class="found"></div>';
  document.querySelector('main').insertBefore(box,document.getElementById('maintenance'));
  var status=box.querySelector('.maintenance-status'),found=box.querySelector('.found'),find=box.querySelector('button');
  function el(tag,props){var e=document.createElement(tag);Object.keys(props||{}).forEach(function(k){e[k]=props[k]});if(tag==='input'||tag==='select')e.style.cssText=css;return e}
  function send(data){
    data.admin_password=box.querySelector('.pw').value;
    status.textContent='Выполняю, это может занять минуту…';status.className='maintenance-status';
    return fetch('/nut-maintenance',{cache:'no-store'}).then(function(r){return r.json()}).then(function(p){
      return fetch('/nut-ups',{method:'POST',headers:{'X-NUT-CSRF':p.csrf,'Content-Type':'application/json'},body:JSON.stringify(data)});
    }).then(function(r){return r.json().then(function(p){if(!r.ok)throw new Error(p.error||'HTTP '+r.status);status.textContent=p.message||'';return p})})
    .catch(function(e){status.textContent=e.message;status.className='maintenance-status error';throw e});
  }
  function done(){setTimeout(function(){location.reload()},1500)}
  find.addEventListener('click',function(){
    send({action:'scan'}).then(function(p){
      found.textContent='';
      if(!p.devices.length)status.textContent='USB-устройства не найдены';
      p.devices.forEach(function(d){
        var row=el('p'),name=el('input',{placeholder:'имя, например ups3'}),title=el('input',{placeholder:'Название'}),sub=el('select'),add=el('button',{type:'button',className:'maintenance-button',textContent:'Подключить'});
        row.appendChild(el('b',{textContent:(d.product||'ИБП')+' · '+d.vendorid+':'+d.productid+' · '+d.driver+' '}));
        if(d.used){row.appendChild(el('span',{textContent:'уже настроен'}))}
        else{
          sub.appendChild(el('option',{value:'',textContent:'subdriver: авто'}));
          if(d.driver==='nutdrv_qx')sub.appendChild(el('option',{value:'cypress',textContent:'cypress'}));
          [name,title,sub,add].forEach(function(x){row.appendChild(x);row.appendChild(document.createTextNode(' '))});
          add.addEventListener('click',function(){send({action:'add_local',name:name.value.trim(),title:title.value.trim(),subdriver:sub.value,vendorid:d.vendorid,productid:d.productid}).then(done)});
        }
        found.appendChild(row);
      });
      p.local.forEach(function(n){
        var row=el('p',{textContent:n+'\x40localhost '}),b=el('button',{type:'button',className:'maintenance-button',textContent:'Удалить'});
        b.addEventListener('click',function(){if(window.confirm('Удалить '+n+'?'))send({action:'remove_local',name:n}).then(done)});
        row.appendChild(b);found.appendChild(row);
      });
    }).catch(function(){});
  });
}
function setupLayout(){
  var main=document.querySelector('main'),cards=[].slice.call(main.querySelectorAll('.ups[data-ups]'));
  var style=document.createElement('style');
  style.textContent='main{max-width:1240px}[hidden]{display:none!important}.bar-ux{position:sticky;top:0;z-index:5;display:flex;flex-wrap:wrap;gap:8px;padding:12px 0;margin-bottom:16px;background:var(--t-bar)}'+
    '.bar-ux button,.bar-ux input,.bar-ux select{padding:9px 16px;border-radius:99px;border:1px solid var(--t-line);background:var(--t-panel);color:var(--t-text);font:inherit}'+
    '.bar-ux button[aria-pressed="true"]{border-color:var(--t-ok);color:var(--t-ok)}.bar-ux input{flex:1;min-width:180px}'+
    '.grid-ux{display:grid;grid-template-columns:repeat(auto-fill,minmax(min(360px,100%),1fr));gap:16px;margin-bottom:24px}.grid-ux .ups{margin:0}.summary-item{cursor:pointer}';
  document.head.appendChild(style);
  var bar=document.createElement('nav');bar.className='bar-ux';
  bar.innerHTML='<button type="button" data-tab="home">Обзор</button><button type="button" data-tab="log">Журнал</button><button type="button" data-tab="admin">Управление</button><button type="button" data-tab="telegram">Уведомления</button><button type="button" data-tab="about">О проекте</button>'+
    '<input type="search" placeholder="Поиск ИБП" aria-label="Поиск ИБП"><select aria-label="Фильтр"><option value="">Все состояния</option><option value="online">Онлайн</option><option value="onbattery">От батареи</option><option value="attention">Требуют внимания</option></select>';
  main.insertBefore(bar,main.querySelector('.fleet-summary'));
  var grid=document.createElement('div');grid.className='grid-ux';
  if(cards.length){cards[0].parentNode.insertBefore(grid,cards[0]);cards.forEach(function(c){grid.appendChild(c)})}
  var search=bar.querySelector('input'),filter=bar.querySelector('select'),tab='home';
  try{tab=localStorage.getItem('nut-tab')||'home'}catch(e){}
  function group(kind){return kind==='online'||kind==='onbattery'?kind:'attention'}
  function apply(){
    [].forEach.call(main.children,function(c){
      if(c===bar||c.id==='update-note'||c.tagName==='HEADER'||c.tagName==='FOOTER'||c.tagName==='SCRIPT'||c.classList.contains('fleet-summary'))return;
      var own=c.dataset.own?c.dataset.own:c.classList.contains('journal-panel')?'log':(c.id==='maintenance'||(c.classList.contains('panel')&&!c.classList.contains('nodes-panel')))?'admin':'home';
      c.hidden=own!==tab;
    });
    bar.querySelectorAll('[data-tab]').forEach(function(b){b.setAttribute('aria-pressed',b.dataset.tab===tab)});
    search.hidden=filter.hidden=tab!=='home';
    var q=search.value.trim().toLowerCase();
    cards.forEach(function(c){
      var g=group(c.querySelector('.badge').dataset.kind);
      c.hidden=(filter.value&&filter.value!==g)||(q&&c.textContent.toLowerCase().indexOf(q)<0);
      c.style.order=g==='attention'?0:g==='onbattery'?1:2;
    });
  }
  bar.addEventListener('click',function(e){if(e.target.dataset.tab){tab=e.target.dataset.tab;try{localStorage.setItem('nut-tab',tab)}catch(x){}apply()}});
  search.addEventListener('input',apply);filter.addEventListener('change',apply);
  [['summary-online','online'],['summary-battery','onbattery'],['summary-attention','attention']].forEach(function(p){
    var item=document.getElementById(p[0]);
    if(item)item.closest('.summary-item').addEventListener('click',function(){tab='home';filter.value=p[1];apply()});
  });
  apply();setInterval(apply,1000);
}
setupUps();
function setupExtra(){
  var main=document.querySelector('main'),footer=document.querySelector('footer');
  var css='display:block;width:100%;max-width:520px;margin:4px 0 12px;padding:10px;border-radius:8px;border:1px solid var(--t-line);background:var(--t-bg);color:var(--t-text)';
  function panel(own,html){var s=document.createElement('section');s.className='panel';s.dataset.own=own;s.innerHTML=html;main.insertBefore(s,footer);return s}
  var field=function(n,label,type){return '<label>'+label+'<input name="'+n+'" type="'+type+'" autocomplete="new-password" style="'+css+'"></label>'};
  var tg=panel('telegram','<h2 style="font-weight:400;margin-bottom:12px">Уведомления в Telegram</h2>'+
    field('token','Токен бота','password')+field('chat_id','Chat ID','text')+field('proxy','Прокси (socks5h:// или http://)','password')+
    '<label><input type="checkbox" name="no_proxy"> Убрать прокси</label><br><br>'+field('admin_password','Ваш пароль от панели','password')+
    '<div class="maintenance-actions"><button type="button" class="maintenance-button" data-a="tg_save">Сохранить</button><button type="button" class="maintenance-button" data-a="tg_test">Отправить тест</button></div>'+
    '<div class="maintenance-status" role="status"></div>');
  panel('about','<h2 style="font-weight:400">О проекте</h2><p style="margin:12px 0">Веб-мониторинг ИБП на базе Network UPS Tools: несколько серверов, уведомления в Telegram, история отключений и резервное копирование.</p>'+
    '<p>Версия панели: __VERSION__</p><p style="margin-top:8px"><a href="https://github.com/lukomsky85/install-nut" target="_blank" rel="noopener" style="color:var(--t-ok)">Репозиторий на GitHub</a></p>');
  var status=tg.querySelector('.maintenance-status'),input=function(n){return tg.querySelector('[name="'+n+'"]')};
  function send(data){
    return fetch('/nut-maintenance',{cache:'no-store'}).then(function(r){return r.json()}).then(function(p){
      return fetch('/nut-ups',{method:'POST',headers:{'X-NUT-CSRF':p.csrf,'Content-Type':'application/json'},body:JSON.stringify(data)});
    }).then(function(r){return r.json().then(function(p){if(!r.ok)throw new Error(p.error||'HTTP '+r.status);return p})});
  }
  function load(){send({action:'tg_get'}).then(function(p){
    input('chat_id').value=p.chat_id||'';
    input('token').placeholder=p.token_set?'задан, оставьте пустым, чтобы не менять':'не задан';
    input('proxy').placeholder=p.proxy_set?'задан, оставьте пустым, чтобы не менять':'без прокси';
  }).catch(function(e){status.textContent=e.message})}
  tg.querySelectorAll('[data-a]').forEach(function(b){b.addEventListener('click',function(){
    var data={action:b.dataset.a,no_proxy:input('no_proxy').checked};
    ['token','chat_id','proxy','admin_password'].forEach(function(n){data[n]=input(n).value.trim()});
    status.textContent='Выполняю…';status.className='maintenance-status';
    send(data).then(function(p){status.textContent=p.message;status.className='maintenance-status success';input('token').value=input('proxy').value='';load()})
      .catch(function(e){status.textContent=e.message;status.className='maintenance-status error'});
  })});
  load();
}
setupLocal();
setupExtra();
setupLayout();
function refreshAll(){
  refreshCurrent();
  document.querySelectorAll('.ups[data-ups]').forEach(function(u){if(u.historyReload)u.historyReload()});
  if(journalReload)journalReload();
}
var refreshLink=document.getElementById('refresh-now');
if(refreshLink)refreshLink.addEventListener('click',function(event){event.preventDefault();refreshAll()});
updateFleetSummary(null);
refreshCurrent();
var n=10;
setInterval(function(){
  if(--n<=0){if(!document.hidden)refreshCurrent();n=10}
  document.getElementById('t').textContent=n;
},1000);
setInterval(function(){
  if(document.hidden)return;
  document.querySelectorAll('.ups[data-ups]').forEach(function(u){if(u.historyReload)u.historyReload()});
},60000);
function freshJournal(){if(!document.hidden&&journalReload)journalReload()}
setInterval(freshJournal,10000);
document.addEventListener('visibilitychange',freshJournal);
window.addEventListener('focus',freshJournal);
document.addEventListener('click',function(e){if(e.target.closest('[data-tab],#refresh-now'))freshJournal()});
</script>
<script>
(function(){
  var names={ups:{},node:{}},editor=null;
  function label(kind,key){return (names[kind]||{})[key]}
  function put(el,key,kind){
    var text=label(kind,key)||el.dataset.original;
    if(el.textContent!==text)el.textContent=text;
  }
  function apply(){
    document.querySelectorAll('.ups[data-ups]').forEach(function(u){
      var el=u.querySelector('.name a')||u.querySelector('.name');
      if(!el)return;
      if(!el.dataset.original)el.dataset.original=el.textContent;
      put(el,u.dataset.ups,'ups');
    });
    document.querySelectorAll('.node-host, td').forEach(function(el){
      if(!el.dataset.original){
        var raw=el.textContent;
        if(el.tagName==='TD'&&!label('ups',raw)&&!label('node',raw))return;
        el.dataset.original=raw;
      }
      put(el,el.dataset.original,label('ups',el.dataset.original)?'ups':'node');
    });
    fill();
  }
  function save(kind,key,value,status){
    status.textContent='Сохраняю…';
    fetch('/nut-maintenance',{cache:'no-store'}).then(function(r){return r.json()}).then(function(p){
      return fetch('/nut-ups',{method:'POST',headers:{'X-NUT-CSRF':p.csrf,'Content-Type':'application/json'},body:JSON.stringify({action:'name_set',kind:kind,key:key,label:value})});
    }).then(function(r){return r.json().then(function(p){if(!r.ok)throw new Error(p.error||'HTTP '+r.status);return p})})
      .then(function(p){status.textContent=p.message;load()}).catch(function(e){status.textContent=e.message});
  }
  function fill(){
    if(!editor)return;
    var items=[];
    document.querySelectorAll('.ups[data-ups]').forEach(function(u){items.push(['ups',u.dataset.ups])});
    document.querySelectorAll('.node-host').forEach(function(n){items.push(['node',n.dataset.original])});
    items.forEach(function(item){
      var id=item[0]+':'+item[1];
      if([].some.call(editor.children,function(c){return c.dataset.id===id}))return;
      var row=document.createElement('p'),input=document.createElement('input'),button=document.createElement('button'),status=document.createElement('span');
      row.dataset.id=id;
      row.textContent=(item[0]==='ups'?'ИБП ':'Узел ')+item[1]+' ';
      input.value=label(item[0],item[1])||'';input.maxLength=60;input.placeholder='Что питает, например: Серверная стойка';
      input.style.cssText='width:min(360px,100%);padding:10px;margin:4px 8px 4px 0;border-radius:8px;border:1px solid var(--t-line);background:var(--t-bg);color:var(--t-text)';
      button.type='button';button.className='maintenance-button';button.textContent='Сохранить';
      button.addEventListener('click',function(){save(item[0],item[1],input.value.trim(),status)});
      row.appendChild(input);row.appendChild(button);row.appendChild(status);editor.appendChild(row);
    });
  }
  function load(){
    fetch('/nut-names',{cache:'no-store'}).then(function(r){if(!r.ok)throw 0;return r.json()}).then(function(p){
      names={ups:p.ups||{},node:p.node||{}};apply();
      try{localStorage.setItem('nut-names',JSON.stringify(names))}catch(e){}
    }).catch(function(){});
  }
  var bar=document.querySelector('.bar-ux');
  if(bar){
    var box=document.createElement('section');box.className='panel';box.dataset.own='admin';
    box.innerHTML='<h2 style="font-weight:400">Названия</h2><p class="maintenance-note">Что питает ИБП или где стоит узел. Пустое поле возвращает исходное имя.</p><div></div>';
    var main=document.querySelector('main');
    main.insertBefore(box,document.querySelector('footer'));
    box.hidden=true;editor=box.lastChild;
  }
  try{names=JSON.parse(localStorage.getItem('nut-names'))||names}catch(e){}
  new MutationObserver(apply).observe(document.querySelector('main'),{childList:true,subtree:true,characterData:true});
  apply();load();setInterval(load,30000);
})();
</script>
<script>
(function(){
  var current='__VERSION__';
  function newer(a,b){
    var x=a.split('.'),y=b.split('.');
    for(var i=0;i<3;i++){var d=(+x[i]||0)-(+y[i]||0);if(d)return d>0}
    return false;
  }
  var about=document.querySelector('[data-own="about"]'),line=null;
  if(about){
    line=document.createElement('p');line.style.marginTop='12px';
    var button=document.createElement('button');
    button.type='button';button.className='maintenance-button';button.textContent='Проверить обновления';
    button.style.marginTop='8px';
    button.addEventListener('click',function(){line.textContent='Проверяю…';check(true)});
    about.appendChild(line);about.appendChild(button);
  }
  function banner(latest){
    if(document.getElementById('update-note'))return;
    var note=document.createElement('p');
    note.id='update-note';
    note.style.cssText='margin:0 0 16px;padding:12px 18px;border:1px solid var(--t-warn);border-radius:12px;color:var(--t-warn)';
    note.textContent='Доступна новая версия '+latest+' (установлена '+current+'). ';
    var link=document.createElement('a');
    link.href='https://github.com/lukomsky85/install-nut/blob/main/CHANGELOG.md';
    link.target='_blank';link.rel='noopener';link.textContent='Что нового';
    note.appendChild(link);
    var header=document.querySelector('main header');
    header.parentNode.insertBefore(note,header.nextSibling);
  }
  function check(force){
    fetch('/nut-update'+(force?'?force=1':''),{cache:'no-store'}).then(function(r){
      if(!r.ok)throw new Error('HTTP '+r.status);return r.json();
    }).then(function(p){
      var fresh=p.latest&&newer(p.latest,current);
      if(fresh)banner(p.latest);
      if(line)line.textContent=p.error?p.error:fresh?'Доступна версия '+p.latest:'Обновлений нет. Последняя на GitHub: '+p.latest;
    }).catch(function(e){if(line)line.textContent='Не удалось проверить обновления: '+e.message});
  }
  check();setInterval(check,3600000);
})();
</script>
</body>
</html>
HTML_MAIN
sed -i "s/__VERSION__/$VERSION/g" /etc/nut/upsstats.html
cat > /etc/nut/upsstats-single.html <<'HTML_ONE'
<!-- upsstats: шаблон "энергоячейка". Внимание: в CSS/JS нельзя использовать символ "собака" -->
@TEMPC@
@UPSSTATSPATH upsstats.cgi@
@UPSIMAGEPATH upsimage.cgi@
<!DOCTYPE html>
<html lang="ru">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Мониторинг ИБП</title><link rel="icon" href="data:image/svg+xml,<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 32 32'><rect width='32' height='32' rx='8' fill='%230e2233'/><path d='M18 3 7 18h8l-2 11 12-16h-8z' fill='%233df5b0'/></svg>">
<style>
:root{--bg:var(--t-bg);--panel:var(--t-panel);--line:var(--t-line);--text:var(--t-text);--muted:var(--t-muted);--c:var(--t-ok)}
*{box-sizing:border-box;margin:0;padding:0}
[hidden]{display:none!important}
body{font:16px/1.5 "Segoe UI",system-ui,Roboto,sans-serif;color:var(--text);min-height:100vh;padding:clamp(16px,4vw,48px);
 background:radial-gradient(circle at 50% -10%,var(--t-glow),transparent 60%),var(--bg)}
main{max-width:980px;margin:auto}
header{display:flex;flex-wrap:wrap;gap:8px;justify-content:space-between;align-items:end;margin-bottom:28px}
h1{font-size:clamp(24px,4vw,36px);font-weight:300;letter-spacing:-.02em}
.date{color:var(--muted);font-variant-numeric:tabular-nums}
.ups{--c:var(--t-ok);background:linear-gradient(160deg,var(--t-panel2),var(--panel) 55%);border:1px solid var(--line);border-top:3px solid var(--c);
 border-radius:24px;padding:clamp(18px,3vw,32px);margin-bottom:24px;box-shadow:0 24px 60px #0007}
.top{display:flex;flex-wrap:wrap;gap:12px;justify-content:space-between;align-items:center}
.name a{color:var(--text);font-size:22px;font-weight:600;text-decoration:none}
.name a:hover,.name a:focus-visible,footer a:hover{color:var(--c);text-decoration:underline}
.model{color:var(--muted);font-size:14px}
.badge{display:flex;align-items:center;gap:10px;color:var(--c);border:1px solid var(--c);border-radius:99px;padding:6px 16px;font-weight:600}
.dot{width:9px;height:9px;border-radius:50%;background:var(--c);box-shadow:0 0 12px 3px var(--c)}
.body{display:flex;flex-wrap:wrap;gap:32px;align-items:center;margin-top:28px}
.ring{--p:0;width:220px;height:220px;margin:auto;border-radius:50%;display:grid;place-items:center;
 background:radial-gradient(closest-side,var(--panel) 80%,transparent 81% 99%,var(--panel)),conic-gradient(var(--c) calc(var(--p)*1%),var(--t-track) 0);
 filter:drop-shadow(0 0 18px #0008)}
.ring div{text-align:center;color:var(--muted);font-size:14px}
.ring b{display:block;color:var(--text);font-size:56px;font-weight:200;line-height:1.1;font-variant-numeric:tabular-nums}
.stats{flex:1;min-width:250px;display:grid;grid-template-columns:repeat(auto-fit,minmax(160px,1fr));column-gap:28px}
.s{padding:14px 0;border-bottom:1px solid var(--line)}
.s span{display:block;color:var(--muted);font-size:14px}
.s b{font-size:28px;font-weight:400;font-variant-numeric:tabular-nums}
.s small{font-size:15px;color:var(--muted);margin-left:4px}
.bar{height:5px;background:var(--t-track);border-radius:9px;overflow:hidden;margin-top:6px}
.bar i{display:block;height:100%;width:0;background:var(--c)}
footer{text-align:center;color:var(--muted);font-size:13px}
footer a{color:var(--muted)}
.charts{display:grid;grid-template-columns:repeat(auto-fit,minmax(260px,1fr));gap:16px;margin-top:24px}
.chart{color:var(--muted);font-size:13px}
.chart svg{display:block;width:100%;height:80px;margin-top:4px;background:var(--t-chart);border-radius:8px}
.chart path{fill:none;stroke:var(--c);stroke-width:2;stroke-linecap:round;vector-effect:non-scaling-stroke}
.history{margin-top:24px}
.history-head{display:flex;flex-wrap:wrap;gap:12px;justify-content:space-between;align-items:center;margin-bottom:12px;color:var(--muted);font-size:14px}
.range-switch{display:flex;flex-wrap:wrap;gap:6px}
.range-switch button{border:1px solid var(--line);border-radius:99px;padding:5px 12px;background:var(--t-chart);color:var(--muted);font:inherit;cursor:pointer}
.range-switch button:hover,.range-switch button:focus-visible{border-color:var(--c);color:var(--text);outline:none}
.range-switch button[aria-pressed="true"]{border-color:var(--c);color:var(--c)}
.chart-status{margin:10px 0;color:var(--muted);font-size:13px}
.section-title{display:flex;flex-wrap:wrap;gap:8px;justify-content:space-between;align-items:center;margin:0 0 14px;color:var(--muted);font-size:13px}
.section-title h2{margin:0;color:var(--text);font-size:20px;font-weight:500}
.fleet-summary{display:grid;grid-template-columns:repeat(4,minmax(0,1fr));padding:0;overflow:hidden}
.summary-item{padding:18px 20px;border-right:1px solid var(--line)}
.summary-item:last-child{border-right:0}
.summary-item span{display:block;color:var(--muted);font-size:13px}
.summary-item b{display:block;margin-top:4px;font-size:28px;font-weight:400;font-variant-numeric:tabular-nums}
.node-row{display:grid;grid-template-columns:minmax(0,1fr) auto auto auto;gap:16px;align-items:center;padding:12px 0;border-bottom:1px solid var(--line)}
.node-row:last-child{border-bottom:0}
.node-host{font-weight:600;overflow-wrap:anywhere}
.node-meta{color:var(--muted);font-size:13px;white-space:nowrap}
.node-state{font-weight:600;white-space:nowrap}
.node-state.online{color:var(--t-ok)}.node-state.degraded,.node-state.stale{color:var(--t-warn)}.node-state.offline{color:var(--t-bad)}
.compact{padding:16px 20px;margin-bottom:12px}
.compact-main{display:flex;flex-wrap:wrap;gap:12px;justify-content:space-between;align-items:center}
.compact-metrics{display:flex;gap:36px;margin-top:12px}
.compact-metrics>div{min-width:100px}
.compact-metrics span{display:block;color:var(--muted);font-size:12px}
.compact-metrics b{font-size:24px;font-weight:400;font-variant-numeric:tabular-nums}
.compact-metrics small{margin-left:4px;color:var(--muted)}
.compact-bar{margin-top:10px}
.ups.is-stale .compact-metrics{opacity:.62}
.panel{background:linear-gradient(160deg,var(--t-panel2),var(--panel) 55%);border:1px solid var(--line);border-radius:24px;padding:clamp(18px,3vw,32px);margin-bottom:24px}
.journal-tabs{margin-bottom:16px}
.telegram-log h2{font-size:20px;font-weight:500}
.telegram-log label{display:flex;align-items:center;gap:8px}
.telegram-log select{border:1px solid var(--line);border-radius:9px;padding:7px 10px;background:var(--t-chart);color:var(--text);font:inherit}
.delivery-list{overflow-x:auto}
.delivery-table{width:100%;border-collapse:collapse;text-align:left;font-size:13px}
.delivery-table th,.delivery-table td{padding:10px 8px;border-bottom:1px solid var(--line);vertical-align:top}
.delivery-table th{color:var(--muted);font-weight:500}
.delivery-table td:last-child{max-width:260px;overflow-wrap:anywhere}
.delivery-status{font-weight:600}
.delivery-status.sent{color:var(--t-ok)}.delivery-status.failed{color:var(--t-bad)}.delivery-status.pending,.delivery-status.sending{color:var(--t-warn)}.delivery-status.skipped{color:var(--t-muted)}
#live-status{display:block;margin-top:6px}
.maintenance-note{color:var(--muted);font-size:13px;max-width:760px}
.maintenance-actions{display:flex;flex-wrap:wrap;gap:10px;margin-top:16px}
.maintenance-button{border:1px solid var(--line);border-radius:10px;padding:10px 16px;background:var(--t-chart);color:var(--text);font:inherit;cursor:pointer}
.maintenance-button:hover,.maintenance-button:focus-visible{border-color:var(--c);outline:none}
.maintenance-button:disabled{opacity:.55;cursor:wait}
.maintenance-button.restore{border-color:var(--t-warnline)}
.maintenance-status{min-height:20px;margin-top:12px;color:var(--muted);font-size:13px;overflow-wrap:anywhere}
.maintenance-status.error{color:var(--t-bad)}.maintenance-status.success{color:var(--t-ok)}

.freshness{margin-top:18px;padding:12px 14px;border:1px solid var(--line);border-radius:12px;color:var(--muted);background:var(--t-chart)}
.ups.is-stale .stats,.ups.is-stale .ring{opacity:.62}
</style>
<style media="(max-width:600px)">
 body{padding:12px}
 main{width:100%}
 header{align-items:flex-start;margin-bottom:18px}
 .fleet-summary{grid-template-columns:repeat(2,minmax(0,1fr))}
 .summary-item{padding:14px}
 .summary-item:nth-child(2){border-right:0}
 .summary-item:nth-child(-n+2){border-bottom:1px solid var(--line)}
 .summary-item b{font-size:24px}
 .node-row{grid-template-columns:minmax(0,1fr) auto;gap:6px 12px}
 .compact-metrics{gap:20px}
 .compact-metrics>div{min-width:0;flex:1}
 .ups,.panel{padding:16px;border-radius:18px}
 .top{align-items:flex-start}
 .name a{font-size:18px}
 .badge{max-width:100%;padding:6px 10px;font-size:12px;gap:7px}
 .body{gap:20px;margin-top:20px}
 .ring{width:180px;height:180px}
 .ring b{font-size:46px}
 .stats{flex:1 0 100%;width:100%;min-width:0;grid-template-columns:repeat(2,minmax(0,1fr));column-gap:14px}
 .s{padding:11px 0;min-width:0}
 .s b{font-size:22px;overflow-wrap:anywhere}
 .s small{font-size:13px}
 .history-head{align-items:flex-start}
 .range-switch{display:grid;grid-template-columns:repeat(2,minmax(0,1fr));width:100%}
 .range-switch button{min-height:38px;padding:7px 10px}
 .charts{grid-template-columns:1fr}
 .telegram-log .history-head{display:block}
 .telegram-log label{margin-top:12px;justify-content:space-between}
 .delivery-list{overflow:visible}
 .delivery-table,.delivery-table tbody,.delivery-table tr,.delivery-table td{display:block;width:100%}
 .delivery-table{min-width:0}
 .delivery-table thead{display:none}
 .delivery-table tr{padding:10px 0;border-bottom:1px solid var(--line)}
 .delivery-table td{padding:4px 0;border:0;max-width:none}
 .delivery-table td[data-label]::before{content:attr(data-label);display:block;color:var(--muted);font-size:11px;margin-bottom:2px}
 .freshness{font-size:14px}
</style>
<style>
:root{--t-ok:#5fd06a;--t-bad:#ec6a6a;--t-line:#243442;--t-text:#f5f5f5;--t-warn:#f0b64e;--t-chart:#1d2a39;--t-bg:#0e1621;--t-muted:#8a9bab;--t-panel:#17212b;--t-track:#242f3d;--t-panel2:#17212b;--t-glow:#0e1621;--t-warnline:#7a6230;--t-bar:#0e1621;--t-link:#6ab2f2;--t-button:#2b5278;color-scheme:dark}
html[data-theme="light"]{--t-ok:#2e8b3e;--t-bad:#cc3d3d;--t-line:#dfe5ea;--t-text:#111b21;--t-warn:#a86400;--t-chart:#f3f6f9;--t-bg:#eef1f4;--t-muted:#6d7f8f;--t-panel:#ffffff;--t-track:#e4e9ee;--t-panel2:#ffffff;--t-glow:#eef1f4;--t-warnline:#e6c27a;--t-bar:#eef1f4;--t-link:#1c75c9;--t-button:#2481cc;color-scheme:light}
html body{background:var(--t-bg);font-family:-apple-system,Roboto,"Segoe UI",sans-serif}
html .panel,html .ups,html .fleet-summary,html form{border:0;border-radius:12px;box-shadow:none;background:var(--t-panel)}
html .ups{border-left:4px solid var(--c)}
html button{border-radius:10px;border-color:var(--t-button);background:var(--t-button);color:#fff}
html .bar-ux button{background:transparent;border-color:transparent;color:var(--t-muted)}
html .bar-ux button[aria-pressed="true"]{background:var(--t-button);color:#fff}
html a{color:var(--t-link)}
html #theme-toggle{display:inline-grid;place-items:center;width:40px;height:40px;padding:0;border-radius:50%;cursor:pointer;border:1px solid var(--t-line);background:var(--t-panel);color:var(--t-text)}
</style>
<script>
(function(){
  var root=document.documentElement,theme='dark';
  try{theme=localStorage.getItem('nut-theme')||theme}catch(e){}
  root.dataset.theme=theme==='light'?'light':'dark';
  document.addEventListener('DOMContentLoaded',function(){
    var header=document.querySelector('header');
    if(!header)return;
    var button=document.createElement('button');
    button.type='button';button.id='theme-toggle';
    var svg='<svg width="20" height="20" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" aria-hidden="true">';
    var sun=svg+'<circle cx="12" cy="12" r="4"/><path d="M12 2v2M12 20v2M4 12H2M22 12h-2M5 5l1.5 1.5M17.5 17.5 19 19M19 5l-1.5 1.5M6.5 17.5 5 19"/></svg>';
    var moon=svg+'<path d="M21 13A9 9 0 1 1 11 3a7 7 0 0 0 10 10z"/></svg>';
    function draw(){
      var light=root.dataset.theme==='light';
      button.innerHTML=light?moon:sun;
      button.title=light?'Тёмная тема':'Светлая тема';
      button.setAttribute('aria-label',button.title);
    }
    button.addEventListener('click',function(){
      root.dataset.theme=root.dataset.theme==='light'?'dark':'light';
      try{localStorage.setItem('nut-theme',root.dataset.theme)}catch(e){}
      draw();
    });
    draw();
    header.appendChild(button);
  });
})();
</script>
</head>
<body>
<main>
<p><a href="upsstats.cgi" style="color:var(--muted)">← Все ИБП</a></p>
<header>
  <h1>Мониторинг ИБП</h1>
  <div class="date">@DATE %d.%m.%Y %H:%M:%S@</div>
  <a href="/nut-logout" style="color:var(--t-text);border:1px solid var(--t-line);border-radius:99px;padding:6px 18px;text-decoration:none">Выйти</a>
</header>

<section class="ups" data-ups="@HOST@">
  <div class="top">
    <div>
      <div class="name">@HOSTDESC@</div>
      <div class="model">@VAR ups.model@</div>
    </div>
    <div class="badge" data-status="@VAR ups.status@" data-driver-state="@VAR driver.state@"><i class="dot"></i><span>@STATUS@</span></div>
  </div>
  <div class="body">
    <div class="ring"><div>Заряд батареи<b class="charge">@IFSUPP battery.charge@@VAR battery.charge@@ELSE@—@ENDIF@</b>процентов</div></div>
    <div class="stats">
      <div class="s"><span>Время от батареи</span><b>@IFSUPP battery.runtime@@RUNTIME@@ELSE@—@ENDIF@</b></div>
      <div class="s"><span>Нагрузка</span><b class="load">@IFSUPP ups.load@@VAR ups.load@@ELSE@—@ENDIF@</b><small>%</small><div class="bar"><i></i></div></div>
      <div class="s"><span>Входное напряжение</span><b>@IFSUPP input.voltage@@VAR input.voltage@@ELSE@—@ENDIF@</b><small>В</small></div>
      <div class="s"><span>Выходное напряжение</span><b>@IFSUPP output.voltage@@VAR output.voltage@@ELSE@—@ENDIF@</b><small>В</small></div>
      <div class="s"><span>Температура</span><b>@IFSUPP ups.temperature@@UPSTEMP@@ELSE@—@ENDIF@</b><small>°C</small></div>
      <div class="s"><span>Напряжение батареи</span><b>@IFSUPP battery.voltage@@VAR battery.voltage@@ELSE@—@ENDIF@</b><small>В</small></div>
      <div class="s"><span>Частота на входе</span><b>@IFSUPP input.frequency@@VAR input.frequency@@ELSE@—@ENDIF@</b><small>Гц</small></div>
      <div class="s"><span>Номинальная мощность</span><b>@IFSUPP ups.power.nominal@@VAR ups.power.nominal@@ELSE@—@ENDIF@</b><small>ВА</small></div>
      <div class="s"><span>Производитель</span><b>@IFSUPP ups.mfr@@VAR ups.mfr@@ELSE@—@ENDIF@</b><small></small></div>
    </div>
  </div>
  <div class="freshness" role="status" aria-live="polite" hidden></div>
</section>

<section id="batt" data-status="@VAR ups.status@" data-charge="@VAR battery.charge@" style="background:var(--t-panel);border:1px solid var(--t-line);border-radius:24px;padding:24px;margin-bottom:24px">
<h2 style="font-weight:400">Состояние батареи</h2>
<div class="stats">
<div class="s"><span>Сейчас</span><b id="bstate">—</b></div>
<div class="s"><span>Заряд</span><b>@IFSUPP battery.charge@@VAR battery.charge@@ELSE@—@ENDIF@</b><small>%</small></div>
<div class="s"><span>Напряжение</span><b>@IFSUPP battery.voltage@@VAR battery.voltage@@ELSE@—@ENDIF@</b><small>В</small></div>
<div class="s"><span>Номинальное напряжение</span><b>@IFSUPP battery.voltage.nominal@@VAR battery.voltage.nominal@@ELSE@—@ENDIF@</b><small>В</small></div>
<div class="s"><span>Порог низкого заряда</span><b>@IFSUPP battery.charge.low@@VAR battery.charge.low@@ELSE@—@ENDIF@</b><small>%</small></div>
<div class="s"><span>Температура батареи</span><b>@IFSUPP battery.temperature@@VAR battery.temperature@@ELSE@—@ENDIF@</b><small>°C</small></div>
<div class="s"><span>Тип</span><b>@IFSUPP battery.type@@VAR battery.type@@ELSE@—@ENDIF@</b><small></small></div>
<div class="s"><span>Дата батареи</span><b>@IFSUPP battery.date@@VAR battery.date@@ELSE@—@ENDIF@</b><small></small></div>
</div>
</section>
<script>
(function(){
  var b=document.getElementById('batt'),f=b.dataset.status.split(' ');
  var has=function(x){return f.indexOf(x)>-1};
  var t=has('RB')?'Требуется замена':has('LB')?'Низкий заряд':(has('OB')||has('DISCHRG'))?'Разряжается':
    has('CHRG')?'Заряжается':!has('OL')?'Нет данных':parseFloat(b.dataset.charge)>=99?'Заряжена':'От сети';
  var el=document.getElementById('bstate');el.textContent=t;
  if(has('RB')||has('LB'))el.style.color='var(--t-bad)';
  b.querySelectorAll('.s').forEach(function(x){var v=x.querySelector('b').textContent.trim();
    if(v==='—'||v==='Not supported')x.style.display='none';});
})();
</script>
<footer>Network UPS Tools @VERSION@<br>Автообновление через <span id="t">10</span> с. <a href="" id="refresh-now">Обновить сейчас</a> <span id="live-status" aria-live="polite"></span></footer>
</main>
<script>
function nutClassify(rawStatus,driverState,charge){
  var raw=String(rawStatus||'').trim(),upper=raw.toUpperCase();
  var driver=String(driverState||'').trim().toLowerCase();
  var flags=upper?upper.split(/\s+/):[],has=function(f){return flags.indexOf(f)>-1};
  var value=Number(charge),hasCharge=isFinite(value);
  function result(kind,label,color,note){return {kind:kind,label:label,color:color,note:note||'',stale:!!note}}
  if(driver.indexOf('reconnect')!==-1||has('DATASTALE')||has('STALE'))
    return result('stale','УСТАРЕВШИЕ ДАННЫЕ','var(--t-warn)','NUT сообщает, что данные устарели. Последние значения показаны только для справки.');
  if(driver==='stopped'||has('NOCOMM')||has('COMMBAD')||!flags.length||/NOT SUPPORTED|NOT AVAILABLE|DRIVER NOT CONNECTED|ERROR|UNKNOWN/.test(upper))
    return result('nocomm','НЕТ СВЯЗИ','var(--t-muted)','Нет связи с драйвером ИБП. Проверьте службу NUT и подключение устройства.');
  if(has('OFF'))return result('off','ВЫКЛЮЧЕН','var(--t-bad)');
  if(has('RB'))return result('replace','ЗАМЕНИТЕ БАТАРЕЮ','var(--t-bad)');
  if(has('FSD')||has('LB')||(hasCharge&&value<20))return result('low','НИЗКИЙ ЗАРЯД','var(--t-bad)');
  if(has('OVER'))return result('overload','ПЕРЕГРУЗКА','var(--t-bad)');
  if(has('OB')||has('DISCHRG'))return result('onbattery','ОТ БАТАРЕИ','var(--t-warn)');
  if(has('OL'))return result('online','ONLINE','var(--t-ok)');
  return result('unknown','НЕТ ДАННЫХ','var(--t-muted)','NUT вернул неизвестное состояние: '+raw);
}
function renderUps(u,state){
  var badge=u.querySelector('.badge');
  u.style.setProperty('--c',state.color);
  u.classList.toggle('is-stale',state.stale);
  badge.dataset.kind=state.kind;
  badge.querySelector('span').textContent=state.label;
  badge.title='ups.status: '+(badge.dataset.status||'—')+'\ndriver.state: '+(badge.dataset.driverState||'—');
  var note=u.querySelector('.freshness');
  if(note){note.hidden=!state.note;note.textContent=state.note}
}
document.querySelectorAll('.ups[data-ups]').forEach(function(u){
  var badge=u.querySelector('.badge');
  var charge=parseFloat(u.querySelector('.charge').textContent);
  var load=parseFloat(u.querySelector('.load').textContent);
  var state=nutClassify(badge.dataset.status,badge.dataset.driverState,charge);
  renderUps(u,state);
  u.querySelectorAll('.s').forEach(function(s){
    var v=s.querySelector('b').textContent.trim();
    if(v==='—'||v==='00:00:00'||v==='Not supported')s.style.display='none';
  });
  var m=u.querySelector('.model');
  if(m&&m.textContent.trim()==='Not supported')m.style.display='none';
  var ring=u.querySelector('.ring');if(ring)ring.style.setProperty('--p',charge||0);
  var bar=u.querySelector('.bar i');if(bar)bar.style.width=Math.min(load||0,100)+'%';
  if(state.kind==='onbattery'&&!window.matchMedia('(prefers-reduced-motion: reduce)').matches)
    u.querySelector('.dot').animate([{opacity:1},{opacity:.2},{opacity:1}],{duration:1200,iterations:Infinity});
});
function chart(box,title,unit,samples,i,start,end,bucket){
  var pts=samples.filter(function(r){return typeof r[i]==='number'&&isFinite(r[i])});
  if(!pts.length)return false;
  var vals=pts.map(function(r){return r[i]});
  var lo=Math.min.apply(null,vals),hi=Math.max.apply(null,vals),pad=(hi-lo)*0.1||1;
  var span=Math.max(1,end-start),prev=null,d='';
  pts.forEach(function(r){
    var x=Math.max(0,Math.min(300,(r[0]-start)/span*300));
    var y=80-(r[i]-lo+pad)/(hi-lo+2*pad)*80;
    d+=(prev===null||r[0]-prev>bucket*2.5?'M':'L')+x.toFixed(1)+' '+y.toFixed(1)+'h0.1';
    prev=r[0];
  });
  var el=document.createElement('div'),label=document.createElement('div');
  el.className='chart';
  label.textContent=title+': от '+Number(lo.toFixed(2))+' до '+Number(hi.toFixed(2))+' '+unit;
  var svg=document.createElementNS('http://www.w3.org/2000/svg','svg');
  svg.setAttribute('viewBox','0 0 300 80');svg.setAttribute('preserveAspectRatio','none');
  var path=document.createElementNS('http://www.w3.org/2000/svg','path');
  path.setAttribute('d',d);svg.appendChild(path);
  el.appendChild(label);el.appendChild(svg);box.appendChild(el);
  return true;
}
function setupHistory(u){
  var ups=u.dataset.ups;
  if(!ups)return;
  var ranges={'2h':'2 часа','24h':'Сутки','7d':'Неделя','30d':'Месяц'};
  var wrap=document.createElement('div');wrap.className='history';
  wrap.innerHTML='<div class="history-head"><span>Серверная история</span><div class="range-switch" role="group" aria-label="Период графиков">'+
    Object.keys(ranges).map(function(r){return '<button type="button" data-range="'+r+'" aria-pressed="false">'+ranges[r]+'</button>'}).join('')+
    '</div></div><div class="chart-status" role="status">Загрузка…</div><div class="charts"></div>';
  u.appendChild(wrap);
  var box=wrap.querySelector('.charts'),status=wrap.querySelector('.chart-status'),serial=0,selected='2h';
  var buttons=Array.prototype.slice.call(wrap.querySelectorAll('[data-range]'));
  function load(range){
    if(!range)range=selected;
    if(!ranges[range])range='2h';
    selected=range;
    try{sessionStorage.setItem('nut-chart-range:'+ups,range)}catch(e){}
    buttons.forEach(function(b){b.setAttribute('aria-pressed',String(b.dataset.range===range))});
    var ticket=++serial;box.textContent='';status.hidden=false;status.textContent='Загрузка…';
    fetch('/nut-history?ups='+encodeURIComponent(ups)+'&range='+encodeURIComponent(range)).then(function(r){
      if(!r.ok)throw new Error('HTTP '+r.status);
      return r.json();
    }).then(function(payload){
      if(ticket!==serial)return;
      var samples=payload.samples||[],start=Number(payload.start),end=Number(payload.end),bucket=Number(payload.bucket);
      if(!samples.length){status.textContent='Нет серверных данных за выбранный период';return}
      var drawn=0;
      [['Нагрузка','%'],['Заряд','%'],['Вход','В'],['Выход','В'],['Температура','°C']].forEach(function(m,k){
        if(chart(box,m[0],m[1],samples,k+1,start,end,bucket))drawn++;
      });
      if(!drawn){status.textContent='В выбранном периоде нет числовых метрик';return}
      status.hidden=true;
    }).catch(function(){
      if(ticket===serial)status.textContent='Не удалось загрузить серверную историю';
    });
  }
  buttons.forEach(function(b){b.addEventListener('click',function(){load(b.dataset.range)})});
  var initial='2h';
  try{initial=sessionStorage.getItem('nut-chart-range:'+ups)||initial}catch(e){}
  load(initial);
  u.historyReload=function(){load(selected)};
}
document.querySelectorAll('.ups[data-ups]:not(.compact)').forEach(setupHistory);
function metricText(value,digits){
  if(value===null||value===undefined||!isFinite(Number(value)))return '—';
  return String(Number(Number(value).toFixed(digits)));
}
function setStat(u,label,value,digits){
  u.querySelectorAll('.s').forEach(function(s){
    if(s.querySelector('span').textContent!==label)return;
    var text=metricText(value,digits);s.querySelector('b').textContent=text;
    s.style.display=text==='—'?'none':'';
  });
}
function runtimeText(value){
  var seconds=Number(value);
  if(!isFinite(seconds)||seconds<0)return '—';
  seconds=Math.floor(seconds);
  var h=String(Math.floor(seconds/3600)).padStart(2,'0');
  var m=String(Math.floor(seconds%3600/60)).padStart(2,'0');
  var s=String(seconds%60).padStart(2,'0');
  return h+':'+m+':'+s;
}
function updateFleetSummary(nodes,serverTime,staleAfter){
  var online=0,battery=0,attention=0;
  document.querySelectorAll('.ups[data-ups]').forEach(function(u){
    var kind=u.querySelector('.badge').dataset.kind;
    if(kind==='online')online++;
    else if(kind==='onbattery')battery++;
    else attention++;
  });
  var set=function(id,value){var el=document.getElementById(id);if(el)el.textContent=value};
  set('summary-online',online);set('summary-battery',battery);set('summary-attention',attention);
  if(nodes===null){set('summary-nodes','—');return}
  var reference=Number(serverTime)||0,limit=Number(staleAfter)||90,healthy=0;
  nodes.forEach(function(node){if(node.status==='online'&&reference-node.ts<=limit)healthy++});
  set('summary-nodes',healthy+' / '+nodes.length);
}
function renderNodes(nodes,serverTime,staleAfter){
  var list=document.getElementById('node-list');
  if(list){
    list.textContent='';
    if(!nodes.length){var empty=document.createElement('div');empty.className='chart-status';empty.textContent='Узлы ещё не передали данные';list.appendChild(empty)}
    var labels={online:'ОНЛАЙН',degraded:'ЧАСТИЧНО',offline:'НЕТ СВЯЗИ',stale:'УСТАРЕЛО'};
    var reference=Number(serverTime)||0,limit=Number(staleAfter)||90;
    nodes.forEach(function(node){
      var status=reference-node.ts>limit?'stale':node.status;
      var row=document.createElement('div');row.className='node-row';
      if(node.error)row.title=node.error;
      var host=document.createElement('div');host.className='node-host';host.textContent=node.host;
      var state=document.createElement('div');state.className='node-state '+status;state.textContent=labels[status]||status;
      var count=document.createElement('div');count.className='node-meta';count.textContent='ИБП: '+node.ups_ok+' / '+node.ups_total;
      var latency=document.createElement('div');latency.className='node-meta';
      latency.textContent=node.latency_ms===null?'Задержка: —':'Задержка: '+Number(node.latency_ms).toFixed(1)+' мс';
      row.appendChild(host);row.appendChild(state);row.appendChild(count);row.appendChild(latency);list.appendChild(row);
    });
  }
  updateFleetSummary(nodes,serverTime,staleAfter);
}
function applySample(sample,serverTime,staleAfter){
  var target=null;
  document.querySelectorAll('.ups[data-ups]').forEach(function(u){if(u.dataset.ups===sample.ups)target=u});
  if(!target)return;
  var charge=parseFloat(sample.charge),load=parseFloat(sample.load);
  target.querySelector('.charge').textContent=metricText(sample.charge,1);
  target.querySelector('.load').textContent=metricText(sample.load,1);
  var ring=target.querySelector('.ring');if(ring)ring.style.setProperty('--p',isFinite(charge)?charge:0);
  var bar=target.querySelector('.bar i');if(bar)bar.style.width=Math.min(isFinite(load)?load:0,100)+'%';
  setStat(target,'Нагрузка',sample.load,1);
  setStat(target,'Входное напряжение',sample.input_voltage,1);
  setStat(target,'Выходное напряжение',sample.output_voltage,1);
  setStat(target,'Температура',sample.temperature,1);
  target.querySelectorAll('.s').forEach(function(s){
    if(s.querySelector('span').textContent!=='Время от батареи')return;
    var text=runtimeText(sample.runtime);s.querySelector('b').textContent=text;
    s.style.display=text==='—'?'none':'';
  });
  var badge=target.querySelector('.badge');
  badge.dataset.status=sample.status||'';badge.dataset.driverState=sample.driver_state||'';
  var reference=Number(serverTime)||Date.now()/1000;
  var age=Math.max(0,reference-Number(sample.ts)),limit=Number(staleAfter)||90;
  var state=nutClassify(badge.dataset.status,badge.dataset.driverState,charge);
  if(age>limit){
    state=nutClassify('OL DATASTALE','reconnect.wait',charge);
    state.note='Нет свежих серверных данных более '+limit+' секунд. Показаны последние сохранённые значения.';
  }
  renderUps(target,state);
}
var currentSerial=0,currentFailures=0,lastCurrentSuccess=0;
function markCurrentUnavailable(){
  currentFailures++;
  var live=document.getElementById('live-status');
  var when=lastCurrentSuccess?new Date(lastCurrentSuccess).toLocaleTimeString('ru-RU'):'время последнего успешного обновления неизвестно';
  if(live)live.textContent=currentFailures<2?'Ошибка автообновления; будет выполнен повтор':'Нет связи с API; данные на '+when+' могут быть устаревшими';
  if(currentFailures<2)return;
  document.querySelectorAll('.ups[data-ups]').forEach(function(u){
    var state=nutClassify('OL DATASTALE','reconnect.wait',parseFloat(u.querySelector('.charge').textContent));
    state.note='Не удалось обновить данные через API. Последнее успешное обновление: '+when+'. Показания могут быть устаревшими.';
    renderUps(u,state);
  });
  document.querySelectorAll('.node-state').forEach(function(el){el.className='node-state stale';el.textContent='НЕТ ОБНОВЛЕНИЯ'});
  updateFleetSummary(null);
}
function refreshCurrent(){
  var ticket=++currentSerial;
  return fetch('/nut-history?current=1').then(function(r){
    if(!r.ok)throw new Error('HTTP '+r.status);return r.json();
  }).then(function(payload){
    if(ticket!==currentSerial)return;
    currentFailures=0;lastCurrentSuccess=Date.now();
    (payload.samples||[]).forEach(function(sample){applySample(sample,payload.server_time,payload.stale_after)});
    renderNodes(payload.nodes||[],payload.server_time,payload.stale_after);
    var date=document.querySelector('.date');if(date)date.textContent=new Date().toLocaleString('ru-RU');
    var live=document.getElementById('live-status');
    if(live)live.textContent='Обновлено '+new Date().toLocaleTimeString('ru-RU');
  }).catch(function(){if(ticket===currentSerial)markCurrentUnavailable()});
}
function setupJournal(){
  var main=document.querySelector('main');if(!main)return null;
  var currentUps=new URLSearchParams(location.search).get('host')||'';
  var suffix=currentUps?'&ups='+encodeURIComponent(currentUps):'';
  var section=document.createElement('section');section.className='panel telegram-log journal-panel';
  section.innerHTML='<div class="history-head"><h2>Журнал</h2><label id="delivery-filter-wrap" hidden>Статус <select id="delivery-filter"><option value="">Все</option><option value="sent">Доставлено</option><option value="failed">Ошибка</option><option value="pending">В очереди</option><option value="sending">Отправляется</option><option value="skipped">Пропущено</option></select></label></div>'+
    '<div class="range-switch journal-tabs" role="group" aria-label="Тип журнала"><button type="button" data-tab="events" aria-pressed="true">События</button><button type="button" data-tab="telegram" aria-pressed="false">Telegram</button></div>'+
    '<div id="events-view"><div class="chart-status" role="status">Загрузка…</div><div class="delivery-list"><table class="delivery-table events-table"><thead><tr><th>Время</th><th>Узел</th><th>ИБП</th><th>Событие</th></tr></thead><tbody class="events-body"></tbody></table></div></div>'+
    '<div id="telegram-view" hidden><div class="chart-status" role="status">Загрузка…</div><div class="delivery-list"><table class="delivery-table"><thead><tr><th>Время</th><th>ИБП</th><th>Событие</th><th>Сообщение</th><th>Статус</th><th>Дубли</th><th>Результат</th></tr></thead><tbody class="delivery-body"></tbody></table></div></div>';
  main.insertBefore(section,document.querySelector('footer'));
  var eventsBody=section.querySelector('.events-body'),deliveryBody=section.querySelector('.delivery-body');
  var eventsStatus=section.querySelector('#events-view .chart-status'),deliveryStatus=section.querySelector('#telegram-view .chart-status');
  var filter=section.querySelector('#delivery-filter'),filterWrap=section.querySelector('#delivery-filter-wrap'),latest=[];
  var eventsSerial=0,deliveriesSerial=0;
  var labels={sent:'Доставлено',failed:'Ошибка',pending:'В очереди',sending:'Отправляется',skipped:'Пропущено'};
  function cell(row,label,value,css){
    var td=row.insertCell();td.dataset.label=label;td.textContent=value;
    if(css)td.className=css;return td;
  }
  function empty(body,columns){
    var row=body.insertRow(),td=row.insertCell();td.colSpan=columns;td.textContent='Записей пока нет';
  }
  function drawDeliveries(){
    var list=latest.filter(function(item){return !filter.value||item.status===filter.value});
    deliveryBody.textContent='';
    if(!list.length){empty(deliveryBody,7);return}
    list.forEach(function(item){
      var row=deliveryBody.insertRow();row.className='delivery-'+item.status;
      cell(row,'Время',new Date(item.ts*1000).toLocaleString('ru-RU'));
      cell(row,'ИБП',item.ups||'Ручная проверка');cell(row,'Событие',item.event_type);
      cell(row,'Сообщение',item.title);cell(row,'Статус',labels[item.status]||item.status,'delivery-status '+item.status);
      cell(row,'Дубли',item.duplicates?'подавлено: '+item.duplicates:'—');
      cell(row,'Результат',item.error||(item.http_code?'HTTP '+item.http_code:'—'));
    });
  }
  function loadEvents(){
    var ticket=++eventsSerial;
    return fetch('/nut-history?journal=1&limit=100'+suffix,{cache:'no-store'}).then(function(r){
      if(!r.ok)throw new Error('HTTP '+r.status);return r.json();
    }).then(function(payload){
      if(ticket!==eventsSerial)return;
      var events=payload.events||[];eventsBody.textContent='';
      if(!events.length)empty(eventsBody,4);
      events.forEach(function(item){
        var row=eventsBody.insertRow();cell(row,'Время',new Date(item.ts*1000).toLocaleString('ru-RU'));
        cell(row,'Узел',item.node);cell(row,'ИБП',item.ups);cell(row,'Событие',item.type);
      });
      eventsStatus.hidden=true;
    }).catch(function(){if(ticket===eventsSerial){eventsStatus.hidden=false;eventsStatus.textContent='Не удалось загрузить журнал событий'}});
  }
  function loadDeliveries(){
    var ticket=++deliveriesSerial;
    return fetch('/nut-history?telegram=1&limit=50'+suffix,{cache:'no-store'}).then(function(r){
      if(!r.ok)throw new Error('HTTP '+r.status);return r.json();
    }).then(function(payload){if(ticket!==deliveriesSerial)return;latest=payload.notifications||[];deliveryStatus.hidden=true;drawDeliveries()})
      .catch(function(){if(ticket===deliveriesSerial){deliveryStatus.hidden=false;deliveryStatus.textContent='Не удалось загрузить журнал Telegram'}});
  }
  function load(){return Promise.all([loadEvents(),loadDeliveries()])}
  section.querySelectorAll('[data-tab]').forEach(function(button){
    button.addEventListener('click',function(){
      var telegram=button.dataset.tab==='telegram';
      section.querySelector('#events-view').hidden=telegram;section.querySelector('#telegram-view').hidden=!telegram;
      filterWrap.hidden=!telegram;
      section.querySelectorAll('[data-tab]').forEach(function(b){b.setAttribute('aria-pressed',String(b===button))});
    });
  });
  filter.addEventListener('change',drawDeliveries);load();
  return load;
}
function setupMaintenance(){
  if(!document.getElementById('node-list'))return;
  var section=document.createElement('section');section.className='panel maintenance-panel';section.id='maintenance';
  section.innerHTML='<div class="section-title"><h2>Резервное копирование</h2><span>Конфигурация и история</span></div>'+
    '<p class="maintenance-note">Архив содержит пароли и токены — храните его как секрет. Восстановление возможно только из подписанного архива этого сервера и перезапустит службы панели.</p>'+
    '<div class="maintenance-actions"><button type="button" class="maintenance-button" id="backup-now">Скачать резервную копию</button><button type="button" class="maintenance-button restore" id="restore-now">Восстановить из архива</button><input id="restore-file" type="file" accept=".nutbackup,application/octet-stream" hidden></div>'+
    '<div class="maintenance-status" id="maintenance-status" role="status" aria-live="polite"></div>';
  document.querySelector('main').insertBefore(section,document.querySelector('footer'));
  var backup=section.querySelector('#backup-now'),restore=section.querySelector('#restore-now'),file=section.querySelector('#restore-file'),status=section.querySelector('#maintenance-status');
  function busy(value){backup.disabled=value;restore.disabled=value}
  function show(text,kind){status.textContent=text;status.className='maintenance-status '+(kind||'')}
  function token(){return fetch('/nut-maintenance',{cache:'no-store'}).then(function(r){if(!r.ok)throw new Error('HTTP '+r.status);return r.json()}).then(function(p){return p.csrf})}
  function responseError(r){return r.json().then(function(p){throw new Error(p&&p.error?p.error:'HTTP '+r.status)},function(){throw new Error('HTTP '+r.status)})}
  function error(err){console.error(err);show((err&&err.message?err.message:'Операция не выполнена')+'. Проверьте журнал nut-login и состояние служб.','error');busy(false)}
  backup.addEventListener('click',function(){
    busy(true);show('Создаю согласованный архив…');
    token().then(function(csrf){return fetch('/nut-backup',{method:'POST',headers:{'X-NUT-CSRF':csrf}})}).then(function(r){
      if(!r.ok)return responseError(r);
      var disposition=r.headers.get('Content-Disposition')||'',match=disposition.match(/filename="([^"]+)"/);
      return r.blob().then(function(blob){return {blob:blob,name:match?match[1]:'nut-backup.nutbackup'}});
    }).then(function(result){
      var url=URL.createObjectURL(result.blob),link=document.createElement('a');link.href=url;link.download=result.name;document.body.appendChild(link);link.click();link.remove();
      setTimeout(function(){URL.revokeObjectURL(url)},1000);show('Архив создан и передан браузеру. Сохраните его в защищённом месте.','success');busy(false);
    }).catch(error);
  });
  restore.addEventListener('click',function(){file.click()});
  file.addEventListener('change',function(){
    var selected=file.files[0];if(!selected)return;
    if(!window.confirm('Восстановить конфигурацию и историю из «'+selected.name+'»? Текущее состояние будет сохранено в pre-restore-копии, а службы перезапущены.')){file.value='';return}
    busy(true);show('Загружаю и проверяю архив…');
    token().then(function(csrf){return fetch('/nut-restore',{method:'POST',headers:{'X-NUT-CSRF':csrf,'Content-Type':'application/octet-stream'},body:selected})}).then(function(r){
      if(!r.ok)return responseError(r);return r.json();
    }).then(function(){
      var attempts=0;show('Восстановление запущено. Панель временно может быть недоступна…');
      function poll(){
        attempts++;
        fetch('/nut-maintenance',{cache:'no-store'}).then(function(r){
          if(r.status===401){location.assign('/');return null}
          if(!r.ok)throw new Error('HTTP '+r.status);return r.json();
        }).then(function(payload){
          if(!payload)return;
          var state=payload.status||{};
          if(state.state==='error'){show('Ошибка восстановления: '+(state.message||'подробности в журнале'),'error');busy(false);return}
          if(state.state==='success'){show('Восстановление завершено. Открываю панель…','success');setTimeout(function(){location.assign('/')},1500);return}
          if(attempts>=100){show('Восстановление выполняется дольше обычного. Проверьте systemctl status nut-web-restore.','error');busy(false);return}
          setTimeout(poll,3000);
        }).catch(function(){
          if(attempts>=100){show('Нет ответа от панели. Проверьте systemctl status nut-web-restore.','error');busy(false);return}
          setTimeout(poll,3000);
        });
      }
      setTimeout(poll,2000);
    }).catch(error);
    file.value='';
  });
}
var journalReload=setupJournal();
setupMaintenance();
function refreshAll(){
  refreshCurrent();
  document.querySelectorAll('.ups[data-ups]').forEach(function(u){if(u.historyReload)u.historyReload()});
  if(journalReload)journalReload();
}
var refreshLink=document.getElementById('refresh-now');
if(refreshLink)refreshLink.addEventListener('click',function(event){event.preventDefault();refreshAll()});
updateFleetSummary(null);
refreshCurrent();
var n=10;
setInterval(function(){
  if(--n<=0){if(!document.hidden)refreshCurrent();n=10}
  document.getElementById('t').textContent=n;
},1000);
setInterval(function(){
  if(document.hidden)return;
  document.querySelectorAll('.ups[data-ups]').forEach(function(u){if(u.historyReload)u.historyReload()});
},60000);
function freshJournal(){if(!document.hidden&&journalReload)journalReload()}
setInterval(freshJournal,10000);
document.addEventListener('visibilitychange',freshJournal);
window.addEventListener('focus',freshJournal);
document.addEventListener('click',function(e){if(e.target.closest('[data-tab],#refresh-now'))freshJournal()});
</script>
<script>
(function(){
  var names={ups:{},node:{}},editor=null;
  function label(kind,key){return (names[kind]||{})[key]}
  function put(el,key,kind){
    var text=label(kind,key)||el.dataset.original;
    if(el.textContent!==text)el.textContent=text;
  }
  function apply(){
    document.querySelectorAll('.ups[data-ups]').forEach(function(u){
      var el=u.querySelector('.name a')||u.querySelector('.name');
      if(!el)return;
      if(!el.dataset.original)el.dataset.original=el.textContent;
      put(el,u.dataset.ups,'ups');
    });
    document.querySelectorAll('.node-host, td').forEach(function(el){
      if(!el.dataset.original){
        var raw=el.textContent;
        if(el.tagName==='TD'&&!label('ups',raw)&&!label('node',raw))return;
        el.dataset.original=raw;
      }
      put(el,el.dataset.original,label('ups',el.dataset.original)?'ups':'node');
    });
    fill();
  }
  function save(kind,key,value,status){
    status.textContent='Сохраняю…';
    fetch('/nut-maintenance',{cache:'no-store'}).then(function(r){return r.json()}).then(function(p){
      return fetch('/nut-ups',{method:'POST',headers:{'X-NUT-CSRF':p.csrf,'Content-Type':'application/json'},body:JSON.stringify({action:'name_set',kind:kind,key:key,label:value})});
    }).then(function(r){return r.json().then(function(p){if(!r.ok)throw new Error(p.error||'HTTP '+r.status);return p})})
      .then(function(p){status.textContent=p.message;load()}).catch(function(e){status.textContent=e.message});
  }
  function fill(){
    if(!editor)return;
    var items=[];
    document.querySelectorAll('.ups[data-ups]').forEach(function(u){items.push(['ups',u.dataset.ups])});
    document.querySelectorAll('.node-host').forEach(function(n){items.push(['node',n.dataset.original])});
    items.forEach(function(item){
      var id=item[0]+':'+item[1];
      if([].some.call(editor.children,function(c){return c.dataset.id===id}))return;
      var row=document.createElement('p'),input=document.createElement('input'),button=document.createElement('button'),status=document.createElement('span');
      row.dataset.id=id;
      row.textContent=(item[0]==='ups'?'ИБП ':'Узел ')+item[1]+' ';
      input.value=label(item[0],item[1])||'';input.maxLength=60;input.placeholder='Что питает, например: Серверная стойка';
      input.style.cssText='width:min(360px,100%);padding:10px;margin:4px 8px 4px 0;border-radius:8px;border:1px solid var(--t-line);background:var(--t-bg);color:var(--t-text)';
      button.type='button';button.className='maintenance-button';button.textContent='Сохранить';
      button.addEventListener('click',function(){save(item[0],item[1],input.value.trim(),status)});
      row.appendChild(input);row.appendChild(button);row.appendChild(status);editor.appendChild(row);
    });
  }
  function load(){
    fetch('/nut-names',{cache:'no-store'}).then(function(r){if(!r.ok)throw 0;return r.json()}).then(function(p){
      names={ups:p.ups||{},node:p.node||{}};apply();
      try{localStorage.setItem('nut-names',JSON.stringify(names))}catch(e){}
    }).catch(function(){});
  }
  var bar=document.querySelector('.bar-ux');
  if(bar){
    var box=document.createElement('section');box.className='panel';box.dataset.own='admin';
    box.innerHTML='<h2 style="font-weight:400">Названия</h2><p class="maintenance-note">Что питает ИБП или где стоит узел. Пустое поле возвращает исходное имя.</p><div></div>';
    var main=document.querySelector('main');
    main.insertBefore(box,document.querySelector('footer'));
    box.hidden=true;editor=box.lastChild;
  }
  try{names=JSON.parse(localStorage.getItem('nut-names'))||names}catch(e){}
  new MutationObserver(apply).observe(document.querySelector('main'),{childList:true,subtree:true,characterData:true});
  apply();load();setInterval(load,30000);
})();
</script>
</body>
</html>
HTML_ONE
chmod 644 /etc/nut/upsstats.html /etc/nut/upsstats-single.html

cat > /usr/local/bin/nut-metrics.py <<'METRICS'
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
METRICS
cat > /usr/local/bin/nut-notify.py <<'NOTIFY'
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
NOTIFY
cat > /usr/local/bin/nut-telegram.sh <<'TG'
#!/bin/bash
if [ "$(id -u)" -eq 0 ]; then
  exec runuser -u nut -- /usr/bin/python3 /usr/local/bin/nut-notify.py "$@"
fi
exec /usr/bin/python3 /usr/local/bin/nut-notify.py "$@"
TG
cat > /usr/local/bin/nut-log.py <<'LOG'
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
LOG
cat > /usr/local/bin/nut-login.py <<'LOGIN'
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
:root{--t-ok:#5fd06a;--t-bad:#ec6a6a;--t-line:#243442;--t-text:#f5f5f5;--t-warn:#f0b64e;--t-chart:#1d2a39;--t-bg:#0e1621;--t-muted:#8a9bab;--t-panel:#17212b;--t-track:#242f3d;--t-panel2:#17212b;--t-glow:#0e1621;--t-warnline:#7a6230;--t-bar:#0e1621;--t-link:#6ab2f2;--t-button:#2b5278;color-scheme:dark}
html[data-theme="light"]{--t-ok:#2e8b3e;--t-bad:#cc3d3d;--t-line:#dfe5ea;--t-text:#111b21;--t-warn:#a86400;--t-chart:#f3f6f9;--t-bg:#eef1f4;--t-muted:#6d7f8f;--t-panel:#ffffff;--t-track:#e4e9ee;--t-panel2:#ffffff;--t-glow:#eef1f4;--t-warnline:#e6c27a;--t-bar:#eef1f4;--t-link:#1c75c9;--t-button:#2481cc;color-scheme:light}
html body{background:var(--t-bg);font-family:-apple-system,Roboto,"Segoe UI",sans-serif}
html .panel,html .ups,html .fleet-summary,html form{border:0;border-radius:12px;box-shadow:none;background:var(--t-panel)}
html .ups{border-left:4px solid var(--c)}
html button{border-radius:10px;border-color:var(--t-button);background:var(--t-button);color:#fff}
html .bar-ux button{background:transparent;border-color:transparent;color:var(--t-muted)}
html .bar-ux button[aria-pressed="true"]{background:var(--t-button);color:#fff}
html a{color:var(--t-link)}
html #theme-toggle{display:inline-grid;place-items:center;width:40px;height:40px;padding:0;border-radius:50%;cursor:pointer;border:1px solid var(--t-line);background:var(--t-panel);color:var(--t-text)}
</style>
<script>
(function(){
  var root=document.documentElement,theme='dark';
  try{theme=localStorage.getItem('nut-theme')||theme}catch(e){}
  root.dataset.theme=theme==='light'?'light':'dark';
  document.addEventListener('DOMContentLoaded',function(){
    var header=document.querySelector('header');
    if(!header)return;
    var button=document.createElement('button');
    button.type='button';button.id='theme-toggle';
    var svg='<svg width="20" height="20" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" aria-hidden="true">';
    var sun=svg+'<circle cx="12" cy="12" r="4"/><path d="M12 2v2M12 20v2M4 12H2M22 12h-2M5 5l1.5 1.5M17.5 17.5 19 19M19 5l-1.5 1.5M6.5 17.5 5 19"/></svg>';
    var moon=svg+'<path d="M21 13A9 9 0 1 1 11 3a7 7 0 0 0 10 10z"/></svg>';
    function draw(){
      var light=root.dataset.theme==='light';
      button.innerHTML=light?moon:sun;
      button.title=light?'Тёмная тема':'Светлая тема';
      button.setAttribute('aria-label',button.title);
    }
    button.addEventListener('click',function(){
      root.dataset.theme=root.dataset.theme==='light'?'dark':'light';
      try{localStorage.setItem('nut-theme',root.dataset.theme)}catch(e){}
      draw();
    });
    draw();
    header.appendChild(button);
  });
})();
</script>
<style>
body{margin:0;min-height:100vh;display:grid;place-items:center;font:16px system-ui,sans-serif;color:var(--t-text);background:radial-gradient(circle at 50% 0,var(--t-glow),var(--t-bg) 65%)}
form{width:min(340px,88vw);padding:32px;background:var(--t-panel);border:1px solid var(--t-line);border-top:3px solid var(--t-ok);border-radius:24px;box-shadow:0 24px 60px #0007}
h1{font-weight:300;margin:0 0 20px;text-align:center}
label{display:block;color:var(--t-muted);font-size:14px;margin-top:14px}
input,button{box-sizing:border-box;width:100%;padding:12px;margin-top:6px;border-radius:10px;font:inherit}
input{background:var(--t-bg);color:var(--t-text);border:1px solid var(--t-line)}
input:focus{outline:2px solid var(--t-ok)}
button{margin-top:22px;border:0;background:var(--t-ok);color:var(--t-bg);font-weight:600;cursor:pointer}
p{color:var(--t-bad);text-align:center;margin:14px 0 0}
</style>
<form method="post" action="/nut-login"><h1>Мониторинг ИБП</h1>
<label>Логин<input name="user" autocomplete="username" required autofocus></label>
<label>Пароль<input name="password" type="password" autocomplete="current-password" required></label>
<button>Войти</button>ERR</form></html>"""

UPS_LOCK = __import__("threading").Lock()

UPDATE_URL = "https://raw.githubusercontent.com/lukomsky85/install-nut/main/install-nut.sh"
UPDATE_CACHE = {"checked": 0, "latest": "", "error": ""}


def update_status(force=False):
    # Только проверка: ничего не скачивается для запуска и не устанавливается.
    if os.path.exists("/etc/nut/no-update-check"):
        return {"latest": "", "error": "Проверка отключена файлом /etc/nut/no-update-check", "checked": 0}
    age = time.time() - UPDATE_CACHE["checked"]
    if age < 60 or (not force and age < (900 if UPDATE_CACHE["error"] else 3600)):
        return dict(UPDATE_CACHE)
    UPDATE_CACHE["checked"] = int(time.time())
    try:
        with __import__("urllib.request").request.urlopen(UPDATE_URL, timeout=5) as response:
            head = response.read(4096).decode("utf-8", errors="ignore")
        found = next((line[9:-1] for line in head.splitlines()
                      if line.startswith('VERSION="') and line.endswith('"')), "")
        if not found or not all(part.isdigit() for part in found.split(".")):
            raise ValueError("в файле нет номера версии")
        UPDATE_CACHE.update(latest=found, error="")
    except (OSError, ValueError) as exc:
        UPDATE_CACHE["error"] = "GitHub недоступен: " + str(getattr(exc, "reason", exc))[:120]
    return dict(UPDATE_CACHE)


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
        if self.path in ("/nut-update", "/nut-update?force=1"):
            if not self.valid():
                return self.send(401)
            return self.send(200, json.dumps(update_status(self.path.endswith("force=1")), ensure_ascii=False),
                             content_type="application/json; charset=utf-8")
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
LOGIN
cat > /usr/local/sbin/nut-web-maintenance.py <<'MAINTENANCE_PY'
#!/usr/bin/env python3
"""Root helper: только подписанные резервные копии панели NUT."""
import fcntl
import hashlib
import hmac
import json
import os
import re
import secrets
import shlex
import shutil
import subprocess
import sys
import tarfile
import tempfile
import time
from pathlib import Path, PurePosixPath

WORK = Path("/var/lib/nut-maintenance")
KEY_FILE = Path("/etc/nut/maintenance.key")
INSTALLER = Path("/usr/local/sbin/nut-dashboard-installer")
DOWNLOAD = WORK / "nut-backup.nutbackup"
UPLOAD = WORK / "restore-upload.nutbackup"
STATUS = WORK / "status.json"
MAGIC = b"NUTWEB1\n"
MAX_FILES = 4000
MAX_UNPACKED = 256 * 1024 * 1024


def write_status(state, message=""):
    temporary = WORK / f".status-{os.getpid()}.tmp"
    with open(temporary, "w", encoding="utf-8") as handle:
        json.dump({"state": state, "message": message[:1000], "ts": int(time.time())}, handle, ensure_ascii=False)
    os.chmod(temporary, 0o640)
    os.replace(temporary, STATUS)


def read_key(path=KEY_FILE):
    path = Path(path)
    try:
        key = path.read_bytes()
    except FileNotFoundError:
        fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        key = secrets.token_bytes(32)
        with os.fdopen(fd, "wb") as handle:
            handle.write(key)
    if len(key) < 32:
        raise RuntimeError(f"Некорректный ключ подписи: {path}")
    return key


def write_container(payload, destination, key_path=KEY_FILE):
    """Упаковывает tar.gz с HMAC, не раскрывая ключ веб-процессу."""
    destination = Path(destination)
    digest = hmac.new(read_key(key_path), digestmod=hashlib.sha256)
    with open(payload, "rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    temporary = destination.with_name(f".{destination.name}.{os.getpid()}.tmp")
    try:
        with open(temporary, "wb") as target, open(payload, "rb") as source:
            target.write(MAGIC + digest.hexdigest().encode("ascii") + b"\n")
            shutil.copyfileobj(source, target, 1024 * 1024)
        os.chmod(temporary, 0o640)
        os.replace(temporary, destination)
    finally:
        if temporary.exists():
            temporary.unlink()


def verify_container(source, destination, key_path=KEY_FILE):
    """Проверяет HMAC и выписывает только tar.gz payload."""
    digest = hmac.new(read_key(key_path), digestmod=hashlib.sha256)
    temporary = Path(str(destination) + f".{os.getpid()}.tmp")
    try:
        with open(source, "rb") as handle, open(temporary, "wb") as target:
            header = handle.read(len(MAGIC) + 65)
            expected = MAGIC
            if not header.startswith(expected) or len(header) != len(expected) + 65 or not header.endswith(b"\n"):
                raise RuntimeError("Это не архив панели NUT")
            signature = header[len(MAGIC):-1]
            try:
                signature.decode("ascii")
                bytes.fromhex(signature.decode("ascii"))
            except (UnicodeError, ValueError) as exc:
                raise RuntimeError("Некорректная подпись архива") from exc
            for chunk in iter(lambda: handle.read(1024 * 1024), b""):
                digest.update(chunk)
                target.write(chunk)
            if not hmac.compare_digest(signature.decode("ascii"), digest.hexdigest()):
                raise RuntimeError("Подпись архива не совпадает; файл изменён или создан другим сервером")
        os.chmod(temporary, 0o600)
        os.replace(temporary, destination)
    finally:
        if temporary.exists():
            temporary.unlink()


def safe_extract(payload, destination):
    """Запрещает ссылки и traversal; сохраняет владельцев и обычные права файлов."""
    with tarfile.open(payload, "r:gz") as archive:
        members = archive.getmembers()
        if len(members) > MAX_FILES:
            raise RuntimeError("Слишком много файлов в архиве")
        total = 0
        for member in members:
            name = PurePosixPath(member.name)
            if not member.name or name.is_absolute() or ".." in name.parts:
                raise RuntimeError("Небезопасный путь в архиве")
            if not (member.isfile() or member.isdir()):
                raise RuntimeError("Ссылки и специальные файлы в архиве запрещены")
            total += member.size
            if total > MAX_UNPACKED:
                raise RuntimeError("Распакованный архив превышает 256 МиБ")
        if hasattr(tarfile, "tar_filter"):
            archive.extractall(destination, filter="tar")
        else:
            # Все member уже проверены выше; ссылки и специальные файлы запрещены.
            archive.extractall(destination)
        # Подписанный архив этого сервера должен сохранять root:nut и group-read:
        # иначе upsd не сможет прочитать upsd.users/upsd.conf. Special bits запрещаем.
        for member in reversed(members):
            target = destination.joinpath(*PurePosixPath(member.name).parts)
            mode = 0o755 if member.mode is None else member.mode
            os.chmod(target, mode & 0o777)


def run_installer(action, source):
    log_path = "/var/log/nut-web-maintenance.log"
    with open(log_path, "ab", buffering=0) as log:
        result = subprocess.run(
            [str(INSTALLER), action, str(source)],
            stdout=log, stderr=subprocess.STDOUT, timeout=300, check=False,
        )
    os.chmod(log_path, 0o600)
    if result.returncode:
        raise RuntimeError(f"Установщик {action} завершился с кодом {result.returncode}; см. {log_path}")


def create_signed_backup():
    temporary = Path(tempfile.mkdtemp(prefix="nut-web-backup-", dir="/root"))
    try:
        source = temporary / "source"
        run_installer("backup", source)
        # Ключ подписи не покидает сервер: иначе скачанный архив позволил бы подделывать новые.
        (source / "nut" / "maintenance.key").unlink(missing_ok=True)
        payload = temporary / "payload.tar.gz"
        with tarfile.open(payload, "w:gz") as archive:
            archive.dereference = True
            for child in source.iterdir():
                archive.add(child, arcname=child.name, recursive=True)
        write_container(payload, DOWNLOAD)
    finally:
        shutil.rmtree(temporary, ignore_errors=True)


def restore_signed_backup():
    # nut-login должен успеть отправить HTTP 202 до того, как installer остановит службу.
    time.sleep(2)
    if not UPLOAD.is_file():
        raise RuntimeError("Загруженный архив не найден")
    temporary = Path(tempfile.mkdtemp(prefix="nut-web-restore-", dir="/root"))
    try:
        payload = temporary / "payload.tar.gz"
        verify_container(UPLOAD, payload)
        source = temporary / "source"
        source.mkdir()
        safe_extract(payload, source)
        if not (source / "manifest.txt").is_file() or not (source / "nut-history").is_dir():
            raise RuntimeError("В архиве отсутствует manifest.txt или nut-history")
        run_installer("restore", source)
        try:
            UPLOAD.unlink()
        except FileNotFoundError:
            pass
    finally:
        shutil.rmtree(temporary, ignore_errors=True)


HOSTS = Path("/etc/nut/hosts.conf")
UPSMON = Path("/etc/nut/upsmon.conf")
UPS_BACKUPS = Path("/root/nut-ups-backup")
UPS_REQUEST = WORK / "ups-request.json"
UPS_RESULT = WORK / "ups-result.json"
UPSCONF = Path("/etc/nut/ups.conf")
NUTCONF = Path("/etc/nut/nut.conf")
USERS = Path("/etc/nut/upsd.users")
DRIVERS = {"usbhid-ups", "nutdrv_qx", "blazer_usb", "richcomm_usb", "tripplite_usb", "bcmxcp_usb", "riello_usb"}


def sections(text):
    found = {}
    for part in re.split(r"(?m)^(?=\s*\[)", text):
        head = re.match(r"\s*\[([^\]]+)\]", part)
        if head:
            found[head[1]] = {k: (a or b).lower() for k, a, b in re.findall(
                r'(?m)^[ \t]*(\w+)[ \t]*=[ \t]*(?:"([^"\n]*)"|([^\s#"]+))[ \t]*(?:#.*)?$', part)}
    return found


def scan():
    out = subprocess.run(["nut-scanner", "-U", "-q"], capture_output=True, text=True, timeout=40).stdout
    used = {(c.get("vendorid"), c.get("productid")) for c in sections(UPSCONF.read_text(encoding="utf-8")).values()}
    devices = []
    for cfg in sections(out).values():
        vendor, product = cfg.get("vendorid", ""), cfg.get("productid", "")
        if cfg.get("driver") in DRIVERS and re.fullmatch(r"[0-9a-f]{4}", vendor) and re.fullmatch(r"[0-9a-f]{4}", product):
            devices.append({"driver": cfg["driver"], "vendorid": vendor, "productid": product,
                            "product": cfg.get("product", "")[:60], "used": (vendor, product) in used})
    return devices


def reload_drivers(name=None):
    subprocess.run(["systemctl", "restart", "nut-driver-enumerator"], check=True, timeout=30)
    if name:
        subprocess.run(["systemctl", "restart", "nut-driver@" + name], check=True, timeout=30)
    subprocess.run(["systemctl", "restart", "nut-server"], check=True, timeout=20)
    if name:
        for _ in range(10):
            if not subprocess.run(["upsc", name + "@localhost", "ups.status"], capture_output=True, timeout=5).returncode:
                break
            time.sleep(2)
        else:
            raise subprocess.SubprocessError("driver")
    restart_monitor()


def local_login():
    for line in UPSMON.read_text(encoding="utf-8").splitlines():
        fields = line.split()
        if len(fields) >= 5 and fields[0] == "MONITOR" and not is_remote(fields[1]):
            return fields[3], fields[4], None
    text = USERS.read_text(encoding="utf-8")
    block = re.search(r'(?ms)^\s*\[monuser\](.*?)(?=^\s*\[|\Z)', text)
    if block:
        found = re.search(r'(?m)^\s*password\s*=\s*"?([A-Za-z0-9._-]+)"?\s*$', block[1])
        if not found:
            raise ValueError("Не удалось прочитать пароль monuser")
        return "monuser", found[1], None
    password = secrets.token_hex(16)
    return "monuser", password, text + f"\n[monuser]\n    password = {password}\n    upsmon secondary\n"


def local_action(request):
    action = request.get("action")
    text = UPSCONF.read_text(encoding="utf-8")
    if action == "scan":
        return {"devices": scan(), "local": [n for n in sections(text) if f"[{n}]\n# nut-panel" in text]}
    name = check_field(request.get("name"), r"[A-Za-z0-9_-]{1,32}", "имя ИБП")
    target = name + "@localhost"
    if action == "remove_local":
        if f"[{name}]\n# nut-panel" not in text:
            raise ValueError("Через панель удаляются только добавленные ею ИБП")
        changes = {UPSCONF: re.sub(rf"(?ms)^\[{name}\]\n# nut-panel.*?(?=^\s*\[|\Z)", "", text)}
        for path in (HOSTS, UPSMON):
            lines = path.read_text(encoding="utf-8").splitlines(True)
            changes[path] = "".join(l for l in lines if l.split()[:2] != ["MONITOR", target])
        apply_change(changes, reload_drivers, reload_drivers)
        return {"message": "Удалён " + target}
    if not re.search(r'(?m)^\s*MODE\s*=\s*"?(standalone|netserver)', NUTCONF.read_text(encoding="utf-8")):
        raise ValueError("В nut.conf нужен MODE=standalone или netserver")
    if name in sections(text) or any(t == target for p in (HOSTS, UPSMON) for t, _ in monitored(p)):
        raise ValueError("Это имя уже занято")
    title = check_field(request.get("title"), r'[^"\\#\x00-\x1f\x7f\x85\u2028\u2029]{1,60}', "название")
    subdriver = check_field(request.get("subdriver", ""), r"(cypress)?", "subdriver")
    device = next((d for d in scan() if (d["vendorid"], d["productid"]) == (request.get("vendorid"), request.get("productid"))), None)
    if not device:
        raise ValueError("Устройство не найдено")
    if device["used"]:
        raise ValueError("Такое устройство уже настроено; одинаковые ИБП добавьте вручную")
    block = (f"[{name}]\n# nut-panel\n    driver = {device['driver']}\n    port = auto\n"
             f"    vendorid = {device['vendorid']}\n    productid = {device['productid']}\n")
    if subdriver and device["driver"] == "nutdrv_qx":
        block += "    subdriver = cypress\n"
    user, password, users = local_login()
    changes = {UPSCONF: text.rstrip("\n") + "\n\n" + block}
    if users:
        changes[USERS] = users
    for path, line in ((HOSTS, f'MONITOR {target} "{title}"'), (UPSMON, f"MONITOR {target} 0 {user} {password} secondary")):
        changes[path] = path.read_text(encoding="utf-8").rstrip("\n") + "\n" + line + "\n"
    apply_change(changes, lambda: reload_drivers(name), reload_drivers)
    return {"message": "Подключён " + target}


def monitored(path):
    out = []
    for line in path.read_text(encoding="utf-8").splitlines():
        try:
            fields = shlex.split(line, comments=True)
        except ValueError:
            continue
        if len(fields) >= 2 and fields[0] == "MONITOR":
            out.append((fields[1], fields[2] if len(fields) > 2 else ""))
    return out


def is_remote(target):
    host = target.partition("@")[2].split(":")[0]
    return bool(host) and host != "localhost" and not host.startswith("127.")


def check_field(value, pattern, label):
    if not isinstance(value, str) or not re.fullmatch(pattern, value):
        raise ValueError("Некорректное поле: " + label)
    return value


def replace_file(path, text):
    info = path.stat()
    fd, temporary = tempfile.mkstemp(dir=path.parent, prefix=".nut-")
    with os.fdopen(fd, "w", encoding="utf-8") as handle:
        handle.write(text)
    os.chown(temporary, info.st_uid, info.st_gid)
    os.chmod(temporary, info.st_mode & 0o777)
    os.replace(temporary, path)


def restart_monitor():
    subprocess.run(["systemctl", "restart", "nut-monitor"], check=True, timeout=20)
    time.sleep(2)
    subprocess.run(["systemctl", "is-active", "--quiet", "nut-monitor"], check=True, timeout=5)


def apply_change(changes, restart=None, undo=None):
    UPS_BACKUPS.mkdir(mode=0o700, exist_ok=True)
    saved = Path(tempfile.mkdtemp(prefix=time.strftime("%Y%m%d-%H%M%S-"), dir=UPS_BACKUPS))
    old = {path: path.read_text(encoding="utf-8") for path in changes}
    for path in changes:
        shutil.copy2(path, saved / path.name)
    try:
        for path, text in changes.items():
            replace_file(path, text)
        (restart or restart_monitor)()
    except (OSError, subprocess.SubprocessError) as exc:
        for path, text in old.items():
            replace_file(path, text)
        try:
            (undo or restart_monitor)()
        except (OSError, subprocess.SubprocessError):
            pass
        raise ValueError("Службы NUT не запустились, изменения отменены") from exc


TGCONF = Path("/etc/nut/telegram.conf")
TG_RULES = {"TOKEN": (r"[0-9]{5,20}:[A-Za-z0-9_-]{20,100}", "токен"),
            "CHAT_ID": (r"-?[0-9]{1,20}|@[A-Za-z0-9_]{5,32}", "chat_id"),
            "PROXY": (r"(socks5h|socks5|http|https)://[A-Za-z0-9._~%+=:@-]{3,200}", "прокси")}


def telegram_action(request):
    action = request.get("action")
    text = TGCONF.read_text(encoding="utf-8")
    if action == "tg_get":
        current = {}
        for line in text.splitlines():
            try:
                fields = shlex.split(line, comments=True)
            except ValueError:
                continue
            if fields and "=" in fields[0]:
                key, value = fields[0].split("=", 1)
                current[key] = value
        # Токен и пароль прокси в браузер не передаются.
        return {"token_set": bool(current.get("TOKEN")), "proxy_set": bool(current.get("PROXY")),
                "chat_id": current.get("CHAT_ID", "")}
    if action == "tg_test":
        if subprocess.run(["/usr/local/bin/nut-telegram.sh", "Проверка из панели"],
                          capture_output=True, timeout=60).returncode:
            raise ValueError("Сообщение не отправлено, смотрите Журнал → Telegram")
        return {"message": "Тестовое сообщение отправлено"}
    changes = {}
    for key, field in (("TOKEN", "token"), ("CHAT_ID", "chat_id"), ("PROXY", "proxy")):
        if request.get(field):
            changes[key] = check_field(request[field], *TG_RULES[key])
    if request.get("no_proxy"):
        changes["PROXY"] = ""
    lines = [l for l in text.splitlines() if l.split("=")[0].replace("export ", "").strip() not in changes]
    lines += [f'{key}="{value}"' for key, value in changes.items()]
    replace_file(TGCONF, "\n".join(lines) + "\n")
    return {"message": "Настройки сохранены"}


NAMES = Path("/etc/nut/display-names.json")


def set_name(request):
    kind = check_field(request.get("kind"), r"ups|node", "тип")
    key = check_field(request.get("key"), r"[A-Za-z0-9_.@:-]{1,128}", "идентификатор")
    label = check_field(str(request.get("label", "")).strip(), r"[^\x00-\x1f\x7f\x85\u2028\u2029]{0,60}", "название")
    try:
        names = json.loads(NAMES.read_text(encoding="utf-8"))
    except FileNotFoundError:
        names = {}
        NAMES.write_text("{}", encoding="utf-8")
    os.chmod(NAMES, 0o644)
    group = names.setdefault(kind, {})
    if label:
        group[key] = label
    else:
        group.pop(key, None)
    replace_file(NAMES, json.dumps(names, ensure_ascii=False, indent=1) + "\n")
    return {"message": "Название сохранено"}


def ups_action(request):
    action = request.get("action")
    if action == "name_set":
        return set_name(request)
    if action in ("tg_get", "tg_save", "tg_test"):
        return telegram_action(request)
    if action in ("scan", "add_local", "remove_local"):
        return local_action(request)
    if action == "list":
        return {"items": [t for t, _ in monitored(HOSTS) if is_remote(t)]}
    if action not in ("test", "add", "remove"):
        raise ValueError("Неизвестное действие")
    name = check_field(request.get("name"), r"[A-Za-z0-9_-]{1,32}", "имя ИБП")
    host = check_field(request.get("host"), r"[A-Za-z0-9][A-Za-z0-9.-]{0,252}", "адрес")
    target = f"{name}@{host}"
    if not is_remote(target):
        raise ValueError("Через панель управляются только удалённые ИБП")
    known = [t for path in (HOSTS, UPSMON) for t, _ in monitored(path)]
    if action == "remove":
        if target not in known:
            raise ValueError("Такого ИБП нет")
        changes = {}
        for path in (HOSTS, UPSMON):
            keep = []
            for line in path.read_text(encoding="utf-8").splitlines(True):
                fields = line.split()
                if not (len(fields) >= 2 and fields[0] == "MONITOR" and fields[1].strip('"') == target):
                    keep.append(line)
            changes[path] = "".join(keep)
        apply_change(changes)
        return {"message": "Удалён " + target}
    probe = subprocess.run(["upsc", target, "ups.status"], capture_output=True, text=True, timeout=10)
    if probe.returncode:
        raise ValueError("Нет связи с " + target)
    if action == "test":
        return {"message": "Связь есть, статус: " + probe.stdout.strip()[:40]}
    if target in known:
        raise ValueError("Этот ИБП уже добавлен")
    title = check_field(request.get("title"), r'[^"\\#\x00-\x1f\x7f\x85\u2028\u2029]{1,60}', "название")
    user = check_field(request.get("user"), r"[A-Za-z0-9._-]{1,32}", "пользователь NUT")
    password = check_field(request.get("password"), r"[A-Za-z0-9._-]{1,128}", "пароль NUT")
    changes = {}
    for path, line in ((HOSTS, f'MONITOR {target} "{title}"'),
                       (UPSMON, f"MONITOR {target} 0 {user} {password} secondary")):
        text = path.read_text(encoding="utf-8")
        changes[path] = text + ("" if text.endswith("\n") or not text else "\n") + line + "\n"
    apply_change(changes)
    return {"message": "Добавлен " + target}


def run_ups_request():
    try:
        fd = os.open(UPS_REQUEST, os.O_RDONLY | os.O_NOFOLLOW)
        with os.fdopen(fd, encoding="utf-8") as handle:
            request = json.loads(handle.read(4096))
        UPS_REQUEST.unlink()
        result = {"ok": True, **ups_action(request)}
        if request.get("action") in ("add", "remove", "add_local", "remove_local", "tg_save"):
            print(time.strftime("%F %T"), "UPS", request["action"], request.get("name"), request.get("host"),
                  "from", request.get("ip"), flush=True)
    except ValueError as exc:
        result = {"ok": False, "error": str(exc)}
    except (OSError, subprocess.SubprocessError, AttributeError):
        result = {"ok": False, "error": "Операция не выполнена, см. journalctl -u nut-web-ups"}
    fd, temporary = tempfile.mkstemp(dir=WORK, prefix=".ups-")
    with os.fdopen(fd, "w", encoding="utf-8") as handle:
        json.dump(result, handle, ensure_ascii=False)
    os.chmod(temporary, 0o640)
    os.replace(temporary, UPS_RESULT)


def main():
    if os.geteuid() == 0 and sys.argv[1:] == ["ups"]:
        with open(WORK / ".lock", "w") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            run_ups_request()
        return
    if os.geteuid() != 0 or len(sys.argv) != 2 or sys.argv[1] not in ("backup", "restore"):
        raise SystemExit("Запуск только root: backup или restore")
    action = sys.argv[1]
    WORK.mkdir(parents=True, exist_ok=True)
    os.chmod(WORK, 0o2770)
    with open(WORK / ".lock", "w") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError as exc:
            raise RuntimeError("Другая операция резервного копирования уже выполняется") from exc
        write_status("running", "Создание архива" if action == "backup" else "Восстановление")
        try:
            if action == "backup":
                create_signed_backup()
                write_status("success", "Архив создан")
            else:
                restore_signed_backup()
                write_status("success", "Восстановление завершено")
        except Exception as exc:
            write_status("error", str(exc))
            raise


if __name__ == "__main__":
    main()
MAINTENANCE_PY
install -m 755 "$0" /usr/local/sbin/nut-dashboard-installer
chmod 755 /usr/local/sbin/nut-web-maintenance.py
install -d -o root -g www-data -m 2770 /var/lib/nut-maintenance
cat > /etc/sudoers.d/nut-web-maintenance <<'SUDOERS'
www-data ALL=(root) NOPASSWD: /usr/bin/systemd-run --unit=nut-web-backup --service-type=oneshot --collect --wait /usr/local/sbin/nut-web-maintenance.py backup, /usr/bin/systemd-run --unit=nut-web-ups --service-type=oneshot --collect --wait /usr/local/sbin/nut-web-maintenance.py ups, /usr/bin/systemd-run --unit=nut-web-restore --service-type=oneshot --collect --no-block /usr/local/sbin/nut-web-maintenance.py restore
SUDOERS
chmod 440 /etc/sudoers.d/nut-web-maintenance
visudo -cf /etc/sudoers.d/nut-web-maintenance
chmod 755 /usr/local/bin/nut-telegram.sh /usr/local/bin/nut-log.py /usr/local/bin/nut-metrics.py /usr/local/bin/nut-notify.py
install -d -o nut -g www-data -m 2750 /var/lib/nut-history
for f in /var/lib/nut-history/*.db /var/lib/nut-history/*.db-wal /var/lib/nut-history/*.db-shm; do
  [ ! -e "$f" ] || { chown nut:www-data "$f"; chmod 660 "$f"; }
done
if [ ! -f /etc/nut/metrics.conf ]; then
  cat > /etc/nut/metrics.conf <<'METRICS_CONF'
NUT_POLL_INTERVAL=30
NUT_POLL_WORKERS=4
NUT_RETENTION_DAYS=35
NUT_EVENTS_RETENTION_DAYS=90
NUT_NOTIFY_RETENTION_DAYS=90
NUT_NOTIFY_MAX_ATTEMPTS=5
NUT_NOTIFY_RETRY_BASE=30
METRICS_CONF
fi
setkv /etc/nut/metrics.conf "NUT_POLL_WORKERS=4"
setkv /etc/nut/metrics.conf "NUT_EVENTS_RETENTION_DAYS=90"
setkv /etc/nut/metrics.conf "NUT_NOTIFY_RETENTION_DAYS=90"
setkv /etc/nut/metrics.conf "NUT_NOTIFY_MAX_ATTEMPTS=5"
setkv /etc/nut/metrics.conf "NUT_NOTIFY_RETRY_BASE=30"
chown root:root /etc/nut/metrics.conf
chmod 644 /etc/nut/metrics.conf

if [ ! -f /etc/nut/telegram.conf ]; then
  printf 'TOKEN=""\nCHAT_ID=""\nPROXY=""\n' > /etc/nut/telegram.conf
fi
chown root:nut /etc/nut/telegram.conf; chmod 640 /etc/nut/telegram.conf

[ -f /etc/nut/webauth.json ] || python3 /usr/local/bin/nut-login.py --setpass
chown root:www-data /etc/nut/webauth.json; chmod 640 /etc/nut/webauth.json
cat > /etc/systemd/system/nut-metrics.service <<'METRICS_UNIT'
[Unit]
Description=NUT server-side metrics collector
After=network.target nut-server.service
Wants=nut-server.service

[Service]
Type=simple
User=nut
Group=www-data
SupplementaryGroups=nut
EnvironmentFile=-/etc/nut/metrics.conf
ExecStart=/usr/bin/python3 /usr/local/bin/nut-metrics.py
Restart=on-failure
RestartSec=5
NoNewPrivileges=true
CapabilityBoundingSet=
PrivateTmp=true
PrivateDevices=true
ProtectHome=true
ProtectSystem=strict
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
RestrictSUIDSGID=true
LockPersonality=true
RestrictRealtime=true
RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6
UMask=0007
ReadWritePaths=/var/lib/nut-history

[Install]
WantedBy=multi-user.target
METRICS_UNIT
cat > /etc/systemd/system/nut-notify.service <<'NOTIFY_UNIT'
[Unit]
Description=NUT persistent Telegram notification worker
After=network.target
Wants=network-online.target

[Service]
Type=simple
User=nut
Group=www-data
SupplementaryGroups=nut
EnvironmentFile=-/etc/nut/metrics.conf
ExecStart=/usr/bin/python3 /usr/local/bin/nut-notify.py --worker
Restart=on-failure
RestartSec=5
NoNewPrivileges=true
CapabilityBoundingSet=
PrivateTmp=true
PrivateDevices=true
ProtectHome=true
ProtectSystem=strict
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
RestrictSUIDSGID=true
LockPersonality=true
RestrictRealtime=true
RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6
UMask=0007
ReadWritePaths=/var/lib/nut-history

[Install]
WantedBy=multi-user.target
NOTIFY_UNIT
cat > /etc/systemd/system/nut-login.service <<'UNIT'
[Unit]
Description=NUT web login
After=network.target
[Service]
User=www-data
EnvironmentFile=-/etc/nut/metrics.conf
ExecStart=/usr/bin/python3 /usr/local/bin/nut-login.py
Restart=on-failure
RestartSec=5
# NoNewPrivileges и RestrictSUIDSGID нельзя: нужны фиксированные sudo-команды maintenance.
PrivateTmp=true
PrivateDevices=true
ProtectHome=true
ProtectSystem=strict
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
LockPersonality=true
RestrictRealtime=true
RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6
UMask=0007
ReadWritePaths=/var/lib/nut-history /var/lib/nut-maintenance
[Install]
WantedBy=multi-user.target
UNIT
systemctl daemon-reload
systemctl enable nut-login nut-metrics nut-notify fcgiwrap.socket
systemctl start fcgiwrap.socket
systemctl restart nut-metrics nut-notify
systemctl restart nut-login

N=/etc/nginx/sites-available/nut
if [ -f "$N" ]; then
  echo "Конфиг nginx $N уже есть, оставляю его"
else
cat > "$N" <<'NGX'
server {
    listen __PORT__;
    server_name _;
    include /etc/nginx/nut-maintenance-locations.conf;
    location = /nut-auth {
        internal;
        proxy_pass http://127.0.0.1:8099/auth;
        proxy_pass_request_body off;
        proxy_set_header Content-Length "";
    }
    location = /nut-login   { proxy_pass http://127.0.0.1:8099; proxy_set_header X-Real-IP $remote_addr; }
    location = /nut-logout  { proxy_pass http://127.0.0.1:8099; }
    location = /nut-history { proxy_pass http://127.0.0.1:8099; }
    location @nutlogin { return 302 $scheme://$http_host/nut-login; }
    location = / {
        auth_request /nut-auth;
        error_page 401 = @nutlogin;
        include /etc/nginx/fastcgi_params;
        fastcgi_pass unix:/var/run/fcgiwrap.socket;
        fastcgi_param SCRIPT_FILENAME /usr/lib/cgi-bin/nut/upsstats.cgi;
    }
    location = /upsstats.cgi {
        auth_request /nut-auth;
        error_page 401 = @nutlogin;
        include /etc/nginx/fastcgi_params;
        fastcgi_pass unix:/var/run/fcgiwrap.socket;
        fastcgi_param SCRIPT_FILENAME /usr/lib/cgi-bin/nut/upsstats.cgi;
    }
    location = /cgi-bin/nut/upsstats.cgi {
        auth_request /nut-auth;
        error_page 401 = @nutlogin;
        include /etc/nginx/fastcgi_params;
        fastcgi_pass unix:/var/run/fcgiwrap.socket;
        fastcgi_param SCRIPT_FILENAME /usr/lib/cgi-bin/nut/upsstats.cgi;
    }
    location = /upsimage.cgi {
        auth_request /nut-auth;
        error_page 401 = @nutlogin;
        include /etc/nginx/fastcgi_params;
        fastcgi_pass unix:/var/run/fcgiwrap.socket;
        fastcgi_param SCRIPT_FILENAME /usr/lib/cgi-bin/nut/upsimage.cgi;
    }
    location = /cgi-bin/nut/upsimage.cgi {
        auth_request /nut-auth;
        error_page 401 = @nutlogin;
        include /etc/nginx/fastcgi_params;
        fastcgi_pass unix:/var/run/fcgiwrap.socket;
        fastcgi_param SCRIPT_FILENAME /usr/lib/cgi-bin/nut/upsimage.cgi;
    }
}
NGX
  sed -i "s/__PORT__/$PORT/" "$N"
  ln -sf "$N" /etc/nginx/sites-enabled/nut
fi

# Маршруты обслуживания; сессия и CSRF проверяются nut-login.py.
cat > /etc/nginx/nut-maintenance-locations.conf <<'NGX_MAINTENANCE'
location = /nut-maintenance { proxy_pass http://127.0.0.1:8099; }
location = /nut-backup { proxy_pass http://127.0.0.1:8099; proxy_read_timeout 180s; }
location = /nut-update { proxy_pass http://127.0.0.1:8099; }
location = /nut-names { proxy_pass http://127.0.0.1:8099; }
location = /nut-ups { proxy_pass http://127.0.0.1:8099; proxy_set_header X-Real-IP $remote_addr; proxy_read_timeout 160s; }
location = /nut-restore {
    client_max_body_size 128m;
    proxy_request_buffering off;
    proxy_pass http://127.0.0.1:8099;
}
NGX_MAINTENANCE
if ! grep -qF 'include /etc/nginx/nut-maintenance-locations.conf;' "$N"; then
  sed -i '/^[[:space:]]*server_name[[:space:]]/a\    include /etc/nginx/nut-maintenance-locations.conf;' "$N"
fi

# Защитные заголовки и ограничение перебора пароля применяются и при обновлении.
cat > /etc/nginx/nut-security-headers.conf <<'NGX_HEADERS'
add_header X-Content-Type-Options "nosniff" always;
add_header X-Frame-Options "DENY" always;
add_header Referrer-Policy "no-referrer" always;
add_header Content-Security-Policy "default-src 'self'; script-src 'self' 'unsafe-inline'; style-src 'self' 'unsafe-inline'; img-src 'self' data:; connect-src 'self'; font-src 'self'; object-src 'none'; base-uri 'none'; form-action 'self'; frame-ancestors 'none'" always;
NGX_HEADERS
if ! grep -qF 'include /etc/nginx/nut-security-headers.conf;' "$N"; then
  sed -i '/^[[:space:]]*server_name[[:space:]]/a\    include /etc/nginx/nut-security-headers.conf;' "$N"
fi
# Удаляем прежний nginx rate limit: в однострочном location он мог оказаться на уровне server.
# Теперь только приложение учитывает неудачные POST-попытки по реальному IP.
rm -f /etc/nginx/conf.d/nut-login-limit.conf
sed -i -E '/^[[:space:]]*#?[[:space:]]*limit_req[[:space:]]+zone=nut_login/d; /^[[:space:]]*limit_req_status[[:space:]]+429;/d' "$N"
sed -i -E 's#^([[:space:]]*)location = /nut-login[[:space:]]*\{[[:space:]]*proxy_pass http://127.0.0.1:8099;[[:space:]]*\}#\1location = /nut-login   { proxy_pass http://127.0.0.1:8099; proxy_set_header X-Real-IP $remote_addr; }#' "$N"
nginx -t
systemctl enable nginx
systemctl reload-or-restart nginx

M=/etc/nut/upsmon.conf
if grep -qE '^\s*NOTIFYCMD\s' "$M" && ! grep -qE '^\s*NOTIFYCMD\s+/usr/local/bin/nut-telegram.sh' "$M"; then
  echo "В upsmon.conf уже есть другой NOTIFYCMD, оставляю его"
elif ! grep -qE '^\s*NOTIFYCMD\s' "$M"; then
  echo "NOTIFYCMD /usr/local/bin/nut-telegram.sh" >> "$M"
fi
for e in ONBATT ONLINE LOWBATT COMMBAD COMMOK NOCOMM REPLBATT; do
  grep -qE "^\s*NOTIFYFLAG\s+$e\s" "$M" || echo "NOTIFYFLAG $e SYSLOG+EXEC" >> "$M"
done
systemctl try-restart nut-monitor || echo "Проверьте nut-monitor"

enable_ssl
printf '%s\n' "$VERSION" > "$VERSION_FILE"
chmod 644 "$VERSION_FILE"
trap - ERR
echo "Готово: NUT Web Dashboard $VERSION. Копии старых файлов: $BK"
echo "Проверка: sudo bash install-nut.sh check"
echo "Страница: https://IP_СЕРВЕРА:$PORT"
echo "Вручную: nut.conf, ups.conf, hosts.conf, upsd.users, MONITOR в upsmon.conf, telegram.conf, metrics.conf"

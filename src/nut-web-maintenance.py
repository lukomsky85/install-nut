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

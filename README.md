# NUT Web Dashboard

Веб-мониторинг ИБП на базе [Network UPS Tools](https://networkupstools.org/): современный интерфейс, вход по паролю, уведомления в Telegram и история отключений питания.

## Возможности

- Карточки всех ИБП: заряд, нагрузка, напряжения, температура, время работы
- Отдельная страница каждого ИБП
- Графики за последние 2 часа (хранятся в браузере, пишутся при открытой странице)
- Форма входа, сессия 12 часов
- Telegram: пропажа и возврат 220 В, низкий заряд, потеря связи, замена батареи
- Поддержка HTTP и SOCKS5 прокси для Telegram
- История отключений в SQLite
- Несколько ИБП: по USB или с других серверов NUT по сети

## Требования

- Ubuntu с systemd
- nginx (ставится скриптом)
- ИБП, поддерживаемый NUT

## Установка

```bash
sudo bash install-nut.sh
```

Другой порт (по умолчанию 8080):

```bash
sudo PORT=9090 bash install-nut.sh
```

Скрипт сохраняет копии прежних файлов в `/root/nut-backup-*`. Шаблоны и служебные скрипты перезаписываются. `ups.conf`, `hosts.conf`, `telegram.conf`, пароль и существующий конфиг `sites-available/nut` не меняются.

## Настройка

1. `/etc/nut/nut.conf`: задайте `MODE=standalone` или `MODE=netserver`.
2. `/etc/nut/ups.conf`: опишите ИБП (найти: `sudo nut-scanner -U`).

   ```ini
   [ups1]
       driver = usbhid-ups
       port = auto
   ```

3. `/etc/nut/hosts.conf`:

   ```
   MONITOR ups1@localhost "ИБП серверной"
   ```

4. `/etc/nut/upsd.users`:

   ```ini
   [monuser]
       password = СМЕНИТЕ_МЕНЯ
       upsmon secondary
   ```

5. `/etc/nut/upsmon.conf` (`1`, если ИБП питает этот сервер, иначе `0`):

   ```
   MONITOR ups1@localhost 1 monuser СМЕНИТЕ_МЕНЯ secondary
   ```

   Роли `primary` и `secondary` и порядок выключения настройте под свою схему питания.

6. `/etc/nut/telegram.conf`:

   ```bash
   TOKEN="токен_от_BotFather"
   CHAT_ID="ваш_chat_id"
   PROXY=""   # socks5h://user:pass@host:1080
   ```

7. Перезапустите службы:

   ```bash
   sudo systemctl restart nut-driver-enumerator nut-server nut-monitor
   ```

Страница: `http://IP_СЕРВЕРА:8080`

## Обслуживание

| Задача | Команда |
|---|---|
| Сменить пароль | `sudo python3 /usr/local/bin/nut-login.py --setpass`, затем `sudo systemctl restart nut-login` |
| Выйти из веб-интерфейса | открыть `/nut-logout` |
| Проверить Telegram | `sudo -u nut /usr/local/bin/nut-telegram.sh "Проверка"` |
| Логи входа | `sudo journalctl -u nut-login` |

## Безопасность

- Интерфейс работает по HTTP без шифрования. Используйте его только в локальной сети или через VPN.
- Не добавляйте в репозиторий `telegram.conf`, `webauth.json`, `upsd.users`, `upsmon.conf` с паролями и базу истории.

## Статус

Отдельные части проверялись в работе. Единый установочный скрипт прошёл только проверку синтаксиса и на чистой системе не тестировался.

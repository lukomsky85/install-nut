#!/bin/bash
# Полная установка веб-мониторинга NUT (nginx). Запуск: sudo bash install-nut.sh
set -euo pipefail
[ "$EUID" -eq 0 ] || { echo "Запустите через sudo"; exit 1; }

VERSION="0.2.0"
VERSION_FILE=/etc/nut/web-dashboard-version

usage() {
  cat <<EOF
NUT Web Dashboard $VERSION
Использование:
  sudo bash install-nut.sh                 Установка или безопасное обновление
  sudo PORT=9090 bash install-nut.sh       Установка на другой порт
  sudo bash install-nut.sh check           Проверка без изменения файлов
  sudo bash install-nut.sh ssl             Включить HTTPS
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
  for service in nginx nut-login fcgiwrap.socket; do
    if systemctl is-active --quiet "$service"; then
      echo "OK: служба $service"
    else
      echo "ОШИБКА: служба $service не активна"
      failed=1
    fi
  done
  if nginx -t; then echo "OK: конфигурация nginx"; else failed=1; fi
  if python3 - <<'PY'
import ast
from pathlib import Path
for path in ("/usr/local/bin/nut-login.py", "/usr/local/bin/nut-log.py"):
    ast.parse(Path(path).read_text(), filename=path)
PY
  then
    echo "OK: Python-компоненты"
  else
    echo "ОШИБКА: Python-компоненты"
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

if [ "${1:-}" = node ]; then
  # на удалённом сервере: sudo bash install-nut.sh node IP_ГЛАВНОГО
  MAIN="${2:?Укажите IP главного сервера}"
  apt-get update; apt-get install -y nut
  MYIP="$(ip -4 route get "$MAIN" | sed -n 's/.* src \([0-9.]*\).*/\1/p')"
  [ -n "$MYIP" ] || { echo "Не удалось определить свой IP"; exit 1; }
  cp -a /etc/nut "/root/nut-backup-$(date +%Y%m%d-%H%M%S)"
  sed -i '/^\s*MODE=/d' /etc/nut/nut.conf; setkv /etc/nut/nut.conf "MODE=netserver"
  setkv /etc/nut/upsd.conf "LISTEN 127.0.0.1 3493"
  setkv /etc/nut/upsd.conf "LISTEN $MYIP 3493"
  if ! grep -qE '^\s*\[monuser\]' /etc/nut/upsd.users; then
    read -rsp "Пароль для monuser (без пробелов и кавычек): " PW; echo
    [[ "$PW" =~ ^[A-Za-z0-9._-]{8,}$ ]] || { echo "Нужно 8+ символов: A-Z a-z 0-9 . _ -"; exit 1; }
    printf '\n[monuser]\n    password = %s\n    upsmon secondary\n' "$PW" >> /etc/nut/upsd.users
  fi
  if command -v ufw >/dev/null && ufw status | grep -q "Status: active"; then
    ufw allow from "$MAIN" to any port 3493 proto tcp
  else
    echo "ufw не активен: ограничьте порт 3493 своим файрволом"
  fi
  systemctl restart nut-server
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

for cmd in apt-get systemctl ss; do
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
mkdir -p "$BK"
printf 'version=%s\ncreated=%s\n' "$VERSION" "$(date --iso-8601=seconds)" > "$BK/manifest.txt"
for p in /etc/nut /etc/nginx /usr/local/bin/nut-*; do [ -e "$p" ] && cp -a "$p" "$BK/"; done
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
:root{--bg:#07131f;--panel:#0e2233;--line:#1d3b52;--text:#eaf6ff;--muted:#86a6bd;--c:#3df5b0}
*{box-sizing:border-box;margin:0;padding:0}
body{font:16px/1.5 "Segoe UI",system-ui,Roboto,sans-serif;color:var(--text);min-height:100vh;padding:clamp(16px,4vw,48px);
 background:radial-gradient(circle at 50% -10%,#17405c,transparent 60%),var(--bg)}
main{max-width:980px;margin:auto}
header{display:flex;flex-wrap:wrap;gap:8px;justify-content:space-between;align-items:end;margin-bottom:28px}
h1{font-size:clamp(24px,4vw,36px);font-weight:300;letter-spacing:-.02em}
.date{color:var(--muted);font-variant-numeric:tabular-nums}
.ups{--c:#3df5b0;background:linear-gradient(160deg,#122b40,var(--panel) 55%);border:1px solid var(--line);border-top:3px solid var(--c);
 border-radius:24px;padding:clamp(18px,3vw,32px);margin-bottom:24px;box-shadow:0 24px 60px #0007}
.top{display:flex;flex-wrap:wrap;gap:12px;justify-content:space-between;align-items:center}
.name a{color:var(--text);font-size:22px;font-weight:600;text-decoration:none}
.name a:hover,.name a:focus-visible,footer a:hover{color:var(--c);text-decoration:underline}
.model{color:var(--muted);font-size:14px}
.badge{display:flex;align-items:center;gap:10px;color:var(--c);border:1px solid var(--c);border-radius:99px;padding:6px 16px;font-weight:600}
.dot{width:9px;height:9px;border-radius:50%;background:var(--c);box-shadow:0 0 12px 3px var(--c)}
.body{display:flex;flex-wrap:wrap;gap:32px;align-items:center;margin-top:28px}
.ring{--p:0;width:220px;height:220px;margin:auto;border-radius:50%;display:grid;place-items:center;
 background:radial-gradient(closest-side,var(--panel) 80%,transparent 81% 99%,var(--panel)),conic-gradient(var(--c) calc(var(--p)*1%),#1a3348 0);
 filter:drop-shadow(0 0 18px #0008)}
.ring div{text-align:center;color:var(--muted);font-size:14px}
.ring b{display:block;color:var(--text);font-size:56px;font-weight:200;line-height:1.1;font-variant-numeric:tabular-nums}
.stats{flex:1;min-width:250px;display:grid;grid-template-columns:repeat(auto-fit,minmax(160px,1fr));column-gap:28px}
.s{padding:14px 0;border-bottom:1px solid var(--line)}
.s span{display:block;color:var(--muted);font-size:14px}
.s b{font-size:28px;font-weight:400;font-variant-numeric:tabular-nums}
.s small{font-size:15px;color:var(--muted);margin-left:4px}
.bar{height:5px;background:#1a3348;border-radius:9px;overflow:hidden;margin-top:6px}
.bar i{display:block;height:100%;width:0;background:var(--c)}
footer{text-align:center;color:var(--muted);font-size:13px}
footer a{color:var(--muted)}
.charts{display:grid;grid-template-columns:repeat(auto-fit,minmax(260px,1fr));gap:16px;margin-top:24px}
.chart{color:var(--muted);font-size:13px}
.chart svg{display:block;width:100%;height:80px;margin-top:4px;background:#0a1b2a;border-radius:8px}
.chart path{fill:none;stroke:var(--c);stroke-width:2;stroke-linecap:round;vector-effect:non-scaling-stroke}
.freshness{margin-top:18px;padding:12px 14px;border:1px solid var(--line);border-radius:12px;color:var(--muted);background:#0a1b2a}
.ups.is-stale .stats,.ups.is-stale .ring{opacity:.62}
</style>
</head>
<body>
<main>
<header>
  <h1>Мониторинг ИБП</h1>
  <div class="date">@DATE %d.%m.%Y %H:%M:%S@</div>
  <a href="/nut-logout" style="color:#eaf6ff;border:1px solid #1d3b52;border-radius:99px;padding:6px 18px;text-decoration:none">Выйти</a>
</header>

@FOREACHUPS@
<section class="ups">
  <div class="top">
    <div>
      <div class="name">@HOSTLINK@</div>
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
    </div>
  </div>
  <div class="freshness" role="status" aria-live="polite" hidden></div>
</section>
@ENDFOR@

<details style="background:#0e2233;border:1px solid #1d3b52;border-radius:16px;padding:16px 20px;margin-bottom:24px">
<summary style="cursor:pointer">О проекте</summary>
<p style="margin-top:12px;color:#86a6bd">Веб-мониторинг ИБП на базе Network UPS Tools: состояние нескольких ИБП, графики, уведомления в Telegram и история отключений питания.</p>
<p style="margin-top:8px"><a href="https://github.com/lukomsky85/install-nut" target="_blank" rel="noopener" style="color:#3df5b0">Репозиторий на GitHub</a></p>
</details>
<footer>Network UPS Tools @VERSION@<br>Обновление через <span id="t">10</span> с. <a href="upsstats.cgi">Обновить сейчас</a></footer>
</main>
<script>
function nutClassify(rawStatus,driverState,charge){
  var raw=String(rawStatus||'').trim(),upper=raw.toUpperCase();
  var driver=String(driverState||'').trim().toLowerCase();
  var flags=upper?upper.split(/\s+/):[],has=function(f){return flags.indexOf(f)>-1};
  var value=Number(charge),hasCharge=isFinite(value);
  function result(kind,label,color,note){return {kind:kind,label:label,color:color,note:note||'',stale:!!note}}
  if(driver.indexOf('reconnect')!==-1||has('DATASTALE')||has('STALE'))
    return result('stale','УСТАРЕВШИЕ ДАННЫЕ','#ffc247','NUT сообщает, что данные устарели. Последние значения показаны только для справки.');
  if(driver==='stopped'||has('NOCOMM')||has('COMMBAD')||!flags.length||/NOT SUPPORTED|NOT AVAILABLE|DRIVER NOT CONNECTED|ERROR|UNKNOWN/.test(upper))
    return result('nocomm','НЕТ СВЯЗИ','#86a6bd','Нет связи с драйвером ИБП. Проверьте службу NUT и подключение устройства.');
  if(has('OFF'))return result('off','ВЫКЛЮЧЕН','#ff5d6c');
  if(has('RB'))return result('replace','ЗАМЕНИТЕ БАТАРЕЮ','#ff5d6c');
  if(has('FSD')||has('LB')||(hasCharge&&value<20))return result('low','НИЗКИЙ ЗАРЯД','#ff5d6c');
  if(has('OVER'))return result('overload','ПЕРЕГРУЗКА','#ff5d6c');
  if(has('OB')||has('DISCHRG'))return result('onbattery','ОТ БАТАРЕИ','#ffc247');
  if(has('OL'))return result('online','ONLINE','#3df5b0');
  return result('unknown','НЕТ ДАННЫХ','#86a6bd','NUT вернул неизвестное состояние: '+raw);
}
document.querySelectorAll('.ups').forEach(function(u){
  var badge=u.querySelector('.badge');
  var charge=parseFloat(u.querySelector('.charge').textContent);
  var load=parseFloat(u.querySelector('.load').textContent);
  var state=nutClassify(badge.dataset.status,badge.dataset.driverState,charge);
  u.style.setProperty('--c',state.color);
  u.classList.toggle('is-stale',state.stale);
  badge.dataset.kind=state.kind;
  badge.querySelector('span').textContent=state.label;
  badge.title='ups.status: '+(badge.dataset.status||'—')+'\ndriver.state: '+(badge.dataset.driverState||'—');
  var note=u.querySelector('.freshness');
  if(note){note.hidden=!state.note;note.textContent=state.note}
  u.querySelectorAll('.s').forEach(function(s){
    var v=s.querySelector('b').textContent.trim();
    if(v==='—'||v==='00:00:00'||v==='Not supported')s.style.display='none';
  });
  var m=u.querySelector('.model');
  if(m.textContent.trim()==='Not supported')m.style.display='none';
  u.querySelector('.ring').style.setProperty('--p',charge||0);
  u.querySelector('.bar i').style.width=Math.min(load||0,100)+'%';
  if(state.kind==='onbattery'&&!window.matchMedia('(prefers-reduced-motion: reduce)').matches)
    u.querySelector('.dot').animate([{opacity:1},{opacity:.2},{opacity:1}],{duration:1200,iterations:Infinity});
});
function chart(box,title,unit,hist,i){
  var pts=hist.filter(function(r){return r[i]!==null});
  if(!pts.length)return;
  var vals=pts.map(function(r){return r[i]});
  var lo=Math.min.apply(null,vals),hi=Math.max.apply(null,vals),pad=(hi-lo)*0.1||1;
  var now=hist[hist.length-1][0],start=now-7200000,prev=0,d='';
  pts.forEach(function(r){
    var x=(r[0]-start)/7200000*300,y=80-(r[i]-lo+pad)/(hi-lo+2*pad)*80;
    d+=(r[0]-prev>60000?'M':'L')+x.toFixed(1)+' '+y.toFixed(1)+'h0.1';
    prev=r[0];
  });
  var el=document.createElement('div');
  el.className='chart';
  el.innerHTML=title+': от '+lo+' до '+hi+' '+unit+'<svg viewBox="0 0 300 80" preserveAspectRatio="none"><path d="'+d+'"/></svg>';
  box.appendChild(el);
}
document.querySelectorAll('.ups').forEach(function(u){
  var num=function(label){
    var found=null;
    u.querySelectorAll('.s').forEach(function(s){
      if(s.querySelector('span').textContent===label)found=parseFloat(s.querySelector('b').textContent);
    });
    return isNaN(found)?null:found;
  };
  var charge=parseFloat(u.querySelector('.charge').textContent);
  var row=[Date.now(),num('Нагрузка'),isNaN(charge)?null:charge,num('Входное напряжение'),num('Выходное напряжение'),num('Температура')];
  var key='ups-history:'+u.querySelector('.name').textContent.trim(),hist=[];
  try{hist=JSON.parse(localStorage.getItem(key))||[]}catch(e){}
  hist=hist.filter(function(r){return row[0]-r[0]<7200000});
  hist.push(row);
  try{localStorage.setItem(key,JSON.stringify(hist))}catch(e){}
  var box=document.createElement('div');
  box.className='charts';
  u.appendChild(box);
  [['Нагрузка','%'],['Заряд','%'],['Вход','В'],['Выход','В'],['Температура','°C']].forEach(function(m,k){
    chart(box,m[0],m[1],hist,k+1);
  });
});
var n=10;
setInterval(function(){
  if(--n<=0){location.reload();n=10}
  document.getElementById('t').textContent=n;
},1000);
</script>
</body>
</html>
HTML_MAIN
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
:root{--bg:#07131f;--panel:#0e2233;--line:#1d3b52;--text:#eaf6ff;--muted:#86a6bd;--c:#3df5b0}
*{box-sizing:border-box;margin:0;padding:0}
body{font:16px/1.5 "Segoe UI",system-ui,Roboto,sans-serif;color:var(--text);min-height:100vh;padding:clamp(16px,4vw,48px);
 background:radial-gradient(circle at 50% -10%,#17405c,transparent 60%),var(--bg)}
main{max-width:980px;margin:auto}
header{display:flex;flex-wrap:wrap;gap:8px;justify-content:space-between;align-items:end;margin-bottom:28px}
h1{font-size:clamp(24px,4vw,36px);font-weight:300;letter-spacing:-.02em}
.date{color:var(--muted);font-variant-numeric:tabular-nums}
.ups{--c:#3df5b0;background:linear-gradient(160deg,#122b40,var(--panel) 55%);border:1px solid var(--line);border-top:3px solid var(--c);
 border-radius:24px;padding:clamp(18px,3vw,32px);margin-bottom:24px;box-shadow:0 24px 60px #0007}
.top{display:flex;flex-wrap:wrap;gap:12px;justify-content:space-between;align-items:center}
.name a{color:var(--text);font-size:22px;font-weight:600;text-decoration:none}
.name a:hover,.name a:focus-visible,footer a:hover{color:var(--c);text-decoration:underline}
.model{color:var(--muted);font-size:14px}
.badge{display:flex;align-items:center;gap:10px;color:var(--c);border:1px solid var(--c);border-radius:99px;padding:6px 16px;font-weight:600}
.dot{width:9px;height:9px;border-radius:50%;background:var(--c);box-shadow:0 0 12px 3px var(--c)}
.body{display:flex;flex-wrap:wrap;gap:32px;align-items:center;margin-top:28px}
.ring{--p:0;width:220px;height:220px;margin:auto;border-radius:50%;display:grid;place-items:center;
 background:radial-gradient(closest-side,var(--panel) 80%,transparent 81% 99%,var(--panel)),conic-gradient(var(--c) calc(var(--p)*1%),#1a3348 0);
 filter:drop-shadow(0 0 18px #0008)}
.ring div{text-align:center;color:var(--muted);font-size:14px}
.ring b{display:block;color:var(--text);font-size:56px;font-weight:200;line-height:1.1;font-variant-numeric:tabular-nums}
.stats{flex:1;min-width:250px;display:grid;grid-template-columns:repeat(auto-fit,minmax(160px,1fr));column-gap:28px}
.s{padding:14px 0;border-bottom:1px solid var(--line)}
.s span{display:block;color:var(--muted);font-size:14px}
.s b{font-size:28px;font-weight:400;font-variant-numeric:tabular-nums}
.s small{font-size:15px;color:var(--muted);margin-left:4px}
.bar{height:5px;background:#1a3348;border-radius:9px;overflow:hidden;margin-top:6px}
.bar i{display:block;height:100%;width:0;background:var(--c)}
footer{text-align:center;color:var(--muted);font-size:13px}
footer a{color:var(--muted)}
.charts{display:grid;grid-template-columns:repeat(auto-fit,minmax(260px,1fr));gap:16px;margin-top:24px}
.chart{color:var(--muted);font-size:13px}
.chart svg{display:block;width:100%;height:80px;margin-top:4px;background:#0a1b2a;border-radius:8px}
.chart path{fill:none;stroke:var(--c);stroke-width:2;stroke-linecap:round;vector-effect:non-scaling-stroke}
.freshness{margin-top:18px;padding:12px 14px;border:1px solid var(--line);border-radius:12px;color:var(--muted);background:#0a1b2a}
.ups.is-stale .stats,.ups.is-stale .ring{opacity:.62}
</style>
</head>
<body>
<main>
<p><a href="upsstats.cgi" style="color:var(--muted)">← Все ИБП</a></p>
<header>
  <h1>Мониторинг ИБП</h1>
  <div class="date">@DATE %d.%m.%Y %H:%M:%S@</div>
  <a href="/nut-logout" style="color:#eaf6ff;border:1px solid #1d3b52;border-radius:99px;padding:6px 18px;text-decoration:none">Выйти</a>
</header>

<section class="ups">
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

<section id="batt" data-status="@VAR ups.status@" data-charge="@VAR battery.charge@" style="background:#0e2233;border:1px solid #1d3b52;border-radius:24px;padding:24px;margin-bottom:24px">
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
  if(has('RB')||has('LB'))el.style.color='#ff5d6c';
  b.querySelectorAll('.s').forEach(function(x){var v=x.querySelector('b').textContent.trim();
    if(v==='—'||v==='Not supported')x.style.display='none';});
})();
</script>
<footer>Network UPS Tools @VERSION@<br>Обновление через <span id="t">10</span> с. <a href="">Обновить сейчас</a></footer>
</main>
<script>
function nutClassify(rawStatus,driverState,charge){
  var raw=String(rawStatus||'').trim(),upper=raw.toUpperCase();
  var driver=String(driverState||'').trim().toLowerCase();
  var flags=upper?upper.split(/\s+/):[],has=function(f){return flags.indexOf(f)>-1};
  var value=Number(charge),hasCharge=isFinite(value);
  function result(kind,label,color,note){return {kind:kind,label:label,color:color,note:note||'',stale:!!note}}
  if(driver.indexOf('reconnect')!==-1||has('DATASTALE')||has('STALE'))
    return result('stale','УСТАРЕВШИЕ ДАННЫЕ','#ffc247','NUT сообщает, что данные устарели. Последние значения показаны только для справки.');
  if(driver==='stopped'||has('NOCOMM')||has('COMMBAD')||!flags.length||/NOT SUPPORTED|NOT AVAILABLE|DRIVER NOT CONNECTED|ERROR|UNKNOWN/.test(upper))
    return result('nocomm','НЕТ СВЯЗИ','#86a6bd','Нет связи с драйвером ИБП. Проверьте службу NUT и подключение устройства.');
  if(has('OFF'))return result('off','ВЫКЛЮЧЕН','#ff5d6c');
  if(has('RB'))return result('replace','ЗАМЕНИТЕ БАТАРЕЮ','#ff5d6c');
  if(has('FSD')||has('LB')||(hasCharge&&value<20))return result('low','НИЗКИЙ ЗАРЯД','#ff5d6c');
  if(has('OVER'))return result('overload','ПЕРЕГРУЗКА','#ff5d6c');
  if(has('OB')||has('DISCHRG'))return result('onbattery','ОТ БАТАРЕИ','#ffc247');
  if(has('OL'))return result('online','ONLINE','#3df5b0');
  return result('unknown','НЕТ ДАННЫХ','#86a6bd','NUT вернул неизвестное состояние: '+raw);
}
document.querySelectorAll('.ups').forEach(function(u){
  var badge=u.querySelector('.badge');
  var charge=parseFloat(u.querySelector('.charge').textContent);
  var load=parseFloat(u.querySelector('.load').textContent);
  var state=nutClassify(badge.dataset.status,badge.dataset.driverState,charge);
  u.style.setProperty('--c',state.color);
  u.classList.toggle('is-stale',state.stale);
  badge.dataset.kind=state.kind;
  badge.querySelector('span').textContent=state.label;
  badge.title='ups.status: '+(badge.dataset.status||'—')+'\ndriver.state: '+(badge.dataset.driverState||'—');
  var note=u.querySelector('.freshness');
  if(note){note.hidden=!state.note;note.textContent=state.note}
  u.querySelectorAll('.s').forEach(function(s){
    var v=s.querySelector('b').textContent.trim();
    if(v==='—'||v==='00:00:00'||v==='Not supported')s.style.display='none';
  });
  var m=u.querySelector('.model');
  if(m.textContent.trim()==='Not supported')m.style.display='none';
  u.querySelector('.ring').style.setProperty('--p',charge||0);
  u.querySelector('.bar i').style.width=Math.min(load||0,100)+'%';
  if(state.kind==='onbattery'&&!window.matchMedia('(prefers-reduced-motion: reduce)').matches)
    u.querySelector('.dot').animate([{opacity:1},{opacity:.2},{opacity:1}],{duration:1200,iterations:Infinity});
});
function chart(box,title,unit,hist,i){
  var pts=hist.filter(function(r){return r[i]!==null});
  if(!pts.length)return;
  var vals=pts.map(function(r){return r[i]});
  var lo=Math.min.apply(null,vals),hi=Math.max.apply(null,vals),pad=(hi-lo)*0.1||1;
  var now=hist[hist.length-1][0],start=now-7200000,prev=0,d='';
  pts.forEach(function(r){
    var x=(r[0]-start)/7200000*300,y=80-(r[i]-lo+pad)/(hi-lo+2*pad)*80;
    d+=(r[0]-prev>60000?'M':'L')+x.toFixed(1)+' '+y.toFixed(1)+'h0.1';
    prev=r[0];
  });
  var el=document.createElement('div');
  el.className='chart';
  el.innerHTML=title+': от '+lo+' до '+hi+' '+unit+'<svg viewBox="0 0 300 80" preserveAspectRatio="none"><path d="'+d+'"/></svg>';
  box.appendChild(el);
}
document.querySelectorAll('.ups').forEach(function(u){
  var num=function(label){
    var found=null;
    u.querySelectorAll('.s').forEach(function(s){
      if(s.querySelector('span').textContent===label)found=parseFloat(s.querySelector('b').textContent);
    });
    return isNaN(found)?null:found;
  };
  var charge=parseFloat(u.querySelector('.charge').textContent);
  var row=[Date.now(),num('Нагрузка'),isNaN(charge)?null:charge,num('Входное напряжение'),num('Выходное напряжение'),num('Температура')];
  var key='ups-history:'+u.querySelector('.name').textContent.trim(),hist=[];
  try{hist=JSON.parse(localStorage.getItem(key))||[]}catch(e){}
  hist=hist.filter(function(r){return row[0]-r[0]<7200000});
  hist.push(row);
  try{localStorage.setItem(key,JSON.stringify(hist))}catch(e){}
  var box=document.createElement('div');
  box.className='charts';
  u.appendChild(box);
  [['Нагрузка','%'],['Заряд','%'],['Вход','В'],['Выход','В'],['Температура','°C']].forEach(function(m,k){
    chart(box,m[0],m[1],hist,k+1);
  });
});
var n=10;
setInterval(function(){
  if(--n<=0){location.reload();n=10}
  document.getElementById('t').textContent=n;
},1000);
</script>
<script>
(function(){
  var ups=new URLSearchParams(location.search).get('host');
  var box=document.createElement('section');
  box.className='ups';
  box.innerHTML='<h2 style="font-weight:400">Отключения 220 В</h2><table style="width:100%;text-align:left;margin-top:12px"><tr><th>Пропало</th><th>Вернулось</th><th>Длительность</th></tr></table>';
  document.querySelector('main').insertBefore(box,document.querySelector('footer'));
  var time=function(t){return new Date(t*1000).toLocaleString('ru-RU')};
  fetch('/nut-history?ups='+encodeURIComponent(ups)).then(function(r){
    if(!r.ok)throw 0;
    return r.json();
  }).then(function(list){
    var table=box.querySelector('table');
    list.forEach(function(e){
      var row=table.insertRow();
      var sec=e[1]===null?null:e[1]-e[0];
      [time(e[0]),sec===null?'ещё нет':time(e[1]),sec===null?'—':Math.floor(sec/60)+' мин '+(sec%60)+' с'].forEach(function(v){row.insertCell().textContent=v});
    });
    if(!list.length)table.insertRow().insertCell().textContent='Записей пока нет';
  }).catch(function(){box.querySelector('table').insertRow().insertCell().textContent='Не удалось загрузить историю'});
})();
</script>
</body>
</html>
HTML_ONE
chmod 644 /etc/nut/upsstats.html /etc/nut/upsstats-single.html

cat > /usr/local/bin/nut-telegram.sh <<'TG'
#!/bin/bash
. /etc/nut/telegram.conf
case "${NOTIFYTYPE:-}" in
  ONBATT|ONLINE) /usr/local/bin/nut-log.py "$NOTIFYTYPE" "$UPSNAME" || true ;;
esac
case "${NOTIFYTYPE:-}" in
  ONBATT)   TITLE="⚠️ Нет 220 В, работа от батареи" ;;
  ONLINE)   TITLE="✅ Питание 220 В восстановлено" ;;
  LOWBATT)  TITLE="🪫 Батарея почти разряжена" ;;
  COMMBAD)  TITLE="❌ Потеряна связь с ИБП" ;;
  COMMOK)   TITLE="🔌 Связь с ИБП восстановлена" ;;
  NOCOMM)   TITLE="❌ ИБП недоступен" ;;
  REPLBATT) TITLE="🔋 Пора заменить батарею" ;;
  *)        TITLE="${1:-Проверка}" ;;
esac
get() { upsc "$UPSNAME" "$1" 2>/dev/null; }
TEXT="$TITLE"
if [ -n "${UPSNAME:-}" ]; then
  TEXT+=$'\n'"ИБП: $UPSNAME"
  case "${NOTIFYTYPE:-}" in
    COMMBAD|NOCOMM) ;;
    *)
      v=$(get battery.charge);  [ -n "$v" ] && TEXT+=$'\n'"Заряд: $v%"
      v=$(get ups.load);        [ -n "$v" ] && TEXT+=$'\n'"Нагрузка: $v%"
      v=$(get input.voltage);   [ -n "$v" ] && TEXT+=$'\n'"Вход: $v В"
      v=$(get battery.runtime); v=${v%.*}
      [ "${v:-0}" -gt 0 ] && TEXT+=$'\n'"Осталось: около $((v/60)) мин"
      ;;
  esac
fi
TEXT+=$'\n'"$(date '+%d.%m.%Y %H:%M:%S')"
printf 'url = "https://api.telegram.org/bot%s/sendMessage"\n' "$TOKEN" |
curl -sS -K - ${PROXY:+--proxy "$PROXY"} \
  --max-time 20 --retry 5 --retry-delay 10 --retry-all-errors \
  --data-urlencode "chat_id=$CHAT_ID" --data-urlencode "text=$TEXT"
TG
cat > /usr/local/bin/nut-log.py <<'LOG'
#!/usr/bin/env python3
import os, sqlite3, sys, time
os.umask(0o027)
db = sqlite3.connect("/var/lib/nut-history/events.db", timeout=10)
with db:
    db.execute("CREATE TABLE IF NOT EXISTS events(ts INTEGER, ups TEXT, type TEXT)")
    db.execute("INSERT INTO events VALUES(?,?,?)", (int(time.time()), sys.argv[2], sys.argv[1]))
LOG
cat > /usr/local/bin/nut-login.py <<'LOGIN'
#!/usr/bin/env python3
import base64, getpass, hashlib, hmac, json, os, secrets, sys, threading, time
from http.cookies import SimpleCookie
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs

CONF = os.environ.get("NUT_AUTH", "/etc/nut/webauth.json")
TTL = 12 * 3600

def digest(pw, salt):
    return hashlib.pbkdf2_hmac("sha256", pw.encode(), bytes.fromhex(salt), 300000).hex()

if "--setpass" in sys.argv:
    user = input("Логин [admin]: ") or "admin"
    pw = getpass.getpass("Пароль: ")
    if len(pw) < 8 or pw != getpass.getpass("Ещё раз: "):
        sys.exit("Пароли не совпали или короче 8 символов")
    salt = secrets.token_hex(16)
    with open(CONF, "w") as f:
        json.dump({"user": user, "salt": salt, "hash": digest(pw, salt), "key": secrets.token_hex(32)}, f)
    sys.exit()

C = json.load(open(CONF))
LOCK = threading.Lock()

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

class H(BaseHTTPRequestHandler):
    def send(self, code, body="", headers=()):
        data = body.encode()
        self.send_response(code)
        for k, v in headers:
            self.send_header(k, v)
        self.send_header("Content-Type", "text/html; charset=utf-8")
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

    def do_GET(self):
        if self.path == "/auth":
            self.send(200 if self.valid() else 401)
        elif self.path == "/nut-logout":
            self.send(303, headers=[("Location", "/nut-login"), ("Set-Cookie", "nut=; Max-Age=0; Path=/")])
        elif self.path.startswith("/nut-history?"):
            if not self.valid():
                return self.send(401)
            import sqlite3
            ups = parse_qs(self.path.split("?", 1)[1]).get("ups", [""])[0]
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
            self.send(200, json.dumps(out[::-1][:50]))
        else:
            self.send(200, PAGE.replace("ERR", ""))

    def do_POST(self):
        size = min(int(self.headers.get("Content-Length", 0)), 4096)
        q = parse_qs(self.rfile.read(size).decode(errors="ignore"))
        user, pw = q.get("user", [""])[0], q.get("password", [""])[0]
        with LOCK:
            ok = hmac.compare_digest(user.encode(), C["user"].encode()) & hmac.compare_digest(digest(pw, C["salt"]), C["hash"])
            if not ok:
                time.sleep(2)
        if not ok:
            return self.send(200, PAGE.replace("ERR", "<p>Неверный логин или пароль</p>"))
        exp = int(time.time()) + TTL
        cookie = f"nut={exp}.{sign(exp)}; Max-Age={TTL}; Path=/; HttpOnly; SameSite=Strict"
        self.send(303, headers=[("Location", "/"), ("Set-Cookie", cookie)])

ThreadingHTTPServer(("127.0.0.1", 8099), H).serve_forever()
LOGIN
chmod 755 /usr/local/bin/nut-telegram.sh /usr/local/bin/nut-log.py
install -d -o nut -g www-data -m 2750 /var/lib/nut-history

if [ ! -f /etc/nut/telegram.conf ]; then
  printf 'TOKEN=""\nCHAT_ID=""\nPROXY=""\n' > /etc/nut/telegram.conf
fi
chown root:nut /etc/nut/telegram.conf; chmod 640 /etc/nut/telegram.conf

[ -f /etc/nut/webauth.json ] || python3 /usr/local/bin/nut-login.py --setpass
chown root:www-data /etc/nut/webauth.json; chmod 640 /etc/nut/webauth.json
cat > /etc/systemd/system/nut-login.service <<'UNIT'
[Unit]
Description=NUT web login
After=network.target
[Service]
User=www-data
ExecStart=/usr/bin/python3 /usr/local/bin/nut-login.py
Restart=on-failure
[Install]
WantedBy=multi-user.target
UNIT
systemctl daemon-reload
systemctl enable nut-login fcgiwrap.socket
systemctl start fcgiwrap.socket
systemctl restart nut-login

N=/etc/nginx/sites-available/nut
if [ -f "$N" ]; then
  echo "Конфиг nginx $N уже есть, оставляю его"
else
cat > "$N" <<'NGX'
server {
    listen __PORT__;
    server_name _;
    location = /nut-auth {
        internal;
        proxy_pass http://127.0.0.1:8099/auth;
        proxy_pass_request_body off;
        proxy_set_header Content-Length "";
    }
    location = /nut-login   { proxy_pass http://127.0.0.1:8099; }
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
echo "Вручную: nut.conf, ups.conf, hosts.conf, upsd.users, MONITOR в upsmon.conf, telegram.conf"

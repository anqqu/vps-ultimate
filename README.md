# ⚡ VPS Ultimate

Единый скрипт для настройки Linux VPS: ядро XanMod, сетевой тюнинг, RemnaNode, защита от сканеров, работа с системой.

**Репозиторий:** https://github.com/anqqu/vps-ultimate

Объединяет два прежних проекта:

| Было | Стало |
|---|---|
| `anqqu/optimizer` (v2.2) — ядро и сеть | разделы **1** и **6** |
| `anqqu/remnanode-installer` (v1.3) — нода | раздел **2** |
| — | разделы **3**, **4**, **5** (защита, система, утилиты) |

ОС: Debian 11/12/13, Ubuntu 22.04/24.04 LTS. Нужен KVM (на OpenVZ/LXC ядро не поменять).

---

## Установка

```bash
# вариант 1: скачать и запустить
curl -fsSL https://raw.githubusercontent.com/anqqu/vps-ultimate/main/vps-ultimate.sh -o /root/vps-ultimate.sh
chmod +x /root/vps-ultimate.sh
bash /root/vps-ultimate.sh

# вариант 2: запуск через пайп (скрипт сам перезапустится с tty)
curl -fsSL https://raw.githubusercontent.com/anqqu/vps-ultimate/main/vps-ultimate.sh | bash
```

При первом запуске скрипт сам создаёт команду **`vps`** в `/usr/local/bin/vps`.
Дальше достаточно набрать:

```bash
vps
```

Обёртка каждый раз скачивает свежую версию скрипта из `ULTIMATE_URL`
(по умолчанию `https://raw.githubusercontent.com/anqqu/vps-ultimate/main/vps-ultimate.sh`).

Переопределить адрес или имя команды можно переменными окружения:

```bash
ULTIMATE_URL="https://example.com/my.sh" ULTIMATE_CLI="myvps" bash vps-ultimate.sh
```

---

## Карта меню

```
1) 🚀 Ядро и сеть           6) 🏆 Полная установка
2) 🌐 RemnaNode             0) ❌ Выход
3) 🛡️  Безопасность
4) 💾 Система
5) 🧰 Утилиты
```

### 1) 🚀 Ядро и сеть

| # | Действие | Что делает |
|---|---|---|
| 1 | Обновить пакеты | `apt update/upgrade`, при недоступном зеркале подбирает рабочее (Яндекс, дебиан.орг, aliyun…) и делает бэкап `sources.list` |
| 2 | Установить XanMod | ключ → ветка репозитория → выбор уровня CPU → установка с резервными вариантами |
| 3 | BBRv3 + fq | `tcp_bbr` + `default_qdisc=fq`, с проверкой, что ядро умеет bbr |
| 4 | TCP Fast Open | `tcp_fastopen=3`, клиентский и серверный |
| 5 | sysctl | conntrack, буферы, `somaxconn`, file-max, лимиты |
| 6 | TCP для прокси | keepalive 600/30/5, `tcp_notsent_lowat` (мёртвые соединения умирают за ~12 мин) |
| 7 | MSS Clamping | авто по MTU / адаптивный подбор через ping / ручной |
| 8 | CAKE → fq | пробует CAKE, при отсутствии откатывается на fq |

### 2) 🌐 RemnaNode

Установка (3 сценария), добавление SSL к готовой ноде, обновление, логи, старт/стоп, удаление.

| # | Действие |
|---|---|
| 1 | Нода без SSL (VLESS + Reality) |
| 2 | Нода + SSL (Certbot: Hysteria2, VLESS + TLS) |
| 3 | Нода + Caddy (XHTTP, авто-TLS, заглушка) ← основной вариант |
| 4 | Добавить SSL к существующей ноде |
| 5–8 | Обновить / логи / остановить / запустить |
| 9 | Удалить компоненты ноды |

### 3) 🛡️ Безопасность

| # | Действие |
|---|---|
| 1 | UFW: SSH + 443 + порт ноды, защита от блокировки текущей SSH-сессии |
| 2 | Fail2Ban: подменю (статус, время бана, попытки, разбан, список) |
| 3 | Защита от сканеров (ГРФЦ / РКН): список диапазонов + опционально rate-limit на :443 |

Список блокировок вынесен в `/etc/vps-ultimate-scanners.list` и переживает перезапуск скрипта.
Правила iptables сохраняются через `iptables-persistent`.

### 4) 💾 Система

| # | Действие |
|---|---|
| 1 | IPv6 включить / выключить (с сохранением в `/etc/sysctl.d/`) |
| 2 | Создать / пересоздать Swap (размер по RAM) |
| 3 | Очистка диска (apt, journald, docker prune, временные файлы скрипта) — с подтверждением |

### 5) 🧰 Утилиты

| # | Действие |
|---|---|
| 1 | Полный статус: ядро, BBR/qdisc, TFO, IPv6, swap, диск, UFW, Fail2Ban, Docker/нода |
| 2 | Установить/обновить команду `vps` |
| 3 | Перезагрузка |

### 6) 🏆 Полная установка

Последовательно, с отчётом по каждому шагу:

```
1/8 обновление пакетов      5/8 sysctl
2/8 XanMod                  6/8 TCP для прокси
3/8 BBRv3 + fq              7/8 MSS Clamping
4/8 TCP Fast Open           8/8 CAKE → fq
```

В конце — сводка: какие шаги упали (если упали), сетевой статус и предложение
перезагрузиться, если установлено новое ядро, но загружено ещё старое.

---

## Про XanMod: что изменилось в 2026

Старая строка репозитория больше не работает:

```diff
- deb [signed-by=...] http://deb.xanmod.org releases main     # ❌ 404
+ deb [signed-by=...] https://deb.xanmod.org <кодовое_имя> main
```

`https://deb.xanmod.org/dists/releases/Release` отдаёт **404**, а ветки теперь называются
по кодовому имени дистрибутива: `bookworm`, `trixie`, `forky`, `sid`, `noble`, `plucky`,
`questing`, …

Скрипт не полагается на захардкоженный список, а **проверяет** ветку запросом
`https://deb.xanmod.org/dists/<codename>/Release` и берёт первую живую из цепочки:

- Debian: `bookworm → trixie → sid`
- Ubuntu: `noble → plucky → questing → bookworm`
- неизвестная ОС: `bookworm`

Пакет выбирается по уровню CPU (`x86-64-v2 / v3 / v4`) из списка и проверяется через
`apt-cache policy`:

- `linux-xanmod-x64v3`, `linux-xanmod-edge-x64v3`, `linux-xanmod-lts-x64v3`
- `linux-xanmod-x64v2`, `linux-xanmod-edge-x64v2`, `linux-xanmod-lts-x64v2`
- `linux-xanmod-lts-x64v1`

Уровень **v4 не даёт выигрыша** для ядра, поэтому трактуется как v3.
Если пакет не установился, скрипт пробует остальные варианты из списка и показывает
хвост лога `/tmp/vps-xanmod-install.log`.

### Если сервер уже настроен старым скриптом

Заменить файл `/etc/apt/sources.list.d/xanmod*.list` на одну строку
(или просто запустить пункт **1 → 2**: скрипт перезапишет файл сам):

```bash
echo "deb [signed-by=/etc/apt/keyrings/xanmod-archive-keyring.gpg] https://deb.xanmod.org $(. /etc/os-release; echo $VERSION_CODENAME) main" \
  > /etc/apt/sources.list.d/xanmod.list
apt-get update
```

---

## Исправленные ошибки исходных скриптов

1. Строка репозитория `releases main` → 404 (главная причина «ядро не ставится»).
2. Не ставились `lsb_release` и `gnupg` — теперь `ensure_deps` ставит их до работы.
3. Проверка ставилась по `apt-cache show` (пакет есть в индексе ≠ установлен) → `apt-cache policy`, `Candidate:`.
4. Статус ядра не различал «установлено, но не загружено» → три состояния: ok / warn / err.
5. `deb822`-формат (`sources.list.d/*.sources`) не учитывался на Debian 12 / Ubuntu 24.04.
6. Полная установка не учитывала упавшие шаги → массив `failed[]` и сводка в конце.
7. `flush ruleset` в ufw-логике без бэкапа → бэкап + защита текущей SSH-сессии.
8. `tc qdisc add` падал при повторном запуске → `replace`.
9. `curl | bash` оставлял недокачанный пайп → `cat > /dev/null` перед `exec`.
10. Rate-limit сканеров не проверял наличие `iptables`.

---

## Структура файлов

```
/usr/local/bin/vps                        обёртка-загрузчик
/etc/apt/sources.list.d/xanmod.list       репозиторий XanMod
/etc/apt/keyrings/xanmod-archive-keyring.gpg
/etc/sysctl.d/99-xanmod.conf              BBR / TFO / MSS / IPv6
/etc/sysctl.d/99-vps-proxy.conf           прокси-тюнинг (keepalive, swappiness)
/etc/vps-ultimate-scanners.list           список блокируемых диапазонов
/etc/fail2ban/jail.local                  Fail2Ban
/opt/certbot/renew.sh                     продление сертификатов (cron)
/opt/remnanode/                           docker-compose ноды
```
# ⚡ VPS Ultimate

Один скрипт для настройки Linux VPS: ядро XanMod, сетевой тюнинг, RemnaNode, защита от сканеров, обслуживание системы.

**Репозиторий:** https://github.com/anqqu/vps-ultimate

Объединяет `anqqu/optimizer` (ядро и сеть) и `anqqu/remnanode-installer` (нода) в единое меню с подразделами.

## Требования

- root, Debian 11/12/13 или Ubuntu 22.04/24.04
- KVM (на OpenVZ/LXC ядро не меняется)
- x86_64 для XanMod

## Установка

```bash
sudo curl -fsSL https://raw.githubusercontent.com/anqqu/vps-ultimate/main/vps-ultimate.sh | sudo bash
```

Скрипт сам создаёт команду `vps` — дальше запуск одной командой:

```bash
vps
```

## Меню

```
1) 🚀 Ядро и сеть     обновление пакетов, XanMod, BBRv3, TFO, sysctl,
                      прокси-тюнинг, MSS Clamping, CAKE
2) 🌐 RemnaNode       установка ноды, SSL, Caddy, управление, удаление
3) 🛡️  Безопасность    UFW, Fail2Ban, блок-лист CIDR, сканеры
4) 💾 Система         IPv6, Swap, очистка диска
5) 🧰 Утилиты         статус, команда vps, перезагрузка
6) 🏆 Полная установка  все сетевые шаги подряд, с отчётом по каждому
```

**RemnaNode (пункт 2):**

| # | Вариант | Что внутри |
|---|---|---|
| 1 | Без SSL | VLESS + Reality |
| 2 | SSL (Certbot) | Hysteria2, VLESS + TLS |
| 3 | Caddy | XHTTP, авто-TLS, сайт-заглушка |
| 4 | Caddy-сертификаты | Caddy выдаёт сертификат, нода берёт те же ключи: Hysteria2 + VLESS/TLS + XHTTP |
| 5 | Добавить SSL | к уже работающей ноде: Certbot (порт 80) **или** Caddy (ставится сам, порт 80 не нужен) — на выбор |
| 6 | Заглушка | 9 шаблонов: виджеты (статус, Minecraft, CS2, мониторинг), nginx, лендинг, блог, пустая; или свой HTML файлом/по URL. Путь XHTTP подбирается под тему страницы |
| 7–11 | Управление | обновить, логи, стоп, старт, удалить |

В варианте 4 Caddy кладёт сертификаты в docker-том `caddy_caddy_data`, который монтируется в ноду как `/caddy_certs:ro`. После установки скрипт печатает готовый блок для панели Remnawave:

```json
{
  "keyFile": "/caddy_certs/caddy/certificates/acme-v02.api.letsencrypt.org-directory/node.example.com/node.example.com.key",
  "certificateFile": "/caddy_certs/caddy/certificates/acme-v02.api.letsencrypt.org-directory/node.example.com/node.example.com.crt"
}
```

Продление сертификата делает сам Caddy — Certbot и cron не нужны.

Так как Caddy занимает `443/tcp` (TLS-ALPN, XHTTP, заглушка), инбаунды распределяются так:

| Инбаунд | Порт | Кто держит TLS |
|---|---|---|
| Hysteria2 | 443/udp | нода (файлы из `/caddy_certs`) |
| VLESS + TLS | 8443/tcp | нода (файлы из `/caddy_certs`) |
| VLESS + XHTTP | 127.0.0.1:10085 | Caddy на 443 |

Нужен VLESS+TLS именно на 443/tcp — тогда Caddy на 443 ставить нельзя, бери вариант с Certbot (пункт 2 или 5 → Certbot).

### Путь XHTTP под заглушку

После выбора заглушки скрипт предлагает пути, которые логично смотрятся на этой странице:

| Заглушка | Предлагаемые пути |
|---|---|
| Service Status | `/api/v1/telemetry`, `/api/v1/health`, `/api/v1/events` |
| Minecraft | `/api/v1/status`, `/api/server/status`, `/api/v1/players` |
| CS2 | `/api/v1/players`, `/api/server/query`, `/api/v1/scoreboard` |
| Мониторинг | `/api/v1/metrics`, `/metrics/api/query`, `/api/v1/telemetry` |
| nginx / пустая | `/api/v1/ping`, `/api/v1/health`, `/api/v1/telemetry` |
| Лендинг | `/api/contact`, `/api/v1/lead`, `/api/v1/quote` |
| Блог | `/api/v1/posts`, `/api/search`, `/api/v1/feed` |

Можно ввести свой путь. Caddyfile получается такой:

```caddyfile
{
    servers {
        protocols h1 h2
    }
}

node.example.com {
    # Проксируем секретный путь в локальный Xray
    reverse_proxy /api/v1/telemetry* 127.0.0.1:10085 {
        flush_interval -1
        transport http {
            versions h2c 2
        }
    }

    # Всё остальное — заглушка
    root * /srv/site
    file_server
}
```

`flush_interval -1` отключает буферизацию (нужно для XHTTP), `versions h2c 2` — HTTP/2 без TLS до Xray. Остальные запросы уходят в `file_server`, то есть на заглушку.

## Блок-лист сканеров (nftables + systemd)

Раздел **Безопасность → 3) Статический блок-лист**.

Источник CIDR: [tread-lightly/CyberOK_Skipa_ips](https://github.com/tread-lightly/CyberOK_Skipa_ips) — адреса сканеров CyberOK Skipa и связанных сетей. Плюс сети **ФГУП «ГРЧЦ»**, которые нашлись в RIPE DB по организации `ORG-CSFG1-RIPE` (AS61280 и AS213853):

| Сеть | Что это |
|---|---|
| `185.224.228.0/22` | CMU_GRCHC (228–231) |
| `195.209.120.0/22` | CMU_GRCHC (120–123) |
| `212.192.156.0/22` | CMU_GRCHC (156–159) |
| `62.76.98.0/24` | AS213853 |
| `2a0c:a9c7:156::/48` и ещё 2 | IPv6-анонсы AS61280 |

В community-списке эти сети перечислены отдельными `/24` (например `212.192.158.0/24`), хотя по RIPE ГРЧЦ принадлежат целые `/22` — поэтому блокируется диапазон шире.

**Как устроено.** Это не баны Fail2Ban, а `nftables`-сет с `flags interval` и одним правилом `drop` в `input` (priority −10). Поиск O(1), CPU не грузит. Таблицу поднимает отдельный oneshot-юнит `vps-blocklist.service` — он стартует до `network-pre.target`, то есть блокировка работает ещё до того, как поднимется сеть, и не зависит от Fail2Ban.

```bash
nft list set inet vps_block block4     # что заблокировано
systemctl status vps-blocklist         # жив ли юнит
```

Список нормализуется и схлопывается: `1.2.3.4` и `1.2.3.4/32` — одна запись, а вложенные сети (`/24` внутри `/22`) выкидываются, иначе nft падает на `conflicting intervals`.

Пункты меню:

| # | Действие |
|---|---|
| 1 | Включить — встроенный снимок + сети ГРЧЦ |
| 2 | Обновить с GitHub — докачивает новые CIDR из репозитория |
| 3 | Добавить свой IP / CIDR |
| 4 | Показать список и состояние |
| 5 | Выключить — снимает юнит и таблицу, файл списка остаётся |

Файлы: `/etc/vps-ultimate-blocklist.list` (список), `/etc/vps-ultimate-blocklist.nft` (правила), `/etc/systemd/system/vps-blocklist.service`.

⚠️ Список community-проекта, не официальный. Диапазоны меняются — обновляй пунктом 2. Блокируются и публичные сайты ГРЧЦ: для ноды это не важно, но если с сервера что-то ходит в их сеть — учти.

## XanMod: важное изменение репозитория

Старая строка не работает (404):

```diff
- deb [signed-by=...] http://deb.xanmod.org releases main
+ deb [signed-by=...] https://deb.xanmod.org bookworm main
```

Ветка теперь называется по кодовому имени дистрибутива. Скрипт сам проверяет
`https://deb.xanmod.org/dists/<codename>/Release` и берёт первую живую,
затем выбирает пакет по уровню CPU (`linux-xanmod-x64v2/v3`, `edge`, `lts`).
Старые файлы `*xanmod*` в `/etc/apt/sources.list.d/` он переносит в `*.bak.*`,
так что вручную чистить ничего не нужно.

## Порты и файлы

```
443/tcp + 443/udp        нода (TLS / Hysteria2), Caddy
80/tcp                   только на время Certbot
NODE_PORT                порт из панели, открывается в UFW
```

```
/usr/local/bin/vps                  обёртка-загрузчик
/etc/apt/sources.list.d/            репозиторий XanMod
/etc/sysctl.d/99-xanmod.conf        BBR / TFO / MSS / IPv6
/etc/sysctl.d/99-vps-proxy.conf     прокси-тюнинг
/etc/vps-ultimate-scanners.list     блокируемые диапазоны
/etc/vps-ultimate-blocklist.list    статический блок-лист CIDR (Skipa / ГРЧЦ)
/etc/vps-ultimate-blocklist.nft     nftables-правила блок-листа
/etc/systemd/system/vps-blocklist.service  юнит автозагрузки блок-листа
/etc/fail2ban/jail.local            Fail2Ban
/opt/remnanode/                     docker-compose ноды
/opt/caddy/                         Caddyfile + site-заглушка
/opt/certbot/                       сертификаты Certbot (варианты 2 и 5)
```

## Лицензия

MIT — см. `LICENSE`.
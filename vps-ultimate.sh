#!/usr/bin/env bash
# =============================================================================
#  ⚡ VPS Ultimate — универсальный инструмент для Linux VPS
#
#  Ядро XanMod · TCP/BBRv3/TFO/MSS · RemnaNode · UFW/Fail2Ban · Система
#
#  Объединено из:
#    github.com/anqqu/optimizer            (v2.2)
#    github.com/anqqu/remnanode-installer  (v1.3)
#
#  ОС: Debian 11/12/13, Ubuntu 22.04/24.04 LTS | KVM (не OpenVZ/LXC)
# =============================================================================

# Запуск под bash, даже если вызвали через sh
if [ -z "${BASH_VERSION:-}" ]; then exec bash "$0" "$@"; fi

ULTIMATE_VERSION="1.9.1"

# --- Адрес, откуда CLI-обёртка тянет свежую версию скрипта.
#     Поменяй, если будешь публиковать в другом репозитории/файле.
REPO_RAW="${ULTIMATE_URL:-https://raw.githubusercontent.com/anqqu/vps-ultimate/main/vps-ultimate.sh}"
CLI_NAME="${ULTIMATE_CLI:-vps}"

# --- Защита от `curl ... | bash`: без tty интерактивное меню работать не будет
if [[ ! -t 0 ]]; then
    _tmp=$(mktemp /tmp/vps-ultimate-XXXXXX.sh)
    if curl -fsSL "$REPO_RAW" -o "$_tmp" 2>/dev/null; then
        chmod +x "$_tmp"
        cat > /dev/null 2>&1   # дочитываем пайп, иначе curl: (23)
        exec bash "$_tmp" "$@" < /dev/tty
    fi
    echo "Не удалось скачать свежую версию. Запусти: bash <(curl -fsSL $REPO_RAW)" >&2
    exit 1
fi

cd /root 2>/dev/null || cd / 2>/dev/null || true

# =============================================================================
# ЦВЕТА И ХЕЛПЕРЫ
# =============================================================================
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; CYAN='\033[0;36m'; BOLD='\033[1m'; DIM='\033[2m'; RESET='\033[0m'

ok()   { echo -e "  ${GREEN}✅ $*${RESET}"; }
err()  { echo -e "  ${RED}❌ $*${RESET}"; }
warn() { echo -e "  ${YELLOW}⚠️  $*${RESET}"; }
info() { echo -e "  ${BLUE}ℹ️  $*${RESET}"; }
sep()  { echo -e "  ${CYAN}────────────────────────────────────────────${RESET}"; }
pause(){ echo ""; read -rp "  Нажми Enter чтобы продолжить..." _; }

APT_OPTS=(-y -q -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" -o Acquire::Retries=3)

pkg_install() {
    DEBIAN_FRONTEND=noninteractive apt-get install "${APT_OPTS[@]}" "$@"
}

# Проверяет, что URL отвечает (любой код, кроме полного отказа)
_http_code() { curl -s -o /dev/null -I -w '%{http_code}' --connect-timeout 6 --max-time 12 "$1" 2>/dev/null || echo 000; }
_url_ok()    { local c; c=$(_http_code "$1"); [[ -n "$c" && "$c" != "000" ]]; }
# Строгая проверка: именно 200 (HEAD поддерживают не все CDN, поэтому GET)
_url_200()   { local c; c=$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 6 --max-time 15 "$1" 2>/dev/null); [[ "$c" == "200" ]]; }

_os_id() { . /etc/os-release 2>/dev/null; printf '%s' "${ID:-}"; }
_os_codename() {
    local cn
    cn=$(. /etc/os-release 2>/dev/null; printf '%s' "${VERSION_CODENAME:-${UBUNTU_CODENAME:-}}")
    if [[ -z "$cn" ]] && command -v lsb_release >/dev/null 2>&1; then
        cn=$(lsb_release -sc 2>/dev/null)
    fi
    printf '%s' "$cn"
}

ensure_deps() {
    local -a need=()
    command -v curl >/dev/null 2>&1      || need+=(curl)
    command -v gpg  >/dev/null 2>&1      || need+=(gnupg)
    command -v bc   >/dev/null 2>&1      || need+=(bc)
    command -v lsb_release >/dev/null 2>&1 || need+=(lsb-release)
    [[ -f /etc/ssl/certs/ca-certificates.crt ]] || need+=(ca-certificates)
    [[ ${#need[@]} -eq 0 ]] && return 0
    info "Устанавливаем зависимости: ${need[*]}"
    apt-get update -qq >/dev/null 2>&1 || true
    if pkg_install "${need[@]}" >/dev/null 2>&1; then
        ok "Зависимости готовы"
        return 0
    fi
    err "Не удалось установить: ${need[*]}"
    return 1
}

check_root() {
    if [[ $EUID -ne 0 ]]; then err "Запусти от root: sudo bash $(basename "$0")"; exit 1; fi
}

check_os() {
    [[ -f /etc/os-release ]] || { warn "ОС не определена, продолжаем..."; return; }
    local id
    id=$(. /etc/os-release; echo "${ID:-}")
    if [[ "$id" != "debian" && "$id" != "ubuntu" ]]; then
        . /etc/os-release
        warn "Неподдерживаемая ОС: ${PRETTY_NAME:-$id}"
        read -rp "  Продолжить? [y/N]: " c
        [[ "$c" =~ ^[Yy]$ ]] || exit 0
    fi
}

_dc_ok() { command -v docker >/dev/null 2>&1 && docker compose version >/dev/null 2>&1; }

# =============================================================================
# БЛОК 1. ЯДРО И СЕТЬ
# =============================================================================

_fix_legacy_mirror() {
    local sources=/etc/apt/sources.list current mirror id
    [[ -f "$sources" ]] || return 0
    id=$(_os_id)
    current=$(awk '$1=="deb"{print $2; exit}' "$sources" 2>/dev/null)
    [[ -z "$current" ]] && return 0
    info "Текущее зеркало: $current"
    if _url_ok "$current"; then ok "Зеркало доступно"; return 0; fi
    warn "Зеркало недоступно, ищем рабочее..."
    local -a mirrors
    if [[ "$id" == "ubuntu" ]]; then
        mirrors=(http://archive.ubuntu.com/ubuntu http://ru.archive.ubuntu.com/ubuntu
                 http://mirror.yandex.ru/ubuntu http://mirrors.aliyun.com/ubuntu)
    else
        mirrors=(http://deb.debian.org/debian http://ftp.de.debian.org/debian
                 http://ftp.ru.debian.org/debian http://mirror.yandex.ru/debian
                 http://mirrors.aliyun.com/debian)
    fi
    for mirror in "${mirrors[@]}"; do
        if _url_ok "$mirror"; then
            cp -a "$sources" "${sources}.bak.$(date +%Y%m%d%H%M%S)" 2>/dev/null || true
            sed -i "s|${current}|${mirror}|g" "$sources"
            ok "Зеркало заменено на $mirror (бэкап рядом)"
            return 0
        fi
    done
    warn "Рабочее зеркало не найдено — оставляем текущее"
}

fn_update() {
    sep; echo -e "${BOLD}📦 Обновление пакетов${RESET}"; sep
    export DEBIAN_FRONTEND=noninteractive
    ensure_deps || return 1

    # Debian 12+/Ubuntu 24.04 используют deb822 (*.sources) — sources.list там нет
    if [[ -f /etc/apt/sources.list ]] && awk '$1=="deb"{f=1} END{exit !f}' /etc/apt/sources.list; then
        _fix_legacy_mirror
    else
        info "Используются deb822-источники (*.sources) — смена зеркала не требуется"
    fi

    info "apt-get update..."
    if apt-get update -o Acquire::Retries=3 -o Acquire::http::Timeout=30 >/tmp/vps-apt-update.log 2>&1; then
        ok "Списки пакетов обновлены"
    else
        warn "apt-get update завершился с ошибкой"
        grep -iE '404|Failed|NO_PUBKEY|Could not' /tmp/vps-apt-update.log 2>/dev/null | head -8 || true
        if grep -qi 'xanmod' /tmp/vps-apt-update.log 2>/dev/null; then
            warn "Похоже, сломан репозиторий XanMod → открой пункт «Установить XanMod» (он перезапишет список)"
        fi
    fi

    info "apt-get upgrade (без интерактивных диалогов)..."
    DEBIAN_FRONTEND=noninteractive apt-get upgrade "${APT_OPTS[@]}" >/tmp/vps-apt-upgrade.log 2>&1 \
        && ok "Пакеты обновлены" \
        || warn "upgrade завершился с замечаниями (лог: /tmp/vps-apt-upgrade.log)"

    DEBIAN_FRONTEND=noninteractive apt-get autoremove "${APT_OPTS[@]}" >/dev/null 2>&1 || true

    info "Ставим базовые зависимости..."
    pkg_install curl gnupg lsb-release ca-certificates dkms libelf-dev build-essential bc >/dev/null 2>&1 \
        && ok "Зависимости установлены" \
        || warn "Часть зависимостей не установилась"
    export DEBIAN_FRONTEND=dialog
}

# --- XanMod ---------------------------------------------------------------
XANMOD_KEYRING="/etc/apt/keyrings/xanmod-archive-keyring.gpg"
XANMOD_LIST="/etc/apt/sources.list.d/xanmod-release.list"

_apt_has() {
    local c
    c=$(apt-cache policy "$1" 2>/dev/null | awk '/Candidate:/{print $2; exit}')
    [[ -n "$c" && "$c" != "(none)" ]]
}

_cpu_level() {
    local flags level="" s out l
    flags=$(awk '/^flags/{print; exit}' /proc/cpuinfo 2>/dev/null)
    if [[ -n "$flags" ]]; then
        if grep -qw avx512f <<<"$flags" && grep -qw avx2 <<<"$flags" && grep -qw bmi2 <<<"$flags"; then
            level="v4"
        elif grep -qw avx2 <<<"$flags" && grep -qw fma <<<"$flags" && \
             grep -qw bmi1 <<<"$flags" && grep -qw bmi2 <<<"$flags"; then
            level="v3"
        elif grep -qw sse4_2 <<<"$flags" && grep -qw popcnt <<<"$flags"; then
            level="v2"
        else
            level="v1"
        fi
    fi
    # Сверяемся с официальным скриптом XanMod, если он доступен
    s=/tmp/xanmod-psabi.$$.sh
    if curl -fsSL --connect-timeout 6 --max-time 20 https://dl.xanmod.org/check_x86-64_psabi.sh -o "$s" 2>/dev/null; then
        out=$(awk -f "$s" 2>/dev/null)
        for l in v4 v3 v2 v1; do
            if grep -q "x86-64-${l}" <<<"$out"; then level="$l"; break; fi
        done
        rm -f "$s"
    fi
    [[ -z "$level" ]] && level="v2"
    printf '%s' "$level"
}

# Подбирает существующую ветку репозитория XanMod (кодовое имя дистрибутива)
_xanmod_pick_branch() {
    local id codename c
    id=$(_os_id); codename=$(_os_codename)
    local -a cands=()
    [[ -n "$codename" ]] && cands+=("$codename")
    case "$id" in
        debian) cands+=(bookworm trixie sid) ;;
        ubuntu) cands+=(noble plucky questing bookworm) ;;
        *)      cands+=(bookworm) ;;
    esac
    for c in "${cands[@]}"; do
        if _url_200 "https://deb.xanmod.org/dists/${c}/Release"; then
            XANMOD_BRANCH="$c"
            return 0
        fi
    done
    return 1
}

# Убирает старые/чужие записи репозитория XanMod, в т.ч. битую 'releases main'
# (иначе apt update каждый раз ругается 404 и старый файл мешает новому)
_xanmod_clean_sources() {
    local f moved=0
    for f in /etc/apt/sources.list.d/*xanmod*; do
        [[ -e "$f" ]] || continue
        [[ "$f" == "$XANMOD_LIST" ]] && continue
        [[ "$f" == *.bak.* ]] && continue
        mv -f "$f" "${f}.bak.$(date +%Y%m%d%H%M%S)" 2>/dev/null && moved=1
    done
    local main=/etc/apt/sources.list
    if [[ -f "$main" ]] && grep -qi xanmod "$main" 2>/dev/null; then
        cp -a "$main" "${main}.bak.$(date +%Y%m%d%H%M%S)" 2>/dev/null || true
        sed -i '/xanmod/Id' "$main" 2>/dev/null || true
        moved=1
    fi
    [[ $moved -eq 1 ]] && info "Старые записи XanMod убраны (бэкапы *.bak.*)"
    return 0
}

fn_xanmod() {
    sep; echo -e "${BOLD}🚀 Установка ядра XanMod${RESET}"; sep

    if [[ "$(uname -m)" != "x86_64" ]]; then
        err "XanMod собирается только под x86_64 (сейчас: $(uname -m))"
        return 1
    fi
    ensure_deps || return 1
    mkdir -p /etc/apt/keyrings

    # 1. PGP-ключ
    info "Импортируем PGP-ключ XanMod..."
    local keytmp=/tmp/xanmod.key.$$
    if ! curl -fsSL --retry 2 --connect-timeout 10 https://dl.xanmod.org/archive.key -o "$keytmp" 2>/dev/null; then
        err "Не удалось скачать ключ (dl.xanmod.org/archive.key). Проверь сеть/DPI."
        rm -f "$keytmp"; return 1
    fi
    gpg --dearmor --yes -o "$XANMOD_KEYRING" "$keytmp" 2>/dev/null || \
        gpg --dearmor --yes -o "$XANMOD_KEYRING" < "$keytmp" 2>/dev/null || true
    rm -f "$keytmp"
    if [[ ! -s "$XANMOD_KEYRING" ]]; then
        err "Ключ XanMod не импортирован"
        return 1
    fi
    ok "Ключ: $XANMOD_KEYRING"

    # 2. Ветка репозитория (в 2026 — кодовое имя дистрибутива, а НЕ 'releases')
    info "Определяем ветку репозитория..."
    if ! _xanmod_pick_branch; then
        err "Не нашёл рабочую ветку репозитория XanMod"
        info "Проверь вручную: https://deb.xanmod.org/dists/"
        return 1
    fi
    echo "deb [signed-by=${XANMOD_KEYRING}] https://deb.xanmod.org ${XANMOD_BRANCH} main" > "$XANMOD_LIST"
    ok "Репозиторий: deb.xanmod.org ${XANMOD_BRANCH} main"

    # 2b. Старые файлы (например, с 'releases main') ломают apt update — убираем
    _xanmod_clean_sources
    if [[ -n "$(_os_codename)" && "$XANMOD_BRANCH" != "$(_os_codename)" ]]; then
        warn "Ветка ${XANMOD_BRANCH} отличается от кодового имени ОС ($(_os_codename)) — это нормально: XanMod собирает generic-пакеты"
    fi

    # 3. Индекс
    info "Обновляем индекс apt..."
    if apt-get update -o Acquire::Retries=3 >/tmp/vps-xanmod-apt.log 2>&1; then
        ok "Индекс обновлён"
    else
        warn "apt update с замечаниями:"
        grep -iE 'xanmod|NO_PUBKEY|404' /tmp/vps-xanmod-apt.log 2>/dev/null | head -6 || true
    fi

    # 4. Уровень CPU
    info "Определяем уровень CPU (x86-64 psABI)..."
    local CPU_LEVEL; CPU_LEVEL=$(_cpu_level)
    info "Уровень CPU: x86-64-${CPU_LEVEL}"

    local -a cands
    case "$CPU_LEVEL" in
        v4|v3) cands=(linux-xanmod-x64v3 linux-xanmod-edge-x64v3 linux-xanmod-lts-x64v3 linux-xanmod-x64v2) ;;
        v2)    cands=(linux-xanmod-x64v2 linux-xanmod-edge-x64v2 linux-xanmod-lts-x64v2) ;;
        *)     cands=(linux-xanmod-lts-x64v1 linux-xanmod-x64v2) ;;
    esac

    # 5. Выбор пакета
    local pkg="" c
    for c in "${cands[@]}"; do _apt_has "$c" && { pkg="$c"; break; }; done
    if [[ -z "$pkg" ]]; then
        for c in linux-xanmod linux-xanmod-lts linux-xanmod-edge; do _apt_has "$c" && { pkg="$c"; break; }; done
    fi
    if [[ -z "$pkg" ]]; then
        err "Пакет XanMod не найден в ветке '${XANMOD_BRANCH}'"
        info "Что реально доступно в apt:"
        apt-cache search '^linux-xanmod' 2>/dev/null | head -10 || true
        return 1
    fi

    # 6. Установка (с резервными вариантами)
    info "Устанавливаем: $pkg"
    if pkg_install "$pkg" >/tmp/vps-xanmod-install.log 2>&1; then
        ok "Ядро установлено: $pkg"
    else
        warn "Не удалось поставить $pkg, пробуем резервные варианты..."
        local alt done_flag=0
        for alt in "${cands[@]}"; do
            [[ "$alt" == "$pkg" ]] && continue
            _apt_has "$alt" || continue
            info "→ $alt"
            if pkg_install "$alt" >/tmp/vps-xanmod-install.log 2>&1; then
                ok "Установлен резервный вариант: $alt"; done_flag=1; break
            fi
        done
        if [[ $done_flag -eq 0 ]]; then
            err "Установка XanMod провалилась"
            tail -15 /tmp/vps-xanmod-install.log 2>/dev/null || true
            return 1
        fi
    fi

    # 7. Проверка результата
    local newkern
    newkern=$(ls -1 /boot/vmlinuz-*xanmod* 2>/dev/null | sed 's|.*/vmlinuz-||' | sort -V | tail -1)
    if [[ -n "$newkern" ]]; then
        ok "В /boot появилось ядро: $newkern"
    else
        warn "Файлы ядра в /boot не найдены (проверь: dpkg -l | grep xanmod)"
    fi
    info "Активно сейчас: $(uname -r) → перезагрузка нужна для загрузки XanMod"
}

fn_bbr() {
    sep; echo -e "${BOLD}📡 BBRv3 + fq qdisc${RESET}"; sep
    modprobe tcp_bbr 2>/dev/null || true
    sysctl -w net.core.default_qdisc=fq >/dev/null 2>&1 || true
    sysctl -w net.ipv4.tcp_congestion_control=bbr >/dev/null 2>&1 || true

    local f=/etc/sysctl.d/99-xanmod.conf
    mkdir -p /etc/sysctl.d
    touch "$f"
    if grep -q '^net.core.default_qdisc' "$f"; then
        sed -i 's|^net.core.default_qdisc.*|net.core.default_qdisc = fq|' "$f"
    else
        echo "net.core.default_qdisc = fq" >> "$f"
    fi
    if grep -q '^net.ipv4.tcp_congestion_control' "$f"; then
        sed -i 's|^net.ipv4.tcp_congestion_control.*|net.ipv4.tcp_congestion_control = bbr|' "$f"
    else
        echo "net.ipv4.tcp_congestion_control = bbr" >> "$f"
    fi

    local act; act=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null)
    if [[ "$act" == "bbr" ]]; then
        local kv; kv=$(uname -r | cut -d. -f1)
        ok "BBR активен (qdisc: fq)"
        [[ "$kv" -ge 6 ]] && info "На ядре 6.x+ в XanMod это BBRv3" || info "На старом ядре это BBRv1 — поставь XanMod для v3"
    else
        warn "BBR прописан в конфиг, активируется после reboot (текущий: ${act:-?})"
    fi
}

fn_tfo() {
    sep; echo -e "${BOLD}⚡ TCP Fast Open${RESET}"; sep
    sysctl -w net.ipv4.tcp_fastopen=3 >/dev/null 2>&1 || true
    local f=/etc/sysctl.d/99-xanmod.conf
    touch "$f"
    if grep -q '^net.ipv4.tcp_fastopen' "$f"; then
        sed -i 's|^net.ipv4.tcp_fastopen.*|net.ipv4.tcp_fastopen = 3|' "$f"
    else
        echo "net.ipv4.tcp_fastopen = 3" >> "$f"
    fi
    local act; act=$(sysctl -n net.ipv4.tcp_fastopen 2>/dev/null)
    [[ "$act" == "3" ]] && ok "TFO активен (3 = клиент + сервер)" || warn "TFO в конфиге, текущее значение: ${act:-0}"
}

fn_sysctl() {
    sep; echo -e "${BOLD}🔧 Настройка sysctl${RESET}"; sep
    modprobe nf_conntrack 2>/dev/null || true
    modprobe br_netfilter 2>/dev/null || true
    local f=/etc/sysctl.d/99-xanmod.conf
    info "Записываем $f ..."
    cat > "$f" <<'SYSEOF'
# VPS Ultimate — сетевые параметры

net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
net.ipv4.tcp_fastopen = 3

# Conntrack
net.netfilter.nf_conntrack_max = 524288
net.netfilter.nf_conntrack_tcp_timeout_time_wait = 30
net.netfilter.nf_conntrack_tcp_timeout_established = 600

# Буферы
net.core.rmem_max = 134217728
net.core.wmem_max = 134217728
net.core.rmem_default = 262144
net.core.wmem_default = 262144
net.core.netdev_max_backlog = 16384
net.core.somaxconn = 65535
net.ipv4.tcp_rmem = 4096 87380 134217728
net.ipv4.tcp_wmem = 4096 65536 134217728
net.ipv4.udp_rmem_min = 16384

# TCP
net.ipv4.tcp_max_syn_backlog = 8192
net.ipv4.tcp_syn_retries = 3
net.ipv4.tcp_synack_retries = 3
net.ipv4.tcp_tw_reuse = 1
net.ipv4.tcp_fin_timeout = 15
net.ipv4.tcp_rfc1337 = 1
net.ipv4.tcp_window_scaling = 1
net.ipv4.tcp_timestamps = 1
net.ipv4.tcp_sack = 1
net.ipv4.tcp_dsack = 1
net.ipv4.tcp_syncookies = 1

# Форвардинг (туннели)
net.ipv4.ip_forward = 1
net.ipv6.conf.all.forwarding = 1

# Лимиты
fs.file-max = 2097152
vm.max_map_count = 262144
SYSEOF

    sysctl --system >/tmp/vps-sysctl.log 2>&1 || warn "sysctl --system: есть неприменённые ключи (лог: /tmp/vps-sysctl.log)"

    if ! grep -q 'VPS Ultimate' /etc/security/limits.conf 2>/dev/null; then
        cat >> /etc/security/limits.conf <<'LIMEOF'

# VPS Ultimate
* soft nofile 1048576
* hard nofile 1048576
root soft nofile 1048576
root hard nofile 1048576
LIMEOF
    fi
    mkdir -p /etc/systemd/system.conf.d
    printf '[Manager]\nDefaultLimitNOFILE=1048576\n' > /etc/systemd/system.conf.d/limits.conf
    ok "sysctl применён"
}

fn_proxy_tune() {
    sep; echo -e "${BOLD}🔌 TCP-тюнинг для прокси${RESET}"; sep
    sysctl -w net.ipv4.tcp_keepalive_time=600   >/dev/null 2>&1 || true
    sysctl -w net.ipv4.tcp_keepalive_intvl=30   >/dev/null 2>&1 || true
    sysctl -w net.ipv4.tcp_keepalive_probes=5   >/dev/null 2>&1 || true
    sysctl -w net.ipv4.tcp_notsent_lowat=16384  >/dev/null 2>&1 || true

    local swap_on=0
    [[ -n "$(swapon --show --noheadings 2>/dev/null)" ]] && swap_on=1
    [[ $swap_on -eq 1 ]] && sysctl -w vm.swappiness=10 >/dev/null 2>&1 || true

    # Отдельный файл: переживает повторный запуск пункта «sysctl»
    local f=/etc/sysctl.d/99-vps-proxy.conf
    cat > "$f" <<'PROXYEOF'
# VPS Ultimate — прокси-тюнинг
# Мёртвые соединения закрываются за ~12 мин вместо ~2 часов
net.ipv4.tcp_keepalive_time = 600
net.ipv4.tcp_keepalive_intvl = 30
net.ipv4.tcp_keepalive_probes = 5
# Меньше задержка при мультиплексировании (HTTP/2, QUIC)
net.ipv4.tcp_notsent_lowat = 16384
PROXYEOF
    if [[ $swap_on -eq 1 ]]; then
        echo "vm.swappiness = 10" >> "$f"
    fi
    sysctl -p "$f" >/dev/null 2>&1 || true

    ok "Применено: keepalive 600/30/5, notsent_lowat=16384"
    [[ $swap_on -eq 1 ]] && info "swappiness=10" || info "swappiness пропущен (нет swap — создай в разделе «Система»)"
}

fn_detect_mtu() {
    local target="${1:-8.8.8.8}"
    DETECTED_MTU=0; MSS_V4=0; MSS_V6=0
    info "Поиск Path MTU (цель: $target)..."
    if ! ping -c 1 -W 2 "$target" >/dev/null 2>&1; then
        warn "Хост недоступен — используем rt mtu"
        return 1
    fi
    local low=576 high=1500 best=1500 mid data
    while [[ $((high - low)) -gt 1 ]]; do
        mid=$(( (low + high) / 2 )); data=$(( mid - 28 )); [[ $data -lt 0 ]] && data=0
        # shellcheck disable=SC1010  # -M do — аргумент ping, не ключевое слово
        if ping -M do -s "$data" -c 2 -W 3 "$target" >/dev/null 2>&1; then best=$mid; low=$mid; else high=$mid; fi
    done
    DETECTED_MTU=$best
    MSS_V4=$(( DETECTED_MTU - 40 ))
    MSS_V6=$(( DETECTED_MTU - 60 ))
    ok "Path MTU: ${DETECTED_MTU} | MSS IPv4: ${MSS_V4} | MSS IPv6: ${MSS_V6}"
}

fn_mss() {
    sep; echo -e "${BOLD}🔒 MSS Clamping (nftables)${RESET}"; sep
    echo ""
    echo -e "  ${GREEN}1)${RESET} 🤖 Авто ${DIM}(rt mtu из таблицы маршрутов)${RESET}"
    echo -e "  ${GREEN}2)${RESET} 🔍 Адаптивный ${DIM}(бинарный поиск Path MTU)${RESET}"
    echo -e "  ${GREEN}3)${RESET} ✏️  Ручной ${DIM}(1420 WireGuard, 1492 PPPoE, 1500 Ethernet)${RESET}"
    echo ""
    read -rp "  Режим [1-3, Enter=1]: " m; m="${m:-1}"

    local use_rt=1
    DETECTED_MTU=0; MSS_V4=0; MSS_V6=0
    case "$m" in
        2) fn_detect_mtu "8.8.8.8" && use_rt=0 || use_rt=1 ;;
        3)
            read -rp "  MTU [576-9000, Enter=1500]: " v; v="${v:-1500}"
            if [[ "$v" =~ ^[0-9]+$ ]] && [ "$v" -ge 576 ] && [ "$v" -le 9000 ]; then
                DETECTED_MTU=$v; MSS_V4=$(( v - 40 )); MSS_V6=$(( v - 60 )); use_rt=0
                info "MTU: $DETECTED_MTU | MSS IPv4: $MSS_V4 | MSS IPv6: $MSS_V6"
            else
                warn "Некорректный MTU — авто-режим"
            fi ;;
        *) info "Режим: авто (rt mtu)" ;;
    esac

    info "Проверяем nftables..."
    if ! command -v nft >/dev/null 2>&1; then
        pkg_install nftables >/dev/null 2>&1 || { err "Не удалось установить nftables"; return 1; }
    fi
    systemctl enable nftables >/dev/null 2>&1 || true

    local conf=/etc/nftables.conf
    [[ -f "$conf" ]] && cp -a "$conf" "${conf}.bak.$(date +%Y%m%d%H%M%S)" 2>/dev/null || true

    if [[ $use_rt -eq 1 ]]; then
        cat > "$conf" <<'NFTEOF'
#!/usr/sbin/nft -f
# VPS Ultimate — MSS Clamping (авто rt mtu)
flush ruleset
table inet mangle {
    chain forward {
        type filter hook forward priority mangle; policy accept;
        tcp flags syn tcp option maxseg size set rt mtu
    }
    chain output {
        type filter hook output priority mangle; policy accept;
        tcp flags syn tcp option maxseg size set rt mtu
    }
}
NFTEOF
    else
        cat > "$conf" <<NFTEOF
#!/usr/sbin/nft -f
# VPS Ultimate — MSS Clamping (MTU: ${DETECTED_MTU})
flush ruleset
table inet mangle {
    chain forward {
        type filter hook forward priority mangle; policy accept;
        meta nfproto ipv4 tcp flags syn tcp option maxseg size set ${MSS_V4}
        meta nfproto ipv6 tcp flags syn tcp option maxseg size set ${MSS_V6}
    }
    chain output {
        type filter hook output priority mangle; policy accept;
        meta nfproto ipv4 tcp flags syn tcp option maxseg size set ${MSS_V4}
        meta nfproto ipv6 tcp flags syn tcp option maxseg size set ${MSS_V6}
    }
}
NFTEOF
    fi

    if systemctl restart nftables 2>/dev/null; then
        ok "nftables перезапущен"
    elif nft -f "$conf" 2>/dev/null; then
        ok "Правила загружены вручную (nft -f)"
    else
        err "Не удалось применить правила nftables"
        return 1
    fi
    nft list ruleset 2>/dev/null | head -20 || true
    ok "MSS Clamping настроен"
}

fn_cake() {
    sep; echo -e "${BOLD}📦 CAKE → fq qdisc${RESET}"; sep

    cat > /usr/local/sbin/tc-fq-apply <<'TCFQ'
#!/bin/bash
for i in $(ip -o link show up | awk -F': ' '{print $2}' | cut -d@ -f1 | grep -Ev '^(lo|docker|br-|veth|virbr)'); do
    tc qdisc replace dev "$i" root fq limit 10000 >/dev/null 2>&1 || true
done
TCFQ
    chmod +x /usr/local/sbin/tc-fq-apply

    local i q
    for i in $(ip -o link show up | awk -F': ' '{print $2}' | cut -d@ -f1); do
        [[ "$i" == "lo" || "$i" =~ ^(docker|br-|veth|virbr) ]] && continue
        q=$(tc qdisc show dev "$i" 2>/dev/null | awk '{print $2; exit}')
        info "  $i: qdisc = ${q:-неизвестно}"
        tc qdisc replace dev "$i" root fq limit 10000 2>/dev/null && ok "fq на $i" || warn "не удалось на $i"
    done

    cat > /etc/systemd/system/tc-fq-optimize.service <<'SVCEOF'
[Unit]
Description=Apply fq qdisc to network interfaces
After=network.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/tc-fq-apply
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
SVCEOF

    systemctl daemon-reload
    systemctl enable tc-fq-optimize.service >/dev/null 2>&1 || true
    ok "Сервис tc-fq-optimize включён"
}

# =============================================================================
# БЛОК 2. REMNANODE
# =============================================================================
REMNA_DIR="/opt/remnanode"
CERTBOT_DIR="/opt/certbot"
CADDY_DIR="/opt/caddy"

check_docker() {
    if ! command -v docker >/dev/null 2>&1; then
        warn "Docker не найден — устанавливаем"
        if ! curl -fsSL https://get.docker.com | sh; then
            err "Ошибка установки Docker"; return 1
        fi
        systemctl enable --now docker >/dev/null 2>&1 || true
    fi
    command -v docker >/dev/null 2>&1 || { err "Docker недоступен"; return 1; }
    if ! docker compose version >/dev/null 2>&1; then
        err "Не найден плагин 'docker compose' (v2)"
        info "Установи: apt install docker-compose-plugin"
        return 1
    fi
    ok "Docker: $(docker --version | awk '{print $3}' | tr -d ',')"
}

_ask_node_params() {
    read -rp "  NODE_PORT (порт из панели Remnawave): " NODE_PORT
    while [[ -z "$NODE_PORT" || ! "$NODE_PORT" =~ ^[0-9]+$ ]]; do
        warn "Порт должен быть числом"
        read -rp "  NODE_PORT: " NODE_PORT
    done
    echo ""
    read -rp "  SECRET_KEY (секретный ключ из панели): " SECRET_KEY
    while [[ -z "$SECRET_KEY" ]]; do
        warn "Ключ не может быть пустым"
        read -rp "  SECRET_KEY: " SECRET_KEY
    done
}

_write_node_compose() {
    local extra_env="${1:-}" extra_tail="${2:-}"
    cat > "${REMNA_DIR}/docker-compose.yml" <<EOF
services:
  remnanode:
    container_name: remnanode
    hostname: remnanode
    image: remnawave/node:latest
    network_mode: host
    restart: always
    cap_add:
      - NET_ADMIN
    ulimits:
      nofile:
        soft: 1048576
        hard: 1048576
    environment:
      - NODE_PORT=${NODE_PORT}
      - SECRET_KEY=${SECRET_KEY}${extra_env}
${extra_tail}
EOF
}

_node_follow_logs() {
    echo ""
    docker compose -f "${REMNA_DIR}/docker-compose.yml" logs --tail=30 -t
    echo ""
    read -rp "  Следить за логами в реальном времени? [y/N]: " c
    if [[ "$c" =~ ^[Yy]$ ]]; then
        info "Ctrl+C — выход"
        docker compose -f "${REMNA_DIR}/docker-compose.yml" logs -f -t
    fi
}

# --- Сайт-заглушка ---------------------------------------------------------
# Что отдавать на домене вместо прокси. Всё локальное, без внешних запросов.
_stub_status() {
    cat > "${CADDY_DIR}/site/index.html" <<'STUBEOF'
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="UTF-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Service Status</title>
<style>
body{font-family:-apple-system,BlinkMacSystemFont,'Segoe UI',Roboto,sans-serif;display:flex;justify-content:center;align-items:center;height:100vh;margin:0;background:#0f172a;color:#f8fafc}
.card{text-align:center;padding:2.5rem;border-radius:14px;background:#1e293b;box-shadow:0 10px 30px rgba(0,0,0,.3)}
h1{margin-bottom:.5rem;font-size:1.8rem;display:flex;align-items:center;justify-content:center;gap:.6rem}
p{color:#94a3b8;font-size:1rem}
.dot{width:10px;height:10px;border-radius:50%;background:#22c55e;box-shadow:0 0 0 4px rgba(34,197,94,.15);animation:pulse 2.4s ease-in-out infinite}
@keyframes pulse{0%,100%{box-shadow:0 0 0 4px rgba(34,197,94,.15)}50%{box-shadow:0 0 0 8px rgba(34,197,94,.05)}}
.meta{margin-top:1.1rem;color:#64748b;font-size:.8rem;font-variant-numeric:tabular-nums}
</style>
</head>
<body>
<div class="card">
<h1><span class="dot"></span>Service Status: Online</h1>
<p>Telemetry gateway and secure API endpoint.</p>
<div class="meta"><span id="up">uptime 99.98%</span> &middot; <span id="upd">checked 0s ago</span></div>
</div>
<script>
(function(){
  var up=99.98, upd=0;
  var el=function(i){return document.getElementById(i);};
  function render(){
    el('up').textContent='uptime '+up.toFixed(2)+'%';
    el('upd').textContent='checked '+upd+'s ago';
  }
  setInterval(function(){
    upd = upd >= 14 ? 0 : upd + 1;
    if(Math.random()<.3) up=Math.max(99.9,Math.min(100,up+(Math.random()*2-1)*0.02));
    render();
  },1000);
  render();
})();
</script>
</body>
</html>
STUBEOF
    _STUB_NAME="Service Status"; _STUB_ID=1
}

_stub_nginx() {
    cat > "${CADDY_DIR}/site/index.html" <<'STUBEOF'
<!DOCTYPE html>
<html>
<head>
<meta charset="UTF-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Welcome to nginx!</title>
<style>
html { color-scheme: light dark; }
body { width: 35em; margin: 0 auto; font-family: Tahoma, Verdana, Arial, sans-serif; }
</style>
</head>
<body>
<h1>Welcome to nginx!</h1>
<p>If you see this page, the nginx web server is successfully installed and
working. Further configuration is required.</p>

<p>For online documentation and support please refer to
<a href="http://nginx.org/">nginx.org</a>.<br/>
Commercial support is available at
<a href="http://nginx.com/">nginx.com</a>.</p>

<p><em>Thank you for using nginx.</em></p>
</body>
</html>
STUBEOF
    _STUB_NAME="Welcome to nginx"; _STUB_ID=5
}

_stub_landing() {
    cat > "${CADDY_DIR}/site/index.html" <<'STUBEOF'
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="UTF-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Aurora Systems — Cloud &amp; Infrastructure</title>
<style>
*{box-sizing:border-box;margin:0;padding:0}
body{font-family:-apple-system,BlinkMacSystemFont,'Segoe UI',Roboto,sans-serif;color:#1f2937;background:#fff;line-height:1.6}
header{padding:1.2rem 1.5rem;border-bottom:1px solid #e5e7eb;display:flex;justify-content:space-between;align-items:center;max-width:1000px;margin:0 auto}
.logo{font-weight:700;letter-spacing:.5px}
nav a{margin-left:1.2rem;color:#4b5563;text-decoration:none;font-size:.95rem}
.hero{max-width:1000px;margin:0 auto;padding:4.5rem 1.5rem 3rem;text-align:center}
.hero h1{font-size:2.4rem;line-height:1.2;margin-bottom:1rem}
.hero p{color:#6b7280;font-size:1.1rem;max-width:620px;margin:0 auto}
.cards{max-width:1000px;margin:2.5rem auto 4rem;padding:0 1.5rem;display:grid;gap:1.2rem;grid-template-columns:repeat(auto-fit,minmax(240px,1fr))}
.card{border:1px solid #e5e7eb;border-radius:12px;padding:1.5rem}
.card h3{font-size:1.05rem;margin-bottom:.5rem}
.card p{color:#6b7280;font-size:.95rem}
footer{border-top:1px solid #e5e7eb;padding:1.5rem;text-align:center;color:#9ca3af;font-size:.85rem}
</style>
</head>
<body>
<header><div class="logo">AURORA SYSTEMS</div>
<nav><a href="#s">Services</a><a href="#a">About</a><a href="#c">Contact</a></nav></header>
<section class="hero">
<h1>Infrastructure that simply works</h1>
<p>We help engineering teams run reliable cloud platforms: migration, automation and monitoring.</p>
</section>
<section class="cards" id="s">
<div class="card"><h3>Cloud migration</h3><p>Move services to managed platforms without downtime.</p></div>
<div class="card"><h3>Automation</h3><p>CI/CD pipelines, infrastructure as code, reproducible environments.</p></div>
<div class="card"><h3>Observability</h3><p>Metrics, logs and alerts tuned to what actually matters.</p></div>
</section>
<footer id="c">&copy; 2026 Aurora Systems. All rights reserved.</footer>
</body>
</html>
STUBEOF
    _STUB_NAME="Лендинг компании"; _STUB_ID=6
}

_stub_blog() {
    cat > "${CADDY_DIR}/site/index.html" <<'STUBEOF'
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="UTF-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Notes on infrastructure — deploying three times faster</title>
<style>
body{font-family:Georgia,'Times New Roman',serif;color:#1f2937;background:#fafaf9;line-height:1.75}
main{max-width:680px;margin:0 auto;padding:3.5rem 1.4rem 5rem}
h1{font-size:2rem;line-height:1.25;margin-bottom:.6rem;font-family:-apple-system,BlinkMacSystemFont,'Segoe UI',Roboto,sans-serif}
.meta{color:#9ca3af;font-size:.85rem;margin-bottom:2rem}
p{margin-bottom:1.15rem}
h2{font-size:1.15rem;margin:2rem 0 .7rem;font-family:-apple-system,BlinkMacSystemFont,'Segoe UI',Roboto,sans-serif}
code{background:#f3f4f6;padding:.1rem .35rem;border-radius:4px;font-size:.9em}
</style>
</head>
<body>
<main>
<h1>How we cut deployment time by two thirds</h1>
<div class="meta">Notes on infrastructure &middot; 12 min read</div>
<p>Six months ago a release took us forty minutes and required two engineers on call. Today it takes twelve and nobody has to watch it. This note is about the boring changes that made the difference.</p>
<h2>Start with the timeline, not the tooling</h2>
<p>We exported every pipeline run into a single table and sorted steps by duration. The picture was unflattering: image builds dominated, and half of them rebuilt layers that had not changed.</p>
<h2>Caching, then parallelism</h2>
<p>Layer caching removed roughly fifteen minutes. Parallelising the test suites another six. Nothing exotic — just <code>cache-from</code> and splitting jobs by module.</p>
<h2>What we would do differently</h2>
<p>We spent two weeks evaluating orchestration platforms before measuring where the time actually went. The measurement took an afternoon and answered the question immediately.</p>
<p>If you are starting from scratch, resist the urge to redesign the pipeline first. Instrument it, then delete the slowest step. Repeat.</p>
</main>
</body>
</html>
STUBEOF
    _STUB_NAME="Статья в блоге"; _STUB_ID=7
}

_stub_empty() {
    cat > "${CADDY_DIR}/site/index.html" <<'STUBEOF'
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="UTF-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title></title>
</head>
<body></body>
</html>
STUBEOF
    _STUB_NAME="Пустая страница"; _STUB_ID=8
}

_stub_game_mc() {
    cat > "${CADDY_DIR}/site/index.html" <<'STUBEOF'
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="UTF-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Aurora SMP — Server Status</title>
<style>
*{box-sizing:border-box;margin:0;padding:0}
body{min-height:100vh;display:flex;align-items:center;justify-content:center;padding:24px;background:radial-gradient(circle at 20% 10%,#14233a 0%,#080d16 55%);font-family:-apple-system,BlinkMacSystemFont,'Segoe UI',Roboto,sans-serif;color:#e2e8f0}
.card{width:100%;max-width:430px;background:#0f172a;border:1px solid #1e2a3f;border-radius:16px;padding:22px;box-shadow:0 18px 50px rgba(0,0,0,.45)}
.head{display:flex;align-items:center;justify-content:space-between;gap:12px}
.name{display:flex;align-items:center;font-weight:600;font-size:1.02rem}
.dot{width:9px;height:9px;border-radius:50%;background:#22c55e;box-shadow:0 0 0 4px rgba(34,197,94,.13);margin-right:10px;flex:none;animation:pulse 2.4s ease-in-out infinite}
@keyframes pulse{0%,100%{box-shadow:0 0 0 4px rgba(34,197,94,.13)}50%{box-shadow:0 0 0 7px rgba(34,197,94,.06)}}
.tag{font-size:.7rem;letter-spacing:.08em;text-transform:uppercase;color:#7dd3fc;background:rgba(56,189,248,.1);border:1px solid rgba(56,189,248,.25);padding:4px 8px;border-radius:99px}
.motd{color:#94a3b8;font-size:.9rem;margin:12px 0 18px}
.grid{display:grid;grid-template-columns:1fr 1fr;gap:10px}
.box{background:#0b1220;border:1px solid #1b2536;border-radius:11px;padding:12px}
.k{font-size:.68rem;letter-spacing:.07em;text-transform:uppercase;color:#64748b}
.v{font-size:1.05rem;font-weight:600;margin-top:4px;font-variant-numeric:tabular-nums}
.v small{font-size:.75rem;font-weight:400;color:#64748b}
.bar{height:6px;border-radius:99px;background:#1b2536;margin-top:16px;overflow:hidden}
.bar i{display:block;height:100%;width:23%;background:linear-gradient(90deg,#38bdf8,#22c55e);border-radius:99px;transition:width .9s ease}
.foot{display:flex;justify-content:space-between;color:#64748b;font-size:.75rem;margin-top:8px}
.act{margin-top:14px;padding-top:12px;border-top:1px solid #1b2536;font-size:.78rem;line-height:18px;height:30px;color:#7c8ba1;overflow:hidden;white-space:nowrap;text-overflow:ellipsis}
.act b{color:#cbd5e1;font-weight:500}
</style>
</head>
<body>
<div class="card">
<div class="head"><div class="name"><span class="dot"></span>Aurora SMP</div><span class="tag">online</span></div>
<div class="motd">Survival &middot; Java Edition &middot; whitelist weekends</div>
<div class="grid">
<div class="box"><div class="k">Players</div><div class="v"><span id="pl">14</span> <small>/ 60</small></div></div>
<div class="box"><div class="k">Version</div><div class="v">1.21.4</div></div>
<div class="box"><div class="k">Latency</div><div class="v"><span id="lat">24</span> <small>ms</small></div></div>
<div class="box"><div class="k">TPS</div><div class="v" id="tps">19.8</div></div>
</div>
<div class="bar"><i id="bar"></i></div>
<div class="foot"><span id="up">Uptime 12d 6h</span><span id="upd">Updated 0s ago</span></div>
<div class="act" id="act"></div>
</div>
<script>
(function(){
  var pl=14, max=60, lat=24, tps=19.8, up=12*86400+6*3600, upd=0;
  var names=['Steve','Alex','Herobrine','Notch','Dinnerbone','Grumm','Jeb_','Ph1lza','Techno','Dream'];
  var acts=['<b>%n</b> joined the game','<b>%n</b> left the game','<b>%n</b> advanced to Nether','<b>%n</b> found diamonds','<b>%n</b> was slain by Zombie'];
  var el=function(i){return document.getElementById(i);};
  function rnd(a,b){return a+Math.random()*(b-a);}
  function upStr(s){var d=Math.floor(s/86400),h=Math.floor(s%86400/3600),m=Math.floor(s%3600/60);return 'Uptime '+d+'d '+h+'h '+m+'m';}
  function render(){
    el('pl').textContent=pl;
    el('lat').textContent=Math.round(lat);
    el('tps').textContent=tps.toFixed(1);
    el('bar').style.width=(pl/max*100).toFixed(1)+'%';
    el('up').textContent=upStr(up);
    el('upd').textContent='Updated '+upd+'s ago';
  }
  function tick(){
    var d=Math.random()<.45?1:(Math.random()<.5?-1:0);
    pl=Math.max(7,Math.min(23,pl+d));
    lat=Math.max(16,Math.min(38,lat+rnd(-4,4)));
    tps=Math.max(19.2,Math.min(20,tps+rnd(-.25,.25)));
    render();
  }
  function actTick(){
    var t=acts[Math.floor(Math.random()*acts.length)].replace('%n',names[Math.floor(Math.random()*names.length)]);
    el('act').innerHTML=t;
  }
  setInterval(function(){upd++;up++;render();},1000);
  setInterval(tick,3200);
  setInterval(function(){upd=0;render();},15000);
  setInterval(actTick,5200);
  render();actTick();
})();
</script>
</body>
</html>
STUBEOF
    _STUB_NAME="Игровой сервер (Minecraft)"; _STUB_ID=2
}

_stub_game_cs() {
    cat > "${CADDY_DIR}/site/index.html" <<'STUBEOF'
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="UTF-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Aurora #1 — Game Server</title>
<style>
*{box-sizing:border-box;margin:0;padding:0}
body{min-height:100vh;display:flex;align-items:center;justify-content:center;padding:24px;background:radial-gradient(circle at 80% 0%,#1b2334 0%,#080b11 60%);font-family:-apple-system,BlinkMacSystemFont,'Segoe UI',Roboto,sans-serif;color:#e5e7eb}
.card{width:100%;max-width:470px;background:#111827;border:1px solid #1f2937;border-radius:14px;overflow:hidden;box-shadow:0 18px 50px rgba(0,0,0,.5)}
.top{padding:18px 20px;background:linear-gradient(180deg,#151f31,#111827);border-bottom:1px solid #1f2937;display:flex;justify-content:space-between;align-items:center}
.title{font-weight:600}
.state{font-size:.72rem;letter-spacing:.08em;text-transform:uppercase;color:#34d399;display:flex;align-items:center;gap:6px}
.state i{width:8px;height:8px;border-radius:50%;background:#34d399;box-shadow:0 0 0 4px rgba(52,211,153,.12);animation:pulse 2.2s ease-in-out infinite}
@keyframes pulse{0%,100%{box-shadow:0 0 0 4px rgba(52,211,153,.12)}50%{box-shadow:0 0 0 7px rgba(52,211,153,.05)}}
.rows{padding:6px 20px 16px}
.row{display:flex;justify-content:space-between;padding:11px 0;border-bottom:1px solid #1b2432;font-size:.92rem}
.row:last-child{border-bottom:0}
.row span:first-child{color:#94a3b8}
.row span:last-child{font-variant-numeric:tabular-nums}
.score{display:flex;align-items:center;justify-content:center;gap:14px;padding:14px 20px;background:#0b1220;border-top:1px solid #1f2937;border-bottom:1px solid #1f2937;font-variant-numeric:tabular-nums}
.score .t{font-size:.7rem;letter-spacing:.08em;text-transform:uppercase;color:#94a3b8}
.score .n{font-size:1.5rem;font-weight:600}
.score .n.ct{color:#60a5fa}
.score .n.t{color:#fbbf24}
.map{padding:12px 20px;background:#0b1220;display:flex;justify-content:space-between;font-size:.85rem;color:#94a3b8}
.map b{color:#e5e7eb;font-weight:600}
.foot{padding:14px 20px;color:#6b7280;font-size:.75rem;display:flex;justify-content:space-between}
.feed{padding:0 20px 14px;font-size:.76rem;line-height:18px;height:32px;color:#7c8ba1;overflow:hidden;white-space:nowrap;text-overflow:ellipsis;background:#0b1220}
.feed b{color:#cbd5e1;font-weight:500}
</style>
</head>
<body>
<div class="card">
<div class="top">
<div class="title">Aurora #1 &mdash; Public</div>
<div class="state"><i></i>online</div>
</div>
<div class="rows">
<div class="row"><span>Address</span><span>aurora-servers.net:27015</span></div>
<div class="row"><span>Players</span><span><span id="pl">18</span> / 24</span></div>
<div class="row"><span>Tickrate</span><span>128</span></div>
<div class="row"><span>Ping</span><span><span id="ping">12</span> ms</span></div>
<div class="row"><span>Vac</span><span>secured</span></div>
</div>
<div class="score">
<span class="t">CT</span><span class="n ct" id="sct">7</span>
<span class="t">:</span>
<span class="n t" id="st">5</span><span class="t">T</span>
</div>
<div class="map"><span>Current map</span><b>de_dust2</b></div>
<div class="feed" id="feed"></div>
<div class="foot"><span id="up">Uptime 3d 14h</span><span>Region: EU-West</span></div>
</div>
<script>
(function(){
  var pl=18, max=24, ping=12, sct=7, st=5, up=3*86400+14*3600;
  var names=['s1mple','ZywOo','device','NiKo','m0NESY','ropz','sh1ro','b1t'];
  var el=function(i){return document.getElementById(i);};
  function rnd(a,b){return a+Math.random()*(b-a);}
  function upStr(s){var d=Math.floor(s/86400),h=Math.floor(s%86400/3600);return 'Uptime '+d+'d '+h+'h';}
  function render(){
    el('pl').textContent=pl;
    el('ping').textContent=Math.round(ping);
    el('sct').textContent=sct;
    el('st').textContent=st;
    el('up').textContent=upStr(up);
  }
  function tick(){
    var d=Math.random()<.4?1:(Math.random()<.5?-1:0);
    pl=Math.max(9,Math.min(24,pl+d));
    ping=Math.max(6,Math.min(28,ping+rnd(-3,3)));
    if(Math.random()<.18){ if(Math.random()<.5) sct++; else st++; }
    if(sct+st>30){ sct=0; st=0; }
    render();
  }
  function feed(){
    var n=names[Math.floor(Math.random()*names.length)];
    var k=Math.random();
    var t = k<.6 ? '<b>'+n+'</b> killed <b>'+names[Math.floor(Math.random()*names.length)]+'</b>' :
            k<.85 ? '<b>'+n+'</b> joined the server' : '<b>'+n+'</b> left the server';
    el('feed').innerHTML=t;
  }
  setInterval(function(){up++;render();},1000);
  setInterval(tick,2800);
  setInterval(feed,4200);
  render();feed();
})();
</script>
</body>
</html>
STUBEOF
    _STUB_NAME="Игровой сервер (CS2)"; _STUB_ID=3
}

_stub_dash() {
    cat > "${CADDY_DIR}/site/index.html" <<'STUBEOF'
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="UTF-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Status — All systems operational</title>
<style>
*{box-sizing:border-box;margin:0;padding:0}
body{min-height:100vh;padding:32px 20px;background:#070b12;font-family:-apple-system,BlinkMacSystemFont,'Segoe UI',Roboto,sans-serif;color:#e2e8f0;display:flex;justify-content:center;align-items:flex-start}
.wrap{width:100%;max-width:720px}
.head{display:flex;align-items:center;justify-content:space-between;margin-bottom:22px}
h1{font-size:1.15rem;font-weight:600}
.ok{display:flex;align-items:center;gap:8px;color:#34d399;font-size:.85rem}
.ok i{width:9px;height:9px;border-radius:50%;background:#34d399;box-shadow:0 0 0 4px rgba(52,211,153,.12);animation:pulse 2.4s ease-in-out infinite}
@keyframes pulse{0%,100%{box-shadow:0 0 0 4px rgba(52,211,153,.12)}50%{box-shadow:0 0 0 7px rgba(52,211,153,.05)}}
.grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(155px,1fr));gap:12px}
.m{background:#0e1520;border:1px solid #1a2333;border-radius:12px;padding:16px}
.k{font-size:.68rem;letter-spacing:.07em;text-transform:uppercase;color:#64748b}
.v{font-size:1.5rem;font-weight:600;margin-top:6px;font-variant-numeric:tabular-nums}
.v small{font-size:.7rem;font-weight:400;color:#64748b;margin-left:2px}
.spark{margin-top:12px;background:#0e1520;border:1px solid #1a2333;border-radius:12px;padding:16px}
.spark .k{margin-bottom:10px}
.legend{display:flex;gap:14px;font-size:.7rem;color:#64748b;margin-top:8px}
.legend b{font-weight:500;color:#94a3b8}
.foot{margin-top:14px;color:#5b6577;font-size:.75rem;display:flex;justify-content:space-between}
</style>
</head>
<body>
<div class="wrap">
<div class="head"><h1>Service overview</h1><div class="ok"><i></i>All systems operational</div></div>
<div class="grid">
<div class="m"><div class="k">Uptime</div><div class="v"><span id="up">99.98</span><small>%</small></div></div>
<div class="m"><div class="k">Latency</div><div class="v"><span id="lat">18</span><small>ms</small></div></div>
<div class="m"><div class="k">Requests</div><div class="v"><span id="rq">1.2</span><small>k/min</small></div></div>
<div class="m"><div class="k">Error rate</div><div class="v"><span id="er">0.02</span><small>%</small></div></div>
</div>
<div class="spark">
<div class="k">Traffic — last 24 hours</div>
<svg viewBox="0 0 600 90" width="100%" height="90" preserveAspectRatio="none" aria-hidden="true">
<polyline id="l1" fill="none" stroke="#38bdf8" stroke-width="2" points=""/>
<polyline id="l2" fill="none" stroke="#22c55e" stroke-width="1.5" stroke-dasharray="4 4" points=""/>
</svg>
<div class="legend"><span><b style="color:#38bdf8">—</b> requests</span><span><b style="color:#22c55e">--</b> errors</span></div>
<div class="foot"><span>api &middot; edge &middot; storage</span><span id="upd">updated 0s ago</span></div>
</div>
</div>
<script>
(function(){
  var N=21, W=600, H=90;
  var a=[], b=[], lat=18, rq=1.2, er=0.02, up=99.98, upd=0;
  var el=function(i){return document.getElementById(i);};
  function rnd(x){return (Math.random()*2-1)*x;}
  for(var i=0;i<N;i++){ a.push(46+rnd(10)); b.push(68+rnd(6)); }
  function path(arr){
    var step=W/(N-1), out=[];
    for(var i=0;i<N;i++){
      var y=Math.max(6,Math.min(H-6,arr[i]));
      out.push((i*step).toFixed(1)+','+y.toFixed(1));
    }
    return out.join(' ');
  }
  function render(){
    el('l1').setAttribute('points',path(a));
    el('l2').setAttribute('points',path(b));
    el('lat').textContent=Math.round(lat);
    el('rq').textContent=rq.toFixed(1);
    el('er').textContent=er.toFixed(2);
    el('up').textContent=up.toFixed(2);
    el('upd').textContent='updated '+upd+'s ago';
  }
  function tick(){
    a.shift(); a.push(a[a.length-1]+rnd(7));
    b.shift(); b.push(b[b.length-1]+rnd(3));
    lat=Math.max(9,Math.min(34,lat+rnd(4)));
    rq=Math.max(0.6,Math.min(2.4,rq+rnd(0.18)));
    er=Math.max(0.0,Math.min(0.12,er+rnd(0.02)));
    up=Math.max(99.90,Math.min(100,up+rnd(0.02)));
    render();
  }
  setInterval(function(){upd++;render();},1000);
  setInterval(function(){upd=0;tick();},2500);
  render();
})();
</script>
</body>
</html>
STUBEOF
    _STUB_NAME="Панель мониторинга"; _STUB_ID=4
}

_stub_custom() {
    local src
    echo ""
    read -rp "  Путь к файлу index.html или URL: " src
    [[ -z "$src" ]] && { warn "Пусто — оставляю как есть"; return 1; }
    if [[ "$src" =~ ^https?:// ]]; then
        curl -fsSL --max-time 30 "$src" -o "${CADDY_DIR}/site/index.html" 2>/dev/null \
            || { err "Не удалось скачать: $src"; return 1; }
    elif [[ -f "$src" ]]; then
        cp -f "$src" "${CADDY_DIR}/site/index.html" || { err "Не удалось скопировать: $src"; return 1; }
    else
        err "Файл не найден: $src"; return 1
    fi
    if ! grep -qi '<html\|<!doctype\|<body' "${CADDY_DIR}/site/index.html" 2>/dev/null; then
        warn "Похоже, это не HTML — проверь содержимое"
    fi
    _STUB_NAME="Свой HTML"; _STUB_ID=0
}

_pick_stub_page() {
    local def="${1-1}" ch
    _STUB_NAME=""
    echo ""
    sep
    echo -e "  ${BOLD}Заглушка — что отдавать на домене:${RESET}"
    echo -e "  ${GREEN}1)${RESET} Service Status ${DIM}(виджет: онлайн, аптайм)${RESET}"
    echo -e "  ${GREEN}2)${RESET} Игровой сервер — Minecraft ${DIM}(живые: игроки, пинг, TPS)${RESET}"
    echo -e "  ${GREEN}3)${RESET} Игровой сервер — CS2 ${DIM}(живые: счёт, игроки, киллфид)${RESET}"
    echo -e "  ${GREEN}4)${RESET} Панель мониторинга ${DIM}(живой график трафика)${RESET}"
    echo -e "  ${GREEN}5)${RESET} Welcome to nginx ${DIM}(классическая заглушка)${RESET}"
    echo -e "  ${GREEN}6)${RESET} Лендинг компании ${DIM}(нейтральный сайт-визитка)${RESET}"
    echo -e "  ${GREEN}7)${RESET} Статья в блоге ${DIM}(текстовая страница)${RESET}"
    echo -e "  ${GREEN}8)${RESET} Пустая страница ${DIM}(200 OK, пусто)${RESET}"
    echo -e "  ${GREEN}9)${RESET} Свой HTML ${DIM}(путь к файлу или URL)${RESET}"
    if [[ -n "$def" ]]; then
        read -rp "  Выбери [1-9, Enter — ${def}]: " ch
    else
        read -rp "  Выбери [1-9, Enter — не менять]: " ch
        [[ -z "$ch" ]] && { info "Оставил как есть"; return 0; }
    fi
    ch="${ch:-$def}"
    case "$ch" in
        1) _stub_status                                  ;;
        2) _stub_game_mc                                 ;;
        3) _stub_game_cs                                 ;;
        4) _stub_dash                                    ;;
        5) _stub_nginx                                   ;;
        6) _stub_landing                                 ;;
        7) _stub_blog                                    ;;
        8) _stub_empty                                   ;;
        9) _stub_custom || { warn "Оставляю прежнюю"; return 0; } ;;
        *) warn "Неверный выбор — Service Status"; _stub_status ;;
    esac
    [[ -n "$_STUB_NAME" ]] && ok "Заглушка: ${_STUB_NAME}"
    return 0
}

fn_caddy_stub() {
    sep; echo -e "${BOLD}🖼️  Сайт-заглушка${RESET}"; sep
    if [[ ! -d "${CADDY_DIR}/site" ]]; then
        err "Caddy не установлен — сначала пункт 3 или 4"
        return 1
    fi
    _pick_stub_page ""
    if docker ps --format '{{.Names}}' 2>/dev/null | grep -qx caddy; then
        ok "Caddy отдаёт новый файл сразу (перезапуск не нужен)"
    else
        warn "Caddy не запущен: cd ${CADDY_DIR} && docker compose up -d"
    fi

    # путь XHTTP мог перестать сочетаться с новой страницей
    local cf="${CADDY_DIR}/Caddyfile" domain port cur email c
    if [[ -f "$cf" ]] && grep -q '127\.0\.0\.1:' "$cf" 2>/dev/null; then
        domain=$(grep -E '^[A-Za-z0-9._-]+ \{' "$cf" 2>/dev/null | head -1 | awk '{print $1}')
        port=$(grep -oE '127\.0\.0\.1:[0-9]+' "$cf" 2>/dev/null | head -1 | cut -d: -f2)
        cur=$(grep -oE 'reverse_proxy [^ ]+' "$cf" 2>/dev/null | head -1 | awk '{print $2}')
        cur="${cur%\*}"
        email=$(grep -E '^[[:space:]]+email ' "$cf" 2>/dev/null | head -1 | awk '{print $2}')
        if [[ -n "$domain" && -n "$port" ]]; then
            echo ""
            info "Текущий XHTTP: ${cur:-?} → 127.0.0.1:${port}"
            read -rp "  Подобрать путь под новую заглушку? [y/N]: " c
            if [[ "$c" =~ ^[Yy]$ ]]; then
                _pick_xhttp_path
                _write_caddyfile "$domain" "$email" "$XHTTP_PATH" "$port"
                if docker ps --format '{{.Names}}' 2>/dev/null | grep -qx caddy; then
                    if docker compose -f "${CADDY_DIR}/docker-compose.yml" exec -T caddy \
                            caddy reload --config /etc/caddy/Caddyfile >/dev/null 2>&1; then
                        ok "Caddy перечитал конфиг"
                    else
                        docker compose -f "${CADDY_DIR}/docker-compose.yml" restart caddy >/dev/null 2>&1 \
                            && ok "Caddy перезапущен"
                    fi
                fi
                warn "Обнови path в инбаунде VLESS+XHTTP в панели: ${XHTTP_PATH}"
            fi
        fi
    fi
}

# Правдоподобные пути XHTTP под выбранную заглушку
_xhttp_path_suggestions() {
    case "${_STUB_ID:-1}" in
        2) printf '%s\n' "/api/v1/status" "/api/server/status" "/api/v1/players" ;;
        3) printf '%s\n' "/api/v1/players" "/api/server/query" "/api/v1/scoreboard" ;;
        4) printf '%s\n' "/api/v1/metrics" "/metrics/api/query" "/api/v1/telemetry" ;;
        5) printf '%s\n' "/api/v1/ping" "/api/v1/health" "/api/v1/telemetry" ;;
        6) printf '%s\n' "/api/contact" "/api/v1/lead" "/api/v1/quote" ;;
        7) printf '%s\n' "/api/v1/posts" "/api/search" "/api/v1/feed" ;;
        *) printf '%s\n' "/api/v1/telemetry" "/api/v1/health" "/api/v1/events" ;;
    esac
}

# Спрашивает путь XHTTP, подставляя варианты под тему заглушки
_pick_xhttp_path() {
    local def="${1:-}" ch i=1 p
    local -a paths=()
    mapfile -t paths < <(_xhttp_path_suggestions)
    [[ -z "$def" ]] && def="${paths[0]}"
    echo ""
    sep
    echo -e "  ${BOLD}Путь XHTTP${RESET} ${DIM}— маскируется под запросы заглушки${RESET}"
    for p in "${paths[@]}"; do
        echo -e "  ${GREEN}${i})${RESET} ${CYAN}${p}${RESET}"
        i=$(( i + 1 ))
    done
    echo -e "  ${GREEN}${i})${RESET} Свой путь"
    read -rp "  Выбери [1-${i}, Enter — ${def}]: " ch
    ch="${ch:-1}"
    if [[ "$ch" =~ ^[0-9]+$ ]] && (( ch >= 1 && ch < i )); then
        XHTTP_PATH="${paths[$(( ch - 1 ))]}"
    elif [[ "$ch" == "$i" ]]; then
        read -rp "  Свой путь [/api/v1/telemetry]: " XHTTP_PATH
        XHTTP_PATH="${XHTTP_PATH:-$def}"
    else
        warn "Неверный выбор — беру ${def}"
        XHTTP_PATH="$def"
    fi
    [[ "$XHTTP_PATH" != /* ]] && XHTTP_PATH="/${XHTTP_PATH}"
    XHTTP_PATH="${XHTTP_PATH%/}"
    [[ -z "$XHTTP_PATH" ]] && XHTTP_PATH="/api/v1/telemetry"
    ok "Путь XHTTP: ${XHTTP_PATH}"
}

# Генерирует Caddyfile: секретный путь → Xray (h2c, без буферизации), остальное — заглушка
_write_caddyfile() {
    local domain="$1" email="${2:-}" path="${3:-}" port="${4:-}" cf="${CADDY_DIR}/Caddyfile"
    [[ -f "$cf" ]] && cp -a "$cf" "${cf}.bak.$(date +%Y%m%d%H%M%S)" 2>/dev/null || true
    {
        echo "{"
        [[ -n "$email" ]] && echo "    email ${email}"
        cat <<'GLOBALEOF'
    # h3 выключен → 443/udp свободен для Hysteria2
    servers {
        protocols h1 h2
    }
}
GLOBALEOF
        echo ""
        echo "${domain} {"
        if [[ -n "$path" && -n "$port" ]]; then
            echo "    # Проксируем секретный путь в локальный Xray"
            echo "    reverse_proxy ${path}* 127.0.0.1:${port} {"
            echo "        flush_interval -1"
            echo "        transport http {"
            echo "            versions h2c 2"
            echo "        }"
            echo "    }"
            echo ""
        fi
        echo "    # Всё остальное — заглушка"
        echo "    root * /srv/site"
        echo "    file_server"
        echo "}"
    } > "$cf"
    ok "Caddyfile создан"
}

fn_node_install_plain() {
    sep; echo -e "${BOLD}🐳 RemnaNode без SSL${RESET}"; sep
    info "Шаг 1/3: Docker"; check_docker || return 1
    info "Шаг 2/3: Каталог ${REMNA_DIR}"; mkdir -p "$REMNA_DIR"; ok "Готово"
    sep; echo -e "  ${DIM}Данные берутся в панели Remnawave при создании ноды${RESET}"; echo ""
    _ask_node_params
    info "Шаг 3/3: docker-compose.yml"
    _write_node_compose
    cd "$REMNA_DIR" || return 1
    docker compose up -d && ok "Нода запущена" || { err "Не удалось запустить"; return 1; }
    _node_follow_logs
}

fn_node_install_ssl() {
    sep; echo -e "${BOLD}🔒 RemnaNode + SSL (Certbot)${RESET}"; sep
    info "Шаг 1/7: Docker"; check_docker || return 1
    info "Шаг 2/7: Каталог ${REMNA_DIR}"; mkdir -p "$REMNA_DIR"; ok "Готово"
    sep; echo -e "  ${DIM}Данные берутся в панели Remnawave${RESET}"; echo ""
    _ask_node_params

    sep
    warn "Домен должен уже указывать A-записью на IP этого сервера"
    warn "Порт 80 понадобится Certbot на время проверки"
    echo ""
    read -rp "  Домен (node.example.com): " DOMAIN
    while [[ -z "$DOMAIN" ]]; do warn "Домен не может быть пустым"; read -rp "  Домен: " DOMAIN; done
    read -rp "  Email для Let's Encrypt: " EMAIL
    while [[ -z "$EMAIL" || ! "$EMAIL" =~ ^[^@]+@[^@]+\.[^@]+$ ]]; do
        warn "Некорректный email"; read -rp "  Email: " EMAIL
    done

    info "Шаг 3/7: Подготовка Certbot"
    mkdir -p "${CERTBOT_DIR}/certs"
    cat > "${CERTBOT_DIR}/docker-compose.yml" <<EOF
services:
  certbot:
    container_name: certbot
    image: certbot/certbot
    network_mode: host
    volumes:
      - ./certs:/etc/letsencrypt
EOF

    info "Шаг 4/7: Получение сертификата"
    local ufw_opened=0
    if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
        ufw allow 80/tcp >/dev/null 2>&1 && ufw_opened=1
    fi
    docker run --rm \
        -v "${CERTBOT_DIR}/certs:/etc/letsencrypt" \
        -v "${CERTBOT_DIR}/var-lib-letsencrypt:/var/lib/letsencrypt" \
        --network host certbot/certbot certonly --standalone \
        --non-interactive --agree-tos --email "$EMAIL" -d "$DOMAIN"
    local rc=$?
    [[ $ufw_opened -eq 1 ]] && ufw delete allow 80/tcp >/dev/null 2>&1 || true
    if [[ $rc -ne 0 ]]; then
        err "Сертификат не получен. Причины: DNS не указывает на сервер / занят порт 80 / DNS ещё не разошёлся"
        return 1
    fi
    ok "Сертификат получен: $DOMAIN"

    info "Шаг 5/7: compose ноды с монтированием сертификатов"
    _write_node_compose "" "    volumes:
      - '${CERTBOT_DIR}/certs:/etc/letsencrypt:ro'"

    info "Шаг 6/7: Автообновление сертификата"
    cat > "${CERTBOT_DIR}/renew.sh" <<'RENEWEOF'
#!/bin/bash
# Обновление сертификатов Let's Encrypt (вызывается из cron)
UFW_OPENED=0
if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
    ufw allow 80/tcp >/dev/null 2>&1 && UFW_OPENED=1
fi
docker compose -f /opt/certbot/docker-compose.yml run --rm certbot renew --quiet
RC=$?
[[ "$UFW_OPENED" == "1" ]] && ufw delete allow 80/tcp >/dev/null 2>&1
# Перезапускаем ноду, если сертификат обновился
if [[ $RC -eq 0 ]]; then
    docker compose -f /opt/remnanode/docker-compose.yml restart >/dev/null 2>&1 || true
fi
exit $RC
RENEWEOF
    chmod +x "${CERTBOT_DIR}/renew.sh"
    ( crontab -l 2>/dev/null | grep -v 'certbot/renew.sh'; \
      echo "0 0 28 * * ${CERTBOT_DIR}/renew.sh >> /var/log/certbot-renew.log 2>&1" ) | crontab -
    ok "Cron: 28-е число каждого месяца"

    info "Шаг 7/7: Запуск"
    cd "$REMNA_DIR" || return 1
    docker compose up -d && ok "Нода запущена с SSL" || { err "Запуск не удался"; return 1; }
    _node_follow_logs
}

fn_node_install_caddy() {
    sep; echo -e "${BOLD}🌐 RemnaNode + Caddy (XHTTP / авто-TLS / заглушка)${RESET}"; sep
    info "Шаг 1/8: Docker"; check_docker || return 1
    info "Шаг 2/8: Каталоги"
    mkdir -p "$REMNA_DIR" "${CADDY_DIR}/site"; ok "Готово"
    sep; echo -e "  ${DIM}Данные берутся в панели Remnawave${RESET}"; echo ""
    _ask_node_params

    sep
    warn "A-запись домена должна указывать на IP этого сервера"
    warn "Порт 80 НЕ нужен: Caddy берёт сертификат по TLS-ALPN-01 через 443"
    echo ""
    read -rp "  Домен (node.example.com): " DOMAIN
    while [[ -z "$DOMAIN" ]]; do warn "Домен не может быть пустым"; read -rp "  Домен: " DOMAIN; done
    read -rp "  Внутренний порт Xray [10085]: " XRAY_PORT
    XRAY_PORT="${XRAY_PORT:-10085}"
    while [[ ! "$XRAY_PORT" =~ ^[0-9]+$ ]]; do
        warn "Порт должен быть числом"; read -rp "  Порт Xray [10085]: " XRAY_PORT; XRAY_PORT="${XRAY_PORT:-10085}"
    done

    info "Шаг 3/8: Сайт-заглушка"
    _pick_stub_page 1
    _pick_xhttp_path

    info "Шаг 4/8: Caddyfile"
    _write_caddyfile "$DOMAIN" "" "$XHTTP_PATH" "$XRAY_PORT"

    info "Шаг 5/8: compose для Caddy"
    cat > "${CADDY_DIR}/docker-compose.yml" <<EOF
services:
  caddy:
    image: caddy:latest
    container_name: caddy
    restart: unless-stopped
    network_mode: host
    volumes:
      - ./Caddyfile:/etc/caddy/Caddyfile:ro
      - ./site:/srv/site:ro
      - caddy_data:/data
      - caddy_config:/config

volumes:
  caddy_data:
    name: caddy_caddy_data
  caddy_config:
    name: caddy_caddy_config
EOF
    docker volume create caddy_caddy_data >/dev/null 2>&1 || true
    ok "compose Caddy создан"

    info "Шаг 6/8: compose для ноды"
    _write_node_compose

    info "Шаг 7/8: Запуск Caddy"
    cd "$CADDY_DIR" && docker compose up -d && ok "Caddy запущен" || { err "Caddy не запустился"; return 1; }
    info "Шаг 8/8: Запуск ноды"
    cd "$REMNA_DIR" && docker compose up -d && ok "Нода запущена" || { err "Нода не запустилась"; return 1; }

    echo ""
    echo -e "${GREEN}${BOLD}══════════════ Настройка инбаунда в RemnaWave ══════════════${RESET}"
    echo -e "  ${BOLD}Серверная часть:${RESET}"
    echo -e "    Listen IP:  ${CYAN}127.0.0.1${RESET}"
    echo -e "    Port:       ${CYAN}${XRAY_PORT}${RESET}"
    echo -e "    Protocol:   ${CYAN}vless${RESET}"
    echo -e "    Transport:  ${CYAN}xhttp${RESET}"
    echo -e "    Path:       ${CYAN}${XHTTP_PATH}${RESET}"
    echo -e "    Security:   ${CYAN}none${RESET}"
    echo ""
    echo -e "  ${BOLD}Клиенты:${RESET}"
    echo -e "    Port:       ${CYAN}443${RESET}"
    echo -e "    SNI/Host:   ${CYAN}${DOMAIN}${RESET}"
    echo -e "    Security:   ${CYAN}TLS${RESET}"
    echo -e "    ALPN:       ${CYAN}h2, http/1.1${RESET}"
    echo -e "    Fingerprint:${CYAN} chrome${RESET}"
    echo -e "${GREEN}${BOLD}═════════════════════════════════════════════════════════════${RESET}"
}

# --- Caddy выдаёт сертификат, нода использует те же PEM-файлы --------------
# Caddy (TLS-ALPN на 443) + заглушка + XHTTP, а его data-том монтируется в ноду
# как /caddy_certs: оттуда Hysteria2 и VLESS+TLS берут keyFile/certificateFile.
# Certbot не нужен: продление делает сам Caddy.
_caddy_wait_cert() {
    local domain="$1" limit="${2:-120}" i=0 d
    while [[ $i -lt $limit ]]; do
        d=$(docker compose -f "${CADDY_DIR}/docker-compose.yml" exec -T caddy \
                sh -c "ls -d /data/caddy/certificates/*/${domain} 2>/dev/null | head -1" 2>/dev/null \
             | tr -d '\r' | tail -1)
        if [[ -n "$d" ]]; then printf '%s' "$d"; return 0; fi
        sleep 3; i=$(( i + 3 ))
    done
    return 1
}

# Добавляет домен в Caddyfile, если его там нет, и перечитывает конфиг
_caddy_ensure_site() {
    local domain="$1" path="${2:-}" port="${3:-}" cf="${CADDY_DIR}/Caddyfile"
    [[ -f "$cf" ]] || return 1
    grep -qF "$domain" "$cf" 2>/dev/null && return 0
    warn "Домена ${domain} нет в Caddyfile"
    read -rp "  Добавить сайт ${domain} в Caddy? [Y/n]: " c
    [[ "$c" =~ ^[Nn]$ ]] && { info "Отменено"; return 1; }
    cp -a "$cf" "${cf}.bak.$(date +%Y%m%d%H%M%S)" 2>/dev/null || true
    {
        echo ""
        echo "${domain} {"
        if [[ -n "$path" && -n "$port" ]]; then
            echo "    # Проксируем секретный путь в локальный Xray"
            echo "    reverse_proxy ${path}* 127.0.0.1:${port} {"
            echo "        flush_interval -1"
            echo "        transport http {"
            echo "            versions h2c 2"
            echo "        }"
            echo "    }"
            echo ""
        fi
        echo "    # Всё остальное — заглушка"
        echo "    root * /srv/site"
        echo "    file_server"
        echo "}"
    } >> "$cf"
    docker compose -f "${CADDY_DIR}/docker-compose.yml" up -d >/dev/null 2>&1 || true
    if docker compose -f "${CADDY_DIR}/docker-compose.yml" exec -T caddy \
            caddy reload --config /etc/caddy/Caddyfile >/dev/null 2>&1; then
        ok "Caddy перечитал конфиг"
    else
        docker compose -f "${CADDY_DIR}/docker-compose.yml" restart caddy >/dev/null 2>&1 || true
        ok "Caddy перезапущен"
    fi
    return 0
}

# Перезаписывает compose ноды, монтируя том сертификатов Caddy
_node_compose_caddy() {
    _write_node_compose "" "    volumes:
      - caddy_caddy_data:/caddy_certs:ro

volumes:
  caddy_caddy_data:
    external: true"
}

# Печатает готовый JSON для панели Remnawave + подсказки по инбаундам
_print_cert_json() {
    local domain="$1" certdir="$2"
    local xport="${3:-}" xpath="${4:-}"
    local keyfile certfile
    # если не передали — пробуем вытащить из Caddyfile
    if [[ -z "$xport" && -f "${CADDY_DIR}/Caddyfile" ]]; then
        xport=$(grep -oE '127\.0\.0\.1:[0-9]+' "${CADDY_DIR}/Caddyfile" 2>/dev/null | head -1 | cut -d: -f2)
        xpath=$(grep -oE 'reverse_proxy [^ ]+' "${CADDY_DIR}/Caddyfile" 2>/dev/null | head -1 | awk '{print $2}')
        xpath="${xpath%\*}"
    fi
    keyfile="/caddy_certs${certdir#/data}/${domain}.key"
    certfile="/caddy_certs${certdir#/data}/${domain}.crt"
    echo ""
    echo -e "${GREEN}${BOLD}════════════════ Сертификат для панели Remnawave ════════════${RESET}"
    cat <<CERTEOF
{
  "keyFile": "${keyfile}",
  "certificateFile": "${certfile}"
}
CERTEOF
    echo -e "${GREEN}${BOLD}═════════════════════════════════════════════════════════════${RESET}"
    echo ""
    echo -e "  ${BOLD}Инбаунды (серверная часть на этой ноде):${RESET}"
    echo -e "    ${CYAN}Hysteria2${RESET}      ${CYAN}443${RESET} udp, SNI ${CYAN}${domain}${RESET}, сертификат выше"
    echo -e "    ${CYAN}VLESS + TLS${RESET}    ${CYAN}8443${RESET} tcp, SNI ${CYAN}${domain}${RESET}, сертификат выше"
    if [[ -n "$xport" ]]; then
        echo -e "    ${CYAN}VLESS + XHTTP${RESET}  ${CYAN}127.0.0.1:${xport}${RESET}, path ${CYAN}${xpath:-/}${RESET}, security ${CYAN}none${RESET} — наружу через Caddy"
    fi
    echo ""
    echo -e "  ${DIM}443/tcp занят Caddy (TLS-ALPN + XHTTP + заглушка), поэтому VLESS+TLS — на 8443.${RESET}"
    echo -e "  ${DIM}Нужен VLESS+TLS именно на 443/tcp? Тогда Caddy на 443 поднимать нельзя —${RESET}"
    echo -e "  ${DIM}используй вариант с Certbot (пункт 2 или 5 → Certbot).${RESET}"
}

# Создаёт Caddy с нуля, если его ещё нет (домен + заглушка + том)
_caddy_bootstrap() {
    local domain="$1" email="$2" want_xhttp="${3:-0}" port="${4:-10085}" path="${5:-}"
    mkdir -p "${CADDY_DIR}/site" || return 1
    if [[ ! -f "${CADDY_DIR}/site/index.html" ]]; then
        _pick_stub_page 1
    fi
    if [[ ! -f "${CADDY_DIR}/Caddyfile" ]]; then
        if [[ "$want_xhttp" == "1" ]]; then
            [[ -z "$path" ]] && _pick_xhttp_path
            _write_caddyfile "$domain" "$email" "$path" "$port"
        else
            _write_caddyfile "$domain" "$email" "" ""
        fi
    fi
    if [[ ! -f "${CADDY_DIR}/docker-compose.yml" ]]; then
        cat > "${CADDY_DIR}/docker-compose.yml" <<EOF
services:
  caddy:
    image: caddy:latest
    container_name: caddy
    restart: unless-stopped
    network_mode: host
    volumes:
      - ./Caddyfile:/etc/caddy/Caddyfile:ro
      - ./site:/srv/site:ro
      - caddy_data:/data
      - caddy_config:/config

volumes:
  caddy_data:
    name: caddy_caddy_data
  caddy_config:
    name: caddy_caddy_config
EOF
        ok "compose Caddy создан"
    fi
    docker volume create caddy_caddy_data >/dev/null 2>&1 || true
    return 0
}

# Готовит сертификат силами Caddy и переключает ноду на его файлы
_node_ssl_from_caddy() {
    local domain="$1" xpath="${2:-}" xport="${3:-}" certdir
    # 443/tcp должен быть свободен: Caddy займёт его под TLS-ALPN и сайт
    if ! docker ps --format '{{.Names}}' 2>/dev/null | grep -qx caddy; then
        if command -v ss >/dev/null 2>&1 && ss -ltnH 'sport = :443' 2>/dev/null | grep -q .; then
            warn "443/tcp уже занят другим процессом"
            ss -ltnp 'sport = :443' 2>/dev/null | tail -n +2 | head -3
            echo -e "  ${DIM}Caddy не сможет получить сертификат по TLS-ALPN.${RESET}"
            read -rp "  Всё равно продолжить? [y/N]: " c
            [[ "$c" =~ ^[Yy]$ ]] || { info "Отменено — выбери Certbot"; return 1; }
        fi
    fi
    _caddy_ensure_site "$domain" "$xpath" "$xport" || return 1
    docker volume create caddy_caddy_data >/dev/null 2>&1 || true
    info "Запускаем Caddy..."
    docker compose -f "${CADDY_DIR}/docker-compose.yml" up -d >/dev/null 2>&1 || true
    info "Ждём сертификат (до 2.5 мин)..."
    if certdir=$(_caddy_wait_cert "$domain" 150); then
        ok "Сертификат выпущен"
    else
        warn "Файлы пока не видны — проверь: docker logs caddy"
        certdir="/data/caddy/certificates/acme-v02.api.letsencrypt.org-directory/${domain}"
    fi
    _node_compose_caddy
    ok "compose обновлён: caddy_caddy_data → /caddy_certs:ro"
    docker compose -f "${REMNA_DIR}/docker-compose.yml" up -d >/dev/null 2>&1 \
        && ok "Нода перезапущена с сертификатами Caddy" \
        || { err "Нода не запустилась"; return 1; }
    _print_cert_json "$domain" "$certdir" "$xport" "$xpath"
}

fn_node_install_caddy_certs() {
    sep; echo -e "${BOLD}🧩 RemnaNode + Caddy-сертификаты${RESET}"; sep
    echo -e "  ${DIM}Caddy берёт сертификат по TLS-ALPN (порт 80 не нужен) и отдаёт заглушку,${RESET}"
    echo -e "  ${DIM}нода получает его же файлы как /caddy_certs → Hysteria2 + VLESS/TLS + XHTTP${RESET}"
    echo ""
    info "Шаг 1/9: Docker"; check_docker || return 1
    info "Шаг 2/9: Каталоги"
    mkdir -p "$REMNA_DIR" "${CADDY_DIR}/site"; ok "Готово"

    sep; echo -e "  ${DIM}Данные берутся в панели Remnawave${RESET}"; echo ""
    _ask_node_params

    sep
    warn "A-запись домена должна указывать на IP этого сервера"
    warn "Порт 80 не нужен: Caddy берёт сертификат через 443 (TLS-ALPN-01)"
    echo ""
    read -rp "  Домен (node.example.com): " DOMAIN
    while [[ -z "$DOMAIN" ]]; do warn "Домен не может быть пустым"; read -rp "  Домен: " DOMAIN; done
    read -rp "  Email для Let's Encrypt (Enter — без него): " EMAIL
    [[ -n "$EMAIL" && ! "$EMAIL" =~ ^[^@]+@[^@]+\.[^@]+$ ]] && { warn "Некорректный email — пропускаем"; EMAIL=""; }
    read -rp "  Внутренний порт Xray [10085]: " XRAY_PORT
    XRAY_PORT="${XRAY_PORT:-10085}"
    while [[ ! "$XRAY_PORT" =~ ^[0-9]+$ ]]; do
        warn "Порт должен быть числом"; read -rp "  Порт Xray [10085]: " XRAY_PORT; XRAY_PORT="${XRAY_PORT:-10085}"
    done

    info "Шаг 3/9: Сайт-заглушка"
    _pick_stub_page 1
    _pick_xhttp_path

    info "Шаг 4/9: Caddyfile"
    _write_caddyfile "$DOMAIN" "$EMAIL" "$XHTTP_PATH" "$XRAY_PORT"

    info "Шаг 5/9: compose для Caddy (том с фиксированным именем)"
    cat > "${CADDY_DIR}/docker-compose.yml" <<EOF
services:
  caddy:
    image: caddy:latest
    container_name: caddy
    restart: unless-stopped
    network_mode: host
    volumes:
      - ./Caddyfile:/etc/caddy/Caddyfile:ro
      - ./site:/srv/site:ro
      - caddy_data:/data
      - caddy_config:/config

volumes:
  caddy_data:
    name: caddy_caddy_data
  caddy_config:
    name: caddy_caddy_config
EOF
    docker volume create caddy_caddy_data >/dev/null 2>&1 || true
    ok "compose Caddy создан"

    info "Шаг 6/9: compose ноды с томом сертификатов"
    _node_compose_caddy
    ok "Том caddy_caddy_data → /caddy_certs:ro"

    info "Шаг 7/9: Запуск Caddy"
    cd "$CADDY_DIR" && docker compose up -d && ok "Caddy запущен" || { err "Caddy не запустился"; return 1; }

    info "Шаг 8/9: Ждём сертификат (до 2 мин)..."
    local certdir
    if certdir=$(_caddy_wait_cert "$DOMAIN" 120); then
        ok "Сертификат выпущен"
    else
        warn "Файлы сертификата пока не видны — проверь логи: docker logs caddy"
        certdir="/data/caddy/certificates/acme-v02.api.letsencrypt.org-directory/${DOMAIN}"
    fi

    info "Шаг 9/9: Запуск ноды"
    cd "$REMNA_DIR" && docker compose up -d && ok "Нода запущена" || { err "Нода не запустилась"; return 1; }

    _print_cert_json "$DOMAIN" "$certdir" "$XRAY_PORT" "$XHTTP_PATH"
    warn "UFW: нужны 443/tcp, 443/udp (Hysteria2) и 8443/tcp (VLESS+TLS)"
}

fn_node_upgrade_ssl() {
    sep; echo -e "${BOLD}🔐 Добавление SSL к существующей ноде${RESET}"; sep
    [[ -f "${REMNA_DIR}/docker-compose.yml" ]] || { err "Нода не установлена"; return 1; }
    if grep -qE 'letsencrypt|caddy_certs' "${REMNA_DIR}/docker-compose.yml" 2>/dev/null; then
        warn "SSL уже прописан в compose ноды"
        read -rp "  Перепривязать другой домен? [y/N]: " c
        [[ "$c" =~ ^[Yy]$ ]] || { info "Отменено"; return; }
    fi

    NODE_PORT=$(grep 'NODE_PORT=' "${REMNA_DIR}/docker-compose.yml" | head -1 | cut -d= -f2 | tr -d '[:space:]')
    SECRET_KEY=$(grep 'SECRET_KEY=' "${REMNA_DIR}/docker-compose.yml" | head -1 | cut -d= -f2 | tr -d '[:space:]')
    [[ -z "$NODE_PORT" || -z "$SECRET_KEY" ]] && { err "Не удалось прочитать NODE_PORT/SECRET_KEY"; return 1; }
    info "Найдено: NODE_PORT=${NODE_PORT}"

    echo ""
    echo -e "  ${BOLD}Способ получения сертификата:${RESET}"
    echo -e "  ${GREEN}1)${RESET} Certbot ${DIM}(нужен порт 80; VLESS+TLS может слушать 443/tcp)${RESET}"
    echo -e "  ${GREEN}2)${RESET} Caddy ${DIM}(ставится сам; порт 80 не нужен, но 443/tcp займёт Caddy)${RESET}"
    echo -e "  ${YELLOW}0)${RESET} Оставить как есть ${DIM}(ничего не менять)${RESET}"
    read -rp "  Выбери [0-2]: " ssl_method
    case "$ssl_method" in
        0) info "Оставили как есть"; return 0 ;;
        1|2) ;;
        *) warn "Неверный выбор"; return 1 ;;
    esac

    echo ""
    read -rp "  Домен: " DOMAIN
    while [[ -z "$DOMAIN" ]]; do warn "Домен не может быть пустым"; read -rp "  Домен: " DOMAIN; done
    read -rp "  Email для Let's Encrypt: " EMAIL
    while [[ -z "$EMAIL" || ! "$EMAIL" =~ ^[^@]+@[^@]+\.[^@]+$ ]]; do
        warn "Некорректный email"; read -rp "  Email: " EMAIL
    done

    if [[ "$ssl_method" == "2" ]]; then
        local want_xhttp=0 xport=10085 xpath=""
        if ! grep -q 'reverse_proxy' "${CADDY_DIR}/Caddyfile" 2>/dev/null; then
            echo ""
            read -rp "  Добавить в Caddy проксирование XHTTP-пути (для VLESS+XHTTP)? [y/N]: " c
            if [[ "$c" =~ ^[Yy]$ ]]; then
                want_xhttp=1
                read -rp "  Внутренний порт Xray [10085]: " xport
                [[ "$xport" =~ ^[0-9]+$ ]] || xport=10085
            fi
        fi
        _caddy_bootstrap "$DOMAIN" "$EMAIL" "$want_xhttp" "$xport" || return 1
        [[ "$want_xhttp" == "1" ]] && xpath="${XHTTP_PATH:-}"
        _node_ssl_from_caddy "$DOMAIN" "$xpath" "$xport" && ok "SSL через Caddy готов" || return 1
        info "Certbot и cron не нужны — продлением занимается Caddy"
        return 0
    fi

    info "Останавливаем ноду (порт 80 должен быть свободен)"
    docker compose -f "${REMNA_DIR}/docker-compose.yml" down >/dev/null 2>&1 || true

    mkdir -p "${CERTBOT_DIR}/certs"
    cat > "${CERTBOT_DIR}/docker-compose.yml" <<EOF
services:
  certbot:
    container_name: certbot
    image: certbot/certbot
    network_mode: host
    volumes:
      - ./certs:/etc/letsencrypt
EOF

    local ufw_opened=0
    if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
        ufw allow 80/tcp >/dev/null 2>&1 && ufw_opened=1
    fi
    docker run --rm \
        -v "${CERTBOT_DIR}/certs:/etc/letsencrypt" \
        -v "${CERTBOT_DIR}/var-lib-letsencrypt:/var/lib/letsencrypt" \
        --network host certbot/certbot certonly --standalone \
        --non-interactive --agree-tos --email "$EMAIL" -d "$DOMAIN"
    local rc=$?
    [[ $ufw_opened -eq 1 ]] && ufw delete allow 80/tcp >/dev/null 2>&1 || true
    if [[ $rc -ne 0 ]]; then
        err "Сертификат не получен — возвращаем ноду в работу без SSL"
        docker compose -f "${REMNA_DIR}/docker-compose.yml" up -d >/dev/null 2>&1 || true
        return 1
    fi
    ok "Сертификат получен: $DOMAIN"

    _write_node_compose "" "    volumes:
      - '${CERTBOT_DIR}/certs:/etc/letsencrypt:ro'"
    ok "compose обновлён"

    cat > "${CERTBOT_DIR}/renew.sh" <<'RENEWEOF'
#!/bin/bash
UFW_OPENED=0
if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
    ufw allow 80/tcp >/dev/null 2>&1 && UFW_OPENED=1
fi
docker compose -f /opt/certbot/docker-compose.yml run --rm certbot renew --quiet
RC=$?
[[ "$UFW_OPENED" == "1" ]] && ufw delete allow 80/tcp >/dev/null 2>&1
if [[ $RC -eq 0 ]]; then
    docker compose -f /opt/remnanode/docker-compose.yml restart >/dev/null 2>&1 || true
fi
exit $RC
RENEWEOF
    chmod +x "${CERTBOT_DIR}/renew.sh"
    ( crontab -l 2>/dev/null | grep -v 'certbot/renew.sh'; \
      echo "0 0 28 * * ${CERTBOT_DIR}/renew.sh >> /var/log/certbot-renew.log 2>&1" ) | crontab -
    ok "Cron автообновления добавлен"

    docker compose -f "${REMNA_DIR}/docker-compose.yml" up -d && ok "Нода запущена с SSL" || { err "Запуск не удался"; return 1; }
}

fn_node_update() {
    sep; echo -e "${BOLD}🔄 Обновление RemnaNode / Caddy${RESET}"; sep
    [[ -f "${REMNA_DIR}/docker-compose.yml" ]] || { err "Нода не установлена"; return 1; }
    info "Скачиваем новый образ ноды..."
    docker compose -f "${REMNA_DIR}/docker-compose.yml" pull
    docker compose -f "${REMNA_DIR}/docker-compose.yml" up -d
    ok "RemnaNode обновлена"

    if [[ -f "${CADDY_DIR}/docker-compose.yml" ]]; then
        info "Обновляем Caddy..."
        docker compose -f "${CADDY_DIR}/docker-compose.yml" pull
        docker compose -f "${CADDY_DIR}/docker-compose.yml" up -d
        ok "Caddy обновлён"
    fi
    echo ""; docker compose -f "${REMNA_DIR}/docker-compose.yml" ps
}

fn_node_logs() {
    sep; echo -e "${BOLD}📋 Логи${RESET}"; sep
    local target="${REMNA_DIR}/docker-compose.yml"
    [[ -f "$target" || -f "${CADDY_DIR}/docker-compose.yml" ]] || { err "Контейнеры не найдены"; return 1; }
    if [[ -f "${CADDY_DIR}/docker-compose.yml" ]]; then
        echo -e "  ${GREEN}1)${RESET} RemnaNode ${DIM}(по умолчанию)${RESET}"
        echo -e "  ${GREEN}2)${RESET} Caddy"
        read -rp "  Выбери [1-2]: " c
        [[ "$c" == "2" ]] && target="${CADDY_DIR}/docker-compose.yml"
    fi
    info "Ctrl+C — выход"
    docker compose -f "$target" logs -f -t
}

fn_node_stop() {
    sep; echo -e "${BOLD}🛑 Остановка${RESET}"; sep
    [[ -f "${REMNA_DIR}/docker-compose.yml" ]] || { err "Нода не установлена"; return 1; }
    read -rp "  Остановить ноду и Caddy? [y/N]: " c
    [[ "$c" =~ ^[Yy]$ ]] || { info "Отменено"; return; }
    docker compose -f "${REMNA_DIR}/docker-compose.yml" down
    ok "Нода остановлена"
    if [[ -f "${CADDY_DIR}/docker-compose.yml" ]]; then
        docker compose -f "${CADDY_DIR}/docker-compose.yml" down >/dev/null 2>&1 || true
        ok "Caddy остановлен"
    fi
}

fn_node_start() {
    sep; echo -e "${BOLD}▶️  Запуск${RESET}"; sep
    [[ -f "${REMNA_DIR}/docker-compose.yml" ]] || { err "Нода не установлена"; return 1; }
    if [[ -f "${CADDY_DIR}/docker-compose.yml" ]]; then
        docker compose -f "${CADDY_DIR}/docker-compose.yml" up -d && ok "Caddy запущен"
    fi
    docker compose -f "${REMNA_DIR}/docker-compose.yml" up -d && ok "Нода запущена"
    echo ""; docker compose -f "${REMNA_DIR}/docker-compose.yml" ps
}

fn_node_uninstall() {
    sep; echo -e "${BOLD}🗑️  Удаление компонентов ноды${RESET}"; sep
    warn "Каждый компонент спрашивается отдельно"
    local rm_node=0 rm_cert=0 rm_caddy=0 rm_cron=0

    if [[ -f "${REMNA_DIR}/docker-compose.yml" ]] || docker ps -a --format '{{.Names}}' 2>/dev/null | grep -q '^remnanode$'; then
        read -rp "  Удалить RemnaNode (${REMNA_DIR})? [y/N]: " c; [[ "$c" =~ ^[Yy]$ ]] && rm_node=1
    fi
    if [[ -d "$CERTBOT_DIR" ]]; then
        read -rp "  Удалить Certbot и сертификаты (${CERTBOT_DIR})? [y/N]: " c; [[ "$c" =~ ^[Yy]$ ]] && rm_cert=1
    fi
    if [[ -d "$CADDY_DIR" ]] || docker ps -a --format '{{.Names}}' 2>/dev/null | grep -q '^caddy$'; then
        read -rp "  Удалить Caddy и заглушку (${CADDY_DIR})? [y/N]: " c; [[ "$c" =~ ^[Yy]$ ]] && rm_caddy=1
    fi
    if crontab -l 2>/dev/null | grep -q 'certbot'; then
        read -rp "  Удалить cron автообновления сертификата? [y/N]: " c; [[ "$c" =~ ^[Yy]$ ]] && rm_cron=1
    fi

    if [[ $((rm_node+rm_cert+rm_caddy+rm_cron)) -eq 0 ]]; then info "Ничего не выбрано"; return; fi
    read -rp "  Подтвердить удаление? [y/N]: " c
    [[ "$c" =~ ^[Yy]$ ]] || { info "Отменено"; return; }

    [[ $rm_node -eq 1 ]] && {
        docker compose -f "${REMNA_DIR}/docker-compose.yml" down >/dev/null 2>&1 || true
        docker rm -f remnanode >/dev/null 2>&1 || true
        rm -rf "$REMNA_DIR"; ok "RemnaNode удалена"
    }
    [[ $rm_cert -eq 1 ]] && {
        docker compose -f "${CERTBOT_DIR}/docker-compose.yml" down >/dev/null 2>&1 || true
        rm -rf "$CERTBOT_DIR"; ok "Certbot удалён"
    }
    [[ $rm_caddy -eq 1 ]] && {
        docker compose -f "${CADDY_DIR}/docker-compose.yml" down -v >/dev/null 2>&1 || true
        docker rm -f caddy >/dev/null 2>&1 || true
        rm -rf "$CADDY_DIR"; ok "Caddy удалён"
    }
    [[ $rm_cron -eq 1 ]] && {
        ( crontab -l 2>/dev/null | grep -v 'certbot' ) | crontab -
        rm -f /var/log/certbot-renew.log; ok "Cron удалён"
    }
    info "Docker-образы не удалялись: docker image prune -a"
}

# =============================================================================
# БЛОК 3. БЕЗОПАСНОСТЬ
# =============================================================================

_ssh_port() {
    local p
    p=$(awk '/^Port[[:space:]]/{print $2; exit}' /etc/ssh/sshd_config 2>/dev/null)
    [[ -z "$p" ]] && p=$(sshd -T 2>/dev/null | awk '/^port /{print $2; exit}')
    printf '%s' "${p:-22}"
}

fn_ufw() {
    sep; echo -e "${BOLD}🔥 Настройка UFW${RESET}"; sep
    if ! command -v ufw >/dev/null 2>&1; then
        info "Устанавливаем ufw..."; pkg_install ufw >/dev/null 2>&1 || { err "Не удалось установить ufw"; return 1; }
    fi

    local sshp; sshp=$(_ssh_port)
    local node_port=""
    [[ -f "${REMNA_DIR}/docker-compose.yml" ]] && \
        node_port=$(grep 'NODE_PORT=' "${REMNA_DIR}/docker-compose.yml" | head -1 | cut -d= -f2 | tr -d '[:space:]')

    if [[ -n "$node_port" ]]; then
        ok "Порт ноды из compose: ${node_port}"
    else
        read -rp "  Порт ноды (Enter — пропустить): " node_port
        [[ ! "$node_port" =~ ^[0-9]+$ ]] && node_port=""
    fi

    echo ""
    echo -e "  ${BOLD}Порт 443:${RESET}"
    echo -e "  ${GREEN}1)${RESET} 443 TCP+UDP ${DIM}(универсально)${RESET} ${GREEN}← рекомендуется${RESET}"
    echo -e "  ${GREEN}2)${RESET} 443/tcp ${DIM}(VLESS, Reality, XTLS)${RESET}"
    echo -e "  ${GREEN}3)${RESET} 443/udp ${DIM}(Hysteria2)${RESET}"
    read -rp "  Выбери [1-3]: " pc
    local u443="443"; [[ "$pc" == "2" ]] && u443="443/tcp"; [[ "$pc" == "3" ]] && u443="443/udp"

    echo ""
    sep
    echo -e "  ${BOLD}Будут применены:${RESET}"
    echo -e "  ${GREEN}✓${RESET} allow ${sshp}/tcp ${DIM}(SSH — иначе потеряешь доступ)${RESET}"
    echo -e "  ${GREEN}✓${RESET} allow ${u443}"
    [[ -n "$node_port" ]] && echo -e "  ${GREEN}✓${RESET} allow ${node_port}/tcp ${DIM}(порт ноды)${RESET}"
    echo -e "  ${GREEN}✓${RESET} ufw enable"
    sep
    read -rp "  Применить? [y/N]: " c
    [[ "$c" =~ ^[Yy]$ ]] || { info "Отменено"; return; }

    ufw allow "${sshp}/tcp"
    ufw allow "$u443"
    [[ -n "$node_port" ]] && ufw allow "${node_port}/tcp"
    ufw --force enable >/dev/null
    ok "UFW активирован"
    echo ""; ufw status numbered
}

# --- Fail2Ban -------------------------------------------------------------
F2B_CONF="/etc/fail2ban/jail.local"
_f2b_get() { grep "^${1}" "$F2B_CONF" 2>/dev/null | head -1 | awk '{print $3}'; }
_f2b_fmt() {
    local s=$1
    [[ ! "$s" =~ ^[0-9]+$ ]] && { echo "$s"; return; }
    (( s >= 86400 )) && { echo "$((s/86400))д $((s%86400/3600))ч"; return; }
    (( s >= 3600  )) && { echo "$((s/3600))ч $((s%3600/60))м"; return; }
    (( s >= 60    )) && { echo "$((s/60))м $((s%60))с"; return; }
    echo "${s}с"
}
_f2b_write_conf() {
    local bt=${1:-$(_f2b_get bantime)};  bt=${bt:-3600}
    local mr=${2:-$(_f2b_get maxretry)}; mr=${mr:-5}
    local ft=${3:-$(_f2b_get findtime)}; ft=${ft:-600}
    local extra=""
    if [[ -f "$F2B_CONF" ]]; then
        extra=$(grep -oE '^\[[A-Za-z0-9_-]+\]' "$F2B_CONF" 2>/dev/null | grep -vxE '\[(DEFAULT|sshd)\]' | tr '\n' ' ')
        cp -a "$F2B_CONF" "${F2B_CONF}.bak.$(date +%Y%m%d%H%M%S)" 2>/dev/null || true
    fi
    cat > "$F2B_CONF" <<EOF
# Fail2Ban — создано VPS Ultimate
[DEFAULT]
bantime  = ${bt}
maxretry = ${mr}
findtime = ${ft}
backend  = systemd
ignoreip = 127.0.0.1/8 ::1

[sshd]
enabled  = true
port     = ssh
filter   = sshd
maxretry = ${mr}
EOF
    ok "Конфиг записан: ${F2B_CONF}"
    [[ -n "$extra" ]] && warn "Свои секции из старого файла не сохранены: ${extra}"
}

# Читает действующие значения из самого демона (а не из файла)
_f2b_live() {
    local bt mr ft
    bt=$(fail2ban-client get sshd bantime  2>/dev/null | tr -d '[:space:]')
    mr=$(fail2ban-client get sshd maxretry 2>/dev/null | tr -d '[:space:]')
    ft=$(fail2ban-client get sshd findtime 2>/dev/null | tr -d '[:space:]')
    [[ -n "$bt" && -n "$mr" && -n "$ft" ]] || return 1
    printf 'bantime=%s maxretry=%s findtime=%s' "$bt" "$mr" "$ft"
}

# Применяет jail.local к работающему демону и проверяет, что значения доехали
_f2b_apply() {
    local want_bt="${1:-}" live got_bt
    if ! systemctl is-active --quiet fail2ban 2>/dev/null; then
        warn "Fail2Ban не запущен — запускаю"
        systemctl start fail2ban >/dev/null 2>&1 \
            || { err "Не удалось запустить fail2ban — конфиг записан, но не применён"; return 1; }
    fi
    # reload мягче (не рвёт соединения), restart — если юнит не умеет reload
    if systemctl reload fail2ban >/dev/null 2>&1; then
        ok "Fail2Ban перечитал конфиг"
    elif systemctl restart fail2ban >/dev/null 2>&1; then
        ok "Fail2Ban перезапущен"
    else
        err "Не удалось применить конфиг — journalctl -u fail2ban -n 30"
        return 1
    fi

    if live=$(_f2b_live); then
        info "Демон: ${live}"
        got_bt="${live#*bantime=}"; got_bt="${got_bt%% *}"
        if [[ -n "$want_bt" && "$got_bt" != "$want_bt" ]]; then
            warn "В демоне bantime=${got_bt}, а в конфиге ${want_bt} — проверь ${F2B_CONF}"
        fi
    else
        warn "Не удалось прочитать действующие значения (jail sshd не активен?)"
    fi
    echo -e "  ${DIM}Уже забаненные IP досиживают прежний срок — новый bantime считается с новых банов.${RESET}"
}

_f2b_install() {
    sep; echo -e "${BOLD}📦 Установка Fail2Ban${RESET}"; sep
    apt-get update -qq >/dev/null 2>&1 || true
    pkg_install fail2ban >/dev/null 2>&1 || { err "Не удалось установить fail2ban"; return 1; }
    command -v fail2ban-client >/dev/null 2>&1 || { err "fail2ban-client не найден"; return 1; }
    ok "Fail2Ban установлен"
    local bt mr ft
    bt=$(_f2b_get bantime);  bt=${bt:-3600}
    mr=$(_f2b_get maxretry); mr=${mr:-5}
    ft=$(_f2b_get findtime); ft=${ft:-600}
    _f2b_write_conf "$bt" "$mr" "$ft"
    systemctl enable fail2ban >/dev/null 2>&1
    _f2b_apply "$bt" || return 1
    ok "Запущен и в автозапуске"
    info "bantime=${bt}с, maxretry=${mr}, findtime=${ft}с"
}

_f2b_set_bantime() {
    local cur; cur=$(_f2b_get bantime); cur=${cur:-3600}
    echo ""
    echo -e "  ${BOLD}⏱️  bantime${RESET} — сейчас ${YELLOW}${cur}с${RESET} ($(_f2b_fmt "$cur"))"
    echo -e "  ${DIM}Примеры: 600 (10 мин), 3600 (1 ч), 86400 (1 день)${RESET}"
    read -rp "  Новое значение [Enter — оставить]: " v
    [[ -z "$v" ]] && { info "Без изменений"; return; }
    [[ ! "$v" =~ ^[0-9]+$ ]] && { warn "Только цифры"; return; }
    _f2b_write_conf "$v" "$(_f2b_get maxretry)" "$(_f2b_get findtime)" >/dev/null
    _f2b_apply "$v"
    ok "bantime = ${v}с"
}

_f2b_set_maxretry() {
    local cur; cur=$(_f2b_get maxretry); cur=${cur:-5}
    echo ""
    echo -e "  ${BOLD}🔢 maxretry${RESET} — сейчас ${YELLOW}${cur}${RESET}"
    echo -e "  ${DIM}Примеры: 3 (строго), 5 (стандарт), 10 (мягко)${RESET}"
    read -rp "  Новое значение [Enter — оставить]: " v
    [[ -z "$v" ]] && { info "Без изменений"; return; }
    [[ ! "$v" =~ ^[0-9]+$ ]] && { warn "Только цифры"; return; }
    _f2b_write_conf "$(_f2b_get bantime)" "$v" "$(_f2b_get findtime)" >/dev/null
    _f2b_apply
    ok "maxretry = ${v}"
}

_f2b_set_findtime() {
    local cur; cur=$(_f2b_get findtime); cur=${cur:-600}
    echo ""
    echo -e "  ${BOLD}🔍 findtime${RESET} — сейчас ${YELLOW}${cur}с${RESET} ($(_f2b_fmt "$cur"))"
    echo -e "  ${DIM}Примеры: 300 (5 мин), 600 (10 мин), 1800 (30 мин)${RESET}"
    read -rp "  Новое значение [Enter — оставить]: " v
    [[ -z "$v" ]] && { info "Без изменений"; return; }
    [[ ! "$v" =~ ^[0-9]+$ ]] && { warn "Только цифры"; return; }
    _f2b_write_conf "$(_f2b_get bantime)" "$(_f2b_get maxretry)" "$v" >/dev/null
    _f2b_apply
    ok "findtime = ${v}с"
}

_f2b_status() {
    sep; echo -e "${BOLD}📊 Статус Fail2Ban${RESET}"; sep
    command -v fail2ban-client >/dev/null 2>&1 || { err "Fail2Ban не установлен"; return; }
    local live
    echo ""; fail2ban-client status 2>/dev/null
    echo ""; sep; echo -e "  ${BOLD}Jail sshd:${RESET}"; sep
    fail2ban-client status sshd 2>/dev/null || warn "Jail sshd не активен"
    echo ""; sep; echo -e "  ${BOLD}Действующие значения:${RESET}"; sep
    if live=$(_f2b_live); then
        echo -e "  ${CYAN}${live}${RESET}  ${DIM}(из демона)${RESET}"
    else
        warn "Не удалось прочитать значения — проверь: systemctl status fail2ban"
    fi
    echo -e "  ${DIM}Файл: ${F2B_CONF}${RESET}"
    echo -e "  ${DIM}Если файл и демон расходятся — перезапусти из меню (пункты 2–4).${RESET}"
}

_f2b_remove() {
    warn "Остановит и удалит Fail2Ban вместе с конфигом"
    read -rp "  Удалить? [y/N]: " c
    [[ "$c" =~ ^[Yy]$ ]] || { info "Отменено"; return; }
    systemctl stop fail2ban >/dev/null 2>&1 || true
    systemctl disable fail2ban >/dev/null 2>&1 || true
    apt-get remove -y --purge fail2ban >/dev/null 2>&1 || true
    rm -f "$F2B_CONF"
    ok "Fail2Ban удалён"
}

# --- Статический блок-лист (nftables + systemd) ----------------------------
# Источник списка: github.com/tread-lightly/CyberOK_Skipa_ips (CIDR).
# Плюс сети ФГУП «ГРЧЦ» (AS61280, AS213853) из RIPE DB — там же нашлись /22,
# которые в community-списке фигурируют как отдельные /24.
#
# Почему не jail fail2ban: баны fail2ban живут в памяти и пересоздаются по
# логам, статический CIDR-список туда не помещается. Плюс сломанный jail
# роняет весь fail2ban вместе с защитой SSH. Поэтому список грузит отдельный
# oneshot-юнит systemd — он же поднимает таблицу при загрузке.
_BL_URL="https://raw.githubusercontent.com/tread-lightly/CyberOK_Skipa_ips/main/lists/skipa_cidr.txt"
_BL_FILE="/etc/vps-ultimate-blocklist.list"
_BL_NFT="/etc/vps-ultimate-blocklist.nft"
_BL_UNIT="/etc/systemd/system/vps-blocklist.service"
_BL_UNIT_NAME="vps-blocklist"
_BL_TABLE="vps_block"

# FGUP "GRCHC" — inetnum с org ORG-CSFG1-RIPE + анонсы AS61280/AS213853
_BL_GRCHC=(
    "185.224.228.0/22"
    "195.209.120.0/22"
    "212.192.156.0/22"
    "62.76.98.0/24"
    "2a0c:a9c7:156::/48"
    "2a0c:a9c7:157::/48"
    "2a0c:a9c7:158::/48"
)

# Снимок CIDR-листа на 2026-11-29 (обновляется пунктом «Обновить с GitHub»).
# Записи 185.224.228.0/24, 185.224.230.0/24, 212.192.158.0/24 и 62.76.98.0/24
# сюда не включены — они целиком покрыты сетями ГРЧЦ ниже.
_bl_builtin_list() {
    cat <<'BLEOF'
5.143.224.100/30
5.143.224.104/30
85.142.100.0/24
92.38.153.0/24
188.68.217.207
212.41.12.45
212.41.12.46
212.41.12.47
212.41.12.48
212.41.13.23
212.41.13.24
212.41.13.25
31.131.251.106
31.131.251.235
31.131.255.205
31.131.255.206
31.131.255.207
31.131.255.208
31.131.255.209
31.131.255.210
31.131.255.211
31.131.255.212
31.131.255.240
37.9.13.54
37.9.13.84
37.9.13.105
37.9.13.217
45.146.167.56
45.146.167.68
45.146.167.105
45.146.167.237
45.92.176.94
45.92.176.129
45.92.176.143
45.92.176.144
45.92.176.145
45.92.177.113
45.92.177.127
45.92.177.237
45.93.20.45
45.93.20.79
45.93.20.103
45.93.20.104
45.93.20.109
45.93.20.126
45.93.20.148
45.93.20.229
62.84.116.11
62.84.116.13
62.84.116.34
62.84.116.219
62.84.116.237
77.223.102.84
77.223.102.101
77.223.102.191
77.223.103.45
77.223.103.53
94.26.228.205
95.143.190.169
95.143.190.179
95.143.191.147
95.143.191.223
95.143.191.245
45.141.86.171
77.223.120.227
194.26.25.137
82.148.21.205
94.26.228.18
5.188.159.228
80.249.131.92
94.25.46.114
95.167.197.242
95.167.199.34
95.167.199.90
95.167.200.10
176.208.65.146
176.208.67.114
176.211.48.242
178.185.170.42
178.185.216.114
178.185.234.162
178.185.235.58
178.185.238.154
178.185.238.178
178.185.241.114
176.211.56.130
176.211.103.178
92.124.109.218
85.175.69.50
95.167.62.66
176.100.243.247
176.208.69.226
176.208.70.162
176.208.79.82
176.210.118.218
176.211.46.130
176.211.47.122
176.211.51.218
178.185.133.251
178.185.202.130
178.185.202.162
178.185.228.58
178.185.235.74
178.185.239.50
178.185.239.58
178.185.241.98
212.164.59.250
213.59.217.242
217.65.82.18
85.175.147.234
91.122.177.241
95.167.133.10
95.167.148.18
95.167.186.2
95.167.198.186
95.167.62.82
95.167.82.26
95.167.87.66
95.189.36.106
80.93.187.17
5.178.87.167
5.159.97.203
188.246.224.80
45.92.176.205
193.168.46.143
212.67.10.218
212.67.11.128
212.67.11.136
212.67.11.167
212.67.11.227
212.67.11.233
212.67.11.234
212.67.11.37
62.113.99.65
176.211.103.202
212.41.26.138
92.223.103.144
212.41.10.41
89.169.28.210
89.169.28.191
89.169.28.214
BLEOF
}

_bl_valid() {
    local l="$1"
    [[ "$l" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}(/[0-9]{1,2})?$ ]] && return 0
    [[ "$l" == *:* && "$l" =~ ^[0-9a-fA-F:]+(/[0-9]{1,3})?$ ]] && return 0
    return 1
}

# Приводит адрес к форме CIDR: 1.2.3.4 -> 1.2.3.4/32, ::1 -> ::1/128
_bl_norm() {
    local l="$1"
    _bl_valid "$l" || return 1
    if [[ "$l" == *:* ]]; then
        [[ "$l" != */* ]] && l="${l}/128"
    else
        [[ "$l" != */* ]] && l="${l}/32"
    fi
    printf '%s' "$l"
}

_bl_ip2int() {
    local IFS=. a b c d
    read -r a b c d <<< "$1"
    printf '%s' $(( (a << 24) | (b << 16) | (c << 8) | d ))
}

_bl_add_line() {
    local l
    l=$(_bl_norm "$1") || return 1
    grep -qxF "$l" "$_BL_FILE" 2>/dev/null && return 1
    printf '%s\n' "$l" >> "$_BL_FILE"
    return 0
}

# Нормализует файл и убирает дубли: 1.2.3.4 и 1.2.3.4/32 — одна и та же сеть.
# Без этого nft падает на "duplicate element" и таблица не создаётся.
_bl_clean_file() {
    [[ -f "$_BL_FILE" ]] || return 0
    local l before after tmp
    before=$(grep -vc '^[[:space:]]*#\|^[[:space:]]*$' "$_BL_FILE" 2>/dev/null) || before=0
    tmp=$(mktemp) || return 1
    while IFS= read -r l; do
        l="${l%%#*}"
        l=$(printf '%s' "$l" | tr -d '[:space:]')
        [[ -z "$l" ]] && continue
        l=$(_bl_norm "$l") || continue
        printf '%s\n' "$l" >> "$tmp"
    done < "$_BL_FILE"
    if [[ -s "$tmp" ]]; then
        sort -u "$tmp" -o "$tmp"
        cat "$tmp" > "$_BL_FILE"
    fi
    rm -f "$tmp"
    after=$(wc -l < "$_BL_FILE" 2>/dev/null)
    after=$(printf '%s' "$after" | tr -cd '0-9')
    [[ -n "$after" && "$before" != "$after" ]] && info "Список нормализован: ${before} → ${after} записей"
    return 0
}

# Выкидывает сети, целиком вложенные в другие: nft не принимает пересечения
# в set с flags interval ("conflicting intervals").
_bl_prune_v4() {
    local -a net=() bits=() num=() out=()
    local l ip b
    for l in "$@"; do
        ip="${l%%/*}"; b="${l##*/}"
        net+=("$l"); bits+=("$b"); num+=("$(_bl_ip2int "$ip")")
    done
    local i j b2 ki kb kn
    for b2 in $(seq 0 32); do
        for i in "${!net[@]}"; do
            [[ "${bits[$i]}" -eq "$b2" ]] || continue
            kn=0
            for j in "${out[@]}"; do
                kb="${bits[$j]}"
                ki="${num[$j]}"
                [[ "$kb" -gt "$b2" ]] && continue
                if (( (num[i] >> (32 - kb)) == (ki >> (32 - kb)) )); then
                    kn=1; break
                fi
            done
            [[ "$kn" -eq 1 ]] && continue
            out+=("$i")
        done
    done
    for i in "${out[@]}"; do printf '%s\n' "${net[$i]}"; done
}

# Собирает /etc/vps-ultimate-blocklist.nft из файла списка
_bl_build_nft() {
    [[ -s "$_BL_FILE" ]] || { err "Список пуст: ${_BL_FILE}"; return 1; }
    _bl_clean_file
    local l v4=() v6=() pruned
    while IFS= read -r l; do
        [[ -z "$l" ]] && continue
        _bl_valid "$l" || continue
        if [[ "$l" == *:* ]]; then v6+=("$l"); else v4+=("$l"); fi
    done < "$_BL_FILE"
    if [[ ${#v4[@]} -gt 0 ]]; then
        pruned=$(_bl_prune_v4 "${v4[@]}")
        v4=()
        while IFS= read -r l; do [[ -n "$l" ]] && v4+=("$l"); done <<< "$pruned"
    fi
    [[ ${#v4[@]} -eq 0 && ${#v6[@]} -eq 0 ]] && { err "В списке нет валидных CIDR"; return 1; }

    mkdir -p "$(dirname "$_BL_NFT")" || return 1
    {
        echo "table inet ${_BL_TABLE} {"
        _bl_emit_set block4 ipv4_addr "${v4[@]}"
        _bl_emit_set block6 ipv6_addr "${v6[@]}"
        echo "    chain input {"
        echo "        type filter hook input priority -10; policy accept;"
        [[ ${#v4[@]} -gt 0 ]] && echo "        ip saddr @block4 drop"
        [[ ${#v6[@]} -gt 0 ]] && echo "        ip6 saddr @block6 drop"
        echo "    }"
        echo "}"
    } > "$_BL_NFT"
    ok "Правила nft: ${#v4[@]} IPv4 + ${#v6[@]} IPv6"
}

_bl_emit_set() {
    local name="$1" type="$2"; shift 2
    [[ $# -eq 0 ]] && return 0
    echo "    set ${name} {"
    echo "        type ${type}"
    echo "        flags interval"
    echo "        elements = {"
    local i=0 n=$#
    for i in "$@"; do
        n=$((n-1))
        [[ $n -gt 0 ]] && echo "            ${i}," || echo "            ${i}"
    done
    echo "        }"
    echo "    }"
}

_bl_write_unit() {
    local nftbin
    nftbin=$(command -v nft 2>/dev/null)
    nftbin=${nftbin:-/usr/sbin/nft}
    mkdir -p "$(dirname "$_BL_UNIT")" || return 1
    cat > "$_BL_UNIT" <<EOF
[Unit]
Description=VPS Ultimate static CIDR blocklist (nftables)
Documentation=${_BL_URL}
DefaultDependencies=no
Wants=network-pre.target
Before=network-pre.target shutdown.target
Conflicts=shutdown.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStartPre=-${nftbin} delete table inet ${_BL_TABLE}
ExecStart=${nftbin} -f ${_BL_NFT}
ExecReload=-${nftbin} delete table inet ${_BL_TABLE}
ExecReload=${nftbin} -f ${_BL_NFT}
ExecStop=-${nftbin} delete table inet ${_BL_TABLE}

[Install]
WantedBy=multi-user.target
EOF
}

# Убирает файлы от версии 1.8, где список висел на jail fail2ban
_bl_drop_legacy() {
    local f removed=0
    for f in /etc/fail2ban/jail.d/vps-blocklist.local \
             /etc/fail2ban/filter.d/vps-blocklist.conf \
             /etc/fail2ban/action.d/vps-blocklist.conf \
             /etc/fail2ban/vps-blocklist.nft; do
        [[ -f "$f" ]] || continue
        rm -f "$f" && removed=$((removed+1))
        info "Удалён устаревший файл: ${f}"
    done
    # если fail2ban всё-таки жив — перечитываем конфиг, чтобы выкинуть старый jail
    if [[ "$removed" -gt 0 ]]; then
        if systemctl is-active --quiet fail2ban 2>/dev/null; then
            systemctl reload fail2ban >/dev/null 2>&1 || systemctl restart fail2ban >/dev/null 2>&1
        elif command -v fail2ban-client >/dev/null 2>&1; then
            warn "Fail2Ban установлен, но не запущен — проверь: systemctl status fail2ban"
        fi
    fi
    return 0
}

_bl_reload() {
    systemctl daemon-reload >/dev/null 2>&1 || true
    systemctl enable "${_BL_UNIT_NAME}" >/dev/null 2>&1 || true
    systemctl restart "${_BL_UNIT_NAME}" >/dev/null 2>&1 || true
}

_bl_verify() {
    local c4 c6 rc=0 st en
    st=$(systemctl is-active "${_BL_UNIT_NAME}" 2>/dev/null)
    en=$(systemctl is-enabled "${_BL_UNIT_NAME}" 2>/dev/null)
    if nft list table inet "${_BL_TABLE}" >/dev/null 2>&1; then
        c4=$(nft list set inet "${_BL_TABLE}" block4 2>/dev/null | grep -oE '([0-9]{1,3}\.){3}[0-9]{1,3}(/[0-9]+)?' | wc -l)
        c6=$(nft list set inet "${_BL_TABLE}" block6 2>/dev/null | grep -oE '[0-9a-fA-F:]{6,}(/[0-9]+)?' | wc -l)
        ok "nft: активна, в сете ${c4} IPv4 / ${c6} IPv6"
    else
        err "Таблица inet ${_BL_TABLE} не создана — journalctl -u ${_BL_UNIT_NAME} -n 30"
        rc=1
    fi
    if [[ "$st" == "active" ]]; then
        ok "Юнит ${_BL_UNIT_NAME}: ${st}, автозапуск: ${en:-?}"
    else
        warn "Юнит ${_BL_UNIT_NAME} не активен — journalctl -u ${_BL_UNIT_NAME} -n 30"
        rc=1
    fi
    return $rc
}

_bl_apply() {
    if ! command -v nft >/dev/null 2>&1; then
        info "Ставим nftables..."
        pkg_install nftables >/dev/null 2>&1 || { err "Не удалось поставить nftables"; return 1; }
    fi
    _bl_build_nft || return 1
    _bl_write_unit || return 1
    _bl_drop_legacy

    local errtmp
    errtmp=$(mktemp)
    nft delete table inet "${_BL_TABLE}" 2>/dev/null || true
    if ! nft -f "$_BL_NFT" 2>"$errtmp"; then
        err "nft не смог загрузить правила:"
        sed -n '1,5p' "$errtmp" | sed 's/^/    /'
        rm -f "$errtmp"
        return 1
    fi
    rm -f "$errtmp"
    _bl_reload
    _bl_verify
}

_bl_seed() {
    mkdir -p "$(dirname "$_BL_FILE")"
    touch "$_BL_FILE"
    _bl_clean_file
    local l added=0
    while IFS= read -r l; do
        [[ -z "$l" ]] && continue
        _bl_add_line "$l" && added=$((added+1))
    done < <(_bl_builtin_list)
    for l in "${_BL_GRCHC[@]}"; do
        _bl_add_line "$l" && added=$((added+1))
    done
    echo "$added"
}

_bl_enable() {
    sep; echo -e "${BOLD}🚫 Статический блок-лист${RESET}"; sep
    echo -e "  ${DIM}Список сканеров Skipa / CyberOK:${RESET} ${DIM}github.com/tread-lightly/CyberOK_Skipa_ips${RESET}"
    echo -e "  ${DIM}Плюс сети ФГУП «ГРЧЦ» из RIPE DB (AS61280, AS213853)${RESET}"
    echo ""
    echo -e "  ${BOLD}Сети ГРЧЦ:${RESET}"
    local g
    for g in "${_BL_GRCHC[@]}"; do echo -e "    ${RED}✗${RESET} ${g}"; done
    echo ""
    echo -e "  ${DIM}Блокировка в nftables-сете: 1 правило, поиск O(1), CPU не грузит.${RESET}"
    echo -e "  ${DIM}Юнит systemd ${_BL_UNIT_NAME} поднимает её при каждой загрузке.${RESET}"
    echo -e "  ${DIM}Fail2Ban не затрагивается — защита SSH не пострадает.${RESET}"
    echo ""
    read -rp "  Включить? [y/N]: " c
    [[ "$c" =~ ^[Yy]$ ]] || { info "Отменено"; return; }

    local added
    added=$(_bl_seed)
    info "Добавлено записей: ${added}"
    _bl_apply || return 1
    ok "Блок-лист включён"
    echo -e "  ${DIM}Файл списка: ${_BL_FILE}${RESET}"
    echo -e "  ${DIM}Проверить: nft list set inet ${_BL_TABLE} block4${RESET}"
}

_bl_update() {
    sep; echo -e "${BOLD}🔄 Обновление списка с GitHub${RESET}"; sep
    command -v curl >/dev/null 2>&1 || command -v wget >/dev/null 2>&1 \
        || { err "Нужен curl или wget"; return 1; }
    [[ -f "$_BL_FILE" ]] || { warn "Блок-лист не включён — сначала пункт 1"; return 1; }
    local tmp; tmp=$(mktemp) || return 1
    info "Скачиваем ${_BL_URL}"
    if command -v curl >/dev/null 2>&1; then
        curl -fsSL --max-time 30 "$_BL_URL" -o "$tmp" || { err "Не удалось скачать"; rm -f "$tmp"; return 1; }
    else
        wget -q -T 30 -O "$tmp" "$_BL_URL" || { err "Не удалось скачать"; rm -f "$tmp"; return 1; }
    fi
    [[ -s "$tmp" ]] || { err "Пустой ответ"; rm -f "$tmp"; return 1; }

    _bl_clean_file
    local l n=0 bad=0
    while IFS= read -r l; do
        l="${l%%#*}"
        l=$(printf '%s' "$l" | tr -d '[:space:]')
        [[ -z "$l" ]] && continue
        if ! _bl_valid "$l"; then bad=$((bad+1)); continue; fi
        _bl_add_line "$l" && n=$((n+1))
    done < "$tmp"
    rm -f "$tmp"
    ok "Новых записей: ${n}"
    [[ "$bad" -gt 0 ]] && warn "Пропущено невалидных строк: ${bad}"

    for l in "${_BL_GRCHC[@]}"; do _bl_add_line "$l"; done
    _bl_apply || return 1
    ok "Список обновлён и применён"
}

_bl_add_custom() {
    echo ""
    read -rp "  IP или CIDR (пример: 1.2.3.0/24): " cidr
    [[ -z "$cidr" ]] && { info "Отменено"; return; }
    cidr=$(printf '%s' "$cidr" | tr -d '[:space:]')
    _bl_valid "$cidr" || { err "Неверный формат: ${cidr}"; return 1; }
    [[ -f "$_BL_FILE" ]] || { warn "Блок-лист не включён — сначала пункт 1"; return 1; }
    _bl_clean_file
    if ! _bl_add_line "$cidr"; then warn "Уже есть в списке"; return; fi
    _bl_apply || return 1
    ok "Добавлен: $(_bl_norm "$cidr")"
}

_bl_show() {
    sep; echo -e "${BOLD}📋 Статический блок-лист${RESET}"; sep
    if [[ ! -s "$_BL_FILE" ]]; then
        warn "Список не создан — включи пунктом 1"
        return
    fi
    local total v4 v6
    total=$(grep -vc '^[[:space:]]*#\|^[[:space:]]*$' "$_BL_FILE" 2>/dev/null) || total=0
    v6=$(grep -c ':' "$_BL_FILE" 2>/dev/null) || v6=0
    v4=$(( total - v6 ))
    echo -e "  Файл: ${_BL_FILE}"
    echo -e "  Записей: ${total}  ${DIM}(IPv4 ${v4}, IPv6 ${v6})${RESET}"
    echo ""
    echo -e "  Юнит: ${_BL_UNIT_NAME} — $(systemctl is-active "${_BL_UNIT_NAME}" 2>/dev/null || echo unknown), автозапуск: $(systemctl is-enabled "${_BL_UNIT_NAME}" 2>/dev/null || echo unknown)"
    if nft list table inet "${_BL_TABLE}" >/dev/null 2>&1; then
        local e4 e6
        e4=$(nft list set inet "${_BL_TABLE}" block4 2>/dev/null | grep -oE '([0-9]{1,3}\.){3}[0-9]{1,3}(/[0-9]+)?' | wc -l)
        e6=$(nft list set inet "${_BL_TABLE}" block6 2>/dev/null | grep -oE '[0-9a-fA-F:]{6,}(/[0-9]+)?' | wc -l)
        echo -e "  ${GREEN}✓${RESET} nft-таблица ${_BL_TABLE} активна: ${e4} IPv4 / ${e6} IPv6"
        echo -e "  ${DIM}(в сете меньше, чем строк в файле: вложенные сети схлопнуты)${RESET}"
    else
        echo -e "  ${YELLOW}○${RESET} nft-таблица не активна — systemctl start ${_BL_UNIT_NAME}"
    fi
    echo ""
    echo -e "  ${BOLD}Сети ГРЧЦ в списке:${RESET}"
    local g
    for g in "${_BL_GRCHC[@]}"; do
        if grep -qxF "$g" "$_BL_FILE" 2>/dev/null; then
            echo -e "    ${GREEN}✓${RESET} ${g}"
        else
            echo -e "    ${YELLOW}○${RESET} ${g}"
        fi
    done
}

_bl_disable() {
    warn "Снимет nft-таблицу и юнит. Файл ${_BL_FILE} останется."
    read -rp "  Продолжить? [y/N]: " c
    [[ "$c" =~ ^[Yy]$ ]] || { info "Отменено"; return; }
    systemctl disable --now "${_BL_UNIT_NAME}" >/dev/null 2>&1 || true
    rm -f "$_BL_UNIT"
    systemctl daemon-reload >/dev/null 2>&1 || true
    nft delete table inet "${_BL_TABLE}" 2>/dev/null || true
    ok "Блок-лист выключен"
}

menu_blocklist() {
    while true; do
        clear
        echo ""
        echo -e "${CYAN}${BOLD}╔═════════════════════════════════════════════╗${RESET}"
        echo -e "${CYAN}${BOLD}║   🚫 Статический блок-лист CIDR             ║${RESET}"
        echo -e "${CYAN}${BOLD}╚═════════════════════════════════════════════╝${RESET}"
        echo ""
        local n=0
        [[ -f "$_BL_FILE" ]] && n=$(grep -vc '^[[:space:]]*#\|^[[:space:]]*$' "$_BL_FILE" 2>/dev/null) || n=0
        if nft list table inet "${_BL_TABLE}" >/dev/null 2>&1; then
            ok "Активен, записей в файле: ${n}"
        else
            warn "Не активен"
        fi
        echo -e "  ${DIM}Юнит: ${_BL_UNIT_NAME} ($(systemctl is-enabled "${_BL_UNIT_NAME}" 2>/dev/null || echo не установлен))${RESET}"
        echo ""
        sep
        echo -e "  ${GREEN}1)${RESET} 🚫 Включить ${DIM}(встроенный снимок + сети ГРЧЦ)${RESET}"
        echo -e "  ${GREEN}2)${RESET} 🔄 Обновить с GitHub"
        echo -e "  ${GREEN}3)${RESET} ➕ Добавить свой IP / CIDR"
        echo -e "  ${GREEN}4)${RESET} 📋 Показать список"
        echo -e "  ${RED}5)${RESET} 🗑️  Выключить"
        sep
        echo -e "  ${YELLOW}0)${RESET} ← Назад"
        echo ""
        read -rp "  Выбери [0-5]: " ch
        echo ""
        case "$ch" in
            1) _bl_enable      ;;
            2) _bl_update      ;;
            3) _bl_add_custom  ;;
            4) _bl_show        ;;
            5) _bl_disable     ;;
            0) return          ;;
            *) warn "Неверный выбор" ;;
        esac
        pause
    done
}

# --- Защита от сканеров ---------------------------------------------------
_SCANNER_LIST="/etc/vps-ultimate-scanners.list"
_SCANNER_BUILTIN=(
    "45.136.205.0/24"
    "45.143.220.0/22"
    "185.117.82.0/23"
    "185.234.218.0/24"
    "193.233.192.0/22"
    "46.188.0.0/18"
)

_scanner_install_builtin() {
    sep; echo -e "${BOLD}🚫 Известные диапазоны сканеров${RESET}"; sep
    warn "Список собран community-проектами, не является официальным от РКН"
    warn "Со временем диапазоны могут меняться — проверяй актуальность"
    echo ""
    local e
    for e in "${_SCANNER_BUILTIN[@]}"; do echo -e "  ${RED}✗${RESET} $e"; done
    echo ""
    read -rp "  Заблокировать через UFW? [y/N]: " c
    [[ "$c" =~ ^[Yy]$ ]] || { info "Отменено"; return; }
    command -v ufw >/dev/null 2>&1 || { warn "UFW не установлен — настрой его в разделе «Безопасность»"; return 1; }

    touch "$_SCANNER_LIST"
    local added=0
    for e in "${_SCANNER_BUILTIN[@]}"; do
        grep -q "^${e}$" "$_SCANNER_LIST" 2>/dev/null || echo "$e" >> "$_SCANNER_LIST"
        if ! ufw status 2>/dev/null | grep -q "$e"; then
            ufw insert 1 deny from "$e" to any >/dev/null 2>&1 && added=$((added+1))
        fi
    done
    ok "Добавлено правил: ${added}"
    info "Список: ${_SCANNER_LIST}"
}

_scanner_add_custom() {
    echo ""
    read -rp "  IP или CIDR (пример: 1.2.3.0/24): " cidr
    [[ -z "$cidr" ]] && { info "Отменено"; return; }
    if [[ ! "$cidr" =~ ^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}(/[0-9]{1,2})?$ ]]; then
        err "Неверный формат: $cidr"; return 1
    fi
    command -v ufw >/dev/null 2>&1 || { warn "UFW не установлен"; return 1; }
    touch "$_SCANNER_LIST"
    grep -q "^${cidr}$" "$_SCANNER_LIST" 2>/dev/null && { warn "Уже есть в списке"; return; }
    echo "$cidr" >> "$_SCANNER_LIST"
    ufw insert 1 deny from "$cidr" to any >/dev/null 2>&1
    ok "Заблокирован: $cidr"
}

_scanner_ratelimit() {
    sep; echo -e "${BOLD}⚡ Rate limit новых подключений к :443${RESET}"; sep
    echo -e "  ${DIM}Больше N новых TCP-подключений/мин с одного IP → DROP${RESET}"
    echo ""
    if ! command -v iptables >/dev/null 2>&1; then
        info "Устанавливаем iptables..."
        pkg_install iptables >/dev/null 2>&1 || { err "Нет iptables"; return 1; }
    fi
    local limit=15
    if iptables -L INPUT -n 2>/dev/null | grep -q 'SCANNER_LIMIT'; then
        warn "Rate limit уже активен"
        read -rp "  Перенастроить? [y/N]: " c
        [[ "$c" =~ ^[Yy]$ ]] || return
        iptables -D INPUT -p tcp --dport 443 -m state --state NEW \
            -m hashlimit --hashlimit-above "${limit}/min" --hashlimit-burst "$limit" \
            --hashlimit-mode srcip --hashlimit-name SCANNER_LIMIT -j DROP 2>/dev/null || true
    fi
    read -rp "  Лимит в минуту [15]: " v
    [[ "$v" =~ ^[0-9]+$ ]] && limit=$v
    read -rp "  Применить? [y/N]: " c
    [[ "$c" =~ ^[Yy]$ ]] || { info "Отменено"; return; }

    iptables -I INPUT -p tcp --dport 443 -m state --state NEW \
        -m hashlimit --hashlimit-above "${limit}/min" --hashlimit-burst "$limit" \
        --hashlimit-mode srcip --hashlimit-name SCANNER_LIMIT -j DROP || { err "iptables отклонил правило"; return 1; }

    if ! dpkg -l 2>/dev/null | grep -q iptables-persistent; then
        info "Ставим iptables-persistent..."
        DEBIAN_FRONTEND=noninteractive pkg_install iptables-persistent >/dev/null 2>&1 || true
    fi
    mkdir -p /etc/iptables
    iptables-save > /etc/iptables/rules.v4 2>/dev/null || true
    ok "Rate limit: ${limit}/мин на IP → DROP (сохранено)"
}

_scanner_show() {
    sep; echo -e "${BOLD}📋 Заблокированные диапазоны${RESET}"; sep
    if [[ ! -s "$_SCANNER_LIST" ]]; then warn "Список пуст"; return; fi
    echo ""
    local n=1 l
    while IFS= read -r l; do
        [[ -z "$l" || "$l" =~ ^# ]] && continue
        echo -e "  ${n}) ${RED}${l}${RESET}"; n=$((n+1))
    done < "$_SCANNER_LIST"
    echo ""
    if iptables -L INPUT -n 2>/dev/null | grep -q 'SCANNER_LIMIT'; then
        echo -e "  ${GREEN}✓${RESET} Rate limit активен"
    else
        echo -e "  ${YELLOW}○${RESET} Rate limit не настроен"
    fi
}

_scanner_remove_all() {
    warn "Снимет все UFW-блоки из списка и отключит rate limit"
    read -rp "  Продолжить? [y/N]: " c
    [[ "$c" =~ ^[Yy]$ ]] || { info "Отменено"; return; }
    local l
    if [[ -f "$_SCANNER_LIST" ]]; then
        while IFS= read -r l; do
            [[ -z "$l" || "$l" =~ ^# ]] && continue
            ufw delete deny from "$l" to any >/dev/null 2>&1 || true
        done < "$_SCANNER_LIST"
        rm -f "$_SCANNER_LIST"
        ok "UFW-блоки сняты"
    fi
    local limit=15
    while iptables -D INPUT -p tcp --dport 443 -m state --state NEW \
            -m hashlimit --hashlimit-above "${limit}/min" --hashlimit-burst "$limit" \
            --hashlimit-mode srcip --hashlimit-name SCANNER_LIMIT -j DROP 2>/dev/null; do :; done
    iptables-save > /etc/iptables/rules.v4 2>/dev/null || true
    ok "Rate limit отключён"
}

menu_scanner() {
    while true; do
        clear
        echo ""
        echo -e "${CYAN}${BOLD}╔═════════════════════════════════════════════╗${RESET}"
        echo -e "${CYAN}${BOLD}║   🤖 Сканеры: блокировка через UFW          ║${RESET}"
        echo -e "${CYAN}${BOLD}╚═════════════════════════════════════════════╝${RESET}"
        echo ""
        local n=0
        if [[ -f "$_SCANNER_LIST" ]]; then
            n=$(grep -vc '^[[:space:]]*#\|^[[:space:]]*$' "$_SCANNER_LIST" 2>/dev/null) || n=0
        fi
        [[ "$n" -gt 0 ]] && ok "Диапазонов в UFW: ${n}" || warn "UFW-блокировок нет"
        if nft list table inet "${_BL_TABLE}" >/dev/null 2>&1; then
            ok "Блок-лист nftables активен"
        fi
        echo -e "  ${DIM}Здесь правила идут в UFW (по одному на CIDR).${RESET}"
        echo -e "  ${DIM}Большой список Skipa / CyberOK / ГРЧЦ — пункт 6.${RESET}"
        echo ""
        sep
        echo -e "  ${GREEN}1)${RESET} 🚫 Заблокировать встроенный список ${DIM}(6 сетей, UFW)${RESET}"
        echo -e "  ${GREEN}2)${RESET} ➕ Добавить свой IP / CIDR ${DIM}(UFW)${RESET}"
        echo -e "  ${GREEN}3)${RESET} ⚡ Rate limit новых подключений"
        echo -e "  ${GREEN}4)${RESET} 📋 Показать список"
        echo -e "  ${RED}5)${RESET} 🗑️  Снять все блокировки"
        echo -e "  ${GREEN}6)${RESET} 🛡️  Статический блок-лист ${DIM}(Skipa / CyberOK / ГРЧЦ, nftables)${RESET}"
        sep
        echo -e "  ${YELLOW}0)${RESET} ← Назад"
        echo ""
        read -rp "  Выбери [0-6]: " ch
        echo ""
        case "$ch" in
            1) _scanner_install_builtin ;;
            2) _scanner_add_custom      ;;
            3) _scanner_ratelimit       ;;
            4) _scanner_show            ;;
            5) _scanner_remove_all      ;;
            6) menu_blocklist           ;;
            0) return ;;
            *) warn "Неверный выбор" ;;
        esac
        pause
    done
}

menu_fail2ban() {
    while true; do
        clear
        echo ""
        echo -e "${CYAN}${BOLD}╔═════════════════════════════════════════════╗${RESET}"
        echo -e "${CYAN}${BOLD}║   🛡️  Fail2Ban — защита от брутфорса        ║${RESET}"
        echo -e "${CYAN}${BOLD}╚═════════════════════════════════════════════╝${RESET}"
        echo ""
        if command -v fail2ban-client >/dev/null 2>&1; then
            if systemctl is-active --quiet fail2ban 2>/dev/null; then
                local j; j=$(fail2ban-client status 2>/dev/null | awk -F: '/Jail list/{print $2}' | tr -d ' ')
                ok "Запущен | jails: ${j:-?}"
            else
                warn "Установлен, но не запущен"
            fi
        else
            warn "Не установлен"
        fi
        local bt mr ft
        bt=$(_f2b_get bantime);  bt=${bt:-—}
        mr=$(_f2b_get maxretry); mr=${mr:-—}
        ft=$(_f2b_get findtime); ft=${ft:-—}
        echo -e "  ${BLUE}bantime:${RESET} ${bt}   ${BLUE}maxretry:${RESET} ${mr}   ${BLUE}findtime:${RESET} ${ft}"
        echo ""
        sep
        echo -e "  ${GREEN}1)${RESET} 📦 Установить / переустановить"
        echo -e "  ${GREEN}2)${RESET} ⏱️  Время бана        ${DIM}(bantime)${RESET}"
        echo -e "  ${GREEN}3)${RESET} 🔢 Попыток до бана   ${DIM}(maxretry)${RESET}"
        echo -e "  ${GREEN}4)${RESET} 🔍 Окно поиска       ${DIM}(findtime)${RESET}"
        echo -e "  ${GREEN}5)${RESET} 📊 Статус и забаненные IP"
        echo -e "  ${GREEN}6)${RESET} 🚫 Статический блок-лист ${DIM}(nftables + systemd)${RESET}"
        echo -e "  ${GREEN}7)${RESET} 🤖 Защита от сканеров"
        echo -e "  ${RED}8)${RESET} 🗑️  Удалить Fail2Ban"
        sep
        echo -e "  ${YELLOW}0)${RESET} ← Назад"
        echo ""
        read -rp "  Выбери [0-8]: " ch
        echo ""
        case "$ch" in
            1) _f2b_install      ;;
            2) _f2b_set_bantime  ;;
            3) _f2b_set_maxretry ;;
            4) _f2b_set_findtime ;;
            5) _f2b_status       ;;
            6) menu_blocklist    ;;
            7) menu_scanner      ;;
            8) _f2b_remove       ;;
            0) return            ;;
            *) warn "Неверный выбор" ;;
        esac
        pause
    done
}

# =============================================================================
# БЛОК 4. СИСТЕМА
# =============================================================================

fn_ipv6() {
    sep; echo -e "${BOLD}🌐 IPv6${RESET}"; sep
    local cur; cur=$(sysctl -n net.ipv6.conf.all.disable_ipv6 2>/dev/null || echo 0)
    local f=/etc/sysctl.d/99-xanmod.conf
    if [[ "$cur" == "1" ]]; then
        echo -e "  Статус: ${RED}выключен${RESET}"
        read -rp "  Включить IPv6? [y/N]: " c
        [[ "$c" =~ ^[Yy]$ ]] || { info "Отменено"; return; }
        sysctl -w net.ipv6.conf.all.disable_ipv6=0 >/dev/null 2>&1 || true
        sysctl -w net.ipv6.conf.default.disable_ipv6=0 >/dev/null 2>&1 || true
        sysctl -w net.ipv6.conf.lo.disable_ipv6=0 >/dev/null 2>&1 || true
        sed -i '/disable_ipv6/d' "$f" 2>/dev/null || true
        ok "IPv6 включён"
    else
        echo -e "  Статус: ${GREEN}включён${RESET}"
        echo ""
        echo -e "  ${DIM}Зачем отключать: утечки через IPv6 при туннеле только на IPv4,${RESET}"
        echo -e "  ${DIM}некоторые прокси-конфиги ломаются на dual-stack.${RESET}"
        echo ""
        read -rp "  Отключить IPv6? [y/N]: " c
        [[ "$c" =~ ^[Yy]$ ]] || { info "Отменено"; return; }
        sysctl -w net.ipv6.conf.all.disable_ipv6=1 >/dev/null 2>&1 || true
        sysctl -w net.ipv6.conf.default.disable_ipv6=1 >/dev/null 2>&1 || true
        sysctl -w net.ipv6.conf.lo.disable_ipv6=1 >/dev/null 2>&1 || true
        touch "$f"
        sed -i '/disable_ipv6/d' "$f" 2>/dev/null || true
        cat >> "$f" <<'EOF'

# IPv6 отключён
net.ipv6.conf.all.disable_ipv6 = 1
net.ipv6.conf.default.disable_ipv6 = 1
net.ipv6.conf.lo.disable_ipv6 = 1
EOF
        ok "IPv6 отключён (сохранено в sysctl)"
    fi
}

fn_swap() {
    sep; echo -e "${BOLD}💾 Swap${RESET}"; sep
    df -h / | awk 'NR==2 {printf "  Всего: %s | Занято: %s | Свободно: %s\n", $2, $3, $4}'
    echo ""
    echo -e "  ${GREEN}1)${RESET} 512 МБ ${DIM}(1+ ГБ RAM)${RESET}"
    echo -e "  ${GREEN}2)${RESET} 1 ГБ   ${DIM}(1-2 ГБ RAM)${RESET}"
    echo -e "  ${GREEN}3)${RESET} 2 ГБ   ${DIM}(2-4 ГБ RAM)${RESET}"
    echo -e "  ${GREEN}4)${RESET} 4 ГБ   ${DIM}(4+ ГБ RAM)${RESET}"
    echo -e "  ${GREEN}5)${RESET} ✏️  Свой размер в МБ"
    echo ""
    read -rp "  Выбор [1-5, Enter=2]: " ch; ch="${ch:-2}"
    local mb label
    case "$ch" in
        1) mb=512 ;;
        2) mb=1024 ;;
        3) mb=2048 ;;
        4) mb=4096 ;;
        5)
            read -rp "  МБ (128-32768): " v
            if [[ "$v" =~ ^[0-9]+$ ]] && [ "$v" -ge 128 ] && [ "$v" -le 32768 ]; then
                mb=$v
            else
                warn "Некорректно — берём 1024"; mb=1024
            fi ;;
        *) mb=1024 ;;
    esac
    if [[ $mb -ge 1024 ]]; then
        label=$(awk -v m="$mb" 'BEGIN{printf "%.1f ГБ", m/1024}')
    else
        label="${mb} МБ"
    fi

    # Проверка свободного места
    local free_mb
    free_mb=$(df -Pm / | awk 'NR==2{print $4}')
    if [[ -n "$free_mb" && $((free_mb - mb)) -lt 512 ]]; then
        err "Мало места: свободно ${free_mb} МБ, нужно ещё ${mb} МБ + запас"
        return 1
    fi

    info "Создаём swap ${label}..."
    swapoff /swapfile >/dev/null 2>&1 || true
    if ! fallocate -l "${mb}M" /swapfile 2>/dev/null; then
        warn "fallocate не сработал (btrfs?) — используем dd"
        dd if=/dev/zero of=/swapfile bs=1M count="$mb" status=progress || { err "dd не удался"; return 1; }
    fi
    chmod 600 /swapfile
    mkswap /swapfile >/dev/null || { err "mkswap не удался"; return 1; }
    swapon /swapfile || { err "swapon не удался"; return 1; }
    grep -qE '^\s*/swapfile\s' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
    swapon --show
    ok "Swap ${label} активен"
}

fn_cleanup() {
    sep; echo -e "${BOLD}🧹 Очистка диска${RESET}"; sep
    df -h / | awk 'NR==2 {printf "  Сейчас: занято %s из %s, свободно %s\n", $3, $2, $4}'
    echo ""
    echo -e "  ${YELLOW}Будет удалено (необратимо):${RESET}"
    echo "  • apt autoremove — пакеты, ставшие ненужными"
    echo "  • apt clean      — кэш .deb в /var/cache/apt"
    echo "  • journald       — логи, останутся последние 100 МБ"
    echo "  • /tmp/vps-ultimate-*  и /tmp/*.log скрипта"
    local docker_ok=0
    if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
        docker_ok=1
        echo "  • docker image prune — образы без тегов ($(docker images -f dangling=true -q 2>/dev/null | wc -l) шт)"
    fi
    echo ""
    warn "Работающие сервисы, данные и конфиги НЕ затрагиваются"
    read -rp "  Начать? [y/N]: " c
    [[ "$c" =~ ^[Yy]$ ]] || { info "Отменено"; return; }

    info "apt autoremove..."; DEBIAN_FRONTEND=noninteractive apt-get autoremove "${APT_OPTS[@]}" >/dev/null 2>&1 || true; ok "Готово"
    info "apt clean...";       apt-get clean >/dev/null 2>&1 || true; ok "Готово"
    info "journald...";        journalctl --vacuum-size=100M >/dev/null 2>&1 || true; ok "Готово"
    rm -f /tmp/vps-ultimate-*.sh /tmp/vps-apt-*.log /tmp/vps-xanmod-*.log /tmp/vps-sysctl.log 2>/dev/null || true
    ok "Временные файлы удалены"
    if [[ $docker_ok -eq 1 ]]; then
        docker image prune -f >/dev/null 2>&1 && ok "Docker: dangling образы удалены" || warn "docker prune не сработал"
    fi
    echo ""
    df -h / | awk 'NR==2 {printf "  После: занято %s из %s, свободно %s\n", $3, $2, $4}'
    ok "Очистка завершена"
}

# =============================================================================
# БЛОК 5. СТАТУС
# =============================================================================

_kernel_state() {  # → "ok|warn|err" и значение
    local run inst
    run=$(uname -r)
    inst=$(ls -1 /boot/vmlinuz-*xanmod* 2>/dev/null | sed 's|.*/vmlinuz-||' | sort -V | tail -1)
    if [[ "$run" == *xanmod* ]]; then
        KSTATE="ok"; KVAL="$run"
    elif [[ -n "$inst" ]]; then
        KSTATE="warn"; KVAL="установлено $inst, активен $run (нужен reboot)"
    else
        KSTATE="err"; KVAL="$run (stock)"
    fi
}

_net_status_line() {
    _kernel_state
    local x
    case "$KSTATE" in
        ok)   x="${GREEN}✅ XanMod${RESET}" ;;
        warn) x="${YELLOW}⚠️  XanMod${RESET}" ;;
        *)    x="${RED}❌ XanMod${RESET}" ;;
    esac

    local bbr; bbr=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null)
    [[ "$bbr" == "bbr" ]] && bbrs="${GREEN}✅ BBR${RESET}" || bbrs="${RED}❌ BBR${RESET}"

    local tfo; tfo=$(sysctl -n net.ipv4.tcp_fastopen 2>/dev/null || echo 0)
    [[ "$tfo" == "3" ]] && tfos="${GREEN}✅ TFO${RESET}" || tfos="${RED}❌ TFO${RESET}"

    local q; q=$(sysctl -n net.core.default_qdisc 2>/dev/null)
    [[ "$q" == "fq" ]] && qs="${GREEN}✅ fq${RESET}" || qs="${RED}❌ fq${RESET}"

    if nft list ruleset 2>/dev/null | grep -q mangle; then
        msss="${GREEN}✅ MSS${RESET}"
    else
        msss="${RED}❌ MSS${RESET}"
    fi

    local ka; ka=$(sysctl -n net.ipv4.tcp_keepalive_time 2>/dev/null || echo 7200)
    [[ "$ka" -le 600 ]] && ps="${GREEN}✅ Proxy${RESET}" || ps="${RED}❌ Proxy${RESET}"

    echo -e "  ${x}  ${bbrs}  ${tfos}  ${qs}  ${msss}  ${ps}"
}

_node_status_line() {
    local node caddy f2b
    if docker ps --format '{{.Names}}' 2>/dev/null | grep -q '^remnanode$'; then
        node="${GREEN}● нода: запущена${RESET}"
    elif [[ -f "${REMNA_DIR}/docker-compose.yml" ]]; then
        node="${RED}● нода: остановлена${RESET}"
    else
        node="${YELLOW}● нода: нет${RESET}"
    fi
    caddy=""
    if docker ps --format '{{.Names}}' 2>/dev/null | grep -q '^caddy$'; then
        caddy="  ${GREEN}● caddy: работает${RESET}"
    elif [[ -f "${CADDY_DIR}/docker-compose.yml" ]]; then
        caddy="  ${RED}● caddy: остановлен${RESET}"
    fi
    f2b=""
    if command -v fail2ban-client >/dev/null 2>&1 && systemctl is-active --quiet fail2ban 2>/dev/null; then
        f2b="  ${GREEN}🛡️ fail2ban${RESET}"
    fi
    echo -e "  ${node}${caddy}${f2b}"
}

fn_status() {
    sep; echo -e "${BOLD}📊 Полный статус${RESET}"; sep; echo ""
    _row() {
        local name="$1" state="$2" value="$3" icon color
        case "$state" in ok) icon="✅"; color="$GREEN";; warn) icon="⚠️ "; color="$YELLOW";; *) icon="❌"; color="$RED";; esac
        printf "  %-22s %b%-3s%b %s\n" "$name" "$color" "$icon" "$RESET" "$value"
    }

    _kernel_state
    _row "Ядро XanMod" "$KSTATE" "$KVAL"

    local bbr; bbr=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo '?')
    [[ "$bbr" == "bbr" ]] && _row "Congestion control" ok "$bbr" || _row "Congestion control" err "$bbr (нужен bbr)"

    local tfo; tfo=$(sysctl -n net.ipv4.tcp_fastopen 2>/dev/null || echo 0)
    case "$tfo" in
        3) _row "TCP Fast Open" ok "3 (клиент + сервер)" ;;
        1|2) _row "TCP Fast Open" warn "частично ($tfo)" ;;
        *) _row "TCP Fast Open" err "выключен ($tfo)" ;;
    esac

    local q; q=$(sysctl -n net.core.default_qdisc 2>/dev/null || echo '?')
    [[ "$q" == "fq" ]] && _row "Default qdisc" ok "fq" || _row "Default qdisc" warn "$q (нужен fq)"

    if nft list ruleset 2>/dev/null | grep -q mangle; then
        local mv; mv=$(grep -o 'maxseg size set [0-9]*' /etc/nftables.conf 2>/dev/null | head -1 | awk '{print $NF}')
        [[ -n "$mv" ]] && _row "MSS Clamping" ok "nftables (MSS=$mv)" || _row "MSS Clamping" ok "nftables (rt mtu)"
    else
        _row "MSS Clamping" err "не настроен"
    fi

    local ka; ka=$(sysctl -n net.ipv4.tcp_keepalive_time 2>/dev/null || echo 7200)
    [[ "$ka" -le 600 ]] && _row "Прокси-тюнинг" ok "keepalive=${ka}s" || _row "Прокси-тюнинг" warn "не настроен (${ka}s)"

    local ct; ct=$(sysctl -n net.netfilter.nf_conntrack_max 2>/dev/null)
    [[ -n "$ct" ]] && _row "Conntrack max" ok "$ct" || _row "Conntrack max" warn "модуль не загружен"

    local sw; sw=$(swapon --show=SIZE,USED --noheadings 2>/dev/null | head -1)
    if [[ -n "$sw" ]]; then
        _row "Swap" ok "$(echo "$sw" | awk '{print $1" (исп: "$2")"}')"
    else
        _row "Swap" warn "не активен"
    fi

    local v6; v6=$(sysctl -n net.ipv6.conf.all.disable_ipv6 2>/dev/null || echo 0)
    [[ "$v6" == "1" ]] && _row "IPv6" warn "выключен" || _row "IPv6" ok "включён"

    if systemctl is-active --quiet tc-fq-optimize.service 2>/dev/null; then
        _row "tc-fq сервис" ok "активен"
    else
        _row "tc-fq сервис" warn "не установлен"
    fi

    echo ""
    sep; echo -e "  ${BOLD}RemnaNode${RESET}"; sep
    if docker ps --format '{{.Names}}' 2>/dev/null | grep -q '^remnanode$'; then
        _row "RemnaNode" ok "контейнер запущен"
    elif [[ -f "${REMNA_DIR}/docker-compose.yml" ]]; then
        _row "RemnaNode" warn "установлен, остановлен"
    else
        _row "RemnaNode" warn "не установлен"
    fi
    if command -v docker >/dev/null 2>&1; then
        local dsv; dsv=$(docker --version 2>/dev/null | awk '{print $3}' | tr -d ',')
        _row "Docker" ok "v${dsv}"
    else
        _row "Docker" warn "нет"
    fi
    if docker ps --format '{{.Names}}' 2>/dev/null | grep -q '^caddy$'; then
        _row "Caddy" ok "работает"
    elif [[ -f "${CADDY_DIR}/docker-compose.yml" ]]; then
        _row "Caddy" warn "остановлен"
    else
        _row "Caddy" warn "не установлен"
    fi
    if [[ -d "${CERTBOT_DIR}/certs/live" ]]; then
        local d; d=$(ls "${CERTBOT_DIR}/certs/live" 2>/dev/null | head -1)
        _row "SSL" ok "${d:-сертификат есть}"
    else
        _row "SSL" warn "нет"
    fi

    echo ""
    sep; echo -e "  ${BOLD}Безопасность${RESET}"; sep
    if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
        _row "UFW" ok "активен ($(ufw status 2>/dev/null | grep -c 'ALLOW') правил allow)"
    else
        _row "UFW" warn "выключен или не установлен"
    fi
    if command -v fail2ban-client >/dev/null 2>&1 && systemctl is-active --quiet fail2ban 2>/dev/null; then
        local ban; ban=$(fail2ban-client status sshd 2>/dev/null | awk -F: '/Currently banned/{print $2}' | tr -d ' ')
        _row "Fail2Ban" ok "активен (забанено: ${ban:-0})"
    else
        _row "Fail2Ban" warn "не активен"
    fi
    if nft list table inet "${_BL_TABLE}" >/dev/null 2>&1; then
        local bln=0
        [[ -f "$_BL_FILE" ]] && bln=$(grep -vc '^[[:space:]]*#\|^[[:space:]]*$' "$_BL_FILE" 2>/dev/null)
        _row "Блок-лист" ok "активен (${bln:-0} CIDR)"
    else
        _row "Блок-лист" warn "не активен"
    fi
    echo ""; sep
}

# =============================================================================
# БЛОК 6. УТИЛИТЫ
# =============================================================================

fn_install_cli() {
    local path="/usr/local/bin/${CLI_NAME}"
    cat > "$path" <<CLIEOF
#!/bin/bash
# ${CLI_NAME} — запуск VPS Ultimate (всегда свежая версия)
_TMP=\$(mktemp /tmp/vps-ultimate-XXXXXX.sh)
curl -fsSL "${REPO_RAW}" -o "\$_TMP" 2>/dev/null || { echo "Не удалось скачать скрипт: ${REPO_RAW}"; rm -f "\$_TMP"; exit 1; }
chmod +x "\$_TMP"
exec bash "\$_TMP" "\$@" < /dev/tty
CLIEOF
    chmod +x "$path"
    ok "Команда установлена: ${CLI_NAME} → ${path}"
    info "Дальше просто: ${CLI_NAME}"
}

fn_reboot_now() {
    warn "Перезагрузка нужна для загрузки нового ядра"
    read -rp "  Перезагрузить сейчас? [y/N]: " c
    if [[ "$c" =~ ^[Yy]$ ]]; then info "Перезагружаемся..."; reboot; fi
    info "Перезагрузись вручную: reboot"
}

fn_full_install() {
    sep; echo -e "${BOLD}🏆 Полная установка${RESET}"; sep
    warn "Займёт несколько минут. Сделай снапшот VPS, если он есть."
    echo -e "  ${DIM}Шаги: обновление → XanMod → BBR → TFO → sysctl → прокси → MSS → CAKE${RESET}"
    echo ""
    read -rp "  Продолжить? [y/N]: " c
    [[ "$c" =~ ^[Yy]$ ]] || { info "Отменено"; return; }

    local -a failed=()
    _step() {
        local name="$1"; shift
        echo ""
        info "▶ ${name}"
        if "$@"; then
            ok "${name}: готово"
        else
            warn "${name}: завершилось с ошибкой"
            failed+=("$name")
        fi
    }

    _step "1/8 Обновление пакетов"      fn_update
    _step "2/8 XanMod"                  fn_xanmod
    _step "3/8 BBRv3 + fq"              fn_bbr
    _step "4/8 TCP Fast Open"           fn_tfo
    _step "5/8 sysctl"                  fn_sysctl
    _step "6/8 TCP для прокси"          fn_proxy_tune
    _step "7/8 MSS Clamping"            fn_mss
    _step "8/8 CAKE → fq"               fn_cake

    echo ""
    sep
    if [[ ${#failed[@]} -eq 0 ]]; then
        ok "=== Всё выполнено успешно ==="
    else
        warn "=== Завершено с ошибками в шагах: ==="
        local f; for f in "${failed[@]}"; do echo -e "  ${RED}✗${RESET} $f"; done
    fi
    sep
    echo ""
    _net_status_line
    echo ""
    local inst; inst=$(ls -1 /boot/vmlinuz-*xanmod* 2>/dev/null | head -1)
    if [[ -n "$inst" && "$(uname -r)" != *xanmod* ]]; then
        fn_reboot_now
    else
        info "Если ядро уже XanMod — перезагрузка не нужна"
    fi
}

# =============================================================================
# ПОДМЕНЮ
# =============================================================================

menu_network() {
    while true; do
        clear
        echo ""
        echo -e "${CYAN}${BOLD}╔═════════════════════════════════════════════╗${RESET}"
        echo -e "${CYAN}${BOLD}║   🚀 Ядро и сеть                            ║${RESET}"
        echo -e "${CYAN}${BOLD}╚═════════════════════════════════════════════╝${RESET}"
        echo ""
        _net_status_line
        echo ""
        sep
        echo -e "  ${GREEN}1)${RESET} 🔄 Обновить пакеты ${DIM}(apt + авто-зеркало)${RESET}"
        echo -e "  ${GREEN}2)${RESET} 🚀 Установить ядро XanMod"
        echo -e "  ${GREEN}3)${RESET} 📡 BBRv3 + fq qdisc"
        echo -e "  ${GREEN}4)${RESET} ⚡ TCP Fast Open"
        echo -e "  ${GREEN}5)${RESET} 🔧 sysctl ${DIM}(conntrack, буферы, лимиты)${RESET}"
        echo -e "  ${GREEN}6)${RESET} 🔌 TCP-тюнинг для прокси ${DIM}(keepalive, notsent_lowat)${RESET}"
        echo -e "  ${GREEN}7)${RESET} 🔒 MSS Clamping ${DIM}(авто / адаптивный / ручной)${RESET}"
        echo -e "  ${GREEN}8)${RESET} 📦 CAKE → fq qdisc"
        sep
        echo -e "  ${YELLOW}0)${RESET} ← Назад"
        echo ""
        read -rp "  Выбери [0-8]: " ch
        echo ""
        case "$ch" in
            1) fn_update      ;;
            2) fn_xanmod      ;;
            3) fn_bbr         ;;
            4) fn_tfo         ;;
            5) fn_sysctl      ;;
            6) fn_proxy_tune  ;;
            7) fn_mss         ;;
            8) fn_cake        ;;
            0) return ;;
            *) warn "Неверный выбор" ;;
        esac
        pause
    done
}

menu_node() {
    while true; do
        clear
        echo ""
        echo -e "${CYAN}${BOLD}╔═════════════════════════════════════════════╗${RESET}"
        echo -e "${CYAN}${BOLD}║   🌐 RemnaNode                              ║${RESET}"
        echo -e "${CYAN}${BOLD}╚═════════════════════════════════════════════╝${RESET}"
        echo ""
        _node_status_line
        echo ""
        sep
        echo -e "  ${BOLD}Установка:${RESET}"
        echo -e "  ${GREEN}1)${RESET} 🐳 Нода без SSL ${DIM}(VLESS+Reality)${RESET}"
        echo -e "  ${GREEN}2)${RESET} 🔒 Нода + SSL ${DIM}(Certbot: Hysteria2, VLESS+TLS)${RESET}"
        echo -e "  ${GREEN}3)${RESET} 🌐 Нода + Caddy ${DIM}(XHTTP, авто-TLS, заглушка)${RESET} ${GREEN}← хит${RESET}"
        echo -e "  ${GREEN}4)${RESET} 🧩 Нода + Caddy-сертификаты ${DIM}(Hysteria2 + VLESS/TLS + XHTTP)${RESET}"
        echo -e "  ${GREEN}5)${RESET} 🔐 Добавить SSL к ноде ${DIM}(Certbot или Caddy)${RESET}"
        echo ""
        echo -e "  ${BOLD}Управление:${RESET}"
        echo -e "  ${GREEN}6)${RESET} 🖼️  Сменить заглушку ${DIM}(9 шаблонов / свой HTML / путь XHTTP)${RESET}"
        echo -e "  ${GREEN}7)${RESET} 🔄 Обновить ноду / Caddy"
        echo -e "  ${GREEN}8)${RESET} 📋 Логи"
        echo -e "  ${GREEN}9)${RESET} 🛑 Остановить"
        echo -e "  ${GREEN}10)${RESET} ▶️  Запустить / перезапустить"
        echo ""
        echo -e "  ${RED}11)${RESET} 🗑️  Удалить компоненты ноды"
        sep
        echo -e "  ${YELLOW}0)${RESET} ← Назад"
        echo ""
        read -rp "  Выбери [0-11]: " ch
        echo ""
        case "$ch" in
            1) fn_node_install_plain       ;;
            2) fn_node_install_ssl         ;;
            3) fn_node_install_caddy       ;;
            4) fn_node_install_caddy_certs ;;
            5) fn_node_upgrade_ssl         ;;
            6) fn_caddy_stub               ;;
            7) fn_node_update              ;;
            8) fn_node_logs                ;;
            9) fn_node_stop                ;;
            10) fn_node_start              ;;
            11) fn_node_uninstall          ;;
            0) return ;;
            *) warn "Неверный выбор" ;;
        esac
        pause
    done
}

menu_security() {
    while true; do
        clear
        echo ""
        echo -e "${CYAN}${BOLD}╔═════════════════════════════════════════════╗${RESET}"
        echo -e "${CYAN}${BOLD}║   🛡️  Безопасность                          ║${RESET}"
        echo -e "${CYAN}${BOLD}╚═════════════════════════════════════════════╝${RESET}"
        echo ""
        if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
            ok "UFW активен"
        else
            warn "UFW выключен"
        fi
        if command -v fail2ban-client >/dev/null 2>&1 && systemctl is-active --quiet fail2ban 2>/dev/null; then
            ok "Fail2Ban активен"
        else
            warn "Fail2Ban не активен"
        fi
        if nft list table inet "${_BL_TABLE}" >/dev/null 2>&1; then
            ok "Блок-лист CIDR активен"
        fi
        echo ""
        sep
        echo -e "  ${GREEN}1)${RESET} 🔥 Настроить UFW ${DIM}(SSH + 443 + порт ноды)${RESET}"
        echo -e "  ${GREEN}2)${RESET} 🛡️  Fail2Ban ${DIM}(подменю)${RESET}"
        echo -e "  ${GREEN}3)${RESET} 🚫 Статический блок-лист ${DIM}(Skipa / CyberOK / ГРЧЦ, nftables)${RESET}"
        echo -e "  ${GREEN}4)${RESET} 🤖 Сканеры и rate limit ${DIM}(блокировка через UFW)${RESET}"
        sep
        echo -e "  ${YELLOW}0)${RESET} ← Назад"
        echo ""
        read -rp "  Выбери [0-4]: " ch
        echo ""
        case "$ch" in
            1) fn_ufw          ;;
            2) menu_fail2ban   ;;
            3) menu_blocklist  ;;
            4) menu_scanner    ;;
            0) return ;;
            *) warn "Неверный выбор" ;;
        esac
        [[ "$ch" != "2" && "$ch" != "3" && "$ch" != "4" ]] && pause
    done
}

menu_system() {
    while true; do
        clear
        echo ""
        echo -e "${CYAN}${BOLD}╔═════════════════════════════════════════════╗${RESET}"
        echo -e "${CYAN}${BOLD}║   💾 Система                                ║${RESET}"
        echo -e "${CYAN}${BOLD}╚═════════════════════════════════════════════╝${RESET}"
        echo ""
        local v6; v6=$(sysctl -n net.ipv6.conf.all.disable_ipv6 2>/dev/null || echo 0)
        [[ "$v6" == "1" ]] && echo -e "  IPv6: ${YELLOW}выключен${RESET}" || echo -e "  IPv6: ${GREEN}включён${RESET}"
        local sw; sw=$(swapon --show=SIZE --noheadings 2>/dev/null | head -1)
        [[ -n "$sw" ]] && echo -e "  Swap: ${GREEN}${sw}${RESET}" || echo -e "  Swap: ${YELLOW}нет${RESET}"
        df -h / | awk 'NR==2 {printf "  Диск: занято %s из %s, свободно %s\n", $3, $2, $4}'
        echo ""
        sep
        echo -e "  ${GREEN}1)${RESET} 🌐 IPv6 ${DIM}(включить / выключить)${RESET}"
        echo -e "  ${GREEN}2)${RESET} 💾 Создать / пересоздать Swap"
        echo -e "  ${GREEN}3)${RESET} 🧹 Очистить диск"
        sep
        echo -e "  ${YELLOW}0)${RESET} ← Назад"
        echo ""
        read -rp "  Выбери [0-3]: " ch
        echo ""
        case "$ch" in
            1) fn_ipv6    ;;
            2) fn_swap    ;;
            3) fn_cleanup ;;
            0) return ;;
            *) warn "Неверный выбор" ;;
        esac
        pause
    done
}

menu_utils() {
    while true; do
        clear
        echo ""
        echo -e "${CYAN}${BOLD}╔═════════════════════════════════════════════╗${RESET}"
        echo -e "${CYAN}${BOLD}║   🧰 Утилиты                                ║${RESET}"
        echo -e "${CYAN}${BOLD}╚═════════════════════════════════════════════╝${RESET}"
        echo ""
        sep
        echo -e "  ${GREEN}1)${RESET} 📊 Полный статус"
        echo -e "  ${GREEN}2)${RESET} 📥 Установить команду ${CYAN}${CLI_NAME}${RESET}"
        echo -e "  ${GREEN}3)${RESET} 🔁 Перезагрузить сервер"
        sep
        echo -e "  ${YELLOW}0)${RESET} ← Назад"
        echo ""
        read -rp "  Выбери [0-3]: " ch
        echo ""
        case "$ch" in
            1) fn_status       ;;
            2) fn_install_cli  ;;
            3) fn_reboot_now   ;;
            0) return ;;
            *) warn "Неверный выбор" ;;
        esac
        pause
    done
}

# =============================================================================
# ГЛАВНОЕ МЕНЮ
# =============================================================================
main_menu() {
    while true; do
        clear
        echo ""
        echo -e "${CYAN}${BOLD}╔═══════════════════════════════════════════════════╗${RESET}"
        echo -e "${CYAN}${BOLD}║        ⚡ VPS Ultimate  v${ULTIMATE_VERSION}                    ║${RESET}"
        echo -e "${CYAN}${BOLD}║   XanMod · Сеть · RemnaNode · Защита · Система     ║${RESET}"
        echo -e "${CYAN}${BOLD}╚═══════════════════════════════════════════════════╝${RESET}"
        echo ""
        echo -e "  ${BLUE}Ядро:${RESET} $(uname -r)"
        echo -e "  ${BLUE}ОС:${RESET} $(grep PRETTY_NAME /etc/os-release 2>/dev/null | cut -d= -f2 | tr -d '"')"
        echo -e "  ${BLUE}RAM:${RESET} $(free -h 2>/dev/null | awk '/^Mem:/{print $2}')  ${BLUE}CPU:${RESET} $(nproc 2>/dev/null)  ${BLUE}Диск:${RESET} $(df -h / 2>/dev/null | awk 'NR==2{print $4}') свободно"
        echo ""
        _net_status_line
        _node_status_line
        echo ""
        sep
        echo -e "  ${GREEN}1)${RESET} 🚀 Ядро и сеть ${DIM}(XanMod, BBR, TFO, MSS)${RESET}"
        echo -e "  ${GREEN}2)${RESET} 🌐 RemnaNode ${DIM}(установка, SSL, Caddy, логи)${RESET}"
        echo -e "  ${GREEN}3)${RESET} 🛡️  Безопасность ${DIM}(UFW, Fail2Ban, блок-лист, сканеры)${RESET}"
        echo -e "  ${GREEN}4)${RESET} 💾 Система ${DIM}(IPv6, Swap, очистка)${RESET}"
        echo -e "  ${GREEN}5)${RESET} 🧰 Утилиты ${DIM}(статус, команда ${CLI_NAME}, reboot)${RESET}"
        echo ""
        echo -e "  ${GREEN}6)${RESET} 🏆 ${BOLD}Полная установка${RESET} ${DIM}(все сетевые шаги сразу)${RESET}"
        sep
        echo -e "  ${RED}0)${RESET} ❌ Выход"
        echo ""
        read -rp "  Выбери [0-6]: " ch
        echo ""
        case "$ch" in
            1) menu_network  ;;
            2) menu_node     ;;
            3) menu_security ;;
            4) menu_system   ;;
            5) menu_utils    ;;
            6) fn_full_install; pause ;;
            0) echo -e "${GREEN}Удачи! 👋${RESET}"; exit 0 ;;
            *) warn "Неверный выбор: '$ch'"; pause ;;
        esac
    done
}

# =============================================================================
# ТОЧКА ВХОДА
# =============================================================================
check_root
check_os
fn_install_cli >/dev/null 2>&1 || true
main_menu
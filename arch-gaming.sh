#!/usr/bin/env bash
# =============================================================================
#  Aurora OS Installer v9.0.4 — универсальная портативная/стационарная установка
#  UEFI + GPT + Btrfs + LUKS2 (опционально) + GRUB + CachyOS kernel + KDE + VR
#  + Автоматическое решение проблем с интернетом (DNS, зеркала, IPv6, retry)
# =============================================================================
set -Eeuo pipefail

VERSION="9.0.4"

# ---------- Цвета ----------
if [[ -t 1 ]]; then
    C_RED=$'\033[31m'; C_GRN=$'\033[32m'; C_YLW=$'\033[33m'
    C_BLU=$'\033[34m'; C_RST=$'\033[0m'; C_BLD=$'\033[1m'
else
    C_RED=""; C_GRN=""; C_YLW=""; C_BLU=""; C_RST=""; C_BLD=""
fi

# ---------- Кириллица в консоли ----------
if command -v setfont >/dev/null 2>&1; then
    setfont cyr-sun16 2>/dev/null || setfont ter-v16n 2>/dev/null || true
fi

info()  { echo "${C_BLU}[INFO]${C_RST} $*"; }
warn()  { echo "${C_YLW}[WARN]${C_RST} $*" >&2; }
die()   { echo "${C_RED}[ERR ]${C_RST} $*" >&2; exit 1; }
step()  { echo; echo "${C_BLD}${C_GRN}==> $*${C_RST}"; }

# ---------- Глобальные переменные ----------
DISK=""
PART_EFI=""
PART_ROOT=""
MAPPER_NAME="aurora_crypt"
LUKS_UUID=""
CRYPT_OPEN=0
SUCCESS=0
ENCRYPT_ROOT=0
TOP_MOUNT="/mnt/aurora-top"
MOUNT_ROOT="/mnt/aurora"

USERNAME=""
USER_PASS=""
ROOT_PASS=""
PROFILE_EXTRAS=0

# Сеть
NET_USE_IPV4_ONLY=0
NET_DNS_FIXED=0
NET_STATE_FILE="/tmp/aurora-net-state"
MIRROR_BENCH_FILE="/tmp/aurora-mirror-bench.txt"
NET_WATCHDOG_PID=""

# ---------- Cleanup ----------
cleanup() {
    local rc=$?
    if [[ -n "$NET_WATCHDOG_PID" ]] && kill -0 "$NET_WATCHDOG_PID" 2>/dev/null; then
        kill "$NET_WATCHDOG_PID" 2>/dev/null || true
    fi
    if (( SUCCESS == 0 )); then
        warn "Установка прервана (rc=$rc). Размонтирую..."
        set +e
        if mountpoint -q "$MOUNT_ROOT"; then
            umount -R "$MOUNT_ROOT" 2>/dev/null
        fi
        if mountpoint -q "$TOP_MOUNT"; then
            umount "$TOP_MOUNT" 2>/dev/null
        fi
        if (( CRYPT_OPEN == 1 )); then
            cryptsetup close "$MAPPER_NAME" 2>/dev/null
        fi
    fi
    exit $rc
}
trap cleanup EXIT

# ---------- Утилиты ----------
ask_yes_no() {
    local prompt="$1" answer
    while true; do
        read -r -p "$prompt [y/N]: " answer
        if [[ "$answer" =~ ^([Yy]|[Yy][Ee][Ss]|[Дд][Аа]?)$ ]]; then
            return 0
        elif [[ -z "$answer" || "$answer" =~ ^([Nn]|[Nn][Oo]|[Нн][Ее][Тт]?)$ ]]; then
            return 1
        fi
        warn "Введите y/yes/да или n/no/нет."
    done
}

# =============================================================================
#  СЕТЬ: диагностика, DNS, IPv6, зеркала, retry
# =============================================================================

# ---------- Проверка DNS ----------
net_dns_ok() {
    # Проверяем, резолвится ли archlinux.org
    if command -v getent >/dev/null 2>&1; then
        getent hosts archlinux.org >/dev/null 2>&1 && return 0
    fi
    if command -v nslookup >/dev/null 2>&1; then
        nslookup archlinux.org >/dev/null 2>&1 && return 0
    fi
    # Fallback: пробуем через curl (он сам резолвит)
    curl -fsSL --max-time 4 --head https://archlinux.org/ >/dev/null 2>&1 && return 0
    return 1
}

# ---------- Проверка IPv4 ----------
net_ipv4_ok() {
    curl -fsSL --max-time 4 -4 --head https://archlinux.org/ >/dev/null 2>&1
}

# ---------- Проверка IPv6 ----------
net_ipv6_ok() {
    curl -fsSL --max-time 4 -6 --head https://archlinux.org/ >/dev/null 2>&1
}

# ---------- Проверка HTTPS ----------
net_https_ok() {
    curl -fsSL --max-time 5 --head https://archlinux.org/ >/dev/null 2>&1
}

# ---------- Проверка «интернет вообще есть» ----------
net_online() {
    # Пробуем 3 разных адреса, чтобы не зависеть от одного
    for host in "https://archlinux.org/" "https://mirror.yandex.ru/" "https://1.1.1.1/"; do
        if curl -fsSL --max-time 4 --head "$host" >/dev/null 2>&1; then
            return 0
        fi
    done
    return 1
}

# ---------- Починка DNS ----------
configure_dns() {
    step "Проверка DNS"

    if net_dns_ok; then
        info "DNS работает."
        return 0
    fi

    warn "DNS не резолвит — пробую починить."

    # Вариант 1: systemd-resolved
    if systemctl list-unit-files 2>/dev/null | grep -q '^systemd-resolved.service'; then
        info "Включаю systemd-resolved с fallback DNS..."
        mkdir -p /etc/systemd/resolved.conf.d
        cat > /etc/systemd/resolved.conf.d/99-aurora-dns.conf <<'DNS'
[Resolve]
DNS=77.88.8.8 77.88.8.1 1.1.1.1 8.8.8.8
FallbackDNS=9.9.9.9 8.8.4.4
DNSOverTLS=opportunistic
DNSSEC=allow-downgrade
DNS
        systemctl restart systemd-resolved 2>/dev/null || true
        if [[ -L /etc/resolv.conf ]] || [[ ! -e /etc/resolv.conf ]]; then
            ln -sf /run/systemd/resolve/stub-resolv.conf /etc/resolv.conf
        fi
        sleep 2
        if net_dns_ok; then
            info "DNS починен через systemd-resolved."
            NET_DNS_FIXED=1
            return 0
        fi
    fi

    # Вариант 2: жёстко прописываем /etc/resolv.conf
    info "Прописываю /etc/resolv.conf напрямую..."
    cp /etc/resolv.conf /etc/resolv.conf.aurora-backup 2>/dev/null || true
    cat > /etc/resolv.conf <<'RESOLV'
# Aurora DNS fallback (RU + international)
nameserver 77.88.8.8
nameserver 77.88.8.1
nameserver 1.1.1.1
nameserver 8.8.8.8
options timeout:2 attempts:2 rotate
RESOLV
    sleep 1
    if net_dns_ok; then
        info "DNS починен через /etc/resolv.conf."
        NET_DNS_FIXED=1
        return 0
    fi

    warn "DNS всё ещё не работает — возможно, сеть не подключена."
    return 1
}

# ---------- Проверка/починка IPv6 ----------
configure_ipv6() {
    step "Проверка IPv6"

    if ! net_ipv4_ok; then
        warn "IPv4 не работает — сеть в целом недоступна."
        return 1
    fi

    if net_ipv6_ok; then
        info "IPv6 работает."
        return 0
    fi

    # IPv6 заявлен (в /proc/net/if_inet6), но не работает — отключаем для pacman/curl
    if [[ -s /proc/net/if_inet6 ]]; then
        warn "IPv6 есть в системе, но не работает — отключаю для pacman/curl."
        NET_USE_IPV4_ONLY=1
        # Для pacman
        mkdir -p /etc/pacman.d
        if ! grep -q '^DisableSandbox' /etc/pacman.conf 2>/dev/null; then
            # pacman не имеет прямой опции IPv4-only, но можно через XferCommand
            if ! grep -q '^XferCommand' /etc/pacman.conf; then
                sed -i '/^\[options\]/a XferCommand = /usr/bin/curl -4 -L -C - -f -o %o %u' /etc/pacman.conf
            fi
        fi
        # Для curl — через переменную окружения (не все версии поддерживают, но попробуем)
        export CURL_HOME="/tmp/aurora-curl-home"
        mkdir -p "$CURL_HOME"
        cat > "$CURL_HOME/.curlrc" <<'CURLRC'
-4
CURLRC
        info "IPv4-only режим включён (XferCommand + ~/.curlrc)."
    else
        info "IPv6 не сконфигурирован — уже IPv4-only."
    fi
    return 0
}

# ---------- Полная диагностика сети ----------
net_health_check() {
    step "Диагностика сети"

    if net_online; then
        info "Интернет доступен."
    else
        warn "Интернет НЕ доступен — проверь кабель/Wi-Fi."
        return 1
    fi

    configure_dns || warn "DNS не починен — продолжаем, но возможны проблемы."
    configure_ipv6 || warn "IPv6 не проверен."

    # Сохраняем состояние
    {
        echo "NET_USE_IPV4_ONLY=$NET_USE_IPV4_ONLY"
        echo "NET_DNS_FIXED=$NET_DNS_FIXED"
    } > "$NET_STATE_FILE"

    return 0
}

# ---------- Замер скорости зеркала ----------
# Возвращает скорость в KB/s (целое число). 0 = зеркало недоступно.
mirror_speed_kbps() {
    local url="$1"
    local probe="${url//\$repo/core}"
    probe="${probe//\$arch/x86_64}"
    # core.db — обычно 2-5 МБ, идеально для замера
    local db_url="${probe%/}/core.db"

    local curl_opts=(-fsSL --max-time 8 --connect-timeout 3 -o /dev/null -w '%{speed_download}')
    if (( NET_USE_IPV4_ONLY == 1 )); then
        curl_opts+=(-4)
    fi

    local speed
    speed="$(curl "${curl_opts[@]}" "$db_url" 2>/dev/null || echo 0)"
    # curl возвращает байты/сек; переводим в KB/s
    speed="${speed%%.*}"
    [[ "$speed" =~ ^[0-9]+$ ]] || speed=0
    echo $(( speed / 1024 ))
}

# ---------- Замер всех зеркал + сортировка ----------
mirror_benchmark() {
    local mirrorlist="${1:-/etc/pacman.d/mirrorlist}"
    local out_file="${2:-$MIRROR_BENCH_FILE}"

    step "Замер скорости зеркал (это займёт ~30-60 секунд)"

    local -a servers=()
    while IFS= read -r line; do
        if [[ "$line" =~ ^Server[[:space:]]*=[[:space:]]*(.+)$ ]]; then
            servers+=("${BASH_REMATCH[1]}")
        fi
    done < "$mirrorlist"

    if (( ${#servers[@]} == 0 )); then
        warn "В mirrorlist нет серверов — пропускаю замер."
        return 1
    fi

    # Ограничиваем до 15 серверов (первый — Яндекс, если есть)
    local -a to_test=("${servers[@]:0:15}")

    : > "$out_file"
    local idx=0
    local total="${#to_test[@]}"
    for url in "${to_test[@]}"; do
        idx=$((idx + 1))
        printf "  [%2d/%2d] %-60s " "$idx" "$total" "${url:0:60}"
        local kbps
        kbps="$(mirror_speed_kbps "$url")"
        if (( kbps > 0 )); then
            printf "%6d KB/s\n" "$kbps"
            echo "$kbps|$url" >> "$out_file"
        else
            printf "  FAIL\n"
        fi
    done

    if [[ ! -s "$out_file" ]]; then
        warn "Ни одно зеркало не ответило — оставляю текущий mirrorlist."
        return 1
    fi

    # Сортируем по убыванию скорости
    sort -t'|' -k1,1nr -o "$out_file" "$out_file"

    info "Топ-5 зеркал по скорости:"
    head -n 5 "$out_file" | while IFS='|' read -r kbps url; do
        echo "    ${kbps} KB/s — $url"
    done

    return 0
}

# ---------- Применить результаты замера к mirrorlist ----------
mirror_apply_benchmark() {
    local mirrorlist="${1:-/etc/pacman.d/mirrorlist}"
    local bench_file="${2:-$MIRROR_BENCH_FILE}"

    [[ -s "$bench_file" ]] || return 1

    local tmp="${mirrorlist}.aurora-tmp"
    {
        echo "## Aurora: зеркала, отсортированные по скорости ($(date '+%F %T'))"
        while IFS='|' read -r kbps url; do
            echo "# ${kbps} KB/s"
            echo "Server = $url"
        done < "$bench_file"
    } > "$tmp"

    mv "$tmp" "$mirrorlist"
    info "mirrorlist обновлён по результатам замера."
    return 0
}

# ---------- Ротация зеркал (сдвиг вниз) ----------
mirror_rotate() {
    local mirrorlist="${1:-/etc/pacman.d/mirrorlist}"
    local tmp="${mirrorlist}.aurora-rot"

    # Берём первый Server, переносим в конец
    local first_url
    first_url="$(grep -m1 '^Server' "$mirrorlist" | sed -E 's/^Server[[:space:]]*=[[:space:]]*//')"
    [[ -n "$first_url" ]] || return 1

    grep -v '^Server' "$mirrorlist" > "$tmp"
    grep '^Server' "$mirrorlist" | tail -n +2 >> "$tmp"
    echo "Server = $first_url" >> "$tmp"
    mv "$tmp" "$mirrorlist"
    return 0
}

# ---------- pacman с retry и ротацией зеркал ----------
pacman_retry() {
    local max_attempts="${PACMAN_RETRY_MAX:-4}"
    local attempt=1
    local rc=0

    while (( attempt <= max_attempts )); do
        if pacman "$@"; then
            return 0
        fi
        rc=$?
        warn "pacman завершился с кодом $rc (попытка $attempt/$max_attempts)."

        if (( attempt < max_attempts )); then
            # Проверяем связь
            if ! net_online; then
                warn "Интернет пропал — жду 5 секунд и пробую снова..."
                sleep 5
                configure_dns >/dev/null 2>&1 || true
            fi
            # Ротация зеркал
            info "Ротация зеркал (первое → в конец)..."
            mirror_rotate /etc/pacman.d/mirrorlist || true
            sleep 2
        fi
        attempt=$((attempt + 1))
    done

    warn "pacman не удался после $max_attempts попыток."
    return $rc
}

# ---------- pacstrap с retry ----------
pacstrap_retry() {
    local max_attempts="${PACSTRAP_RETRY_MAX:-3}"
    local attempt=1
    local rc=0

    while (( attempt <= max_attempts )); do
        if pacstrap "$@"; then
            return 0
        fi
        rc=$?
        warn "pacstrap завершился с кодом $rc (попытка $attempt/$max_attempts)."

        if (( attempt < max_attempts )); then
            if ! net_online; then
                warn "Интернет пропал — жду и чиню DNS..."
                sleep 5
                configure_dns >/dev/null 2>&1 || true
            fi
            info "Ротация зеркал перед повтором pacstrap..."
            mirror_rotate /etc/pacman.d/mirrorlist || true
            sleep 3
        fi
        attempt=$((attempt + 1))
    done

    warn "pacstrap не удался после $max_attempts попыток."
    return $rc
}

# ---------- Фоновый watchdog ----------
net_watchdog_start() {
    (
        while true; do
            sleep 30
            if ! net_online; then
                echo "[watchdog] $(date '+%T') — интернет пропал, чиню DNS..." >&2
                configure_dns >/dev/null 2>&1 || true
            fi
        done
    ) &
    NET_WATCHDOG_PID=$!
    info "Фоновый watchdog сети запущен (PID $NET_WATCHDOG_PID)."
}

net_watchdog_stop() {
    if [[ -n "$NET_WATCHDOG_PID" ]] && kill -0 "$NET_WATCHDOG_PID" 2>/dev/null; then
        kill "$NET_WATCHDOG_PID" 2>/dev/null || true
        wait "$NET_WATCHDOG_PID" 2>/dev/null || true
    fi
    NET_WATCHDOG_PID=""
}

# =============================================================================
#  Настройка зеркал Arch (Россия + ближние страны + Яндекс)
# =============================================================================
YANDEX_MIRROR="https://mirror.yandex.ru/archlinux/\$repo/os/\$arch"

mirror_alive() {
    local url="$1"
    local probe="${url//\$repo/core}"
    probe="${probe//\$arch/x86_64}"
    local curl_opts=(-fsSL --max-time 5 --head)
    (( NET_USE_IPV4_ONLY == 1 )) && curl_opts+=(-4)
    curl "${curl_opts[@]}" "$probe" >/dev/null 2>&1
}

configure_arch_mirrors() {
    local mirrorlist="/etc/pacman.d/mirrorlist"
    local tmp_list="/tmp/aurora-mirrorlist.$$"
    : > "$tmp_list"

    # ---------- 1. Яндекс (приоритет) ----------
    if mirror_alive "$YANDEX_MIRROR"; then
        info "Яндекс-зеркало доступно — ставим первым."
        {
            echo "## Russia — Yandex (priority)"
            echo "Server = $YANDEX_MIRROR"
            echo
        } >> "$tmp_list"
    else
        warn "Яндекс-зеркало недоступно — пропускаем."
    fi

    # ---------- 2. reflector: РФ + ближние страны ----------
    if command -v reflector >/dev/null 2>&1; then
        info "Автоподбор зеркал через reflector (RU/BY/KZ, HTTPS, sort rate)..."
        local refl_out="/tmp/aurora-reflector.$$"
        if reflector \
            --country Russia \
            --country Belarus \
            --country Kazakhstan \
            --protocol https \
            --latest 30 \
            --sort rate \
            --fastest 10 \
            --age 12 \
            --save "$refl_out" 2>/dev/null && [[ -s "$refl_out" ]]; then
            {
                echo "## Russia + neighbors — reflector (auto, sorted by rate)"
                grep -E '^Server\s*=' "$refl_out" || true
                echo
            } >> "$tmp_list"
            rm -f "$refl_out"
        else
            warn "reflector не дал результата — используем статический список."
            rm -f "$refl_out"
        fi
    else
        warn "reflector не установлен — используем статический список."
    fi

    # ---------- 3. Статический fallback ----------
    if ! grep -q '^Server' "$tmp_list"; then
        info "Статический fallback-список зеркал (RU + международные)."
        cat >> "$tmp_list" <<'STATIC_MIRRORS'
## Russia — static fallback
Server = https://mirror.yandex.ru/archlinux/$repo/os/$arch
Server = https://mirror.kpfu.ru/archlinux/$repo/os/$arch
Server = https://mirror.sitiriti.name/archlinux/$repo/os/$arch
Server = https://mirror.truenetwork.ru/archlinux/$repo/os/$arch

## International fallback
Server = https://geo.mirror.pkgbuild.com/$repo/os/$arch
Server = https://mirror.rackspace.com/archlinux/$repo/os/$arch
Server = https://mirrors.kernel.org/archlinux/$repo/os/$arch
STATIC_MIRRORS
    fi

    # ---------- 4. Установка ----------
    if [[ -s "$tmp_list" ]]; then
        cp "$tmp_list" "$mirrorlist"
        info "mirrorlist обновлён ($(grep -c '^Server' "$mirrorlist") серверов)."
    else
        warn "Пустой mirrorlist — оставляем оригинал."
    fi
    rm -f "$tmp_list"
}

# =============================================================================
#  ЭТАП 1: Проверки окружения
# =============================================================================
step "Проверка окружения (Aurora v$VERSION)"

[[ $EUID -eq 0 ]] || die "Запусти скрипт от root: sudo bash $0"
[[ -d /sys/firmware/efi ]] || die "Система загружена не в UEFI-режиме."
command -v pacstrap >/dev/null || die "Нет pacstrap — запусти из Arch ISO."
command -v parted >/dev/null || die "Нет parted."
command -v mkfs.btrfs >/dev/null || die "Нет mkfs.btrfs."
command -v cryptsetup >/dev/null || die "Нет cryptsetup."

# ---------- Сеть: диагностика ----------
if ! net_health_check; then
    die "Нет интернета. Подключи сеть (Wi-Fi через iwctl / кабель) и перезапусти."
fi

# ---------- Фоновый watchdog ----------
net_watchdog_start

# ---------- Выбор диска ----------
step "Выбор целевого диска"
lsblk -d -o NAME,SIZE,TYPE,MODEL,TRAN | grep -E 'disk' || true
echo
read -r -p "Целевой диск (например /dev/sda или /dev/nvme0n1): " DISK_INPUT
[[ -n "$DISK_INPUT" ]] || die "Диск не указан."
DISK="$(readlink -f -- "$DISK_INPUT")"
[[ -b "$DISK" ]] || die "Устройство $DISK не найдено."
[[ "$(lsblk -dnro TYPE "$DISK")" == "disk" ]] || die "$DISK — не целый диск."
[[ "$(blockdev --getro "$DISK")" == "0" ]] || die "$DISK только для чтения."
if lsblk -nrpo MOUNTPOINT "$DISK" | grep -q '[^[:space:]]'; then
    die "На $DISK есть смонтированные разделы — размонтируй их."
fi
DISK_TRAN="$(lsblk -dnro TRAN "$DISK" | xargs || true)"
info "Диск: $DISK (транспорт: ${DISK_TRAN:-unknown})"

# ---------- Подтверждение ----------
echo
warn "ВСЕ ДАННЫЕ НА $DISK БУДУТ УНИЧТОЖЕНЫ!"
read -r -p "Для подтверждения введи точно: ERASE $DISK : " ERASE_CONFIRM
[[ "$ERASE_CONFIRM" == "ERASE $DISK" ]] || die "Подтверждение не совпало."

# ---------- Пользователь и пароли ----------
step "Пользователь и пароли"
while true; do
    read -r -p "Имя пользователя (латиница, не root): " USERNAME
    [[ "$USERNAME" =~ ^[a-z_][a-z0-9_-]*$ ]] || { warn "Некорректное имя."; continue; }
    [[ "$USERNAME" != "root" ]] || { warn "Нельзя root."; continue; }
    (( ${#USERNAME} <= 32 )) || { warn "Слишком длинное имя."; continue; }
    break
done

while true; do
    read -r -s -p "Пароль пользователя $USERNAME: " USER_PASS; echo
    read -r -s -p "Повтори пароль: " USER_PASS2; echo
    [[ "$USER_PASS" == "$USER_PASS2" ]] || { warn "Пароли не совпадают."; continue; }
    [[ -n "$USER_PASS" ]] || { warn "Пароль не может быть пустым."; continue; }
    break
done
unset USER_PASS2

while true; do
    read -r -s -p "Пароль root: " ROOT_PASS; echo
    read -r -s -p "Повтори пароль root: " ROOT_PASS2; echo
    [[ "$ROOT_PASS" == "$ROOT_PASS2" ]] || { warn "Пароли не совпадают."; continue; }
    [[ -n "$ROOT_PASS" ]] || { warn "Пароль не может быть пустым."; continue; }
    break
done
unset ROOT_PASS2

# ---------- Шифрование ----------
if ask_yes_no "Шифровать корневой раздел LUKS2?"; then
    ENCRYPT_ROOT=1
fi

# ---------- Профиль Extras ----------
if ask_yes_no "Установить дополнительные приложения (discord, telegram, firefox, flatpak)?"; then
    PROFILE_EXTRAS=1
fi

# =============================================================================
#  ЭТАП 2: Разметка диска
# =============================================================================
step "Разметка $DISK"
wipefs -a "$DISK"
parted --script "$DISK" \
    mklabel gpt \
    mkpart AURORA_EFI fat32 1MiB 2049MiB \
    set 1 esp on \
    mkpart AURORA_ROOT btrfs 2049MiB 100%

udevadm settle
sleep 2

if [[ "$DISK" =~ nvme|mmcblk ]]; then
    PART_EFI="${DISK}p1"
    PART_ROOT="${DISK}p2"
else
    PART_EFI="${DISK}1"
    PART_ROOT="${DISK}2"
fi
[[ -b "$PART_EFI"  ]] || die "Нет $PART_EFI"
[[ -b "$PART_ROOT" ]] || die "Нет $PART_ROOT"

mkfs.fat -F 32 -n AURORA_EFI "$PART_EFI"

# ---------- LUKS2 ----------
if (( ENCRYPT_ROOT == 1 )); then
    step "LUKS2 шифрование"
    cryptsetup luksFormat --type luks2 --cipher aes-xts-plain64 \
        --key-size 512 --hash sha512 --pbkdf argon2id "$PART_ROOT"
    cryptsetup open "$PART_ROOT" "$MAPPER_NAME"
    CRYPT_OPEN=1
    LUKS_UUID="$(cryptsetup luksUUID "$PART_ROOT")"
    ROOT_DEV="/dev/mapper/$MAPPER_NAME"
else
    ROOT_DEV="$PART_ROOT"
fi

# ---------- Btrfs ----------
step "Создание Btrfs и subvolumes"
mkfs.btrfs -f -L AURORA_ROOT "$ROOT_DEV"

mkdir -p "$TOP_MOUNT"
mount "$ROOT_DEV" "$TOP_MOUNT"

for subvol in @ @home @snapshots @var_log @var_cache; do
    btrfs subvolume create "$TOP_MOUNT/$subvol"
done

umount "$TOP_MOUNT"

mkdir -p "$MOUNT_ROOT"
mount -o noatime,compress=zstd:3,subvol=@ "$ROOT_DEV" "$MOUNT_ROOT"
mkdir -p "$MOUNT_ROOT"/{home,var/log,var/cache,boot,.snapshots}
mount -o noatime,compress=zstd:3,subvol=@home       "$ROOT_DEV" "$MOUNT_ROOT/home"
mount -o noatime,compress=zstd:3,subvol=@snapshots  "$ROOT_DEV" "$MOUNT_ROOT/.snapshots"
mount -o noatime,compress=zstd:3,subvol=@var_log    "$ROOT_DEV" "$MOUNT_ROOT/var/log"
mount -o noatime,compress=zstd:3,subvol=@var_cache  "$ROOT_DEV" "$MOUNT_ROOT/var/cache"
mount "$PART_EFI" "$MOUNT_ROOT/boot"

# =============================================================================
#  ЭТАП 3: pacstrap (с автопочинкой сети)
# =============================================================================
step "Базовые пакеты (pacstrap)"
configure_arch_mirrors

# Замер скорости зеркал (только если их > 1)
if (( $(grep -c '^Server' /etc/pacman.d/mirrorlist) > 1 )); then
    if mirror_benchmark /etc/pacman.d/mirrorlist "$MIRROR_BENCH_FILE"; then
        mirror_apply_benchmark /etc/pacman.d/mirrorlist "$MIRROR_BENCH_FILE"
    fi
fi

pacman_retry -Syy --noconfirm

pacstrap_retry -K "$MOUNT_ROOT" \
    base base-devel linux linux-firmware linux-headers \
    btrfs-progs grub efibootmgr os-prober \
    networkmanager sudo vim nano zsh git curl wget \
    terminus-font amd-ucode intel-ucode \
    cryptsetup dkms mkinitcpio reflector

# =============================================================================
#  ЭТАП 4: Настройка target
# =============================================================================
step "Генерация fstab"
genfstab -U "$MOUNT_ROOT" > "$MOUNT_ROOT/etc/fstab"

# ---------- Подготовка переменных для chroot ----------
if (( ENCRYPT_ROOT == 1 )); then
    AURORA_LUKS_UUID="$LUKS_UUID"
else
    AURORA_LUKS_UUID=""
fi

AURORA_ROOT_UUID="$(blkid -s UUID -o value "$PART_ROOT")"

# ---------- Копируем chroot-скрипт ----------
cat > "$MOUNT_ROOT/root/aurora-chroot.sh" <<'CHROOT_SCRIPT'
#!/usr/bin/env bash
set -Eeuo pipefail

# [FIX 3] MAKEFLAGS и параллелизм — до установки NVIDIA/DKMS
export MAKEFLAGS="-j10"
export CMAKE_BUILD_PARALLEL_LEVEL=10
export CARGO_BUILD_JOBS=10

mkdir -p /var/log/aurora
PACMAN_FAILED_FILE="/var/log/aurora/pacman-failed.txt"
AUR_FAILED_FILE="/var/log/aurora/aur-failed.txt"
: > "$PACMAN_FAILED_FILE"
: > "$AUR_FAILED_FILE"

info()  { echo "[INFO] $*"; }
warn()  { echo "[WARN] $*" >&2; }
die()   { echo "[ERR ] $*" >&2; exit 1; }
step()  { echo; echo "==> $*"; }

# ---------- Сеть внутри chroot ----------
net_online_chroot() {
    for host in "https://archlinux.org/" "https://mirror.yandex.ru/" "https://1.1.1.1/"; do
        curl -fsSL --max-time 4 --head "$host" >/dev/null 2>&1 && return 0
    done
    return 1
}

configure_dns_chroot() {
    if curl -fsSL --max-time 4 --head https://archlinux.org/ >/dev/null 2>&1; then
        return 0
    fi
    warn "DNS в chroot не резолвит — прописываю /etc/resolv.conf."
    cat > /etc/resolv.conf <<'RESOLV'
nameserver 77.88.8.8
nameserver 77.88.8.1
nameserver 1.1.1.1
nameserver 8.8.8.8
options timeout:2 attempts:2 rotate
RESOLV
    sleep 1
    curl -fsSL --max-time 4 --head https://archlinux.org/ >/dev/null 2>&1
}

mirror_rotate_chroot() {
    local mirrorlist="${1:-/etc/pacman.d/mirrorlist}"
    local tmp="${mirrorlist}.aurora-rot"
    local first_url
    first_url="$(grep -m1 '^Server' "$mirrorlist" | sed -E 's/^Server[[:space:]]*=[[:space:]]*//')"
    [[ -n "$first_url" ]] || return 1
    grep -v '^Server' "$mirrorlist" > "$tmp"
    grep '^Server' "$mirrorlist" | tail -n +2 >> "$tmp"
    echo "Server = $first_url" >> "$tmp"
    mv "$tmp" "$mirrorlist"
    return 0
}

pacman_retry_chroot() {
    local max_attempts="${PACMAN_RETRY_MAX:-4}"
    local attempt=1
    local rc=0
    while (( attempt <= max_attempts )); do
        if pacman "$@"; then
            return 0
        fi
        rc=$?
        warn "pacman в chroot: код $rc (попытка $attempt/$max_attempts)."
        if (( attempt < max_attempts )); then
            if ! net_online_chroot; then
                warn "Интернет в chroot пропал — чиню DNS, жду..."
                sleep 5
                configure_dns_chroot || true
            fi
            mirror_rotate_chroot /etc/pacman.d/mirrorlist || true
            sleep 2
        fi
        attempt=$((attempt + 1))
    done
    warn "pacman в chroot не удался после $max_attempts попыток."
    return $rc
}

configure_dns_chroot || warn "DNS в chroot не починен."

# ---------- Пользователь ----------
: "${AURORA_USER:?AURORA_USER не задан}"
USER_HOME="/home/$AURORA_USER"

if ! id "$AURORA_USER" >/dev/null 2>&1; then
    useradd --create-home --groups wheel --shell /usr/bin/zsh "$AURORA_USER"
fi

groupadd --force input
usermod -aG input "$AURORA_USER"

# ---------- sudo ----------
cat > /etc/sudoers.d/99-aurora-install <<EOF
$AURORA_USER ALL=(ALL) NOPASSWD: ALL
EOF
chmod 440 /etc/sudoers.d/99-aurora-install
visudo -c >/dev/null

# ---------- hostname ----------
echo 'aurora-portable' > /etc/hostname
cat > /etc/hosts <<'HOSTS'
127.0.0.1   localhost
::1         localhost
127.0.1.1   aurora-portable.localdomain aurora-portable
HOSTS

# ---------- locale / time ----------
sed -i -E 's/^#?en_US.UTF-8/en_US.UTF-8/' /etc/locale.gen
sed -i -E 's/^#?ru_RU.UTF-8/ru_RU.UTF-8/' /etc/locale.gen
locale-gen
echo 'LANG=en_US.UTF-8' > /etc/locale.conf
ln -sf /usr/share/zoneinfo/Europe/Moscow /etc/localtime
hwclock --systohc

# ---------- vconsole (кириллица на tty) ----------
cat > /etc/vconsole.conf <<'VCON'
KEYMAP=us
FONT=cyr-sun16
VCON

# ---------- pacman ----------
sed -i -E 's/^#?Color/Color/' /etc/pacman.conf
sed -i -E 's/^#?ParallelDownloads.*/ParallelDownloads = 10/' /etc/pacman.conf
sed -i -E 's/^#?VerbosePkgLists/VerbosePkgLists/' /etc/pacman.conf
sed -i -E 's/^#?CheckSpace/CheckSpace/' /etc/pacman.conf

# ---------- Зеркала Arch внутри target ----------
configure_target_mirrors() {
    local mirrorlist="/etc/pacman.d/mirrorlist"
    local tmp_list="/tmp/aurora-target-mirrorlist.$$"
    local yandex='https://mirror.yandex.ru/archlinux/$repo/os/$arch'
    local probe_url="https://mirror.yandex.ru/archlinux/core/os/x86_64/"
    : > "$tmp_list"

    if curl -fsSL --max-time 5 --head "$probe_url" >/dev/null 2>&1; then
        {
            echo "## Russia — Yandex (priority)"
            echo "Server = $yandex"
            echo
        } >> "$tmp_list"
        info "Яндекс-зеркало добавлено первым."
    else
        warn "Яндекс-зеркало недоступно внутри target — пропускаем."
    fi

    if command -v reflector >/dev/null 2>&1; then
        local refl_out="/tmp/aurora-target-reflector.$$"
        if reflector \
            --country Russia \
            --country Belarus \
            --country Kazakhstan \
            --protocol https \
            --latest 30 \
            --sort rate \
            --fastest 10 \
            --age 12 \
            --save "$refl_out" 2>/dev/null && [[ -s "$refl_out" ]]; then
            {
                echo "## Russia + neighbors — reflector (auto, sorted by rate)"
                grep -E '^Server\s*=' "$refl_out" || true
                echo
            } >> "$tmp_list"
            rm -f "$refl_out"
        else
            rm -f "$refl_out"
        fi
    fi

    if ! grep -q '^Server' "$tmp_list"; then
        cat >> "$tmp_list" <<'STATIC_MIRRORS'
## Russia — static fallback
Server = https://mirror.yandex.ru/archlinux/$repo/os/$arch
Server = https://mirror.kpfu.ru/archlinux/$repo/os/$arch
Server = https://mirror.sitiriti.name/archlinux/$repo/os/$arch
Server = https://mirror.truenetwork.ru/archlinux/$repo/os/$arch

## International fallback
Server = https://geo.mirror.pkgbuild.com/$repo/os/$arch
Server = https://mirror.rackspace.com/archlinux/$repo/os/$arch
Server = https://mirrors.kernel.org/archlinux/$repo/os/$arch
STATIC_MIRRORS
    fi

    if [[ -s "$tmp_list" ]]; then
        cp "$tmp_list" "$mirrorlist"
        info "Target mirrorlist обновлён ($(grep -c '^Server' "$mirrorlist") серверов)."
    fi
    rm -f "$tmp_list"
}
configure_target_mirrors

# ---------- CachyOS bootstrap ----------
CACHY_BOOTSTRAP_OK=0
CACHY_BOOTSTRAP_DIR="/tmp/cachy-bootstrap"
mkdir -p "$CACHY_BOOTSTRAP_DIR"

CACHY_BOOTSTRAP_MIRRORS=(
    "https://mirror.cachyos.org/repo/x86_64/cachyos"
    "https://cdn-1.cachyos.org/repo/x86_64/cachyos"
)

download_cachy_bootstrap() {
    local file="$1" url
    for base in "${CACHY_BOOTSTRAP_MIRRORS[@]}"; do
        url="${base}/${file}"
        if curl -fsSL --retry 3 --retry-delay 2 -o "$CACHY_BOOTSTRAP_DIR/$file" "$url"; then
            return 0
        fi
    done
    return 1
}

if pacman-key --recv-keys F3B607488DB35A47 --keyserver hkps://keyserver.ubuntu.com 2>/dev/null \
   && pacman-key --lsign-key F3B607488DB35A47 2>/dev/null; then
    if download_cachy_bootstrap "cachyos-keyring-20240331-1-any.pkg.tar.zst" \
       && download_cachy_bootstrap "cachyos-mirrorlist-27-1-any.pkg.tar.zst"; then
        pacman -U --noconfirm \
            "$CACHY_BOOTSTRAP_DIR/cachyos-keyring-20240331-1-any.pkg.tar.zst" \
            "$CACHY_BOOTSTRAP_DIR/cachyos-mirrorlist-27-1-any.pkg.tar.zst" \
            && CACHY_BOOTSTRAP_OK=1
    fi
fi

if (( CACHY_BOOTSTRAP_OK == 1 )); then
    sed -i -E 's/^[[:space:]]*#?[[:space:]]*Architecture[[:space:]]*=.*/Architecture = x86_64/' /etc/pacman.conf
    if ! grep -q '^\[cachyos\]' /etc/pacman.conf; then
        cat >> /etc/pacman.conf <<'CACHY_REPO'

[cachyos]
Include = /etc/pacman.d/cachyos-mirrorlist
CACHY_REPO
    fi
    cat > /etc/pacman.d/cachyos-mirrorlist <<'CACHY_MIRRORS'
Server = https://mirror.cachyos.org/repo/$arch/$repo
Server = https://cdn-1.cachyos.org/repo/$arch/$repo
CACHY_MIRRORS
    pacman_retry_chroot -Syy --noconfirm || true
fi

pacman_retry_chroot -Syu --noconfirm || warn "Syu завершился с предупреждениями (продолжаем)."

# ---------- install_group ----------
record_failure() {
    local list="$1" pkg="$2"
    echo "$pkg" >> "$list"
}

install_group() {
    local label="$1"; shift
    local -a pkgs=("$@")
    local -a available=()
    local pkg

    step "$label"
    for pkg in "${pkgs[@]}"; do
        if pacman -Si "$pkg" >/dev/null 2>&1; then
            available+=("$pkg")
        else
            warn "  Пакет не найден в репозиториях: $pkg"
            record_failure "$PACMAN_FAILED_FILE" "$pkg"
        fi
    done
    ((${#available[@]})) || return 0

    if pacman_retry_chroot -S --needed --noconfirm "${available[@]}"; then
        return 0
    fi

    warn "  Групповая установка не удалась — пробую по одному..."
    for pkg in "${available[@]}"; do
        if ! pacman_retry_chroot -S --needed --noconfirm "$pkg"; then
            warn "  Не удалось установить: $pkg"
            record_failure "$PACMAN_FAILED_FILE" "$pkg"
        fi
    done
}

# ---------- Ядро CachyOS ----------
if (( CACHY_BOOTSTRAP_OK == 1 )) && pacman -Si cachyos/linux-cachyos >/dev/null 2>&1; then
    install_group "CachyOS generic kernel" \
        cachyos/linux-cachyos cachyos/linux-cachyos-headers
else
    warn "CachyOS репозиторий недоступен — остаёмся на linux."
fi

# ---------- GPU ----------
install_group "GPU — NVIDIA + AMD + Intel" \
    nvidia-open-dkms nvidia-utils nvidia-settings lib32-nvidia-utils \
    vulkan-intel vulkan-radeon lib32-vulkan-intel lib32-vulkan-radeon \
    mesa lib32-mesa xf86-video-amdgpu xf86-video-intel

# ---------- KDE ----------
install_group "KDE Plasma + system" \
    plasma-meta kde-applications-meta sddm sddm-kcm \
    pipewire pipewire-pulse pipewire-alsa wireplumber \
    networkmanager bluez bluez-utils avahi \
    snapper grub-btrfs btrfs-assistant \
    firewalld ufw \
    zram-generator

install_group "Базовые утилиты" wireguard-tools

# ---------- zram ----------
mkdir -p /etc/systemd
cat > /etc/systemd/zram-generator.conf <<'ZRAM'
[zram0]
zram-size = min(ram / 2, 8192)
compression-algorithm = zstd
ZRAM

# ---------- uinput для VR ----------
printf 'uinput\n' > /etc/modules-load.d/aurora-uinput.conf

# ---------- mkinitcpio ----------
AURORA_ENCRYPTED="${AURORA_ENCRYPTED:-0}"
if [[ "$AURORA_ENCRYPTED" == "1" ]]; then
    : "${AURORA_LUKS_UUID:?AURORA_LUKS_UUID не задан при шифровании}"
    sed -i -E 's/^HOOKS=.*/HOOKS=(base systemd microcode modconf kms sd-vconsole block sd-encrypt filesystems fsck)/' /etc/mkinitcpio.conf
else
    sed -i -E 's/^HOOKS=.*/HOOKS=(base systemd microcode modconf kms sd-vconsole block filesystems fsck)/' /etc/mkinitcpio.conf
fi

sed -i -E 's/^MODULES=.*/MODULES=(xhci_pci nvme nvme_core)/' /etc/mkinitcpio.conf
sed -i -E 's/^COMPRESSION=.*/COMPRESSION="zstd"/' /etc/mkinitcpio.conf

# ---------- GRUB ----------
set_grub_var() {
    local key="$1" value="$2"
    if grep -qE "^#?${key}=" /etc/default/grub; then
        sed -i -E "s|^#?${key}=.*|${key}=${value}|" /etc/default/grub
    else
        echo "${key}=${value}" >> /etc/default/grub
    fi
}

if [[ "$AURORA_ENCRYPTED" == "1" ]]; then
    KERNEL_CMDLINE="rd.luks.name=${AURORA_LUKS_UUID}=${AURORA_MAPPER_NAME:-aurora_crypt} root=/dev/mapper/${AURORA_MAPPER_NAME:-aurora_crypt} rootfstype=btrfs rootflags=subvol=@"
else
    KERNEL_CMDLINE="root=UUID=${AURORA_ROOT_UUID} rootfstype=btrfs rootflags=subvol=@"
fi

set_grub_var GRUB_CMDLINE_LINUX "\"$KERNEL_CMDLINE\""
set_grub_var GRUB_CMDLINE_LINUX_DEFAULT '"quiet loglevel=3 nvidia_drm.modeset=1"'
set_grub_var GRUB_DISABLE_OS_PROBER true
set_grub_var GRUB_DEFAULT 0
set_grub_var GRUB_TIMEOUT 3

# ---------- AUR: yay ----------
AURORA_AUR_NEEDED=0
if [[ "${AURORA_NEEDS_AUR:-0}" == "1" ]]; then
    AURORA_AUR_NEEDED=1
fi

if (( AURORA_AUR_NEEDED == 1 )); then
    step "Установка yay-bin"
    tmp_yay="/tmp/aurora-yay-bin"
    rm -rf "$tmp_yay"
    if git clone https://aur.archlinux.org/yay-bin.git "$tmp_yay"; then
        chown -R "$AURORA_USER:$AURORA_USER" "$tmp_yay"
        if runuser -u "$AURORA_USER" -- env HOME="$USER_HOME" MAKEFLAGS="-j10" \
             bash -c "cd '$tmp_yay' && makepkg -si --noconfirm"; then
            info "yay установлен."
        else
            warn "yay не установлен."
        fi
    else
        warn "Не удалось клонировать yay-bin."
    fi
fi

aur_install_group() {
    local label="$1"; shift
    local -a pkgs=("$@")
    local -a available=()
    local pkg

    step "$label"
    command -v yay >/dev/null 2>&1 || { warn "yay недоступен — пропускаю $label"; return 0; }

    for pkg in "${pkgs[@]}"; do
        if runuser -u "$AURORA_USER" -- env HOME="$USER_HOME" yay -Si "$pkg" >/dev/null 2>&1; then
            available+=("$pkg")
        else
            warn "  Пакет не найден в AUR: $pkg"
            record_failure "$AUR_FAILED_FILE" "$pkg"
        fi
    done
    ((${#available[@]})) || return 0

    if runuser -u "$AURORA_USER" -- env HOME="$USER_HOME" MAKEFLAGS="-j10" \
         yay -S --needed --noconfirm "${available[@]}"; then
        return 0
    fi

    warn "  Групповая AUR-установка не удалась — пробую по одному..."
    for pkg in "${available[@]}"; do
        if ! runuser -u "$AURORA_USER" -- env HOME="$USER_HOME" MAKEFLAGS="-j10" \
             yay -S --needed --noconfirm "$pkg"; then
            warn "  Не удалось установить: $pkg"
            record_failure "$AUR_FAILED_FILE" "$pkg"
        fi
    done
}

# ---------- Gaming / VR / Creator ----------
install_group "Gaming" \
    steam gamemode mangohud lib32-mangohud wine wine-mono wine-gecko \
    lutris heroic-games-launcher-bin

install_group "VR base dependencies" \
    monado-git openxr-loader xr-hardware

install_group "Creator" \
    obs-studio blender kdenlive gimp krita inkscape

# ---------- Extras ----------
if [[ "${AURORA_EXTRAS:-0}" == "1" ]]; then
    install_group "Дополнительные приложения" \
        discord telegram-desktop firefox flatpak
fi

# ---------- DaVinci Resolve ----------
if (( AURORA_AUR_NEEDED == 1 )); then
    DAVINCI_BUILD_DIR="$USER_HOME/.cache/yay/davinci-resolve"
    if runuser -u "$AURORA_USER" -- env HOME="$USER_HOME" yay -G davinci-resolve >/dev/null 2>&1; then
        if [[ -d "$DAVINCI_BUILD_DIR" ]]; then
            DAVINCI_PKGVER="$(sed -n -E 's/^pkgver=([^#]+)$/\1/p' "$DAVINCI_BUILD_DIR/PKGBUILD" | head -n1 | tr -d '"' | xargs)"
            info "DaVinci Resolve версия: ${DAVINCI_PKGVER:-unknown}"
        fi
    fi
fi

# ---------- Snapper ----------
step "Настройка snapper"
snapper -c root create-config / || die "snapper create-config failed"

if btrfs subvolume show /.snapshots >/dev/null 2>&1; then
    btrfs subvolume delete /.snapshots
fi
mkdir -p /.snapshots
mount -o noatime,compress=zstd:3,subvol=@snapshots "$AURORA_ROOT_DEVICE" /.snapshots

snapper -c root set-config \
    "ALLOW_USERS=$AURORA_USER" \
    "TIMELINE_CREATE=yes" \
    "TIMELINE_CLEANUP=yes" \
    "TIMELINE_LIMIT_HOURLY=5" \
    "TIMELINE_LIMIT_DAILY=7" \
    "TIMELINE_LIMIT_WEEKLY=4" \
    "TIMELINE_LIMIT_MONTHLY=2" \
    "TIMELINE_LIMIT_YEARLY=0"
chmod 750 /.snapshots

# ---------- OpenXR env ----------
mkdir -p /etc/environment.d
cat > /etc/environment.d/90-aurora-openxr.conf <<'OPENXR'
PRESSURE_VESSEL_IMPORT_OPENXR_1_RUNTIMES=1
OPENXR_RUNTIME=1
OPENXR

# ---------- zsh / oh-my-zsh ----------
if [[ ! -d "$USER_HOME/.oh-my-zsh" ]]; then
    runuser -u "$AURORA_USER" -- env HOME="$USER_HOME" \
        git clone --depth=1 https://github.com/ohmyzsh/ohmyzsh.git "$USER_HOME/.oh-my-zsh" \
        || warn "Не удалось скачать oh-my-zsh"
fi
cat > "$USER_HOME/.zshrc" <<'ZSHRC'
export ZSH="$HOME/.oh-my-zsh"
ZSH_THEME="robbyrussell"
plugins=(git sudo)
source "$ZSH/oh-my-zsh.sh"
ZSHRC
chown "$AURORA_USER:$AURORA_USER" "$USER_HOME/.zshrc"

# ---------- KDE конфиг ----------
if command -v kwriteconfig6 >/dev/null 2>&1; then
    runuser -u "$AURORA_USER" -- env HOME="$USER_HOME" PATH="/usr/bin:/bin" \
        kwriteconfig6 --file kdeglobals --group KDE --key SingleClick false || true
fi

# ---------- reinstall.sh ----------
cat > "$USER_HOME/reinstall.sh" <<'RETRY_SCRIPT'
#!/usr/bin/env bash
set -Eeuo pipefail
PACMAN_FILE="/var/log/aurora/pacman-failed.txt"
AUR_FILE="/var/log/aurora/aur-failed.txt"

echo "Повторная установка неустановленных пакетов..."
if [[ -s "$PACMAN_FILE" ]]; then
    while IFS= read -r pkg; do
        [[ -n "$pkg" ]] || continue
        echo "pacman: $pkg"
        pacman -S --needed --noconfirm "$pkg" || echo "  всё ещё не удалось: $pkg"
    done < "$PACMAN_FILE"
fi
if [[ -s "$AUR_FILE" ]] && command -v yay >/dev/null 2>&1; then
    while IFS= read -r pkg; do
        [[ -n "$pkg" ]] || continue
        echo "yay: $pkg"
        yay -S --needed --noconfirm "$pkg" || echo "  всё ещё не удалось: $pkg"
    done < "$AUR_FILE"
fi
echo "Готово."
RETRY_SCRIPT
sed -i "s/__AURORA_USER__/$AURORA_USER/g" "$USER_HOME/reinstall.sh"
chmod +x "$USER_HOME/reinstall.sh"
chown "$AURORA_USER:$AURORA_USER" "$USER_HOME/reinstall.sh"

# ---------- mkinitcpio ----------
step "Сборка initramfs"
mkinitcpio -P

# ---------- Сервисы ----------
step "Включение сервисов"
for svc in NetworkManager bluetooth avahi-daemon sddm fstrim.timer \
           snapper-timeline.timer snapper-cleanup.timer grub-btrfsd.service; do
    systemctl enable "$svc" 2>/dev/null || warn "Не удалось включить $svc"
done

# ---------- Чистка ----------
rm -f /etc/sudoers.d/99-aurora-install
rm -f /root/aurora-chroot.sh

echo
echo "=== chroot-этап завершён ==="
CHROOT_SCRIPT

chmod +x "$MOUNT_ROOT/root/aurora-chroot.sh"

# ---------- Пользователь (FIX 1: защищённый useradd) ----------
step "Создание пользователя $USERNAME"
arch-chroot "$MOUNT_ROOT" bash -c \
    "id '$USERNAME' >/dev/null 2>&1 || useradd --create-home --groups wheel --shell /usr/bin/zsh '$USERNAME'"

# ---------- Пароли ----------
step "Установка паролей"
printf 'root:%s\n' "$ROOT_PASS" | arch-chroot "$MOUNT_ROOT" chpasswd
printf '%s:%s\n' "$USERNAME" "$USER_PASS" | arch-chroot "$MOUNT_ROOT" chpasswd

# ---------- Запуск chroot-скрипта ----------
step "Выполнение chroot-этапа"
arch-chroot "$MOUNT_ROOT" /usr/bin/env \
    "AURORA_USER=$USERNAME" \
    "AURORA_ENCRYPTED=$ENCRYPT_ROOT" \
    "AURORA_LUKS_UUID=$AURORA_LUKS_UUID" \
    "AURORA_ROOT_UUID=$AURORA_ROOT_UUID" \
    "AURORA_ROOT_DEVICE=$ROOT_DEV" \
    "AURORA_MAPPER_NAME=$MAPPER_NAME" \
    "AURORA_EXTRAS=$PROFILE_EXTRAS" \
    "AURORA_NEEDS_AUR=1" \
    /bin/bash /root/aurora-chroot.sh

unset USER_PASS ROOT_PASS

# =============================================================================
#  ЭТАП 5: GRUB + EFI
# =============================================================================
step "Установка GRUB"
arch-chroot "$MOUNT_ROOT" grub-install \
    --target=x86_64-efi --efi-directory=/boot \
    --bootloader-id=Aurora --no-nvram --recheck

arch-chroot "$MOUNT_ROOT" grub-install \
    --target=x86_64-efi --efi-directory=/boot \
    --removable --no-nvram --recheck

arch-chroot "$MOUNT_ROOT" grub-mkconfig -o /boot/grub/grub.cfg

# ---------- EFI NVRAM ----------
step "Создание EFI-записи"
EFI_PARTNUM="$(lsblk -no PARTN "$PART_EFI" | tr -d ' ')"
[[ -n "$EFI_PARTNUM" ]] || EFI_PARTNUM="1"
efibootmgr --create --disk "$DISK" --part "$EFI_PARTNUM" \
    --label "Arch Linux" --loader '\EFI\Aurora\grubx64.efi' \
    || warn "efibootmgr --create завершился с ошибкой."

NEW_NUM="$(efibootmgr | awk '/^Boot[0-9A-F]{4}/ && /Arch Linux/ {gsub(/^Boot/,"",$1); gsub(/\*/,"",$1); print $1; exit}')"
if [[ -n "$NEW_NUM" ]]; then
    REST="$(efibootmgr | sed -n 's/^BootOrder: //p' | tr ',' '\n' | grep -v "^${NEW_NUM}$" | paste -sd, -)"
    efibootmgr -o "${NEW_NUM}${REST:+,$REST}" || warn "Не удалось обновить BootOrder."
fi

# =============================================================================
#  ЭТАП 6: Финальные проверки
# =============================================================================
step "Финальные проверки"
[[ -s "$MOUNT_ROOT/boot/grub/grub.cfg" ]] || die "grub.cfg не создан!"
if [[ -s "$MOUNT_ROOT/boot/vmlinuz-linux-cachyos" ]]; then
    info "Ядро CachyOS установлено."
elif [[ -s "$MOUNT_ROOT/boot/vmlinuz-linux" ]]; then
    warn "Ядро CachyOS отсутствует — используется linux."
else
    die "Не найдено ни одного ядра!"
fi

arch-chroot "$MOUNT_ROOT" findmnt --verify --tab-file /etc/fstab \
    || warn "findmnt --verify выдал предупреждения."

# ---------- reinstall.sh ----------
REINSTALL_IN_CHROOT="/home/${USERNAME}/reinstall.sh"

if arch-chroot "$MOUNT_ROOT" test -s /var/log/aurora/pacman-failed.txt \
   || arch-chroot "$MOUNT_ROOT" test -s /var/log/aurora/aur-failed.txt; then
    echo
    echo "=================================================="
    echo "  Есть неустановленные приложения."
    echo "  Запустить reinstall.sh? [YES/NO]"
    echo "=================================================="
    read -rp "Введите YES для повторной попытки: " REINSTALL_ANSWER
    if [[ "$REINSTALL_ANSWER" == "YES" ]]; then
        info "Запуск reinstall.sh внутри chroot..."
        arch-chroot "$MOUNT_ROOT" /bin/bash "$REINSTALL_IN_CHROOT" \
            || warn "reinstall.sh завершился с ошибками."
    else
        info "reinstall.sh не запущен. Позже: sudo ${REINSTALL_IN_CHROOT}"
    fi
fi

# =============================================================================
#  ЭТАП 7: Завершение
# =============================================================================
step "Завершение"
net_watchdog_stop
sync
umount -R "$MOUNT_ROOT" || true
if mountpoint -q "$TOP_MOUNT"; then umount "$TOP_MOUNT" || true; fi
if (( CRYPT_OPEN == 1 )); then
    cryptsetup close "$MAPPER_NAME" || true
    CRYPT_OPEN=0
fi

SUCCESS=1
echo
echo "${C_BLD}${C_GRN}=================================================="
echo "  Установка Aurora OS v$VERSION завершена успешно!"
echo "  Перезагрузи систему и выбери 'Arch Linux' в меню."
echo "==================================================${C_RST}"
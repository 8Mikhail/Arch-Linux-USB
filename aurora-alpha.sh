#!/usr/bin/env bash
# =============================================================================
# Aurora v9.0.7 — Portable Arch Gaming System
# UEFI/GPT + Btrfs + LUKS2 (opt) + GRUB + CachyOS generic kernel + Arch fallback
# KDE Plasma + NVIDIA/AMD/Intel + Steam/PortProton + WiVRn/Pico 4 + Waywallen
# CUDA + Zsh/OhMyZsh + русский язык + zram 16 GiB + swapfile 16 GiB на @swap
# =============================================================================
set -Eeuo pipefail

VERSION="9.0.7"
MAPPER_NAME="aurora_crypt"
MOUNT_ROOT="/mnt/aurora"
TOP_MOUNT="/mnt/aurora-top"
LOG_FILE=""
SUCCESS=0
CRYPT_OPEN=0
NET_WATCHDOG_PID=""
NET_USE_IPV4_ONLY=0
MIRROR_BENCH_FILE="/tmp/aurora-mirror-bench.txt"
SWAPFILE_SIZE=16

if [[ -t 1 ]]; then
    C_RED=$'\033[31m'; C_GRN=$'\033[32m'; C_YLW=$'\033[33m'
    C_BLU=$'\033[34m'; C_RST=$'\033[0m'; C_BLD=$'\033[1m'
else
    C_RED=""; C_GRN=""; C_YLW=""; C_BLU=""; C_RST=""; C_BLD=""
fi
command -v setfont >/dev/null 2>&1 && { setfont cyr-sun16 2>/dev/null || setfont ter-v16n 2>/dev/null || true; }

info() { echo "${C_BLU}[INFO]${C_RST} $*"; }
ok()   { echo "${C_GRN}[ OK ]${C_RST} $*"; }
warn() { echo "${C_YLW}[WARN]${C_RST} $*" >&2; }
die()  { echo "${C_RED}[FAIL]${C_RST} $*" >&2; exit 1; }
step() { echo; echo "${C_BLD}${C_GRN}==> $*${C_RST}"; }

SELF="$(readlink -f -- "$0")"
if [[ "${AURORA_TTY_WRAPPED:-0}" != "1" ]] && [[ -t 1 ]] && command -v script >/dev/null 2>&1; then
    LOG_FILE="/tmp/aurora-v${VERSION}-$(date +%Y%m%d-%H%M%S).log"
    export AURORA_TTY_WRAPPED=1 AURORA_LOG_FILE="$LOG_FILE"
    exec script -qefc "bash $(printf '%q' "$SELF")" "$LOG_FILE"
fi
LOG_FILE="${AURORA_LOG_FILE:-/tmp/aurora-v${VERSION}-$(date +%Y%m%d-%H%M%S).log}"

cleanup() {
    local rc=$?
    if [[ -n "$NET_WATCHDOG_PID" ]] && kill -0 "$NET_WATCHDOG_PID" 2>/dev/null; then
        kill "$NET_WATCHDOG_PID" 2>/dev/null || true
    fi
    if (( SUCCESS == 0 )); then
        warn "Установка прервана (rc=$rc). Размонтирую..."
        sync 2>/dev/null || true
        set +e
        if mountpoint -q "$MOUNT_ROOT"; then umount -R "$MOUNT_ROOT" 2>/dev/null; fi
        if mountpoint -q "$TOP_MOUNT"; then umount "$TOP_MOUNT" 2>/dev/null; fi
        if (( CRYPT_OPEN == 1 )); then cryptsetup close "$MAPPER_NAME" 2>/dev/null; fi
        warn "Лог: $LOG_FILE"
    fi
    exit $rc
}
trap cleanup EXIT

ask_yes_no() {
    local prompt="$1" answer
    while true; do
        read -r -p "$prompt [y/N]: " answer || true
        if [[ "$answer" =~ ^([Yy]|[Yy][Ee][Ss]|[Дд][Аа]?)$ ]]; then
            return 0
        elif [[ -z "$answer" || "$answer" =~ ^([Nn]|[Nn][Oo]|[Нн]|[Нн][Ее][Тт]?)$ ]]; then
            return 1
        fi
        warn "Введите y/yes/да или n/no/нет."
    done
}

# =============================================================================
#  СЕТЬ
# =============================================================================
net_dns_ok() {
    getent hosts archlinux.org >/dev/null 2>&1 && return 0
    curl -fsSL --max-time 4 --head https://archlinux.org/ >/dev/null 2>&1
}
net_ipv4_ok() { curl -fsSL --max-time 4 -4 --head https://archlinux.org/ >/dev/null 2>&1; }
net_ipv6_ok() { curl -fsSL --max-time 4 -6 --head https://archlinux.org/ >/dev/null 2>&1; }
net_online() {
    for host in "https://archlinux.org/" "https://mirror.yandex.ru/" "https://1.1.1.1/"; do
        curl -fsSL --max-time 4 --head "$host" >/dev/null 2>&1 && return 0
    done
    return 1
}

configure_dns() {
    if net_dns_ok; then info "DNS работает."; return 0; fi
    warn "DNS не резолвит — пробую починить."

    if systemctl list-unit-files 2>/dev/null | grep -q '^systemd-resolved.service'; then
        mkdir -p /etc/systemd/resolved.conf.d
        cat > /etc/systemd/resolved.conf.d/99-aurora-dns.conf <<'DNS'
[Resolve]
DNS=77.88.8.8 77.88.8.1 1.1.1.1 8.8.8.8
FallbackDNS=9.9.9.9 8.8.4.4
DNSOverTLS=opportunistic
DNSSEC=allow-downgrade
DNS
        systemctl restart systemd-resolved 2>/dev/null || true
        [[ -L /etc/resolv.conf ]] || ln -sf /run/systemd/resolve/stub-resolv.conf /etc/resolv.conf 2>/dev/null || true
        sleep 2
        net_dns_ok && { info "DNS починен через systemd-resolved."; return 0; }
    fi

    cp /etc/resolv.conf /etc/resolv.conf.aurora-backup 2>/dev/null || true
    cat > /etc/resolv.conf <<'RESOLV'
nameserver 77.88.8.8
nameserver 77.88.8.1
nameserver 1.1.1.1
nameserver 8.8.8.8
options timeout:2 attempts:2 rotate
RESOLV
    sleep 1
    net_dns_ok && { info "DNS починен через /etc/resolv.conf."; return 0; }
    warn "DNS всё ещё не работает."
    return 1
}

configure_ipv6() {
    if ! net_ipv4_ok; then warn "IPv4 не работает."; return 1; fi
    if net_ipv6_ok; then info "IPv6 работает."; return 0; fi
    if [[ -s /proc/net/if_inet6 ]]; then
        warn "IPv6 есть, но не работает — IPv4-only для pacman/curl."
        NET_USE_IPV4_ONLY=1
        if ! grep -q '^XferCommand' /etc/pacman.conf 2>/dev/null; then
            sed -i '/^\[options\]/a XferCommand = /usr/bin/curl -4 -L -C - -f -o %o %u' /etc/pacman.conf
        fi
        export CURL_HOME="/tmp/aurora-curl-home"
        mkdir -p "$CURL_HOME"
        printf -- '-4\n' > "$CURL_HOME/.curlrc"
    fi
    return 0
}

net_health_check() {
    if ! net_online; then warn "Интернет недоступен."; return 1; fi
    configure_dns || warn "DNS не починен."
    configure_ipv6 || warn "IPv6 не проверен."
    return 0
}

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
}
net_watchdog_stop() {
    if [[ -n "$NET_WATCHDOG_PID" ]] && kill -0 "$NET_WATCHDOG_PID" 2>/dev/null; then
        kill "$NET_WATCHDOG_PID" 2>/dev/null || true
        wait "$NET_WATCHDOG_PID" 2>/dev/null || true
    fi
    NET_WATCHDOG_PID=""
}

# =============================================================================
#  ЗЕРКАЛА / RETRY
# =============================================================================
mirror_alive() {
    local url="$1"
    local probe="${url//\$repo/core}"
    probe="${probe//\$arch/x86_64}"
    probe="${probe%/}/core.db"
    local curl_opts=(-fsSL --max-time 5 --head)
    (( NET_USE_IPV4_ONLY == 1 )) && curl_opts+=(-4)
    curl "${curl_opts[@]}" "$probe" >/dev/null 2>&1
}

mirror_speed_kbps() {
    local url="$1"
    local probe="${url//\$repo/core}"
    probe="${probe//\$arch/x86_64}"
    probe="${probe%/}/core.db"
    local curl_opts=(-fsSL --max-time 8 --connect-timeout 3 -o /dev/null -w '%{speed_download}')
    (( NET_USE_IPV4_ONLY == 1 )) && curl_opts+=(-4)
    local speed
    speed="$(curl "${curl_opts[@]}" "$probe" 2>/dev/null || echo 0)"
    speed="${speed%%.*}"
    [[ "$speed" =~ ^[0-9]+$ ]] || speed=0
    echo $(( speed / 1024 ))
}

mirror_benchmark() {
    local mirrorlist="${1:-/etc/pacman.d/mirrorlist}"
    local out_file="${2:-$MIRROR_BENCH_FILE}"
    step "Замер скорости зеркал (30–60 сек)"
    local -a servers=()
    while IFS= read -r line; do
        if [[ "$line" =~ ^Server[[:space:]]*=[[:space:]]*(.+)$ ]]; then
            servers+=("${BASH_REMATCH[1]}")
        fi
    done < "$mirrorlist"
    ((${#servers[@]})) || { warn "Пустой mirrorlist."; return 1; }
    local -a to_test=("${servers[@]:0:15}")
    : > "$out_file"
    local idx=0 total="${#to_test[@]}" url kbps
    for url in "${to_test[@]}"; do
        idx=$((idx + 1))
        printf "  [%2d/%2d] %-60s " "$idx" "$total" "${url:0:60}"
        kbps="$(mirror_speed_kbps "$url")"
        if (( kbps > 0 )); then
            printf "%6d KB/s\n" "$kbps"
            echo "$kbps|$url" >> "$out_file"
        else
            printf "  FAIL\n"
        fi
    done
    [[ -s "$out_file" ]] || { warn "Ни одно зеркало не ответило."; return 1; }
    sort -t'|' -k1,1nr -o "$out_file" "$out_file"
    info "Топ-5:"
    head -n 5 "$out_file" | while IFS='|' read -r kbps url; do
        echo "    ${kbps} KB/s — $url"
    done
    return 0
}

mirror_apply_benchmark() {
    local mirrorlist="${1:-/etc/pacman.d/mirrorlist}"
    local bench_file="${2:-$MIRROR_BENCH_FILE}"
    [[ -s "$bench_file" ]] || return 1
    local tmp="${mirrorlist}.aurora-tmp"
    {
        echo "## Aurora: sorted by speed ($(date '+%F %T'))"
        while IFS='|' read -r kbps url; do
            echo "# ${kbps} KB/s"
            echo "Server = $url"
        done < "$bench_file"
    } > "$tmp"
    mv "$tmp" "$mirrorlist"
    info "mirrorlist обновлён по результатам замера."
    return 0
}

mirror_rotate() {
    local mirrorlist="${1:-/etc/pacman.d/mirrorlist}"
    local tmp="${mirrorlist}.aurora-rot"
    local first_url
    first_url="$(grep -m1 '^Server' "$mirrorlist" | sed -E 's/^Server[[:space:]]*=[[:space:]]*//')"
    [[ -n "$first_url" ]] || return 1
    grep -v '^Server' "$mirrorlist" > "$tmp"
    grep '^Server' "$mirrorlist" | tail -n +2 >> "$tmp"
    echo "Server = $first_url" >> "$tmp"
    mv "$tmp" "$mirrorlist"
}

pacman_retry() {
    local max_attempts="${PACMAN_RETRY_MAX:-4}" attempt=1 rc=0
    while (( attempt <= max_attempts )); do
        pacman "$@" && return 0
        rc=$?
        warn "pacman rc=$rc (attempt $attempt/$max_attempts)"
        if (( attempt < max_attempts )); then
            net_online || { warn "Интернет пропал — жду..."; sleep 5; configure_dns >/dev/null 2>&1 || true; }
            info "Ротация зеркал..."
            mirror_rotate /etc/pacman.d/mirrorlist || true
            sleep 2
        fi
        attempt=$((attempt + 1))
    done
    warn "pacman не удался после $max_attempts попыток."
    return $rc
}

pacstrap_retry() {
    local max_attempts="${PACSTRAP_RETRY_MAX:-3}" attempt=1 rc=0
    while (( attempt <= max_attempts )); do
        pacstrap "$@" && return 0
        rc=$?
        warn "pacstrap rc=$rc (attempt $attempt/$max_attempts)"
        if (( attempt < max_attempts )); then
            net_online || { warn "Интернет пропал — жду..."; sleep 5; configure_dns >/dev/null 2>&1 || true; }
            mirror_rotate /etc/pacman.d/mirrorlist || true
            sleep 3
        fi
        attempt=$((attempt + 1))
    done
    warn "pacstrap не удался после $max_attempts попыток."
    return $rc
}

configure_arch_mirrors() {
    local mirrorlist="/etc/pacman.d/mirrorlist"
    local tmp_list="/tmp/aurora-mirrorlist.$$"
    : > "$tmp_list"

    local yandex='https://mirror.yandex.ru/archlinux/$repo/os/$arch'
    if mirror_alive "$yandex"; then
        info "Яндекс-зеркало доступно — первым."
        {
            echo "## Russia — Yandex (priority)"
            echo "Server = $yandex"
            echo
        } >> "$tmp_list"
    else
        warn "Яндекс-зеркало недоступно."
    fi

    if command -v reflector >/dev/null 2>&1; then
        local refl_out="/tmp/aurora-reflector.$$"
        if reflector --country Russia --country Belarus --country Kazakhstan \
            --protocol https --latest 30 --sort rate --fastest 10 --age 12 \
            --save "$refl_out" 2>/dev/null && [[ -s "$refl_out" ]]; then
            {
                echo "## Russia+neighbors (reflector, sorted)"
                grep -E '^Server\s*=' "$refl_out" || true
                echo
            } >> "$tmp_list"
        fi
        rm -f "$refl_out"
    fi

    if ! grep -q '^Server' "$tmp_list"; then
        cat >> "$tmp_list" <<'STATIC_MIRRORS'
## Russia static
Server = https://mirror.yandex.ru/archlinux/$repo/os/$arch
Server = https://mirror.kpfu.ru/archlinux/$repo/os/$arch
Server = https://mirror.sitiriti.name/archlinux/$repo/os/$arch
Server = https://mirror.truenetwork.ru/archlinux/$repo/os/$arch
## International
Server = https://geo.mirror.pkgbuild.com/$repo/os/$arch
Server = https://mirror.rackspace.com/archlinux/$repo/os/$arch
Server = https://mirrors.kernel.org/archlinux/$repo/os/$arch
STATIC_MIRRORS
    fi

    if [[ -s "$tmp_list" ]]; then
        cp "$tmp_list" "$mirrorlist"
        info "mirrorlist: $(grep -c '^Server' "$mirrorlist") серверов."
    fi
    rm -f "$tmp_list"
}

# =============================================================================
#  ЭТАП 1: Проверки
# =============================================================================
step "Aurora v$VERSION — pre-flight"
[[ $EUID -eq 0 ]] || die "Запусти от root."
[[ -d /sys/firmware/efi ]] || die "Только UEFI. Отключи CSM."
command -v pacstrap >/dev/null || die "Нужен Arch ISO (нет pacstrap)."
command -v parted >/dev/null || die "Нет parted."
command -v mkfs.btrfs >/dev/null || die "Нет mkfs.btrfs."
command -v cryptsetup >/dev/null || die "Нет cryptsetup."

info "Лог: $LOG_FILE"
timedatectl set-ntp true 2>/dev/null || true

if ! net_health_check; then
    die "Нет интернета. Подключи Wi-Fi (iwctl) или кабель и перезапусти."
fi

net_watchdog_start
info "Watchdog сети запущен (PID $NET_WATCHDOG_PID)."

step "Выбор диска"
lsblk -d -o NAME,SIZE,TYPE,MODEL,TRAN | grep -E 'disk' || true
echo
read -r -p "Целевой диск (например /dev/sda или /dev/nvme0n1): " DISK_INPUT
[[ -n "$DISK_INPUT" ]] || die "Диск не указан."
if [[ "$DISK_INPUT" == /dev/* ]]; then DISK="$DISK_INPUT"; else DISK="/dev/$DISK_INPUT"; fi
DISK="$(readlink -f -- "$DISK")"
[[ -b "$DISK" ]] || die "Нет $DISK."
[[ "$(lsblk -dnro TYPE "$DISK")" == "disk" ]] || die "$DISK не целый диск."
[[ "$(blockdev --getro "$DISK")" == "0" ]] || die "$DISK read-only."
if lsblk -nrpo MOUNTPOINT "$DISK" | grep -q '[^[:space:]]'; then
    die "На $DISK есть смонтированные разделы."
fi
DISK_SIZE_GIB=$(( $(blockdev --getsize64 "$DISK") / 1024 / 1024 / 1024 ))
(( DISK_SIZE_GIB >= 64 )) || warn "Диск <64 GiB. Рекомендуется ≥256 GiB."
DISK_TRAN="$(lsblk -dnro TRAN "$DISK" | xargs || true)"
info "Диск: $DISK (${DISK_SIZE_GIB} GiB, transport=${DISK_TRAN:-unknown})"

warn "ВСЕ ДАННЫЕ НА $DISK БУДУТ УНИЧТОЖЕНЫ!"
read -r -p "Для подтверждения введи: ERASE $DISK : " ERASE_CONFIRM
[[ "$ERASE_CONFIRM" == "ERASE $DISK" ]] || die "Отменено."

step "Пользователь и пароли"
while true; do
    read -r -p "Имя пользователя (латиница): " USERNAME
    [[ "$USERNAME" =~ ^[a-z_][a-z0-9_-]*$ ]] || { warn "Некорректное имя."; continue; }
    [[ "$USERNAME" != "root" ]] || { warn "Нельзя root."; continue; }
    (( ${#USERNAME} <= 32 )) || { warn "Слишком длинное."; continue; }
    break
done
while true; do
    read -r -s -p "Пароль $USERNAME: " USER_PASS; echo
    read -r -s -p "Повтори: " USER_PASS2; echo
    [[ "$USER_PASS" == "$USER_PASS2" && -n "$USER_PASS" ]] || { warn "Не совпадает или пусто."; continue; }
    break
done
unset USER_PASS2
while true; do
    read -r -s -p "Пароль root: " ROOT_PASS; echo
    read -r -s -p "Повтори root: " ROOT_PASS2; echo
    [[ "$ROOT_PASS" == "$ROOT_PASS2" && -n "$ROOT_PASS" ]] || { warn "Не совпадает или пусто."; continue; }
    break
done
unset ROOT_PASS2

read -r -p "Часовой пояс [Asia/Novokuznetsk]: " TIMEZONE
TIMEZONE="${TIMEZONE:-Asia/Novokuznetsk}"
[[ -e "/usr/share/zoneinfo/$TIMEZONE" ]] || die "Неизвестный пояс: $TIMEZONE"

ENCRYPT_ROOT=0
ask_yes_no "Включить LUKS2-шифрование root/home?" && ENCRYPT_ROOT=1
PROFILE_GAMING=0; PROFILE_VR=0; PROFILE_CREATOR=0; PROFILE_EXTRAS=0
ask_yes_no "Профиль Gaming (Steam, Wine, Lutris, MangoHud, PortProton)?" && PROFILE_GAMING=1
ask_yes_no "Профиль VR (WiVRn/Pico 4, OpenXR, xrizer)?" && PROFILE_VR=1
ask_yes_no "Профиль Creator (OBS, Kdenlive, VLC, DaVinci Resolve при наличии архива)?" && PROFILE_CREATOR=1
ask_yes_no "Доп. программы (Discord, Telegram, браузер, Flatpak)?" && PROFILE_EXTRAS=1

step "Swap / zram"
info "zram: всегда включён (до 16 GiB сжатый zstd, агрессивный swappiness=180)."
read -r -p "Размер swapfile в GiB (0 = только zram) [16]: " SWAPFILE_INPUT
SWAPFILE_SIZE="${SWAPFILE_INPUT:-16}"
[[ "$SWAPFILE_SIZE" =~ ^[0-9]+$ ]] || die "Некорректный размер swapfile."
if (( SWAPFILE_SIZE > 0 )); then
    info "Swapfile: ${SWAPFILE_SIZE} GiB на subvolume @swap (без COW, без сжатия)."
else
    info "Swapfile отключён — только zram."
fi

printf '\n'
info "План:"
printf '  Диск:          %s (%s GiB)\n' "$DISK" "$DISK_SIZE_GIB"
printf '  Пользователь:  %s\n' "$USERNAME"
printf '  Часовой пояс:  %s\n' "$TIMEZONE"
printf '  LUKS2:         %s\n' "$([[ $ENCRYPT_ROOT -eq 1 ]] && echo ВКЛЮЧЕНО || echo нет)"
printf '  Профили:       Gaming=%s VR=%s Creator=%s Extras=%s\n' \
    "$PROFILE_GAMING" "$PROFILE_VR" "$PROFILE_CREATOR" "$PROFILE_EXTRAS"
printf '  Swap:          zram до 16 GiB + swapfile %s GiB\n' "$SWAPFILE_SIZE"
warn "Secure Boot должен быть выключен (или подписывай GRUB/kernel отдельно)."
read -r -p "Начать установку? Введи START: " START_CONFIRM
[[ "$START_CONFIRM" == "START" ]] || die "Отменено."

# =============================================================================
#  ЭТАП 2: Разметка
# =============================================================================
step "Разметка $DISK"
wipefs -a --force "$DISK"
parted --script "$DISK" \
    mklabel gpt \
    mkpart AURORA_EFI fat32 1MiB 2049MiB \
    set 1 esp on \
    mkpart AURORA_ROOT btrfs 2049MiB 100%
partprobe "$DISK" || true
udevadm settle
sleep 2

if [[ "$DISK" =~ nvme|mmcblk ]]; then
    PART_EFI="${DISK}p1"; PART_ROOT="${DISK}p2"
else
    PART_EFI="${DISK}1"; PART_ROOT="${DISK}2"
fi
[[ -b "$PART_EFI"  ]] || die "Нет $PART_EFI"
[[ -b "$PART_ROOT" ]] || die "Нет $PART_ROOT"

mkfs.fat -F 32 -n AURORA_EFI "$PART_EFI"

if (( ENCRYPT_ROOT == 1 )); then
    step "LUKS2"
    cryptsetup luksFormat --type luks2 --cipher aes-xts-plain64 \
        --key-size 512 --hash sha512 --pbkdf argon2id "$PART_ROOT"
    cryptsetup open "$PART_ROOT" "$MAPPER_NAME"
    CRYPT_OPEN=1
    LUKS_UUID="$(cryptsetup luksUUID "$PART_ROOT")"
    ROOT_DEV="/dev/mapper/$MAPPER_NAME"
else
    LUKS_UUID=""
    ROOT_DEV="$PART_ROOT"
fi

step "Btrfs + subvolumes (включая @swap)"
mkfs.btrfs -f -L AURORA_ROOT "$ROOT_DEV"
ROOT_BTRFS_UUID="$(blkid -s UUID -o value "$ROOT_DEV")"

mkdir -p "$TOP_MOUNT"
mount -o noatime,compress=zstd:3 "$ROOT_DEV" "$TOP_MOUNT"
for sub in @ @home @snapshots @swap @var_log @var_cache; do
    btrfs subvolume create "$TOP_MOUNT/$sub"
done
umount "$TOP_MOUNT"

mkdir -p "$MOUNT_ROOT"
mount -o noatime,compress=zstd:3,subvol=@ "$ROOT_DEV" "$MOUNT_ROOT"
mkdir -p "$MOUNT_ROOT"/{home,var/log,var/cache,boot,swap}
mount -o noatime,compress=zstd:3,subvol=@home      "$ROOT_DEV" "$MOUNT_ROOT/home"
mount -o noatime,compress=zstd:3,subvol=@var_log   "$ROOT_DEV" "$MOUNT_ROOT/var/log"
mount -o noatime,compress=zstd:3,subvol=@var_cache "$ROOT_DEV" "$MOUNT_ROOT/var/cache"
mount -o noatime,subvol=@swap "$ROOT_DEV" "$MOUNT_ROOT/swap"
mount "$PART_EFI" "$MOUNT_ROOT/boot"

# =============================================================================
#  ЭТАП 3: pacstrap
# =============================================================================
step "Базовые пакеты (pacstrap)"
configure_arch_mirrors
if (( $(grep -c '^Server' /etc/pacman.d/mirrorlist) > 1 )); then
    mirror_benchmark /etc/pacman.d/mirrorlist "$MIRROR_BENCH_FILE" \
        && mirror_apply_benchmark /etc/pacman.d/mirrorlist "$MIRROR_BENCH_FILE" \
        || warn "Замер зеркал не удался — использую исходный список."
fi
pacman_retry -Syy --noconfirm

pacstrap_retry -K "$MOUNT_ROOT" \
    base base-devel sudo \
    linux linux-headers linux-firmware amd-ucode intel-ucode \
    mkinitcpio btrfs-progs cryptsetup dosfstools \
    grub efibootmgr os-prober \
    networkmanager wpa_supplicant bluez bluez-utils \
    zsh git curl wget reflector nano vim dkms \
    terminus-font

# =============================================================================
#  ЭТАП 4: chroot-скрипт
# =============================================================================
AURORA_LUKS_UUID="$LUKS_UUID"
AURORA_MAPPER="$MAPPER_NAME"
AURORA_ENCRYPTED="$ENCRYPT_ROOT"

step "Генерация /root/aurora-chroot.sh"
cat > "$MOUNT_ROOT/root/aurora-chroot.sh" <<'CHROOT_SCRIPT'
#!/usr/bin/env bash
set -Eeuo pipefail
export MAKEFLAGS="-j10"
export CMAKE_BUILD_PARALLEL_LEVEL=10
export CARGO_BUILD_JOBS=10

info()  { echo "[INFO] $*"; }
ok()    { echo "[ OK ] $*"; }
warn()  { echo "[WARN] $*" >&2; }
die()   { echo "[FAIL] $*" >&2; exit 1; }
step()  { echo; echo "==> $*"; }

: "${AURORA_USER:?}"
: "${AURORA_TZ:?}"
: "${AURORA_ROOT_DEVICE:?}"
: "${AURORA_ROOT_UUID:?}"
: "${AURORA_ENCRYPTED:?}"
: "${AURORA_LUKS_UUID:=}"
: "${AURORA_MAPPER:=aurora_crypt}"
: "${AURORA_PROFILE_GAMING:=0}"
: "${AURORA_PROFILE_VR:=0}"
: "${AURORA_PROFILE_CREATOR:=0}"
: "${AURORA_PROFILE_EXTRAS:=0}"
: "${AURORA_SWAPFILE_SIZE:=0}"
: "${NET_USE_IPV4_ONLY:=0}"

PACMAN_FAILED_FILE="/var/log/aurora/pacman-failed.txt"
AUR_FAILED_FILE="/var/log/aurora/aur-failed.txt"
mkdir -p /var/log/aurora
: > "$PACMAN_FAILED_FILE"
: > "$AUR_FAILED_FILE"

record_failure() {
    local file="$1" pkg="$2"
    grep -qxF "$pkg" "$file" 2>/dev/null || printf '%s\n' "$pkg" >> "$file"
}

configure_dns_chroot() {
    curl -fsSL --max-time 4 --head https://archlinux.org/ >/dev/null 2>&1 && return 0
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
configure_dns_chroot || warn "DNS в chroot всё ещё не работает."

if [[ "$NET_USE_IPV4_ONLY" == "1" ]]; then
    if ! grep -q '^XferCommand' /etc/pacman.conf; then
        sed -i '/^\[options\]/a XferCommand = /usr/bin/curl -4 -L -C - -f -o %o %u' /etc/pacman.conf
    fi
    export CURL_HOME="/tmp/aurora-curl-home"
    mkdir -p "$CURL_HOME"
    printf -- '-4\n' > "$CURL_HOME/.curlrc"
fi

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
}

pacman_retry_chroot() {
    local max_attempts="${PACMAN_RETRY_MAX:-4}" attempt=1 rc=0
    while (( attempt <= max_attempts )); do
        pacman "$@" && return 0
        rc=$?
        warn "pacman в chroot rc=$rc (attempt $attempt/$max_attempts)"
        if (( attempt < max_attempts )); then
            curl -fsSL --max-time 4 --head https://archlinux.org/ >/dev/null 2>&1 \
                || { sleep 5; configure_dns_chroot || true; }
            mirror_rotate_chroot /etc/pacman.d/mirrorlist || true
            sleep 2
        fi
        attempt=$((attempt + 1))
    done
    return $rc
}

echo 'aurora-portable' > /etc/hostname
cat > /etc/hosts <<'HOSTS'
127.0.0.1   localhost
::1         localhost
127.0.1.1   aurora-portable.localdomain aurora-portable
HOSTS

ln -sf "/usr/share/zoneinfo/$AURORA_TZ" /etc/localtime
hwclock --systohc || true

sed -i -E 's/^#(ru_RU.UTF-8 UTF-8)/\1/' /etc/locale.gen
sed -i -E 's/^#(en_US.UTF-8 UTF-8)/\1/' /etc/locale.gen
locale-gen
cat > /etc/locale.conf <<'LOCALE'
LANG=ru_RU.UTF-8
LC_TIME=ru_RU.UTF-8
LOCALE
cat > /etc/vconsole.conf <<'VCON'
KEYMAP=ru
FONT=cyr-sun16
VCON

sed -i -E 's/^#?Color/Color/' /etc/pacman.conf
sed -i -E 's/^#?ParallelDownloads.*/ParallelDownloads = 10/' /etc/pacman.conf
sed -i -E 's/^#?VerbosePkgLists/VerbosePkgLists/' /etc/pacman.conf
sed -i -E 's/^#?CheckSpace/CheckSpace/' /etc/pacman.conf
if ! grep -q '^\[multilib\]' /etc/pacman.conf; then
    sed -i '/^#\[multilib\]/,/^#Include/ s/^#//' /etc/pacman.conf
fi

configure_target_mirrors() {
    local mirrorlist="/etc/pacman.d/mirrorlist"
    local tmp_list="/tmp/aurora-target-mirrorlist.$$"
    local yandex='https://mirror.yandex.ru/archlinux/$repo/os/$arch'
    : > "$tmp_list"
    if curl -fsSL --max-time 5 --head "https://mirror.yandex.ru/archlinux/core/os/x86_64/core.db" >/dev/null 2>&1; then
        {
            echo "## Russia — Yandex (priority)"
            echo "Server = $yandex"
            echo
        } >> "$tmp_list"
    fi
    if command -v reflector >/dev/null 2>&1; then
        local refl_out="/tmp/aurora-target-reflector.$$"
        if reflector --country Russia --country Belarus --country Kazakhstan \
            --protocol https --latest 30 --sort rate --fastest 10 --age 12 \
            --save "$refl_out" 2>/dev/null && [[ -s "$refl_out" ]]; then
            {
                echo "## Russia+neighbors (reflector, sorted)"
                grep -E '^Server\s*=' "$refl_out" || true
                echo
            } >> "$tmp_list"
        fi
        rm -f "$refl_out"
    fi
    if ! grep -q '^Server' "$tmp_list"; then
        cat >> "$tmp_list" <<'STATIC_MIRRORS'
## Russia static
Server = https://mirror.yandex.ru/archlinux/$repo/os/$arch
Server = https://mirror.kpfu.ru/archlinux/$repo/os/$arch
Server = https://mirror.sitiriti.name/archlinux/$repo/os/$arch
Server = https://mirror.truenetwork.ru/archlinux/$repo/os/$arch
## International
Server = https://geo.mirror.pkgbuild.com/$repo/os/$arch
Server = https://mirror.rackspace.com/archlinux/$repo/os/$arch
Server = https://mirrors.kernel.org/archlinux/$repo/os/$arch
STATIC_MIRRORS
    fi
    if [[ -s "$tmp_list" ]]; then
        cp "$tmp_list" "$mirrorlist"
        info "Target mirrorlist: $(grep -c '^Server' "$mirrorlist") серверов."
    fi
    rm -f "$tmp_list"
}
configure_target_mirrors

if ! id "$AURORA_USER" >/dev/null 2>&1; then
    useradd --create-home --groups wheel --shell /usr/bin/zsh "$AURORA_USER"
fi
groupadd --force input
usermod -aG input "$AURORA_USER"
USER_HOME="/home/$AURORA_USER"

cat > /etc/sudoers.d/10-wheel <<'WHEEL'
%wheel ALL=(ALL:ALL) ALL
WHEEL
chmod 440 /etc/sudoers.d/10-wheel
cat > /etc/sudoers.d/99-aurora-install <<EOF
${AURORA_USER} ALL=(ALL) NOPASSWD: ALL
EOF
chmod 440 /etc/sudoers.d/99-aurora-install
visudo -c >/dev/null

cat > /etc/udev/rules.d/99-aurora-uinput.rules <<'UINPUT_RULE'
KERNEL=="uinput", GROUP="input", MODE="0660", OPTIONS+="static_node=uinput"
UINPUT_RULE
printf 'uinput\n' > /etc/modules-load.d/aurora-uinput.conf

if [[ "$AURORA_ENCRYPTED" == "1" ]]; then
    sed -i -E 's/^HOOKS=.*/HOOKS=(base systemd microcode modconf keyboard sd-vconsole block sd-encrypt filesystems fsck)/' /etc/mkinitcpio.conf
else
    sed -i -E 's/^HOOKS=.*/HOOKS=(base systemd microcode modconf keyboard sd-vconsole block filesystems fsck)/' /etc/mkinitcpio.conf
fi
sed -i -E 's/^MODULES=.*/MODULES=(xhci_pci xhci_hcd ehci_pci ehci_hcd usb_storage uas nvme nvme_core)/' /etc/mkinitcpio.conf
sed -i -E 's/^COMPRESSION=.*/COMPRESSION="zstd"/' /etc/mkinitcpio.conf

CACHY_BOOTSTRAP_OK=0
CACHY_BOOTSTRAP_DIR="/tmp/cachy-bootstrap"
mkdir -p "$CACHY_BOOTSTRAP_DIR"
CACHY_BOOTSTRAP_MIRRORS=(
    "https://mirror.cachyos.org/repo/x86_64/cachyos"
    "https://cdn-1.cachyos.org/repo/x86_64/cachyos"
    "https://us.cachyos.org/repo/x86_64/cachyos"
)
download_cachy_bootstrap() {
    local file="$1" url base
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
        if pacman -U --noconfirm \
            "$CACHY_BOOTSTRAP_DIR/cachyos-keyring-20240331-1-any.pkg.tar.zst" \
            "$CACHY_BOOTSTRAP_DIR/cachyos-mirrorlist-27-1-any.pkg.tar.zst"; then
            CACHY_BOOTSTRAP_OK=1
        fi
    fi
fi
rm -rf "$CACHY_BOOTSTRAP_DIR"

if (( CACHY_BOOTSTRAP_OK == 1 )); then
    sed -i -E 's/^[[:space:]]*#?[[:space:]]*Architecture[[:space:]]*=.*/Architecture = x86_64/' /etc/pacman.conf
    grep -q '^\[cachyos\]' /etc/pacman.conf || cat >> /etc/pacman.conf <<'CACHY_REPO'

[cachyos]
Include = /etc/pacman.d/cachyos-mirrorlist
CACHY_REPO
    cat > /etc/pacman.d/cachyos-mirrorlist <<'CACHY_MIRRORS'
Server = https://mirror.cachyos.org/repo/$arch/$repo
Server = https://cdn-1.cachyos.org/repo/$arch/$repo
Server = https://us.cachyos.org/repo/$arch/$repo
CACHY_MIRRORS
fi

pacman_retry_chroot -Syy --noconfirm || die "Syy не удался."
pacman_retry_chroot -Syu --noconfirm || warn "Syu завершился с предупреждениями."

install_group() {
    local label="$1"; shift
    local -a pkgs=("$@") available=()
    local pkg
    step "Pacman: $label"
    for pkg in "${pkgs[@]}"; do
        if pacman -Si "$pkg" >/dev/null 2>&1; then
            available+=("$pkg")
        else
            warn "  Не найден в репо: $pkg"
            record_failure "$PACMAN_FAILED_FILE" "$pkg"
        fi
    done
    ((${#available[@]})) || return 0
    if pacman_retry_chroot -S --needed --noconfirm "${available[@]}"; then
        ok "$label"
        return 0
    fi
    warn "  Групповая не прошла — по одному."
    for pkg in "${available[@]}"; do
        if ! pacman_retry_chroot -S --needed --noconfirm "$pkg"; then
            warn "  Не установлено: $pkg"
            record_failure "$PACMAN_FAILED_FILE" "$pkg"
        fi
    done
}

if (( CACHY_BOOTSTRAP_OK == 1 )) && pacman -Si cachyos/linux-cachyos >/dev/null 2>&1; then
    install_group "Ядро CachyOS generic" cachyos/linux-cachyos cachyos/linux-cachyos-headers
    pacman -Q linux-cachyos >/dev/null 2>&1 && ok "linux-cachyos установлен." || warn "linux-cachyos не установлен."
else
    warn "CachyOS-репо недоступно — остаётся Arch linux."
fi

install_group "GPU — NVIDIA + AMD + Intel" \
    dkms nvidia-open-dkms nvidia-utils nvidia-settings lib32-nvidia-utils \
    nvidia-prime opencl-nvidia cuda \
    mesa lib32-mesa vulkan-icd-loader lib32-vulkan-icd-loader vulkan-tools \
    vulkan-radeon lib32-vulkan-radeon vulkan-intel lib32-vulkan-intel \
    libva-mesa-driver intel-media-driver

install_group "KDE Plasma + system" \
    plasma-meta kde-applications-meta sddm sddm-kcm \
    konsole dolphin ark kate systemsettings plasma-nm bluedevil \
    networkmanager bluez bluez-utils avahi \
    pipewire pipewire-audio pipewire-alsa pipewire-pulse pipewire-jack lib32-pipewire wireplumber pavucontrol \
    xdg-desktop-portal xdg-desktop-portal-kde xorg-xwayland qt6-wayland \
    noto-fonts noto-fonts-cjk noto-fonts-emoji ttf-liberation ttf-dejavu \
    zsh zsh-completions zsh-autosuggestions zsh-syntax-highlighting \
    snapper snap-pac grub-btrfs inotify-tools btrfs-assistant \
    fzf fastfetch htop unzip p7zip unrar gvfs gvfs-mtp udisks2 sshfs zram-generator \
    xdotool python-websockets libc++ libc++abi

# ---------- zram (до 16 GiB) ----------
step "zram"
if pacman -Q zram-generator >/dev/null 2>&1; then
    mkdir -p /etc/systemd
    cat > /etc/systemd/zram-generator.conf <<'ZRAM'
[zram0]
zram-size = min(ram / 2, 16384)
compression-algorithm = zstd
ZRAM
    ok "zram-generator: до 16 GiB, zstd."
else
    warn "zram-generator не установлен — zram не будет."
fi

# ---------- sysctl для zram ----------
mkdir -p /etc/sysctl.d
cat > /etc/sysctl.d/99-aurora-swap.conf <<'SYSCTL'
# Агрессивнее использовать zram (сжатый swap), меньше трогать диск.
vm.swappiness = 180
vm.page-cluster = 0
vm.vfs_cache_pressure = 50
SYSCTL
ok "sysctl: swappiness=180, page-cluster=0."

# ---------- swapfile на @swap ----------
if (( AURORA_SWAPFILE_SIZE > 0 )); then
    step "Swapfile ${AURORA_SWAPFILE_SIZE} GiB на @swap"
    if [[ -d /swap ]]; then
        rm -f /swap/swapfile 2>/dev/null || true
        if btrfs filesystem mkswapfile --size "${AURORA_SWAPFILE_SIZE}G" /swap/swapfile 2>/dev/null; then
            ok "swapfile создан (btrfs mkswapfile)."
        else
            warn "btrfs mkswapfile не сработал — fallback chattr+dd."
            truncate -s 0 /swap/swapfile
            chattr +C /swap/swapfile 2>/dev/null || true
            dd if=/dev/zero of=/swap/swapfile bs=1M count=$((AURORA_SWAPFILE_SIZE * 1024)) status=progress
            chmod 600 /swap/swapfile
            mkswap /swap/swapfile
        fi
        chmod 600 /swap/swapfile || true
        swapon /swap/swapfile 2>/dev/null || warn "swapon не сработал — systemd подхватит по fstab."
    else
        warn "/swap не смонтирован — swapfile пропущен."
    fi
fi

if [[ ! -d "$USER_HOME/.oh-my-zsh" ]]; then
    runuser -u "$AURORA_USER" -- env HOME="$USER_HOME" \
        git clone --depth=1 https://github.com/ohmyzsh/ohmyzsh.git "$USER_HOME/.oh-my-zsh" \
        || warn "Не удалось скачать oh-my-zsh"
fi
cat > "$USER_HOME/.zshrc" <<'ZSHRC'
export ZSH="$HOME/.oh-my-zsh"
ZSH_THEME="robbyrussell"
plugins=(git sudo)
[[ -r "$ZSH/oh-my-zsh.sh" ]] && source "$ZSH/oh-my-zsh.sh"
[[ -r /usr/share/zsh/plugins/zsh-autosuggestions/zsh-autosuggestions.zsh ]] && source /usr/share/zsh/plugins/zsh-autosuggestions/zsh-autosuggestions.zsh
[[ -r /usr/share/zsh/plugins/zsh-syntax-highlighting/zsh-syntax-highlighting.zsh ]] && source /usr/share/zsh/plugins/zsh-syntax-highlighting/zsh-syntax-highlighting.zsh
ZSHRC
chown "$AURORA_USER:$AURORA_USER" "$USER_HOME/.zshrc"
[[ -d "$USER_HOME/.oh-my-zsh" ]] && chown -R "$AURORA_USER:$AURORA_USER" "$USER_HOME/.oh-my-zsh"

if command -v kwriteconfig6 >/dev/null 2>&1; then
    runuser -u "$AURORA_USER" -- env HOME="$USER_HOME" kwriteconfig6 --file kxkbrc --group Layout --key LayoutList 'us,ru' || true
    runuser -u "$AURORA_USER" -- env HOME="$USER_HOME" kwriteconfig6 --file kxkbrc --group Layout --key Use true || true
    runuser -u "$AURORA_USER" -- env HOME="$USER_HOME" kwriteconfig6 --file kxkbrc --group Layout --key Options 'grp:alt_shift_toggle' || true
    runuser -u "$AURORA_USER" -- env HOME="$USER_HOME" kwriteconfig6 --file plasma-localerc --group Translations --key LANGUAGE 'ru:en_US' || true
    runuser -u "$AURORA_USER" -- env HOME="$USER_HOME" kwriteconfig6 --file plasma-localerc --group Formats --key LANG 'ru_RU.UTF-8' || true
fi

if [[ "$AURORA_PROFILE_GAMING" == "1" ]]; then
    install_group "Gaming (pacman)" \
        steam gamemode lib32-gamemode mangohud lib32-mangohud gamescope \
        lutris wine wine-mono wine-gecko winetricks protontricks vulkan-tools
fi
if [[ "$AURORA_PROFILE_VR" == "1" ]]; then
    install_group "VR base (pacman)" \
        libusb libxkbcommon pipewire wireplumber vulkan-icd-loader openxr-loader
fi
if [[ "$AURORA_PROFILE_CREATOR" == "1" ]]; then
    install_group "Creator (pacman)" \
        obs-studio vlc kdenlive audacity ffmpeg fuse2 libxcrypt-compat \
        blender gimp krita inkscape
fi
if [[ "$AURORA_PROFILE_EXTRAS" == "1" ]]; then
    install_group "Extras (pacman)" \
        discord telegram-desktop firefox flatpak wireguard-tools
fi

set_grub_var() {
    local key="$1" value="$2"
    if grep -qE "^#?${key}=" /etc/default/grub; then
        sed -i -E "s|^#?${key}=.*|${key}=${value}|" /etc/default/grub
    else
        echo "${key}=${value}" >> /etc/default/grub
    fi
}
if [[ "$AURORA_ENCRYPTED" == "1" ]]; then
    KERNEL_CMDLINE="rd.luks.name=${AURORA_LUKS_UUID}=${AURORA_MAPPER} root=/dev/mapper/${AURORA_MAPPER} rootfstype=btrfs rootflags=subvol=@ rootwait"
else
    KERNEL_CMDLINE="root=UUID=${AURORA_ROOT_UUID} rootfstype=btrfs rootflags=subvol=@ rootwait"
fi
set_grub_var GRUB_CMDLINE_LINUX "\"$KERNEL_CMDLINE\""
set_grub_var GRUB_CMDLINE_LINUX_DEFAULT '"quiet loglevel=3 nvidia_drm.modeset=1"'
set_grub_var GRUB_DISABLE_OS_PROBER true
set_grub_var GRUB_DEFAULT 0
set_grub_var GRUB_TIMEOUT 5

need_yay=0
[[ "$AURORA_PROFILE_GAMING" == "1" || "$AURORA_PROFILE_VR" == "1" || "$AURORA_PROFILE_CREATOR" == "1" || "$AURORA_PROFILE_EXTRAS" == "1" ]] && need_yay=1
if (( need_yay == 1 )); then
    step "yay-bin"
    tmp_yay="/tmp/aurora-yay-bin"
    rm -rf "$tmp_yay"
    if git clone https://aur.archlinux.org/yay-bin.git "$tmp_yay"; then
        chown -R "$AURORA_USER:$AURORA_USER" "$tmp_yay"
        if runuser -u "$AURORA_USER" -- env HOME="$USER_HOME" MAKEFLAGS="-j10" \
             bash -c "cd '$tmp_yay' && makepkg -si --noconfirm"; then
            ok "yay установлен."
        else
            warn "yay не установлен."
            record_failure "$AUR_FAILED_FILE" yay-bin
        fi
    else
        record_failure "$AUR_FAILED_FILE" yay-bin
    fi
fi

aur_install_group() {
    local label="$1"; shift
    local -a pkgs=("$@") available=()
    local pkg
    step "AUR: $label"
    if ! command -v yay >/dev/null 2>&1; then
        warn "  yay недоступен — пропуск $label."
        for pkg in "${pkgs[@]}"; do record_failure "$AUR_FAILED_FILE" "$pkg"; done
        return 0
    fi
    for pkg in "${pkgs[@]}"; do
        if runuser -u "$AURORA_USER" -- env HOME="$USER_HOME" yay -Si "$pkg" >/dev/null 2>&1; then
            available+=("$pkg")
        else
            warn "  Нет в AUR: $pkg"
            record_failure "$AUR_FAILED_FILE" "$pkg"
        fi
    done
    ((${#available[@]})) || return 0
    if runuser -u "$AURORA_USER" -- env HOME="$USER_HOME" MAKEFLAGS="-j10" \
         CMAKE_BUILD_PARALLEL_LEVEL=10 CARGO_BUILD_JOBS=10 \
         yay -S --needed --noconfirm "${available[@]}"; then
        ok "$label"
        return 0
    fi
    warn "  Групповая AUR не прошла — по одному."
    for pkg in "${available[@]}"; do
        if ! runuser -u "$AURORA_USER" -- env HOME="$USER_HOME" MAKEFLAGS="-j10" \
             CMAKE_BUILD_PARALLEL_LEVEL=10 CARGO_BUILD_JOBS=10 \
             yay -S --needed --noconfirm "$pkg"; then
            warn "  Не установлено: $pkg"
            record_failure "$AUR_FAILED_FILE" "$pkg"
        fi
    done
}

if (( need_yay == 1 )); then
    if [[ "$AURORA_PROFILE_GAMING" == "1" ]]; then
        aur_install_group "Gaming AUR" portproton protonup-qt xpadneo-dkms game-devices-udev
    fi
    if [[ "$AURORA_PROFILE_VR" == "1" ]]; then
        aur_install_group "VR AUR (WiVRn/Pico 4)" \
            wivrn-server wivrn-dashboard xrizer-git monado-git envision-xr-git \
            opencomposite-git cnmatrix libuvc openhmd xr-hardware powershell-bin
    fi
    if [[ "$AURORA_PROFILE_EXTRAS" == "1" ]]; then
        aur_install_group "Extras AUR" \
            waywallen waywallen-display lito ttf-ms-fonts amneziavpn-bin \
            yandex-music yandex-browser onlyoffice-bin python-gevent-eventemitter
    fi
fi

if [[ "$AURORA_PROFILE_CREATOR" == "1" ]] && command -v yay >/dev/null 2>&1; then
    step "DaVinci Resolve"
    DAVINCI_BUILD_DIR="$USER_HOME/.cache/yay/davinci-resolve"
    install -d -m 755 -o "$AURORA_USER" -g "$AURORA_USER" "$USER_HOME/.cache/yay"
    if [[ ! -d "$DAVINCI_BUILD_DIR/.git" ]]; then
        runuser -u "$AURORA_USER" -- env HOME="$USER_HOME" \
            git clone --depth=1 https://aur.archlinux.org/davinci-resolve.git "$DAVINCI_BUILD_DIR" \
            || warn "Не удалось склонировать PKGBUILD DaVinci."
    fi
    DAVINCI_PKGVER=""
    if [[ -f "$DAVINCI_BUILD_DIR/PKGBUILD" ]]; then
        DAVINCI_PKGVER="$(sed -n -E 's/^pkgver=([^#]+)$/\1/p' "$DAVINCI_BUILD_DIR/PKGBUILD" | head -n1 | tr -d '"' | xargs)"
    fi
    DAVINCI_ARCHIVE="$USER_HOME/Downloads/DaVinci_Resolve_${DAVINCI_PKGVER}_Linux.zip"
    cat > "$USER_HOME/install-davinci-resolve.sh" <<'DAVINCI_HELPER'
#!/usr/bin/env bash
set -Eeuo pipefail
AUR_DIR="$HOME/.cache/yay/davinci-resolve"
install -d -m 755 "$HOME/.cache/yay"
[[ -d "$AUR_DIR/.git" ]] || git clone --depth=1 https://aur.archlinux.org/davinci-resolve.git "$AUR_DIR"
PKGVER="$(sed -n -E 's/^pkgver=([^#]+)$/\1/p' "$AUR_DIR/PKGBUILD" | head -n1 | tr -d '"' | xargs)"
[[ -n "$PKGVER" ]] || { echo "Не удалось определить pkgver." >&2; exit 1; }
ARCHIVE="$HOME/Downloads/DaVinci_Resolve_${PKGVER}_Linux.zip"
[[ -s "$ARCHIVE" ]] || { echo "Скачай DaVinci_Resolve_${PKGVER}_Linux.zip с blackmagicdesign.com в ~/Downloads" >&2; exit 1; }
cp -- "$ARCHIVE" "$AUR_DIR/"
cd "$AUR_DIR"
MAKEFLAGS="-j10" CMAKE_BUILD_PARALLEL_LEVEL=10 makepkg -si
DAVINCI_HELPER
    chmod 755 "$USER_HOME/install-davinci-resolve.sh"
    chown "$AURORA_USER:$AURORA_USER" "$USER_HOME/install-davinci-resolve.sh"

    if [[ -n "$DAVINCI_PKGVER" && -f "$DAVINCI_ARCHIVE" ]]; then
        cp -- "$DAVINCI_ARCHIVE" "$DAVINCI_BUILD_DIR/"
        chown "$AURORA_USER:$AURORA_USER" "$DAVINCI_BUILD_DIR/$(basename "$DAVINCI_ARCHIVE")"
        if ! runuser -u "$AURORA_USER" -- env HOME="$USER_HOME" MAKEFLAGS="-j10" \
             bash -c "cd '$DAVINCI_BUILD_DIR' && makepkg -si --noconfirm"; then
            record_failure "$AUR_FAILED_FILE" davinci-resolve
        fi
    else
        info "DaVinci Resolve отложен. Скачай ZIP (${DAVINCI_PKGVER:-?}) в ~/Downloads и запусти: ~/install-davinci-resolve.sh"
        record_failure "$AUR_FAILED_FILE" davinci-resolve
    fi
fi

step "Snapper"
snapper -c root create-config / || die "snapper create-config упал"
if mountpoint -q /.snapshots 2>/dev/null; then
    umount /.snapshots || warn "umount /.snapshots failed"
fi
if btrfs subvolume show /.snapshots >/dev/null 2>&1; then
    btrfs subvolume delete /.snapshots || warn "delete /.snapshots failed"
fi
mkdir -p /.snapshots
mount -o noatime,compress=zstd:3,subvol=@snapshots "$AURORA_ROOT_DEVICE" /.snapshots \
    || warn "mount @snapshots failed"
chmod 750 /.snapshots || true
snapper -c root set-config \
    "ALLOW_USERS=$AURORA_USER" "SYNC_ACL=yes" \
    "TIMELINE_CREATE=yes" "TIMELINE_CLEANUP=yes" \
    "NUMBER_CLEANUP=yes" "NUMBER_LIMIT=10" "NUMBER_LIMIT_IMPORTANT=5" \
    "TIMELINE_LIMIT_HOURLY=5" "TIMELINE_LIMIT_DAILY=7" \
    "TIMELINE_LIMIT_WEEKLY=4" "TIMELINE_LIMIT_MONTHLY=6" "TIMELINE_LIMIT_YEARLY=0"

mkdir -p /etc/environment.d
cat > /etc/environment.d/90-aurora-openxr.conf <<'OPENXR'
PRESSURE_VESSEL_IMPORT_OPENXR_1_RUNTIMES=1
OPENXR

cat > "$USER_HOME/reinstall.sh" <<'RETRY_SCRIPT'
#!/usr/bin/env bash
set -Eeuo pipefail
TARGET_USER="__AURORA_USER__"
PACMAN_FILE="/var/log/aurora/pacman-failed.txt"
AUR_FILE="/var/log/aurora/aur-failed.txt"
[[ $EUID -eq 0 ]] || exec sudo /bin/bash "$0" "$@"

retry_file() {
    local file="$1" kind="$2" pkg
    [[ -s "$file" ]] || { echo "$kind: список пуст."; return 0; }
    mapfile -t pkgs < <(grep -v '^[[:space:]]*$' "$file" | sort -u)
    : > "${file}.new"
    for pkg in "${pkgs[@]}"; do
        echo "[$kind] $pkg"
        if [[ "$kind" == "Pacman" ]]; then
            pacman -S --needed --noconfirm "$pkg" || echo "$pkg" >> "${file}.new"
        else
            if ! command -v yay >/dev/null 2>&1; then
                echo "$pkg" >> "${file}.new"
            elif ! runuser -u "$TARGET_USER" -- env HOME="/home/$TARGET_USER" MAKEFLAGS="-j10" yay -S --needed --noconfirm "$pkg"; then
                echo "$pkg" >> "${file}.new"
            fi
        fi
    done
    mv "${file}.new" "$file"
}
retry_file "$PACMAN_FILE" Pacman
retry_file "$AUR_FILE" AUR
echo "Готово. Остатки: $PACMAN_FILE, $AUR_FILE"
RETRY_SCRIPT
sed -i "s/__AURORA_USER__/$AURORA_USER/g" "$USER_HOME/reinstall.sh"
chmod 755 "$USER_HOME/reinstall.sh"
chown "$AURORA_USER:$AURORA_USER" "$USER_HOME/reinstall.sh"

step "mkinitcpio -P"
mkinitcpio -P

step "Включение сервисов"
for svc in NetworkManager bluetooth avahi-daemon sddm fstrim.timer \
           snapper-timeline.timer snapper-cleanup.timer grub-btrfsd.service; do
    systemctl enable "$svc" 2>/dev/null || warn "Не включено: $svc"
done

rm -f /etc/sudoers.d/99-aurora-install
rm -f /root/aurora-chroot.sh
echo
echo "=== chroot-этап завершён ==="
CHROOT_SCRIPT
chmod 700 "$MOUNT_ROOT/root/aurora-chroot.sh"

# =============================================================================
#  ЭТАП 5: Пароли, chroot, fstab, GRUB
# =============================================================================
step "Пароли"
printf 'root:%s\n' "$ROOT_PASS" | arch-chroot "$MOUNT_ROOT" chpasswd
printf '%s:%s\n' "$USERNAME" "$USER_PASS" | arch-chroot "$MOUNT_ROOT" chpasswd

step "chroot-этап (10–30 мин)"
arch-chroot "$MOUNT_ROOT" /usr/bin/env \
    "AURORA_USER=$USERNAME" \
    "AURORA_TZ=$TIMEZONE" \
    "AURORA_ROOT_DEVICE=$ROOT_DEV" \
    "AURORA_ROOT_UUID=$ROOT_BTRFS_UUID" \
    "AURORA_LUKS_UUID=$AURORA_LUKS_UUID" \
    "AURORA_MAPPER=$AURORA_MAPPER" \
    "AURORA_ENCRYPTED=$ENCRYPT_ROOT" \
    "AURORA_PROFILE_GAMING=$PROFILE_GAMING" \
    "AURORA_PROFILE_VR=$PROFILE_VR" \
    "AURORA_PROFILE_CREATOR=$PROFILE_CREATOR" \
    "AURORA_PROFILE_EXTRAS=$PROFILE_EXTRAS" \
    "AURORA_SWAPFILE_SIZE=$SWAPFILE_SIZE" \
    "NET_USE_IPV4_ONLY=$NET_USE_IPV4_ONLY" \
    /bin/bash /root/aurora-chroot.sh
unset USER_PASS ROOT_PASS

step "fstab"
genfstab -U "$MOUNT_ROOT" > "$MOUNT_ROOT/etc/fstab"
if (( SWAPFILE_SIZE > 0 )) && [[ -f "$MOUNT_ROOT/swap/swapfile" ]]; then
    if ! grep -q '^/swap/swapfile' "$MOUNT_ROOT/etc/fstab"; then
        echo '/swap/swapfile none swap defaults 0 0' >> "$MOUNT_ROOT/etc/fstab"
        info "swapfile добавлен в fstab."
    fi
fi

step "GRUB"
arch-chroot "$MOUNT_ROOT" grub-install --target=x86_64-efi --efi-directory=/boot --bootloader-id=Aurora --no-nvram --recheck
arch-chroot "$MOUNT_ROOT" grub-install --target=x86_64-efi --efi-directory=/boot --removable --no-nvram --recheck
arch-chroot "$MOUNT_ROOT" grub-mkconfig -o /boot/grub/grub.cfg

step "EFI NVRAM запись Arch Linux (первой)"
if command -v efibootmgr >/dev/null 2>&1; then
    efibootmgr --create --disk "$DISK" --part 1 --label "Arch Linux" --loader '\EFI\Aurora\grubx64.efi' \
        || warn "efibootmgr --create не прошёл (fallback EFI/BOOT остаётся)."
    NEW_NUM="$(efibootmgr | awk '/^Boot[0-9A-F]{4}/ && /Arch Linux/ {gsub(/^Boot/,"",$1); gsub(/\*/,"",$1); print $1; exit}')"
    if [[ -n "$NEW_NUM" ]]; then
        REST="$(efibootmgr | sed -n 's/^BootOrder: //p' | tr ',' '\n' | grep -v "^${NEW_NUM}$" | paste -sd, -)"
        efibootmgr -o "${NEW_NUM}${REST:+,$REST}" || warn "BootOrder не обновлён."
    fi
fi

# =============================================================================
#  ЭТАП 6: Финальные проверки
# =============================================================================
step "Финальные проверки"
[[ -s "$MOUNT_ROOT/boot/grub/grub.cfg" ]] || die "grub.cfg отсутствует!"
if [[ -s "$MOUNT_ROOT/boot/vmlinuz-linux-cachyos" ]]; then
    ok "Ядро: CachyOS"
elif [[ -s "$MOUNT_ROOT/boot/vmlinuz-linux" ]]; then
    warn "CachyOS-ядро отсутствует, но Arch linux есть."
else
    die "Нет ни одного ядра в /boot!"
fi
[[ -s "$MOUNT_ROOT/boot/initramfs-linux-cachyos.img" || -s "$MOUNT_ROOT/boot/initramfs-linux.img" ]] \
    || warn "initramfs не найден."
arch-chroot "$MOUNT_ROOT" findmnt --verify --tab-file /etc/fstab \
    || warn "findmnt --verify выдал предупреждения."

REINSTALL_IN_CHROOT="/home/${USERNAME}/reinstall.sh"
if arch-chroot "$MOUNT_ROOT" test -s /var/log/aurora/pacman-failed.txt \
   || arch-chroot "$MOUNT_ROOT" test -s /var/log/aurora/aur-failed.txt; then
    echo
    echo "=================================================="
    echo "  Есть неустановленные пакеты."
    echo "  Запустить reinstall.sh? [YES/NO]"
    echo "=================================================="
    read -rp "Введите YES: " REINSTALL_ANSWER
    if [[ "$REINSTALL_ANSWER" == "YES" ]]; then
        arch-chroot "$MOUNT_ROOT" /bin/bash "$REINSTALL_IN_CHROOT" \
            || warn "reinstall.sh завершился с ошибками."
    else
        info "Позже: sudo ${REINSTALL_IN_CHROOT}"
    fi
fi

# =============================================================================
#  ЭТАП 7: Завершение
# =============================================================================
step "Завершение"
net_watchdog_stop
sync
umount -R "$MOUNT_ROOT" 2>/dev/null || true
mountpoint -q "$TOP_MOUNT" && umount "$TOP_MOUNT" 2>/dev/null || true
if (( CRYPT_OPEN == 1 )); then
    cryptsetup close "$MAPPER_NAME" 2>/dev/null || true
    CRYPT_OPEN=0
fi
SUCCESS=1

printf '\n'
ok "AURORA v$VERSION УСТАНОВЛЕНА"
printf '  Диск:        %s\n' "$DISK"
printf '  EFI:         %s (2 GiB FAT32, /boot)\n' "$PART_EFI"
printf '  Root:        %s (Btrfs%s)\n' "$PART_ROOT" "$([[ $ENCRYPT_ROOT -eq 1 ]] && echo ', LUKS2' || true)"
printf '  Пользователь: %s\n' "$USERNAME"
printf '  Часовой пояс: %s\n' "$TIMEZONE"
printf '  Язык:        ru_RU.UTF-8\n'
printf '  Ядро:        CachyOS generic + Arch linux fallback\n'
printf '  Desktop:     KDE Plasma Wayland + SDDM\n'
printf '  Shell:       Zsh + Oh My Zsh\n'
printf '  Snapshots:   Snapper + snap-pac + grub-btrfs\n'
printf '  Swap:        zram до 16 GiB (zstd)'
if (( SWAPFILE_SIZE > 0 )); then
    printf ' + swapfile %s GiB на @swap\n' "$SWAPFILE_SIZE"
else
    printf ' (без swapfile)\n'
fi
printf '  Swap tuning: swappiness=180, page-cluster=0\n'
printf '  Профили:     Gaming=%s VR=%s Creator=%s Extras=%s\n' \
    "$PROFILE_GAMING" "$PROFILE_VR" "$PROFILE_CREATOR" "$PROFILE_EXTRAS"
printf '  Лог:         %s\n' "$LOG_FILE"
printf '\n'
warn "Secure Boot оставь выключенным (или подпиши GRUB/kernel отдельно)."
warn "EFI /boot не входит в Btrfs-снимки Snapper; при откате обновления ядра учитывай это."
warn "LUKS2 шифрует root и /home, но не /boot."
warn "WiVRn Dashboard: после первого входа открой его и запусти мастер Pico 4."
warn "DaVinci Resolve: если не установился — скачай ZIP с blackmagicdesign.com и запусти ~/install-davinci-resolve.sh"
printf '\nИзвлеки Live USB и перезагрузись.\n'
printf 'При проблемах: sudo /home/%s/reinstall.sh\n' "$USERNAME"
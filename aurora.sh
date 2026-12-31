#!/usr/bin/env bash
# =============================================================================
# Aurora v9.0.1 — Portable Arch Gaming System
# Target: external USB SSD, UEFI/GPT, Btrfs, optional LUKS2, KDE Plasma,
#         CachyOS generic kernel + Arch fallback kernel, Snapper, GRUB fallback,
#         NVIDIA/AMD/Intel userspace, Steam, WiVRn, CUDA, Zsh + Oh My Zsh.
# Run from the official Arch Linux ISO as root.
# =============================================================================
set -Eeuo pipefail

# Russian keyboard layout and Cyrillic console font in the Arch Live TTY.
# Run before the logging/PTTY wrapper and before any interactive prompts.
loadkeys ru 2>/dev/null || true
setfont cyr-sun16 2>/dev/null || true

umask 022

VERSION="9.0.1"
MAPPER_NAME="aurora_crypt"
MOUNT_ROOT="/mnt"
TOP_MOUNT="/run/aurora-btrfs-top"
SUCCESS=0
CRYPT_OPEN=0
ROOT_DEVICE=""
LOG_FILE=""

RED=$'\033[31m'; GREEN=$'\033[32m'; YELLOW=$'\033[33m'; CYAN=$'\033[36m'; RESET=$'\033[0m'

info() { printf '%s[INFO]%s %s\n' "$CYAN" "$RESET" "$*"; }
ok()   { printf '%s[ OK ]%s %s\n' "$GREEN" "$RESET" "$*"; }
warn() { printf '%s[WARN]%s %s\n' "$YELLOW" "$RESET" "$*" >&2; }
die()  { printf '%s[FAIL]%s %s\n' "$RED" "$RESET" "$*" >&2; exit 1; }

# Keep pacman/makepkg attached to a PTY so progress indicators remain visible.
SELF="$(readlink -f -- "$0")"
if [[ "${AURORA_TTY_WRAPPED:-0}" != "1" ]] && [[ -t 1 ]] && command -v script >/dev/null 2>&1; then
    LOG_FILE="/tmp/aurora-v${VERSION}-$(date +%Y%m%d-%H%M%S).log"
    export AURORA_TTY_WRAPPED=1 AURORA_LOG_FILE="$LOG_FILE"
    exec script -qefc "bash $(printf '%q' "$SELF")" "$LOG_FILE"
fi
LOG_FILE="${AURORA_LOG_FILE:-/tmp/aurora-v${VERSION}-$(date +%Y%m%d-%H%M%S).log}"

cleanup() {
    local rc=$?
    if (( SUCCESS == 0 )); then
        warn "Установка прервана (код $rc). Выполняю размонтирование."
        if mountpoint -q "$MOUNT_ROOT"; then umount -R "$MOUNT_ROOT" 2>/dev/null || true; fi
        if mountpoint -q "$TOP_MOUNT"; then umount "$TOP_MOUNT" 2>/dev/null || true; fi
        if (( CRYPT_OPEN == 1 )); then cryptsetup close "$MAPPER_NAME" 2>/dev/null || true; fi
        warn "Лог: $LOG_FILE"
    fi
}
trap cleanup EXIT

ask_yes_no() {
    local prompt="$1" default="${2:-N}" answer
    if [[ "$default" == "Y" ]]; then
        read -r -p "$prompt [Y/n]: " answer || true
        answer="${answer:-Y}"
    else
        read -r -p "$prompt [y/N]: " answer || true
        answer="${answer:-N}"
    fi
    [[ "$answer" =~ ^([Yy]|[Yy][Ee][Ss]|Д|ДА)$ ]]
}

require_cmds() {
    local cmd
    for cmd in "$@"; do command -v "$cmd" >/dev/null 2>&1 || die "Не найдена команда '$cmd'. Запустите официальный Arch Linux ISO."; done
}

set_pacman_option() {
    local file="$1" key="$2" value="$3"
    if grep -qE "^[[:space:]]*#?[[:space:]]*${key}[[:space:]]*=" "$file"; then
        sed -i -E "s|^[[:space:]]*#?[[:space:]]*${key}[[:space:]]*=.*|${key} = ${value}|" "$file"
    else
        sed -i "/^\[options\]/a ${key} = ${value}" "$file"
    fi
}

record_failure() {
    local file="$1" package="$2"
    mkdir -p "$(dirname "$file")"
    grep -qxF "$package" "$file" 2>/dev/null || printf '%s\n' "$package" >> "$file"
}

install_pacman_group() {
    local label="$1"; shift
    local package
    local -a available=()
    info "Pacman: $label"
    for package in "$@"; do
        if pacman -Si "$package" >/dev/null 2>&1; then
            available+=("$package")
        else
            warn "Пакет '$package' не найден в подключённых репозиториях. Записываю для проверки."
            record_failure /var/log/aurora/pacman-failed.txt "$package"
        fi
    done
    ((${#available[@]})) || return 0
    if pacman -S --needed --noconfirm "${available[@]}"; then
        ok "$label установлена."
        return 0
    fi
    warn "Групповая установка '$label' не прошла; пробую пакеты по одному."
    for package in "${available[@]}"; do
        if pacman -S --needed --noconfirm "$package"; then
            ok "$package"
        else
            warn "Не удалось установить $package."
            record_failure /var/log/aurora/pacman-failed.txt "$package"
        fi
    done
    return 0
}

# -----------------------------------------------------------------------------
# Pre-flight
# -----------------------------------------------------------------------------
[[ "$EUID" -eq 0 ]] || die "Запустите установщик от root: sudo bash aurora-v9.0.sh"
[[ -t 0 && -t 1 ]] || die "Установщик интерактивный: запустите его из терминала Arch Linux Live USB."
# Keep LUKS passphrase input consistent between the Live ISO and first boot.
command -v loadkeys >/dev/null 2>&1 && loadkeys us || true
[[ -d /sys/firmware/efi ]] || die "Live USB загружен не в UEFI. Перезагрузитесь в UEFI-режиме и отключите CSM."
[[ ! -e "$MOUNT_ROOT" || ! -L "$MOUNT_ROOT" ]] || die "$MOUNT_ROOT неожиданно является ссылкой."
mountpoint -q "$MOUNT_ROOT" && die "$MOUNT_ROOT уже смонтирован. Размонтируйте его перед запуском."
require_cmds script lsblk parted partprobe udevadm wipefs mkfs.fat mkfs.btrfs btrfs pacstrap genfstab arch-chroot cryptsetup blkid blockdev curl

info "Aurora v$VERSION — установщик переносной системы на внешний SSD."
info "Лог установки: $LOG_FILE"
info "Проверьте, что Live USB подключён отдельно от целевого SSD."

if command -v timedatectl >/dev/null 2>&1; then timedatectl set-ntp true || true; fi
# Russia-first Arch mirror configuration. Reflector ranks current Russian HTTPS
# mirrors first; known Russian mirrors and global HTTPS mirrors are retained as
# fallbacks so one unavailable regional mirror cannot block installation.
configure_arch_mirrors() {
    local generated="/tmp/aurora-arch-mirrorlist.$$"
    local global_generated="/tmp/aurora-arch-global.$$"
    local count=0
    : > "$generated"
    : > "$global_generated"

    if command -v reflector >/dev/null 2>&1; then
        info "Ищу быстрые и синхронизированные HTTPS-зеркала Arch в России..."
        timeout 55 reflector --country Russia --latest 20 --protocol https \
            --age 24 --completion-percent 95 --sort rate --save "$generated" \
            || warn "Reflector не смог получить российские зеркала; использую резервный список."
        count="$(grep -c '^Server[[:space:]]*=' "$generated" 2>/dev/null || true)"
        if (( count < 2 )); then
            warn "Найдено меньше двух российских зеркал; подбираю международные HTTPS-зеркала."
            timeout 55 reflector --latest 30 --protocol https --age 24 \
                --completion-percent 95 --sort rate --save "$global_generated" || true
        fi
    fi

    {
        echo '# Aurora: Russia-first, HTTPS-only. Reflector results are first.'
        grep '^Server[[:space:]]*=' "$generated" 2>/dev/null || true
        echo '# Russian HTTPS fallbacks.'
        cat <<'RU_ARCH_MIRRORS'
Server = https://mirror.kamtv.ru/archlinux/$repo/os/$arch
Server = https://mirror.nw-sys.ru/archlinux/$repo/os/$arch
Server = https://mirror.cachy-arch.ru/archlinux/$repo/os/$arch
Server = https://mirror.yandex.ru/archlinux/$repo/os/$arch
RU_ARCH_MIRRORS
        echo '# Global HTTPS fallbacks.'
        grep '^Server[[:space:]]*=' "$global_generated" 2>/dev/null || true
        cat <<'GLOBAL_ARCH_MIRRORS'
Server = https://geo.mirror.pkgbuild.com/$repo/os/$arch
Server = https://mirror.rackspace.com/archlinux/$repo/os/$arch
Server = https://mirrors.kernel.org/archlinux/$repo/os/$arch
GLOBAL_ARCH_MIRRORS
    } | awk '!seen[$0]++' > /etc/pacman.d/mirrorlist

    rm -f "$generated" "$global_generated"
    grep -q '^Server[[:space:]]*=' /etc/pacman.d/mirrorlist \
        || die "Не удалось сформировать /etc/pacman.d/mirrorlist."
    info "Порядок Arch-зеркал: быстрые российские → российские fallback → международные HTTPS."
    awk '/^Server[[:space:]]*=/ { print; if (++n == 8) exit }' /etc/pacman.d/mirrorlist
}
configure_arch_mirrors

# Verify Arch mirrors before asking for the destructive disk confirmation.
# If Russia-first endpoints fail, retry using a freshly ranked global HTTPS list.
info "Проверяю доступность зеркал Arch до разметки SSD..."
if ! pacman -Syy --noconfirm; then
    warn "Российский список не прошёл синхронизацию. Переключаюсь на международные HTTPS-зеркала."
    global_retry="/tmp/aurora-arch-global-retry.$$"
    : > "$global_retry"
    if command -v reflector >/dev/null 2>&1; then
        timeout 55 reflector --latest 40 --protocol https --age 48 \
            --completion-percent 90 --sort rate --save "$global_retry" || true
    fi
    {
        echo '# Aurora fallback: globally ranked HTTPS mirrors.'
        grep '^Server[[:space:]]*=' "$global_retry" 2>/dev/null || true
        cat <<'GLOBAL_RETRY_MIRRORS'
Server = https://geo.mirror.pkgbuild.com/$repo/os/$arch
Server = https://mirror.rackspace.com/archlinux/$repo/os/$arch
Server = https://mirrors.kernel.org/archlinux/$repo/os/$arch
GLOBAL_RETRY_MIRRORS
    } | awk '!seen[$0]++' > /etc/pacman.d/mirrorlist
    rm -f "$global_retry"
    pacman -Syy --noconfirm || die "Не удалось синхронизировать Arch-репозитории ни через российские, ни через международные зеркала. SSD ещё не размечался. Проверьте сеть и повторите запуск."
fi

set_pacman_flag() {
    local file="$1" flag="$2"
    if grep -qE "^[[:space:]]*#?[[:space:]]*${flag}([[:space:]]|$)" "$file"; then
        sed -i -E "s/^[[:space:]]*#[[:space:]]*(${flag})([[:space:]]*).*$/\1/" "$file"
    else
        sed -i "/^\[options\]/a ${flag}" "$file"
    fi
}
set_pacman_flag /etc/pacman.conf Color
set_pacman_flag /etc/pacman.conf VerbosePkgLists
set_pacman_option /etc/pacman.conf ParallelDownloads 10
set_pacman_flag /etc/pacman.conf CheckSpace

info "Доступные физические диски:"
lsblk -dpno NAME,SIZE,MODEL,TRAN,TYPE | awk '$5 == "disk" {print}'
printf '\n'
read -r -p "Целевой диск (например /dev/sda или /dev/nvme0n1): " DISK_INPUT
[[ -n "$DISK_INPUT" ]] || die "Диск не указан."
if [[ "$DISK_INPUT" == /dev/* ]]; then DISK="$DISK_INPUT"; else DISK="/dev/$DISK_INPUT"; fi
DISK="$(readlink -f -- "$DISK")"
[[ -b "$DISK" ]] || die "Устройство $DISK не найдено."
[[ "$(lsblk -dnro TYPE "$DISK")" == "disk" ]] || die "$DISK не является целым физическим диском. Выберите диск, а не раздел."
[[ "$(blockdev --getro "$DISK")" == "0" ]] || die "$DISK доступен только для чтения."
if lsblk -nrpo MOUNTPOINT "$DISK" | grep -q '[^[:space:]]'; then
    lsblk -o NAME,SIZE,FSTYPE,MOUNTPOINTS "$DISK"
    die "На выбранном диске есть смонтированные разделы. Размонтируйте их и запустите установщик снова."
fi

DISK_SIZE_BYTES="$(blockdev --getsize64 "$DISK")"
DISK_SIZE_GIB=$((DISK_SIZE_BYTES / 1024 / 1024 / 1024))
(( DISK_SIZE_GIB >= 64 )) || warn "Диск меньше 64 GiB. Для KDE, Steam, CUDA и игр рекомендуется SSD от 256 GiB."
DISK_TRAN="$(lsblk -dnro TRAN "$DISK" | xargs || true)"
if [[ "$DISK_TRAN" != "usb" ]]; then
    warn "lsblk не определяет $DISK как USB-диск (TRAN='$DISK_TRAN'). Проверьте модель и убедитесь, что выбран ARDOR USB-бокс."
fi
info "Выбранный диск:"
lsblk -o NAME,SIZE,MODEL,TRAN,TYPE "$DISK"
printf '\n'
warn "ВНИМАНИЕ: будут удалены таблица разделов, файловые системы и ВСЕ данные на $DISK."
read -r -p "Для подтверждения введи точно: ERASE $DISK : " ERASE_CONFIRM
[[ "$ERASE_CONFIRM" == "ERASE $DISK" ]] || die "Подтверждение не совпало. Ничего не изменено."

read -r -p "Имя пользователя (латиница, например gamer): " USERNAME
[[ "$USERNAME" =~ ^[a-z_][a-z0-9_-]*$ ]] || die "Некорректное имя пользователя."
(( ${#USERNAME} <= 32 )) || die "Имя пользователя длиннее 32 символов."
read -r -p "Часовой пояс [Europe/Helsinki]: " TIMEZONE
TIMEZONE="${TIMEZONE:-Europe/Helsinki}"
[[ -e "/usr/share/zoneinfo/$TIMEZONE" ]] || die "Неизвестный часовой пояс: $TIMEZONE"

read -r -s -p "Пароль пользователя $USERNAME: " USER_PASS; printf '\n'
[[ -n "$USER_PASS" ]] || die "Пароль пользователя не может быть пустым."
read -r -s -p "Повтори пароль пользователя: " USER_PASS2; printf '\n'
[[ "$USER_PASS" == "$USER_PASS2" ]] || die "Пароли пользователя не совпадают."
read -r -s -p "Пароль root: " ROOT_PASS; printf '\n'
[[ -n "$ROOT_PASS" ]] || die "Пароль root не может быть пустым."
read -r -s -p "Повтори пароль root: " ROOT_PASS2; printf '\n'
[[ "$ROOT_PASS" == "$ROOT_PASS2" ]] || die "Пароли root не совпадают."
unset USER_PASS2 ROOT_PASS2

ENCRYPT_ROOT=0
if ask_yes_no "Включить LUKS2-шифрование корневого раздела и /home?" N; then ENCRYPT_ROOT=1; fi
PROFILE_GAMING=0; PROFILE_VR=0; PROFILE_CREATOR=0; PROFILE_EXTRAS=0
if ask_yes_no "Установить игровой профиль (Steam, Wine, Lutris, MangoHud, PortProton)?" Y; then PROFILE_GAMING=1; fi
if ask_yes_no "Установить VR-профиль (WiVRn для PCVR/Pico 4, OpenXR-совместимость)?" Y; then PROFILE_VR=1; fi
if ask_yes_no "Установить Creator-профиль (OBS, Kdenlive, VLC, DaVinci Resolve при наличии архива)?" Y; then PROFILE_CREATOR=1; fi
if ask_yes_no "Установить дополнительные программы (Discord, Telegram, офис/архиваторы)?" Y; then PROFILE_EXTRAS=1; fi

printf '\n'
info "План установки:"
printf '  Диск:              %s (%s GiB)\n' "$DISK" "$DISK_SIZE_GIB"
printf '  Пользователь:      %s\n' "$USERNAME"
printf '  Часовой пояс:      %s\n' "$TIMEZONE"
printf '  LUKS2:             %s\n' "$([[ $ENCRYPT_ROOT -eq 1 ]] && echo ВКЛЮЧЕНО || echo выключено)"
printf '  GPU:               NVIDIA + AMD + Intel userspace\n'
printf '  Kernel:            CachyOS linux-cachyos (x86_64 generic) + Arch linux fallback\n'
printf '  AUR build jobs:    10 (MAKEFLAGS=-j10); pacman downloads: 10\n'
printf '  Профили:           Gaming=%s VR=%s Creator=%s Extras=%s\n' "$PROFILE_GAMING" "$PROFILE_VR" "$PROFILE_CREATOR" "$PROFILE_EXTRAS"
warn "Secure Boot должен быть отключён (либо GRUB/kernel нужно отдельно подписывать)."
warn "При LUKS2 раздел /boot (EFI) останется незашифрованным: там лежат GRUB, ядра и initramfs."
read -r -p "Начать разметку и установку? Введи START: " START_CONFIRM
[[ "$START_CONFIRM" == "START" ]] || die "Отменено до разметки диска."

# -----------------------------------------------------------------------------
# Partitioning and filesystems
# -----------------------------------------------------------------------------
info "Очищаю сигнатуры и создаю GPT..."
wipefs --all --force "$DISK"
parted --script "$DISK" mklabel gpt
# 2 GiB ESP mounted at /boot: needed for portable GRUB and encrypted-root boot.
parted --script "$DISK" mkpart AURORA_EFI fat32 1MiB 2049MiB
parted --script "$DISK" set 1 esp on
parted --script "$DISK" mkpart AURORA_ROOT btrfs 2049MiB 100%
partprobe "$DISK" || true
udevadm settle
sleep 2
mapfile -t PARTITIONS < <(lsblk -nrpo NAME,TYPE "$DISK" | awk '$2 == "part" {print $1}')
((${#PARTITIONS[@]} == 2)) || die "Не удалось определить два созданных раздела на $DISK."
PART_EFI="${PARTITIONS[0]}"
PART_ROOT="${PARTITIONS[1]}"

mkfs.fat -F 32 -n AURORA_EFI "$PART_EFI"
if (( ENCRYPT_ROOT == 1 )); then
    info "Создаю LUKS2. Cryptsetup попросит ввести и подтвердить пароль шифрования."
    cryptsetup luksFormat --type luks2 --label AURORA_LUKS "$PART_ROOT"
    cryptsetup open "$PART_ROOT" "$MAPPER_NAME"
    CRYPT_OPEN=1
    ROOT_DEVICE="/dev/mapper/$MAPPER_NAME"
else
    ROOT_DEVICE="$PART_ROOT"
fi
mkfs.btrfs --force --label AURORA_ROOT "$ROOT_DEVICE"
ROOT_BTRFS_UUID="$(blkid -s UUID -o value "$ROOT_DEVICE")"
if (( ENCRYPT_ROOT == 1 )); then LUKS_UUID="$(cryptsetup luksUUID "$PART_ROOT")"; fi

mkdir -p "$TOP_MOUNT" "$MOUNT_ROOT"
mount -o noatime,compress=zstd:3 "$ROOT_DEVICE" "$TOP_MOUNT"
for subvol in @ @home @snapshots @var_log @var_cache; do
    btrfs subvolume create "$TOP_MOUNT/$subvol"
done
umount "$TOP_MOUNT"

BTRFS_OPTS="noatime,compress=zstd:3"
mount -o "$BTRFS_OPTS,subvol=@" "$ROOT_DEVICE" "$MOUNT_ROOT"
mkdir -p "$MOUNT_ROOT"/{home,var/log,var/cache,boot}
mount -o "$BTRFS_OPTS,subvol=@home" "$ROOT_DEVICE" "$MOUNT_ROOT/home"
mount -o "$BTRFS_OPTS,subvol=@var_log" "$ROOT_DEVICE" "$MOUNT_ROOT/var/log"
mount -o "$BTRFS_OPTS,subvol=@var_cache" "$ROOT_DEVICE" "$MOUNT_ROOT/var/cache"
mount "$PART_EFI" "$MOUNT_ROOT/boot"

# -----------------------------------------------------------------------------
# Minimal bootable Arch base
# -----------------------------------------------------------------------------
info "Устанавливаю базовую систему Arch Linux..."
pacstrap -K "$MOUNT_ROOT" \
    base base-devel \
    linux linux-headers linux-firmware amd-ucode intel-ucode \
    mkinitcpio btrfs-progs cryptsetup dosfstools \
    grub efibootmgr sudo networkmanager wpa_supplicant bluez bluez-utils \
    zsh git curl wget reflector nano vim dkms \
    terminus-font

# -----------------------------------------------------------------------------
# Target configuration + profile installer
# -----------------------------------------------------------------------------
cat > "$MOUNT_ROOT/root/aurora-chroot.sh" <<'CHROOT_SCRIPT'
#!/usr/bin/env bash
set -Eeuo pipefail

info() { printf '\033[36m[INFO]\033[0m %s\n' "$*"; }
ok() { printf '\033[32m[ OK ]\033[0m %s\n' "$*"; }
warn() { printf '\033[33m[WARN]\033[0m %s\n' "$*" >&2; }
die() { printf '\033[31m[FAIL]\033[0m %s\n' "$*" >&2; exit 1; }

: "${AURORA_USER:?}"
: "${AURORA_TZ:?}"
: "${AURORA_ROOT_DEVICE:?}"
: "${AURORA_ROOT_UUID:?}"
: "${AURORA_ENCRYPTED:?}"
: "${AURORA_PROFILE_GAMING:?}"
: "${AURORA_PROFILE_VR:?}"
: "${AURORA_PROFILE_CREATOR:?}"
: "${AURORA_PROFILE_EXTRAS:?}"

FAILED_PACMAN="/var/log/aurora/pacman-failed.txt"
FAILED_AUR="/var/log/aurora/aur-failed.txt"
mkdir -p /var/log/aurora
: > "$FAILED_PACMAN"
: > "$FAILED_AUR"

record_failure() {
    local file="$1" pkg="$2"
    grep -qxF "$pkg" "$file" 2>/dev/null || printf '%s\n' "$pkg" >> "$file"
}

install_group() {
    local label="$1"; shift
    local pkg
    local -a available=()
    info "Pacman: $label"
    for pkg in "$@"; do
        if pacman -Si "$pkg" >/dev/null 2>&1; then
            available+=("$pkg")
        else
            warn "Пакет $pkg не найден в репозиториях; записан для ручной проверки."
            record_failure "$FAILED_PACMAN" "$pkg"
        fi
    done
    ((${#available[@]})) || return 0
    if pacman -S --needed --noconfirm "${available[@]}"; then
        ok "$label"
        return 0
    fi
    warn "Групповая транзакция '$label' не прошла; повторяю пакеты по одному."
    for pkg in "${available[@]}"; do
        if pacman -S --needed --noconfirm "$pkg"; then
            ok "$pkg"
        else
            warn "Пакет не установлен: $pkg"
            record_failure "$FAILED_PACMAN" "$pkg"
        fi
    done
}

# Multilib for Steam and 32-bit Vulkan/OpenGL libraries.
if ! grep -q '^\[multilib\]' /etc/pacman.conf; then
    sed -i '/^#\[multilib\]/,/^#Include/ s/^#//' /etc/pacman.conf
fi
grep -q '^\[multilib\]' /etc/pacman.conf || die "Не удалось включить multilib."

# Keep package downloads parallel, but keep pacman transactions serialized.
if grep -qE '^[[:space:]]*#?[[:space:]]*ParallelDownloads[[:space:]]*=' /etc/pacman.conf; then
    sed -i -E 's/^[[:space:]]*#?[[:space:]]*ParallelDownloads[[:space:]]*=.*/ParallelDownloads = 10/' /etc/pacman.conf
else
    sed -i '/^\[options\]/a ParallelDownloads = 10' /etc/pacman.conf
fi
for opt in Color VerbosePkgLists CheckSpace; do
    if grep -qE "^[[:space:]]*#[[:space:]]*${opt}([[:space:]]|$)" /etc/pacman.conf; then
        sed -i -E "s/^[[:space:]]*#[[:space:]]*(${opt})([[:space:]]*).*$/\1/" /etc/pacman.conf
    elif ! grep -qE "^[[:space:]]*${opt}([[:space:]]|$)" /etc/pacman.conf; then
        sed -i "/^\[options\]/a ${opt}" /etc/pacman.conf
    fi
done

# Locale, clock, console, hostname.
ln -sf "/usr/share/zoneinfo/$AURORA_TZ" /etc/localtime
hwclock --systohc || true
sed -i -E 's/^#(ru_RU.UTF-8 UTF-8)/\1/' /etc/locale.gen
sed -i -E 's/^#(en_US.UTF-8 UTF-8)/\1/' /etc/locale.gen
locale-gen
cat > /etc/locale.conf <<'LOCALE'
LANG=ru_RU.UTF-8
LC_TIME=ru_RU.UTF-8
LOCALE
cat > /etc/vconsole.conf <<'VCONSOLE'
# US layout is intentional: it matches the Live ISO during LUKS setup.
KEYMAP=us
FONT=ter-v16n
VCONSOLE
echo 'aurora-portable' > /etc/hostname
cat > /etc/hosts <<'HOSTS'
127.0.0.1 localhost
::1       localhost
127.0.1.1 aurora-portable.localdomain aurora-portable
HOSTS

# User and sudo.
if ! id "$AURORA_USER" >/dev/null 2>&1; then
    useradd --create-home --groups wheel --shell /usr/bin/zsh "$AURORA_USER"
fi
groupadd --force input
usermod -aG input "$AURORA_USER"
cat > /etc/udev/rules.d/99-aurora-uinput.rules <<'UINPUT_RULE'
KERNEL=="uinput", GROUP="input", MODE="0660", OPTIONS+="static_node=uinput"
UINPUT_RULE
printf 'uinput\n' > /etc/modules-load.d/aurora-uinput.conf
printf '%%wheel ALL=(ALL:ALL) ALL\n' > /etc/sudoers.d/10-wheel
chmod 440 /etc/sudoers.d/10-wheel
visudo -c >/dev/null

# Universal systemd-based initramfs: no autodetect, so USB/NVMe controllers
# are not pruned according to the machine used for installation. sd-encrypt
# is used for LUKS2 and rd.luks.name is passed by GRUB.
if [[ "$AURORA_ENCRYPTED" == "1" ]]; then
    sed -i -E 's/^HOOKS=.*/HOOKS=(base systemd microcode modconf keyboard sd-vconsole block sd-encrypt filesystems fsck)/' /etc/mkinitcpio.conf
else
    sed -i -E 's/^HOOKS=.*/HOOKS=(base systemd microcode modconf keyboard sd-vconsole block filesystems fsck)/' /etc/mkinitcpio.conf
fi
sed -i -E 's/^MODULES=.*/MODULES=(xhci_pci xhci_hcd ehci_pci ehci_hcd usb_storage uas nvme nvme_core)/' /etc/mkinitcpio.conf
sed -i -E 's/^COMPRESSION=.*/COMPRESSION="zstd"/' /etc/mkinitcpio.conf

# Configure only CachyOS x86_64 (generic) repository. The upstream helper
# auto-selects CPU-specific tiers and installs the CachyOS pacman fork; both
# behaviors are deliberately avoided for this portable Arch installation.
info "Подключаю только универсальный CachyOS x86_64 repository..."
if ! pacman-key --recv-keys F3B607488DB35A47 --keyserver hkps://keyserver.ubuntu.com; then
    warn "Основной OpenPGP keyserver недоступен; пробую резервный keyserver."
    pacman-key --recv-keys F3B607488DB35A47 --keyserver hkps://keys.openpgp.org \
        || die "Не удалось получить ключ подписи CachyOS."
fi
pacman-key --lsign-key F3B607488DB35A47

# Download CachyOS bootstrap packages from several mirrors instead of relying
# on mirror.cachyos.org as a single point of failure. Package versions follow
# the current official CachyOS manual installation instructions.
CACHY_BOOTSTRAP_DIR="/tmp/aurora-cachyos-bootstrap"
mkdir -p "$CACHY_BOOTSTRAP_DIR"
CACHY_BOOTSTRAP_MIRRORS=(
    "https://wan.metrosg.ru/cachyos/repo/x86_64/cachyos"
    "https://us.cachyos.org/repo/x86_64/cachyos"
    "https://mirror.krfoss.org/cachyos/repo/x86_64/cachyos"
    "https://mirror.limda.net/cachy/repo/x86_64/cachyos"
    "https://mirror.pileus.kr/cachyos/repo/x86_64/cachyos"
    "https://mirror.rosely.me/cachyos/repo/x86_64/cachyos"
    "https://mirrors.logal.dev/cachyos/repo/x86_64/cachyos"
    "https://mirror.cachyos.org/repo/x86_64/cachyos"
)
download_cachy_bootstrap() {
    local filename="$1" base
    for base in "${CACHY_BOOTSTRAP_MIRRORS[@]}"; do
        info "Загружаю $filename с $base ..."
        if curl --fail --location --silent --show-error \
            --connect-timeout 12 --max-time 180 --retry 1 \
            "$base/$filename" -o "$CACHY_BOOTSTRAP_DIR/$filename"; then
            return 0
        fi
        warn "Зеркало $base не отдало $filename; переключаюсь на следующее."
        rm -f "$CACHY_BOOTSTRAP_DIR/$filename"
    done
    return 1
}
download_cachy_bootstrap cachyos-keyring-20240331-1-any.pkg.tar.zst \
    || die "Не удалось скачать cachyos-keyring ни с одного зеркала."
download_cachy_bootstrap cachyos-mirrorlist-27-1-any.pkg.tar.zst \
    || die "Не удалось скачать cachyos-mirrorlist ни с одного зеркала."
pacman -U --noconfirm \
    "$CACHY_BOOTSTRAP_DIR/cachyos-keyring-20240331-1-any.pkg.tar.zst" \
    "$CACHY_BOOTSTRAP_DIR/cachyos-mirrorlist-27-1-any.pkg.tar.zst"
rm -rf "$CACHY_BOOTSTRAP_DIR"

if grep -qE '^[[:space:]]*#?[[:space:]]*Architecture[[:space:]]*=' /etc/pacman.conf; then
    sed -i -E 's/^[[:space:]]*#?[[:space:]]*Architecture[[:space:]]*=.*/Architecture = x86_64/' /etc/pacman.conf
else
    sed -i '/^\[options\]/a Architecture = x86_64' /etc/pacman.conf
fi
if ! grep -q '^\[cachyos\]' /etc/pacman.conf; then
    cat >> /etc/pacman.conf <<'CACHY_REPO'

# Aurora: generic x86_64 kernel repository only; no v3/v4/znver repositories.
[cachyos]
Include = /etc/pacman.d/cachyos-mirrorlist
CACHY_REPO
fi

# Russia-first CachyOS mirrors. wan.metrosg.ru is currently reported healthy;
# healthy international mirrors follow, then partially synced Russian mirrors.
cat > /etc/pacman.d/cachyos-mirrorlist <<'CACHY_MIRRORS'
# Aurora Russia-first CachyOS mirror order.
Server = https://wan.metrosg.ru/cachyos/repo/$arch/$repo
# International mirrors currently reported healthy by CachyOS mirror dashboard.
Server = https://us.cachyos.org/repo/$arch/$repo
Server = https://mirror.krfoss.org/cachyos/repo/$arch/$repo
Server = https://mirror.limda.net/cachy/repo/$arch/$repo
Server = https://mirror.pileus.kr/cachyos/repo/$arch/$repo
Server = https://mirror.rosely.me/cachyos/repo/$arch/$repo
Server = https://mirrors.logal.dev/cachyos/repo/$arch/$repo
# Russian mirrors reported partially synced; keep only as last-resort fallback.
Server = https://archlinux.gay/cachy/repo/$arch/$repo
Server = https://mirror.cachy-arch.ru/cachyos/repo/$arch/$repo
CACHY_MIRRORS

pacman -Syy --noconfirm
pacman -Syu --noconfirm

if ! pacman -Si cachyos/linux-cachyos >/dev/null 2>&1; then
    die "linux-cachyos не найден в базовом CachyOS x86_64 repo. Установка остановлена; Arch linux остаётся резервным ядром."
fi
install_group "CachyOS generic kernel" cachyos/linux-cachyos cachyos/linux-cachyos-headers
pacman -Q linux-cachyos >/dev/null 2>&1 || die "Критично: linux-cachyos не установлен."

# GPU userspace for all three vendors. NVIDIA open kernel modules support
# Turing and newer; this includes the user's RTX 4060 (Ada).
install_group "GPU — NVIDIA + AMD + Intel" \
    dkms nvidia-open-dkms nvidia-utils lib32-nvidia-utils nvidia-settings nvidia-prime \
    opencl-nvidia cuda \
    mesa lib32-mesa vulkan-icd-loader lib32-vulkan-icd-loader vulkan-tools \
    vulkan-radeon lib32-vulkan-radeon vulkan-intel lib32-vulkan-intel \
    libva-mesa-driver intel-media-driver

# KDE Plasma Wayland, audio, Bluetooth, networking and Zsh ecosystem.
install_group "KDE Plasma + system" \
    plasma-meta sddm konsole dolphin ark kate systemsettings plasma-nm bluedevil \
    networkmanager bluez bluez-utils avahi \
    pipewire pipewire-audio pipewire-alsa pipewire-pulse pipewire-jack lib32-pipewire wireplumber pavucontrol \
    xdg-desktop-portal xdg-desktop-portal-kde xorg-xwayland qt6-wayland \
    noto-fonts noto-fonts-cjk noto-fonts-emoji ttf-liberation ttf-dejavu \
    zsh zsh-completions zsh-autosuggestions zsh-syntax-highlighting \
    snapper snap-pac grub-btrfs inotify-tools btrfs-assistant \
    fzf fastfetch htop unzip p7zip unrar gvfs gvfs-mtp udisks2 sshfs zram-generator

# Portable swap without a Btrfs swapfile: compressed RAM swap, sized to
# half of installed RAM but capped at 8 GiB. This is not hibernation storage.
mkdir -p /etc/systemd
cat > /etc/systemd/zram-generator.conf <<'ZRAM_CONF'
[zram0]
zram-size = min(ram / 2, 8192)
compression-algorithm = zstd
ZRAM_CONF

# Install Oh My Zsh as the target user; no root-owned shell configuration.
USER_HOME="/home/$AURORA_USER"
if [[ ! -d "$USER_HOME/.oh-my-zsh" ]]; then
    if ! runuser -u "$AURORA_USER" -- git clone --depth=1 https://github.com/ohmyzsh/ohmyzsh.git "$USER_HOME/.oh-my-zsh"; then
        warn "Oh My Zsh не удалось скачать. Zsh и пакетные плагины останутся доступными без framework."
    fi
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
if [[ -d "$USER_HOME/.oh-my-zsh" ]]; then chown -R "$AURORA_USER:$AURORA_USER" "$USER_HOME/.oh-my-zsh"; fi

# KDE default keyboard layouts for the first login.
if command -v kwriteconfig6 >/dev/null 2>&1; then
    runuser -u "$AURORA_USER" -- env HOME="$USER_HOME" kwriteconfig6 --file kxkbrc --group Layout --key LayoutList 'us,ru' || true
    runuser -u "$AURORA_USER" -- env HOME="$USER_HOME" kwriteconfig6 --file kxkbrc --group Layout --key Use true || true
    runuser -u "$AURORA_USER" -- env HOME="$USER_HOME" kwriteconfig6 --file kxkbrc --group Layout --key Options 'grp:alt_shift_toggle' || true
    runuser -u "$AURORA_USER" -- env HOME="$USER_HOME" kwriteconfig6 --file plasma-localerc --group Translations --key LANGUAGE 'ru:en_US' || true
fi

# Gaming profile.
if [[ "$AURORA_PROFILE_GAMING" == "1" ]]; then
    install_group "Gaming" \
        steam gamemode lib32-gamemode mangohud lib32-mangohud gamescope \
        lutris wine wine-mono wine-gecko winetricks protontricks \
        vulkan-tools
fi

# VR host stack for WiVRn. The dashboard should register/select its runtime
# through its own setup wizard; do not hard-code an active_runtime.json path.
if [[ "$AURORA_PROFILE_VR" == "1" ]]; then
    install_group "VR base dependencies" \
        libusb libxkbcommon pipewire wireplumber vulkan-icd-loader openxr
fi

# Creator profile. DaVinci Resolve is proprietary; the AUR recipe needs the
# vendor archive obtained by the user from Blackmagic Design.
if [[ "$AURORA_PROFILE_CREATOR" == "1" ]]; then
    install_group "Creator" obs-studio vlc kdenlive audacity ffmpeg fuse2 libxcrypt-compat
fi

if [[ "$AURORA_PROFILE_EXTRAS" == "1" ]]; then
    install_group "Дополнительные приложения" discord telegram-desktop firefox flatpak
fi

# Pacman transactions are serialized by design. Ten is the parallel download
# count; MAKEFLAGS provides up to ten compile jobs to each AUR build.
export MAKEFLAGS="-j10"
export CMAKE_BUILD_PARALLEL_LEVEL=10
export CARGO_BUILD_JOBS=10

needs_aur=0
[[ "$AURORA_PROFILE_GAMING" == "1" || "$AURORA_PROFILE_VR" == "1" || "$AURORA_PROFILE_CREATOR" == "1" || "$AURORA_PROFILE_EXTRAS" == "1" ]] && needs_aur=1
if (( needs_aur == 1 )); then
    info "Устанавливаю yay-bin из AUR (от имени обычного пользователя)."
    tmp_yay="/tmp/aurora-yay-bin"
    rm -rf "$tmp_yay"
    if git clone https://aur.archlinux.org/yay-bin.git "$tmp_yay"; then
        chown -R "$AURORA_USER:$AURORA_USER" "$tmp_yay"
        if ! runuser -u "$AURORA_USER" -- env HOME="$USER_HOME" MAKEFLAGS="-j10" bash -c 'cd /tmp/aurora-yay-bin && makepkg -si'; then
            warn "Не удалось собрать yay-bin. AUR-пакеты будут пропущены; установите yay вручную после первого запуска."
            record_failure "$FAILED_AUR" yay-bin
        fi
    else
        warn "Не удалось клонировать yay-bin из AUR. AUR-пакеты будут пропущены."
        record_failure "$FAILED_AUR" yay-bin
    fi
fi

aur_install_group() {
    local label="$1"; shift
    local pkg
    local -a available=()
    if ! command -v yay >/dev/null 2>&1; then
        warn "yay не найден; AUR-профиль пропущен."
        for pkg in "$@"; do record_failure "$FAILED_AUR" "$pkg"; done
        return 0
    fi
    for pkg in "$@"; do
        if runuser -u "$AURORA_USER" -- env HOME="$USER_HOME" yay -Si "$pkg" >/dev/null 2>&1; then
            available+=("$pkg")
        else
            warn "AUR-пакет '$pkg' не найден или недоступен. Записываю для повторной проверки."
            record_failure "$FAILED_AUR" "$pkg"
        fi
    done
    ((${#available[@]})) || return 0
    printf '\nAUR-профиль %s. Пакеты: %s\n' "$label" "${available[*]}"
    warn "AUR — сторонние PKGBUILD. Просматривайте изменения/скрипты перед подтверждением сборки."
    if runuser -u "$AURORA_USER" -- env HOME="$USER_HOME" MAKEFLAGS="-j10" CMAKE_BUILD_PARALLEL_LEVEL=10 CARGO_BUILD_JOBS=10 yay -S --needed --editmenu "${available[@]}"; then
        ok "AUR: $label"
        return 0
    fi
    warn "Групповая сборка AUR '$label' не прошла; пробую по одному."
    for pkg in "${available[@]}"; do
        if runuser -u "$AURORA_USER" -- env HOME="$USER_HOME" MAKEFLAGS="-j10" CMAKE_BUILD_PARALLEL_LEVEL=10 CARGO_BUILD_JOBS=10 yay -S --needed --editmenu "$pkg"; then
            ok "AUR: $pkg"
        else
            warn "Не удалось установить AUR-пакет $pkg."
            record_failure "$FAILED_AUR" "$pkg"
        fi
    done
}

if [[ "$AURORA_PROFILE_GAMING" == "1" ]]; then
    aur_install_group "Gaming" portproton protonup-qt
fi
if [[ "$AURORA_PROFILE_VR" == "1" ]]; then
    aur_install_group "WiVRn / Pico VR" wivrn-server wivrn-dashboard xrizer-git
fi
if [[ "$AURORA_PROFILE_EXTRAS" == "1" ]]; then
    aur_install_group "Waywallen — динамические обои KDE" waywallen plasma-wallpaper-waywallen lito
fi

if [[ "$AURORA_PROFILE_CREATOR" == "1" ]]; then
    # The current ArchWiki/AUR procedure requires the vendor ZIP beside the
    # PKGBUILD. Match its exact pkgver rather than guessing a filename.
    DAVINCI_BUILD_DIR="$USER_HOME/.cache/yay/davinci-resolve"
    install -d -m 755 -o "$AURORA_USER" -g "$AURORA_USER" "$USER_HOME/.cache/yay"
    if [[ ! -d "$DAVINCI_BUILD_DIR/.git" ]]; then
        runuser -u "$AURORA_USER" -- env HOME="$USER_HOME" git clone --depth=1 https://aur.archlinux.org/davinci-resolve.git "$DAVINCI_BUILD_DIR" || true
    else
        runuser -u "$AURORA_USER" -- env HOME="$USER_HOME" git -C "$DAVINCI_BUILD_DIR" pull --ff-only || true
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
if [[ ! -d "$AUR_DIR/.git" ]]; then
    git clone --depth=1 https://aur.archlinux.org/davinci-resolve.git "$AUR_DIR"
else
    git -C "$AUR_DIR" pull --ff-only
fi
PKGVER="$(sed -n -E 's/^pkgver=([^#]+)$/\1/p' "$AUR_DIR/PKGBUILD" | head -n1 | tr -d '"' | xargs)"
[[ -n "$PKGVER" ]] || { echo "Не удалось определить pkgver в PKGBUILD." >&2; exit 1; }
ARCHIVE="$HOME/Downloads/DaVinci_Resolve_${PKGVER}_Linux.zip"
[[ -s "$ARCHIVE" ]] || { echo "Скачайте официальный DaVinci_Resolve_${PKGVER}_Linux.zip с сайта Blackmagic Design в ~/Downloads." >&2; exit 1; }
cp -- "$ARCHIVE" "$AUR_DIR/"
cd "$AUR_DIR"
MAKEFLAGS="-j10" CMAKE_BUILD_PARALLEL_LEVEL=10 makepkg -si
DAVINCI_HELPER
    chmod 755 "$USER_HOME/install-davinci-resolve.sh"
    chown "$AURORA_USER:$AURORA_USER" "$USER_HOME/install-davinci-resolve.sh"
    if [[ -n "$DAVINCI_PKGVER" && -f "$DAVINCI_ARCHIVE" ]]; then
        cp -- "$DAVINCI_ARCHIVE" "$DAVINCI_BUILD_DIR/"
        chown "$AURORA_USER:$AURORA_USER" "$DAVINCI_BUILD_DIR/$(basename "$DAVINCI_ARCHIVE")"
        aur_install_group "DaVinci Resolve" davinci-resolve
    else
        info "DaVinci Resolve отложен: после первого входа скачайте официальный ZIP с сайта Blackmagic Design в ~/Downloads и запустите: ~/install-davinci-resolve.sh (ожидаемая версия PKGBUILD: ${DAVINCI_PKGVER:-будет определена скриптом})."
    fi
fi

# Snapper: create its config first, then replace the automatically-created
# nested .snapshots subvolume with the pre-created top-level @snapshots.
info "Настраиваю Snapper и отдельный Btrfs subvolume @snapshots..."
snapper -c root create-config / || die "Не удалось создать Snapper root config."
btrfs subvolume delete /.snapshots
mkdir -p /.snapshots
mount -o noatime,compress=zstd:3,subvol=@snapshots "$AURORA_ROOT_DEVICE" /.snapshots
chmod 750 /.snapshots
snapper -c root set-config \
    "ALLOW_USERS=$AURORA_USER" "SYNC_ACL=yes" \
    "TIMELINE_CREATE=yes" "TIMELINE_CLEANUP=yes" \
    "NUMBER_CLEANUP=yes" "NUMBER_LIMIT=10" "NUMBER_LIMIT_IMPORTANT=5" \
    "TIMELINE_LIMIT_HOURLY=5" "TIMELINE_LIMIT_DAILY=7" \
    "TIMELINE_LIMIT_WEEKLY=4" "TIMELINE_LIMIT_MONTHLY=6" "TIMELINE_LIMIT_YEARLY=0"

# OpenXR: WiVRn dashboard manages active runtime selection. Never write a
# speculative library_path; the path varies with the package build.
mkdir -p /etc/environment.d
cat > /etc/environment.d/90-aurora-openxr.conf <<'OPENXR_ENV'
# Steam/Pressure Vessel can import runtimes registered by the host system.
PRESSURE_VESSEL_IMPORT_OPENXR_1_RUNTIMES=1
OPENXR_ENV

# GRUB kernel parameters. /boot is the unencrypted ESP, so GRUB never has to
# unlock LUKS; initramfs unlocks the root filesystem once during boot.
if [[ "$AURORA_ENCRYPTED" == "1" ]]; then
    KERNEL_CMDLINE="rd.luks.name=$AURORA_LUKS_UUID=$AURORA_MAPPER root=/dev/mapper/$AURORA_MAPPER rootfstype=btrfs rootflags=subvol=@ rootwait"
else
    KERNEL_CMDLINE="root=UUID=$AURORA_ROOT_UUID rootfstype=btrfs rootflags=subvol=@ rootwait"
fi
set_grub_var() {
    local key="$1" value="$2"
    if grep -q "^${key}=" /etc/default/grub; then
        sed -i "s|^${key}=.*|${key}=\"${value}\"|" /etc/default/grub
    else
        printf '%s="%s"\n' "$key" "$value" >> /etc/default/grub
    fi
}
set_grub_var GRUB_CMDLINE_LINUX "$KERNEL_CMDLINE"
set_grub_var GRUB_CMDLINE_LINUX_DEFAULT "quiet loglevel=3 nvidia_drm.modeset=1"
set_grub_var GRUB_TIMEOUT 5
set_grub_var GRUB_TIMEOUT_STYLE menu
set_grub_var GRUB_DISABLE_OS_PROBER true

# A simple retry script for failed official/AUR packages.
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
        echo "[$kind] Повтор: $pkg"
        if [[ "$kind" == "Pacman" ]]; then
            pacman -S --needed "$pkg" || echo "$pkg" >> "${file}.new"
        else
            if ! command -v yay >/dev/null 2>&1; then
                echo "$pkg" >> "${file}.new"
            elif ! runuser -u "$TARGET_USER" -- env HOME="/home/$TARGET_USER" MAKEFLAGS="-j10" yay -S --needed --editmenu "$pkg"; then
                echo "$pkg" >> "${file}.new"
            fi
        fi
    done
    mv "${file}.new" "$file"
}
retry_file "$PACMAN_FILE" Pacman
retry_file "$AUR_FILE" AUR
echo "Готово. Остатки ошибок: $PACMAN_FILE и $AUR_FILE"
RETRY_SCRIPT
sed -i "s/__AURORA_USER__/$AURORA_USER/g" "$USER_HOME/reinstall.sh"
chmod 755 "$USER_HOME/reinstall.sh"
chown "$AURORA_USER:$AURORA_USER" "$USER_HOME/reinstall.sh"

# Final kernel/initramfs build. No autodetect means USB controller/root-storage
# modules are not pruned based on the install machine's hardware.
info "Генерирую универсальные initramfs для обоих ядер..."
mkinitcpio -P

systemctl enable NetworkManager bluetooth avahi-daemon sddm fstrim.timer
systemctl enable snapper-timeline.timer snapper-cleanup.timer grub-btrfsd.service

# Remove temporary installer script from target root.
rm -f /root/aurora-chroot.sh
ok "Настройка chroot завершена."
CHROOT_SCRIPT
chmod 700 "$MOUNT_ROOT/root/aurora-chroot.sh"

# Create the account and set passwords through chpasswd stdin. Passwords are
# not embedded in generated scripts or passed as command-line arguments.
arch-chroot "$MOUNT_ROOT" useradd --create-home --groups wheel --shell /usr/bin/zsh "$USERNAME"
printf 'root:%s\n' "$ROOT_PASS" | arch-chroot "$MOUNT_ROOT" chpasswd
printf '%s:%s\n' "$USERNAME" "$USER_PASS" | arch-chroot "$MOUNT_ROOT" chpasswd

# Pass non-secret configuration as arguments/environment; no credentials are
# persisted in the target-side installer script.
if (( ENCRYPT_ROOT == 1 )); then
    AURORA_LUKS_UUID="$LUKS_UUID"
else
    AURORA_LUKS_UUID=""
fi
arch-chroot "$MOUNT_ROOT" /usr/bin/env \
    "AURORA_USER=$USERNAME" \
    "AURORA_TZ=$TIMEZONE" \
    "AURORA_ROOT_DEVICE=$ROOT_DEVICE" \
    "AURORA_ROOT_UUID=$ROOT_BTRFS_UUID" \
    "AURORA_LUKS_UUID=$AURORA_LUKS_UUID" \
    "AURORA_MAPPER=$MAPPER_NAME" \
    "AURORA_ENCRYPTED=$ENCRYPT_ROOT" \
    "AURORA_PROFILE_GAMING=$PROFILE_GAMING" \
    "AURORA_PROFILE_VR=$PROFILE_VR" \
    "AURORA_PROFILE_CREATOR=$PROFILE_CREATOR" \
    "AURORA_PROFILE_EXTRAS=$PROFILE_EXTRAS" \
    /bin/bash /root/aurora-chroot.sh
unset USER_PASS ROOT_PASS

# /boot is the ESP; /.snapshots is now a separate Btrfs subvolume.
info "Создаю /etc/fstab по UUID всех файловых систем и subvolume..."
genfstab -U "$MOUNT_ROOT" > "$MOUNT_ROOT/etc/fstab"

info "Устанавливаю GRUB: обычный путь EFI/Aurora и резервный EFI/BOOT/BOOTX64.EFI..."
arch-chroot "$MOUNT_ROOT" grub-install --target=x86_64-efi --efi-directory=/boot --bootloader-id=Aurora --no-nvram --recheck
arch-chroot "$MOUNT_ROOT" grub-install --target=x86_64-efi --efi-directory=/boot --removable --no-nvram --recheck
arch-chroot "$MOUNT_ROOT" grub-mkconfig -o /boot/grub/grub.cfg

[[ -s "$MOUNT_ROOT/boot/grub/grub.cfg" ]] || die "GRUB config не создан."
[[ -s "$MOUNT_ROOT/boot/vmlinuz-linux-cachyos" ]] || die "CachyOS kernel image не найден в /boot."
[[ -s "$MOUNT_ROOT/boot/initramfs-linux-cachyos.img" ]] || warn "Не найден стандартный initramfs CachyOS; проверьте mkinitcpio -P после первой загрузки."

info "Проверяю fstab и ключевые настройки..."
arch-chroot "$MOUNT_ROOT" findmnt --verify --tab-file /etc/fstab || warn "findmnt обнаружил замечания в fstab; проверьте после загрузки."

sync
umount -R "$MOUNT_ROOT"
if mountpoint -q "$TOP_MOUNT"; then umount "$TOP_MOUNT"; fi
if (( CRYPT_OPEN == 1 )); then cryptsetup close "$MAPPER_NAME"; CRYPT_OPEN=0; fi
SUCCESS=1

printf '\n'
ok "AURORA v$VERSION УСТАНОВЛЕНА."
printf '  Диск: %s\n' "$DISK"
printf '  EFI: %s (2 GiB, FAT32, /boot)\n' "$PART_EFI"
printf '  Root: %s (Btrfs%s)\n' "$PART_ROOT" "$([[ $ENCRYPT_ROOT -eq 1 ]] && echo ', LUKS2' || true)"
printf '  Kernel: CachyOS generic + Arch fallback\n'
printf '  Desktop: KDE Plasma Wayland + SDDM\n'
printf '  Shell: Zsh + Oh My Zsh\n'
printf '  Snapshots: Snapper + snap-pac + grub-btrfs\n'
printf '  GPU: NVIDIA + AMD + Intel userspace; CUDA/OpenCL included\n'
printf '  AUR build jobs: -j10; pacman downloads: 10\n'
printf '  Лог: %s\n' "$LOG_FILE"
printf '\n'
warn "Важно: EFI-раздел /boot не входит в Btrfs-снимки. Snapper сохраняет root subvolume, но откат обновления ядра требует отдельно учитывать версии файлов в /boot."
warn "LUKS2 шифрует root и /home, но не EFI /boot. Пароль LUKS потребуется при каждой загрузке."
warn "После первой загрузки откройте WiVRn Dashboard и выполните мастер настройки Pico 4; активный OpenXR runtime не прописывается вслепую."
warn "DaVinci Resolve требует официальный архив Blackmagic Design; AUR-пакет не скачивает его за вас."
warn "Secure Boot отключён не автоматически — оставьте его выключенным для этой установки."
printf '\nИзвлеките Live USB (не целевой SSD) и перезагрузитесь.\n'
printf 'При проблемах: sudo /home/%s/reinstall.sh\n' "$USERNAME"

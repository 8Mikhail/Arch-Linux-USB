#!/usr/bin/env bash
# Aurora 10.0 Universal Installer
# Target: official Arch Linux ISO, x86_64, UEFI, run as root.
# Modes: --plan | --check | --install | --resume
# WARNING: --install erases the selected disk. --resume never repartitions or formats.

set -Eeuo pipefail
setfont cyr-sun16 2>/dev/null || true
umask 022
export LC_ALL=C.UTF-8

VERSION='10.0.0'
MAPPER='aurora_crypt'
ESP_SIZE='4G'
MIN_ROOT_GIB=48

WORK=''
ROOT=''
TOP=''
DATA_DEV=''
DISK=''
DISK_ID=''
ESP_PART=''
DATA_PART=''
FS_UUID=''
ESP_UUID=''
LUKS_UUID=''
ENC=0
SWAP_GIB=0
LOGIN=''
ZONE='Europe/Helsinki'
GPU_VENDOR=''
GPU_PROFILE='none'
STATE_DIR=''
CONF=''
MOUNTED=0
TOP_MOUNTED=0
OPEN=0
INSTALL_KIND=''
SCRIPT_FILE=''

say() { printf '\n\033[1;36m==> %s\033[0m\n' "$*"; }
info() { printf '[INFO] %s\n' "$*"; }
warn() { printf '\033[33m[WARN]\033[0m %s\n' "$*" >&2; }
die() { printf '\033[31m[ERROR]\033[0m %s\n' "$*" >&2; exit 1; }

usage() {
    cat <<EOF
Aurora $VERSION — Universal Arch Linux installer

Usage:
  bash aurora_v10.0.sh --plan      Show package groups and stages
  bash aurora_v10.0.sh --check     Check the Live ISO and network; no disk changes
  bash aurora_v10.0.sh --install   New installation; selected disk will be ERASED
  bash aurora_v10.0.sh --resume    Resume an existing Aurora install; never formats

Requirements:
  Official Arch Linux ISO, x86_64, UEFI boot, root shell, Internet access.
  A target SSD with at least $((MIN_ROOT_GIB + 4)) GiB recommended; more is better.

The installer stores progress on the target SSD under:
  /var/lib/aurora/install-state/

After the first boot, optional packages can be retried with:
  bash ~/aurora-postinstall.sh

The installer is also copied to the EFI partition:
  /EFI/AURORA/aurora_v10.0.sh
For --resume after reboot, copy the EFI copy to the Live ISO RAM filesystem,
then unmount the target ESP before running --resume (see README).
EOF
}

cleanup() {
    local rc=$? safe_to_remove=1
    trap - EXIT ERR INT TERM
    set +e

    if [[ -n ${ROOT:-} && -d ${ROOT:-} ]] && mountpoint -q "$ROOT"; then
        sync
        if umount -R "$ROOT"; then
            MOUNTED=0
        else
            echo "[WARN] Не удалось полностью размонтировать $ROOT." >&2
            echo "Проверь: findmnt -R '$ROOT'. Не отключай целевой SSD." >&2
            rc=1
            safe_to_remove=0
        fi
    fi

    if [[ -n ${TOP:-} && -d ${TOP:-} ]] && mountpoint -q "$TOP"; then
        if umount "$TOP"; then
            TOP_MOUNTED=0
        else
            echo "[WARN] Не удалось размонтировать временную точку $TOP." >&2
            rc=1
            safe_to_remove=0
        fi
    fi

    if (( OPEN )); then
        if (( safe_to_remove )); then
            cryptsetup close "$MAPPER" || { rc=1; safe_to_remove=0; }
            (( safe_to_remove )) && OPEN=0
        else
            echo "[WARN] LUKS mapper оставлен открытым, пока монтирования не освобождены." >&2
        fi
    fi

    # Never remove the temporary workspace if it still contains a mounted target.
    if (( safe_to_remove )) && [[ -n ${WORK:-} && -d ${WORK:-} ]]; then
        rm -rf -- "$WORK"
    elif [[ -n ${WORK:-} && -d ${WORK:-} ]]; then
        echo "[WARN] Временные файлы оставлены в $WORK из-за ошибки размонтирования." >&2
    fi
    exit "$rc"
}

on_error() {
    local rc=$?
    printf '\n[ERROR] Ошибка в строке %s (код %s). Прогресс сохранён на целевом SSD, если разделы уже созданы.\n' \
        "${BASH_LINENO[0]:-unknown}" "$rc" >&2
    return "$rc"
}

retry_prompt() {
    local prompt="$1" answer
    if [[ ! -t 0 ]]; then
        warn 'Нет интерактивного терминала; автоматический повтор невозможен.'
        return 1
    fi
    read -r -p "$prompt [y/N]: " answer || answer='n'
    [[ $answer == y || $answer == Y || $answer == yes || $answer == YES || $answer == Yes ]]
}

require_live_iso() {
    [[ $EUID -eq 0 ]] || die 'Запусти установщик от root.'
    [[ -d /run/archiso ]] || die 'Нужен официальный Arch Linux Live ISO.'
    [[ $(uname -m) == x86_64 ]] || die 'Нужна архитектура x86_64.'
    [[ -d /sys/firmware/efi ]] || die 'Live ISO загружен не в режиме UEFI.'
    [[ $(cat /sys/firmware/efi/fw_platform_size 2>/dev/null || echo 0) == 64 ]] ||
        die 'Нужен 64-битный UEFI.'
    local cmd
    for cmd in pacstrap arch-chroot pacman sfdisk lsblk blockdev udevadm mkfs.fat \
        mkfs.btrfs btrfs cryptsetup blkid wipefs mount umount findmnt curl getent \
        systemctl chroot; do
        command -v "$cmd" >/dev/null 2>&1 || die "В Live ISO отсутствует команда: $cmd"
    done
}

check_secure_boot() {
    local f value
    for f in /sys/firmware/efi/efivars/SecureBoot-*; do
        [[ -f $f ]] || continue
        value=$(od -An -tu1 -j4 -N1 "$f" 2>/dev/null | tr -d ' ' || true)
        [[ $value == 0 ]] || die 'Отключи Secure Boot в UEFI перед установкой.'
        break
    done
}

net_online() {
    curl -fsSI --max-time 6 https://archlinux.org/ >/dev/null 2>&1
}

network_preflight() {
    say 'Проверка сети, DNS и системного времени'
    timedatectl set-ntp true >/dev/null 2>&1 || true
    if ! net_online; then
        warn 'HTTPS-проверка archlinux.org не прошла.'
        warn 'Проверь Ethernet/Wi-Fi, DNS и время системы.'
        if command -v iwctl >/dev/null 2>&1; then
            echo 'Для Wi-Fi можно использовать: iwctl'
        fi
        return 1
    fi
    getent hosts archlinux.org >/dev/null 2>&1 || warn 'DNS lookup нестабилен, но HTTPS доступен.'
    info 'Интернет доступен.'
}

ensure_multilib() {
    local file="$1"
    if grep -Eq '^\[multilib\]' "$file"; then
        return 0
    fi
    cat >> "$file" <<'MULTILIB'

[multilib]
Include = /etc/pacman.d/mirrorlist
MULTILIB
}

package_groups() {
    BASE_PKGS=(
        base base-devel linux-zen linux-zen-headers linux-lts linux-lts-headers
        linux-firmware amd-ucode intel-ucode mkinitcpio dkms
        btrfs-progs dosfstools cryptsetup sudo git curl ca-certificates tzdata kbd
        networkmanager wpa_supplicant zram-generator snapper
    )

    DESKTOP_PKGS=(
        plasma-meta sddm xorg-server xorg-xwayland
        dolphin konsole kate ark firefox
        noto-fonts noto-fonts-emoji ttf-liberation
        xdg-user-dirs xdg-desktop-portal-kde
        mesa vulkan-icd-loader vulkan-tools
        vulkan-intel lib32-vulkan-intel vulkan-radeon lib32-vulkan-radeon
        pipewire pipewire-alsa pipewire-pulse wireplumber
        bluez bluez-utils sof-firmware alsa-utils
        zsh zsh-completions zsh-autosuggestions zsh-syntax-highlighting
        nano man-db pacman-contrib jq unzip unrar 7zip
    )

    EXTRA_PKGS=(
        steam wine wine-mono wine-gecko winetricks gamemode lib32-gamemode
        mangohud lib32-mangohud lutris gamescope
        lib32-vulkan-icd-loader lib32-mesa lib32-libpulse lib32-alsa-plugins lib32-pipewire vulkan-mesa-layers
        lib32-vulkan-mesa-layers intel-media-driver libva-utils mesa-utils
        ffmpeg gst-plugins-good gst-plugins-bad gst-plugins-ugly gst-libav
        android-tools avahi nss-mdns steam-devices snap-pac
        obs-studio vlc krita blender gimp kdenlive inkscape
        discord telegram-desktop wireguard-tools switcheroo-control
    )

    AUR_PKGS=(
        ttf-ms-fonts yandex-browser yandex-music onlyoffice-bin
        amneziavpn-bin powershell-bin monado-git envision-xr-git
        waywallen waywallen-display protonup-qt xpadneo-dkms
        game-devices-udev python-gevent-eventemitter
        xrizer-git xrizer-common-git cnmatrix libuvc openhmd
        xr-hardware openxr-loader-git portproton wivrn-dashboard
        wivrn-server resolve-update
    )
}

show_plan() {
    package_groups
    echo "Aurora $VERSION"
    printf '\nBase/required (%d):\n' "${#BASE_PKGS[@]}"
    printf '  %s\n' "${BASE_PKGS[@]}"
    printf '\nDesktop/required (%d):\n' "${#DESKTOP_PKGS[@]}"
    printf '  %s\n' "${DESKTOP_PKGS[@]}"
    printf '\nOptional official (%d):\n' "${#EXTRA_PKGS[@]}"
    printf '  %s\n' "${EXTRA_PKGS[@]}"
    printf '\nOptional AUR (%d):\n' "${#AUR_PKGS[@]}"
    printf '  %s\n' "${AUR_PKGS[@]}"
    cat <<'EOF'

Stages:
  Live ISO -> pacstrap base -> required desktop packages -> chroot config
  -> Snapper -> bootloader -> core verification -> optional official -> AUR

Resume:
  bash aurora_v10.0.sh --resume
EOF
}

list_disks() {
    lsblk -e7 -o PATH,SIZE,MODEL,SERIAL,TRAN,LOG-SEC,TYPE,FSTYPE,MOUNTPOINTS
}

select_disk() {
    list_disks
    read -r -p 'Целевой SSD (целый диск, например /dev/sdb или /dev/nvme0n1): ' DISK
    [[ -b ${DISK:-} ]] || die 'Указанный диск не найден.'
    DISK=$(realpath -e "$DISK")
    [[ $(lsblk -dnro TYPE "$DISK") == disk ]] || die 'Выбери целый физический диск, а не раздел.'
    [[ $DISK =~ ^/dev/(sd[a-z]+|nvme[0-9]+n[0-9]+|mmcblk[0-9]+|vd[a-z]+)$ ]] ||
        die 'Неподдерживаемое имя диска.'
    DISK_ID=$(disk_identity)
    [[ -n $DISK_ID ]] || die 'Не удалось получить идентификатор выбранного диска.'
}

disk_identity() {
    lsblk -bdnr -o MAJ:MIN,DISK-SEQ,SIZE,LOG-SEC,MODEL,SERIAL,WWN "$DISK" 2>/dev/null || true
}

part_prefix() {
    local d="$1"
    if [[ $d =~ [0-9]$ ]]; then printf '%sp' "$d"; else printf '%s' "$d"; fi
}

ensure_root_mountpoint_available() {
    [[ $ROOT == /mnt ]] || die 'Внутренняя ошибка: точка chroot должна быть /mnt.'
    mkdir -p /mnt
    [[ ! -L /mnt ]] || die '/mnt не должен быть символической ссылкой.'
    if mountpoint -q /mnt; then
        die '/mnt уже смонтирован. Размонтируй его перед запуском Aurora.'
    fi
    local content
    content=$(find /mnt -mindepth 1 -maxdepth 1 -print -quit)
    [[ -z $content ]] || die '/mnt не пуст. Перемести его содержимое и повтори запуск.'
}

check_disk_unmounted() {
    local mounts fstype bytes current_id
    current_id=$(disk_identity)
    [[ -n $DISK_ID && $current_id == "$DISK_ID" ]] || die 'Идентификатор диска изменился после выбора. Запусти проверку заново.'
    mounts=$(lsblk -nr -o MOUNTPOINTS "$DISK")
    [[ -z ${mounts//[[:space:]]/} ]] || die 'На выбранном диске есть смонтированные разделы или активный swap.'
    fstype=$(lsblk -nr -o FSTYPE "$DISK" | tr '\n' ' ')
    [[ $fstype != *iso9660* && $fstype != *udf* ]] || die 'Выбран установочный носитель.'
    [[ $(blockdev --getro "$DISK") == 0 ]] || die 'Диск доступен только для чтения.'
    bytes=$(blockdev --getsize64 "$DISK")
    (( bytes >= (MIN_ROOT_GIB + 4) * 1024**3 )) ||
        die "Диск слишком мал. Рекомендуется не менее $((MIN_ROOT_GIB + 4)) GiB."
}

get_gpu_profile() {
    local dev vendor class
    GPU_VENDOR=''
    GPU_PROFILE='none'
    for dev in /sys/bus/pci/devices/*; do
        [[ -r $dev/vendor && -r $dev/class ]] || continue
        vendor=$(<"$dev/vendor")
        class=$(<"$dev/class")
        [[ $class == 0x03* ]] || continue
        case "$vendor" in
            0x10de) GPU_VENDOR='NVIDIA' ;;
            0x1002) [[ $GPU_VENDOR == NVIDIA ]] || GPU_VENDOR='AMD' ;;
            0x8086) [[ -n $GPU_VENDOR ]] || GPU_VENDOR='Intel' ;;
        esac
    done
    say "Обнаруженный графический профиль: ${GPU_VENDOR:-не определён}"
    if [[ $GPU_VENDOR == NVIDIA ]]; then
        echo 'Открытый модуль NVIDIA подходит для Turing и новее (например RTX 20/30/40/50).'
        if retry_prompt 'Установить nvidia-open-dkms?'; then
            GPU_PROFILE='nvidia-open'
        else
            warn 'NVIDIA-драйвер пропущен. Для старых GPU может потребоваться отдельный legacy-драйвер.'
        fi
    else
        if retry_prompt 'Подготовить систему также для NVIDIA Turing+ (например, если SSD будет использоваться на другом ПК)?'; then
            GPU_PROFILE='nvidia-open'
        elif [[ $GPU_VENDOR == AMD ]]; then
            GPU_PROFILE='amd'
        elif [[ $GPU_VENDOR == Intel ]]; then
            GPU_PROFILE='intel'
        fi
    fi
}

collect_swap_size() {
    local answer disk_bytes
    read -r -p 'Размер дополнительного swap-файла в GiB [0, только zram]: ' answer || answer=0
    SWAP_GIB=${answer:-0}
    [[ $SWAP_GIB =~ ^(0|[1-9][0-9]?)$ ]] || die 'Допустимы значения от 0 до 99 GiB.'
    disk_bytes=$(blockdev --getsize64 "$DISK")
    (( disk_bytes >= (MIN_ROOT_GIB + 4 + SWAP_GIB) * 1024**3 )) ||
        die "Недостаточно места для выбранного swap: требуется около $((MIN_ROOT_GIB + 4 + SWAP_GIB)) GiB. Диск ещё не изменялся."
}

write_state_env() {
    install -d -m 700 "$STATE_DIR"
    local tmp="$STATE_DIR/install.env.tmp"
    {
        printf 'VERSION=%q\n' "$VERSION"
        printf 'FS_UUID=%q\n' "$FS_UUID"
        printf 'ESP_UUID=%q\n' "$ESP_UUID"
        printf 'LUKS_UUID=%q\n' "$LUKS_UUID"
        printf 'ENC=%q\n' "$ENC"
        printf 'MAPPER=%q\n' "$MAPPER"
        printf 'SWAP_GIB=%q\n' "$SWAP_GIB"
        printf 'LOGIN=%q\n' "$LOGIN"
        printf 'ZONE=%q\n' "$ZONE"
        printf 'GPU_VENDOR=%q\n' "$GPU_VENDOR"
        printf 'GPU_PROFILE=%q\n' "$GPU_PROFILE"
    } > "$tmp"
    chmod 600 "$tmp"
    mv -f "$tmp" "$STATE_DIR/install.env"
}

load_state_env() {
    local f="$STATE_DIR/install.env"
    [[ -f $f && ! -L $f && -s $f ]] || die 'На выбранном диске нет корректного файла состояния Aurora. Это не готовая установка для --resume.'
    [[ $(stat -c '%u' "$f") == 0 ]] || die 'Файл состояния Aurora не принадлежит root.'
    [[ $(stat -c '%a' "$f") == 600 ]] || die 'Неверные права доступа к файлу состояния Aurora.'
    # Only a fixed allow-list of simple KEY=value records is accepted before
    # sourcing, so a tampered state file cannot inject shell commands.
    if grep -Ev '^(VERSION|FS_UUID|ESP_UUID|LUKS_UUID|ENC|MAPPER|SWAP_GIB|LOGIN|ZONE|GPU_VENDOR|GPU_PROFILE)=[A-Za-z0-9._/+:-]*$' "$f" >/dev/null; then
        die 'Файл состояния Aurora содержит недопустимые данные.'
    fi
    # shellcheck disable=SC1090
    source "$f"
    [[ ${VERSION:-} == 10.0.0 ]] || die 'Версия состояния не соответствует Aurora 10.0.0.'
    [[ ${FS_UUID:-} =~ ^[A-Fa-f0-9-]+$ ]] || die 'Повреждён FS_UUID.'
    [[ ${ESP_UUID:-} =~ ^[A-Fa-f0-9-]+$ ]] || die 'Повреждён ESP_UUID.'
    [[ ${ENC:-} == 0 || ${ENC:-} == 1 ]] || die 'Повреждён параметр ENC.'
    [[ ${LOGIN:-} =~ ^[a-z][a-z0-9_-]{0,30}$ ]] || die 'Повреждён LOGIN.'
    [[ ${ZONE:-} =~ ^[A-Za-z0-9_+/-]+$ ]] || die 'Повреждён ZONE.'
    [[ ${MAPPER:-} == aurora_crypt ]] || die 'Недопустимое имя LUKS mapper.'
    [[ ${SWAP_GIB:-0} =~ ^(0|[1-9][0-9]?)$ ]] || die 'Повреждён размер swap.'
    case "${GPU_PROFILE:-none}" in none|nvidia-open|amd|intel) ;; *) die 'Повреждён GPU_PROFILE.' ;; esac
}

preflight_required_packages() {
    local attempt=1 rc
    local -a required=("${BASE_PKGS[@]}" "${DESKTOP_PKGS[@]}")
    case "$GPU_PROFILE" in
        nvidia-open) required+=(nvidia-open-dkms nvidia-utils lib32-nvidia-utils nvidia-prime nvidia-settings) ;;
        intel) required+=(intel-media-driver) ;;
    esac

    while :; do
        say "Предварительная проверка обязательных пакетов до стирания диска (попытка $attempt)"
        rc=0
        pacman --config "$CONF" -Sy --noconfirm || rc=$?
        if (( rc == 0 )); then
            pacman --config "$CONF" -Sp --print-format '%n' "${required[@]}" \
                > "$WORK/required-package-plan.txt" || rc=$?
        fi
        if (( rc == 0 )); then
            printf 'Разрешено пакетов и зависимостей: %s\n' "$(wc -l < "$WORK/required-package-plan.txt")"
            return 0
        fi
        warn 'Не удалось разрешить весь обязательный набор пакетов. Диск ещё не изменялся.'
        if retry_prompt 'Повторить предварительную проверку пакетов?'; then
            ((attempt += 1))
        else
            die 'Предварительная проверка пакетов не пройдена. Исправь сеть/зеркала и запусти --install снова.'
        fi
    done
}

create_partition_table() {
    local prefix
    check_disk_unmounted
    ensure_root_mountpoint_available
    [[ ! -e "/dev/mapper/$MAPPER" ]] || die "Имя LUKS mapper занято: /dev/mapper/$MAPPER. Закрой предыдущий mapper и повтори запуск."
    say 'Подготовка диска — ВСЕ ДАННЫЕ БУДУТ УДАЛЕНЫ'
    echo "Целевой диск: $DISK"
    lsblk -o NAME,SIZE,MODEL,SERIAL,TRAN,FSTYPE,MOUNTPOINTS "$DISK"
    read -r -p "Для подтверждения введи точно: ERASE $DISK : " answer
    [[ $answer == "ERASE $DISK" ]] || die 'Установка отменена; диск не изменён.'

    wipefs --all --lock=yes "$DISK"
    sfdisk --lock=yes --wipe always --wipe-partitions always "$DISK" <<EOF
label: gpt
size=$ESP_SIZE, type=U, name="AURORA_EFI"
type=L, name="AURORA_DATA"
EOF
    udevadm settle

    prefix=$(part_prefix "$DISK")
    ESP_PART="${prefix}1"
    DATA_PART="${prefix}2"
    [[ -b $ESP_PART && -b $DATA_PART ]] || die 'Не удалось создать ESP и раздел данных.'

    mkfs.fat -F32 -n AURORA_EFI "$ESP_PART"

    read -r -p 'Использовать LUKS2 для шифрования системы? [y/N]: ' answer || answer=n
    case "$answer" in y|Y|yes|YES) ENC=1 ;; *) ENC=0 ;; esac

    if (( ENC )); then
        cryptsetup luksFormat --type luks2 --verify-passphrase "$DATA_PART"
        LUKS_UUID=$(cryptsetup luksUUID "$DATA_PART")
        cryptsetup open "$DATA_PART" "$MAPPER"
        OPEN=1
        DATA_DEV="/dev/mapper/$MAPPER"
    else
        DATA_DEV="$DATA_PART"
        LUKS_UUID=''
    fi

    mkfs.btrfs -f -L AURORA "$DATA_DEV"
    FS_UUID=$(blkid -s UUID -o value "$DATA_DEV")
    ESP_UUID=$(blkid -s UUID -o value "$ESP_PART")
    [[ -n $FS_UUID && -n $ESP_UUID ]] || die 'Не удалось получить UUID файловых систем.'

    ROOT=/mnt
    TOP="$WORK/top"
    mkdir -p "$TOP"
    mount "$DATA_DEV" "$TOP"
    TOP_MOUNTED=1
    for sub in @ @home @snapshots @swap @aurora; do
        btrfs subvolume create "$TOP/$sub"
    done
    umount "$TOP"
    TOP_MOUNTED=0

    mount -o noatime,compress=zstd:3,subvol=@ "$DATA_DEV" "$ROOT"
    MOUNTED=1
    mkdir -p "$ROOT"/{etc,home,.snapshots,swap,boot,var/lib/aurora}
    mount -o noatime,compress=zstd:3,subvol=@home "$DATA_DEV" "$ROOT/home"
    mount -o noatime,compress=zstd:3,subvol=@snapshots "$DATA_DEV" "$ROOT/.snapshots"
    mount -o noatime,compress=zstd:3,subvol=@swap "$DATA_DEV" "$ROOT/swap"
    mount -o noatime,compress=zstd:3,subvol=@aurora "$DATA_DEV" "$ROOT/var/lib/aurora"
    mount -o umask=0077 "$ESP_PART" "$ROOT/boot"

    if (( SWAP_GIB > 0 )); then
        btrfs filesystem mkswapfile --size "${SWAP_GIB}G" "$ROOT/swap/swapfile"
    fi

    STATE_DIR="$ROOT/var/lib/aurora/install-state"
    install -d -m 700 "$STATE_DIR"
    write_fstab
    write_state_env
    stage_mark layout
}

write_fstab() {
    cat > "$ROOT/etc/fstab" <<EOF
UUID=$FS_UUID / btrfs noatime,compress=zstd:3,subvol=@ 0 0
UUID=$FS_UUID /home btrfs noatime,compress=zstd:3,subvol=@home 0 0
UUID=$FS_UUID /.snapshots btrfs noatime,compress=zstd:3,subvol=@snapshots 0 0
UUID=$FS_UUID /swap btrfs noatime,compress=zstd:3,subvol=@swap 0 0
UUID=$FS_UUID /var/lib/aurora btrfs noatime,compress=zstd:3,subvol=@aurora 0 0
UUID=$ESP_UUID /boot vfat umask=0077 0 2
EOF
    if (( SWAP_GIB > 0 )); then
        echo '/swap/swapfile none swap defaults,pri=10 0 0' >> "$ROOT/etc/fstab"
    fi
}

mount_resume_target() {
    local prefix
    check_disk_unmounted
    ensure_root_mountpoint_available
    prefix=$(part_prefix "$DISK")
    ESP_PART="${prefix}1"
    DATA_PART="${prefix}2"
    [[ -b $ESP_PART && -b $DATA_PART ]] || die 'На диске не найдены разделы Aurora.'

    local fs_type
    fs_type=$(blkid -s TYPE -o value "$DATA_PART" || true)
    if [[ $fs_type == crypto_LUKS ]]; then
        if cryptsetup status "$MAPPER" >/dev/null 2>&1; then
            local mapped_device
            mapped_device=$(cryptsetup status "$MAPPER" | awk '$1 == "device:" {print $2; exit}')
            [[ -n $mapped_device && $(realpath -e "$mapped_device") == $(realpath -e "$DATA_PART") ]] ||
                die "Открытый mapper $MAPPER не соответствует выбранному разделу $DATA_PART."
            OPEN=1
        else
            cryptsetup open "$DATA_PART" "$MAPPER"
            OPEN=1
        fi
        DATA_DEV="/dev/mapper/$MAPPER"
    else
        DATA_DEV="$DATA_PART"
    fi
    [[ $(blkid -s TYPE -o value "$DATA_DEV" || true) == btrfs ]] || die 'Раздел данных не содержит Btrfs.'

    ROOT=/mnt
    TOP="$WORK/top"
    mkdir -p "$TOP"
    mount -o subvolid=5 "$DATA_DEV" "$TOP"
    TOP_MOUNTED=1
    [[ -d $TOP/@ ]] || die 'Не найден Btrfs subvolume @. Возобновление невозможно.'
    mount -o noatime,compress=zstd:3,subvol=@ "$DATA_DEV" "$ROOT"
    MOUNTED=1
    umount "$TOP"
    TOP_MOUNTED=0

    local actual_fs_uuid actual_esp_uuid actual_data_type
    actual_fs_uuid=$(blkid -s UUID -o value "$DATA_DEV")
    actual_esp_uuid=$(blkid -s UUID -o value "$ESP_PART")
    actual_data_type=$(blkid -s TYPE -o value "$DATA_PART" || true)
    mkdir -p "$ROOT/var/lib/aurora"
    mount -o noatime,compress=zstd:3,subvol=@aurora "$DATA_DEV" "$ROOT/var/lib/aurora"
    STATE_DIR="$ROOT/var/lib/aurora/install-state"
    load_state_env

    [[ $FS_UUID == "$actual_fs_uuid" ]] || die 'UUID Btrfs не совпадает с сохранённым состоянием.'
    [[ $ESP_UUID == "$actual_esp_uuid" ]] || die 'UUID ESP не совпадает с сохранённым состоянием.'
    if (( ENC )); then
        [[ $actual_data_type == crypto_LUKS ]] || die 'Ожидался LUKS2.'
        [[ -n ${LUKS_UUID:-} ]] || die 'В сохранённом состоянии отсутствует UUID LUKS.'
        [[ $(cryptsetup luksUUID "$DATA_PART") == "$LUKS_UUID" ]] || die 'UUID LUKS не совпадает с сохранённым состоянием.'
    else
        [[ $actual_data_type != crypto_LUKS ]] || die 'На диске обнаружен LUKS, но состояние указывает ENC=0.'
    fi
    FS_UUID="$actual_fs_uuid"
    ESP_UUID="$actual_esp_uuid"

    mkdir -p "$ROOT/home" "$ROOT/.snapshots" "$ROOT/swap" "$ROOT/boot"
    mount -o noatime,compress=zstd:3,subvol=@home "$DATA_DEV" "$ROOT/home"
    mount -o noatime,compress=zstd:3,subvol=@snapshots "$DATA_DEV" "$ROOT/.snapshots"
    mount -o noatime,compress=zstd:3,subvol=@swap "$DATA_DEV" "$ROOT/swap"
    mount -o umask=0077 "$ESP_PART" "$ROOT/boot"
    info 'Существующая Aurora смонтирована. Разметка и форматирование не выполнялись.'
}

stage_done() { [[ -s "$STATE_DIR/$1.done" ]]; }
stage_mark() {
    local name="$1" tmp="$STATE_DIR/$1.done.tmp"
    printf '%s\n' "$(date -Is)" > "$tmp"
    mv -f "$tmp" "$STATE_DIR/$name.done"
    rm -f "$STATE_DIR/$name.pending"
}
stage_pending() {
    local name="$1"; shift
    printf '%s\n' "$@" > "$STATE_DIR/$name.pending"
    rm -f "$STATE_DIR/$name.done"
}

pkg_installed() {
    arch-chroot "$ROOT" pacman -Qq "$1" >/dev/null 2>&1
}

install_package_group() {
    local stage="$1" policy="$2"
    shift 2
    local -a requested=("$@") pending=() failed=()
    local pkg answer attempt=1 batch_rc
    local pending_file="$STATE_DIR/$stage.pending"

    if ((${#requested[@]} == 0)); then
        stage_mark "$stage"
        return 0
    fi

    while :; do
        pending=()
        for pkg in "${requested[@]}"; do
            pkg_installed "$pkg" || pending+=("$pkg")
        done

        if ((${#pending[@]} == 0)); then
            stage_mark "$stage"
            say "Этап $stage завершён: все пакеты установлены."
            return 0
        fi

        say "$stage — установка недостающих пакетов, попытка $attempt"
        printf '  - %s\n' "${pending[@]}"
        batch_rc=0
        arch-chroot "$ROOT" pacman -S --needed --noconfirm "${pending[@]}" || batch_rc=$?

        # If a batch transaction failed, retry each missing package separately
        # so one unavailable package cannot hide the status of the rest.
        if (( batch_rc != 0 )); then
            warn 'Групповая транзакция не прошла; проверяю пакеты по одному.'
            for pkg in "${pending[@]}"; do
                pkg_installed "$pkg" && continue
                arch-chroot "$ROOT" pacman -S --needed --noconfirm "$pkg" || true
            done
        fi

        failed=()
        for pkg in "${requested[@]}"; do
            pkg_installed "$pkg" || failed+=("$pkg")
        done
        pending=("${failed[@]}")

        if ((${#pending[@]} == 0)); then
            stage_mark "$stage"
            say "Этап $stage завершён после повторной проверки."
            return 0
        fi

        stage_pending "$stage" "${pending[@]}"
        echo
        echo "Не все пакеты этапа '$stage' установлены. Остались:"
        printf '  - %s\n' "${pending[@]}"

        if [[ $policy == required ]]; then
            if retry_prompt 'Повторить установку недостающих обязательных пакетов?'; then
                ((attempt += 1))
                continue
            fi
            die "Обязательный этап '$stage' не завершён. Диск сохранён; повтори: bash aurora_v10.0.sh --resume"
        else
            if retry_prompt 'Попробовать снова установить недостающие пакеты?'; then
                ((attempt += 1))
                continue
            fi
            warn "Необязательный этап '$stage' отложен. Основная установка продолжится."
            return 2
        fi
    done
}

install_base_with_pacstrap() {
    local attempt=1 rc
    local -a base=("${BASE_PKGS[@]}")

    if stage_done base-system; then
        info 'Базовая система уже установлена; pacstrap пропущен.'
        return 0
    fi

    while :; do
        say "pacstrap: установка базовой системы (попытка $attempt)"
        rc=0
        pacstrap -K -C "$CONF" "$ROOT" "${base[@]}" || rc=$?
        if (( rc == 0 )); then
            if arch-chroot "$ROOT" pacman -Q base base-devel linux-zen linux-lts >/dev/null 2>&1 &&
                arch-chroot "$ROOT" test -x /usr/bin/makepkg; then
                stage_mark base-system
                return 0
            fi
            warn 'pacstrap вернул успех, но проверка обязательных базовых пакетов или makepkg не пройдена.'
            rc=1
        fi
        warn "pacstrap завершился с кодом $rc. Проверяю сеть и время."
        timedatectl set-ntp true >/dev/null 2>&1 || true
        if ! net_online; then warn 'HTTPS недоступен. Проверь подключение.'; fi
        if retry_prompt 'Повторить pacstrap для базовой системы?'; then
            ((attempt += 1))
            continue
        fi
        die 'Базовая система не установлена. Нельзя продолжать к загрузчику; состояние диска сохранено для --resume.'
    done
}

write_chroot_stage() {
    install -d -m 700 "$ROOT/root/aurora"
    cat > "$ROOT/root/aurora/chroot-stage.sh" <<'CHROOT_STAGE'
#!/usr/bin/env bash
set -Eeuo pipefail
[[ $EUID -eq 0 ]] || { echo 'chroot-stage must run as root.' >&2; exit 1; }
source /var/lib/aurora/install-state/install.env

# Locale and timezone
ln -sf "/usr/share/zoneinfo/$ZONE" /etc/localtime
sed -i -E 's/^#(ru_RU.UTF-8 UTF-8|en_US.UTF-8 UTF-8)/\1/' /etc/locale.gen
locale-gen
printf 'LANG=ru_RU.UTF-8\n' > /etc/locale.conf
printf 'KEYMAP=us\nFONT=cyr-sun16\n' > /etc/vconsole.conf

# Host identity and shell
printf 'aurora\n' > /etc/hostname

# zram
install -d -m 755 /etc/systemd
cat > /etc/systemd/zram-generator.conf <<'ZRAM'
[zram0]
zram-size = min(ram / 2, 8192)
compression-algorithm = zstd
swap-priority = 100
ZRAM
install -d -m 755 /etc/sysctl.d
cat > /etc/sysctl.d/99-aurora-memory.conf <<'SYSCTL'
vm.swappiness = 100
vm.page-cluster = 0
SYSCTL

# Keyboard layout for X11; Plasma's user defaults are installed separately.
install -d -m 755 /etc/X11/xorg.conf.d
cat > /etc/X11/xorg.conf.d/00-keyboard.conf <<'XKB'
Section "InputClass"
    Identifier "system-keyboard"
    MatchIsKeyboard "on"
    Option "XkbLayout" "us,ru"
    Option "XkbOptions" "grp:alt_shift_toggle"
EndSection
XKB

# NVIDIA DRM modesetting is requested only when the NVIDIA profile was selected.
if [[ ${GPU_PROFILE:-none} == nvidia-open ]]; then
    install -d -m 755 /etc/modprobe.d
    printf 'options nvidia_drm modeset=1\n' > /etc/modprobe.d/aurora-nvidia.conf
fi

# Create account only when it does not already exist.
if ! id "$LOGIN" >/dev/null 2>&1; then
    useradd -m -G wheel -s /usr/bin/zsh "$LOGIN"
fi
install -d -m 755 /etc/sudoers.d
printf '%%wheel ALL=(ALL:ALL) ALL\n' > /etc/sudoers.d/10-aurora-wheel
chmod 0440 /etc/sudoers.d/10-aurora-wheel
visudo -c
passwd -l root || true

# initramfs: systemd-based hooks; sd-encrypt only for encrypted root.
if (( ENC )); then
    HOOKS_LINE='HOOKS=(base systemd microcode modconf kms keyboard sd-vconsole block sd-encrypt filesystems fsck)'
else
    HOOKS_LINE='HOOKS=(base systemd microcode modconf kms keyboard sd-vconsole block filesystems fsck)'
fi
MODULES_LINE='MODULES=(nvme ahci vmd usb_storage uas sd_mod xhci_pci ehci_pci virtio_pci virtio_blk virtio_scsi btrfs dm_mod)'
if [[ ${GPU_PROFILE:-none} == nvidia-open ]]; then
    MODULES_LINE='MODULES=(nvme ahci vmd usb_storage uas sd_mod xhci_pci ehci_pci virtio_pci virtio_blk virtio_scsi btrfs dm_mod nvidia nvidia_modeset nvidia_uvm nvidia_drm)'
fi
# Write the primary config directly. Some kernel presets set ALL_config and
# therefore ignore /etc/mkinitcpio.conf.d drop-ins.
if [[ -f /etc/mkinitcpio.conf ]]; then
    cp -a /etc/mkinitcpio.conf /etc/mkinitcpio.conf.aurora-original
fi
cat > /etc/mkinitcpio.conf <<EOF
# Aurora universal initramfs configuration.
# No autodetect: include common storage and keyboard drivers so this external
# SSD can boot on different x86_64 PCs.
$MODULES_LINE
BINARIES=()
FILES=()
$HOOKS_LINE
COMPRESSION="zstd"
EOF

systemctl enable NetworkManager.service bluetooth.service sddm.service systemd-timesyncd.service
systemctl enable fstrim.timer || true
ln -sfn /usr/lib/systemd/system/graphical.target /etc/systemd/system/default.target

# Steam/Pressure-Vessel may import the registered OpenXR runtime.
install -d -m 755 /etc/environment.d
printf 'PRESSURE_VESSEL_IMPORT_OPENXR_1_RUNTIMES=1\n' > /etc/environment.d/90-aurora-openxr.conf

# Convenient root snapshot helper.
install -d -m 755 /usr/local/sbin
cat > /usr/local/sbin/aurora-snapshot <<'SNAPSHOT'
#!/usr/bin/env bash
set -Eeuo pipefail
if (( EUID != 0 )); then exec sudo /usr/local/sbin/aurora-snapshot "$@"; fi
mountpoint -q /.snapshots || { echo 'Раздел /.snapshots не смонтирован.' >&2; exit 1; }
description=${*:-Manual Aurora snapshot}
exec snapper -c root create --type single --cleanup-algorithm number --description "$description"
SNAPSHOT
chmod 755 /usr/local/sbin/aurora-snapshot

# Default user configuration.
install -d -m 755 "/home/$LOGIN/.config"
cat > "/home/$LOGIN/.config/kxkbrc" <<'KX'
[Layout]
Use=true
LayoutList=us,ru
Options=grp:alt_shift_toggle
ResetOldOptions=true
KX
cat > "/home/$LOGIN/.config/plasma-localerc" <<'LOC'
[Formats]
LANG=ru_RU.UTF-8
[Translations]
LANGUAGE=ru:en_US
LOC
chown -R "$LOGIN:$LOGIN" "/home/$LOGIN/.config"

# zsh config does not require Oh My Zsh to be present.
cat > "/home/$LOGIN/.zshrc" <<'ZSH'
autoload -Uz compinit && compinit
[[ -r /usr/share/zsh/plugins/zsh-autosuggestions/zsh-autosuggestions.zsh ]] && source /usr/share/zsh/plugins/zsh-autosuggestions/zsh-autosuggestions.zsh
[[ -r /usr/share/zsh/plugins/zsh-syntax-highlighting/zsh-syntax-highlighting.zsh ]] && source /usr/share/zsh/plugins/zsh-syntax-highlighting/zsh-syntax-highlighting.zsh
ZSH
chown "$LOGIN:$LOGIN" "/home/$LOGIN/.zshrc"

if [[ ${GPU_PROFILE:-none} == nvidia-open ]]; then
    dkms autoinstall
fi

mkinitcpio -P

CHROOT_STAGE
    chmod 700 "$ROOT/root/aurora/chroot-stage.sh"
}

write_postinstall_script() {
    local home="$ROOT/home/$LOGIN"
    install -d -m 755 "$home"
    cat > "$home/aurora-postinstall.sh" <<'POSTINSTALL'
#!/usr/bin/env bash
# Aurora post-install: optional official packages and AUR packages.
set -Eeuo pipefail

if (( EUID == 0 )); then
    echo 'Запусти этот скрипт обычным пользователем, не root.' >&2
    exit 1
fi

STATE="$HOME/.local/state/aurora"
mkdir -p "$STATE"
chmod 700 "$STATE"
exec > >(tee -a "$STATE/postinstall.log") 2>&1

EXTRA_PKGS=(
    steam wine wine-mono wine-gecko winetricks gamemode lib32-gamemode
    mangohud lib32-mangohud lutris gamescope
    lib32-vulkan-icd-loader lib32-mesa lib32-libpulse lib32-alsa-plugins lib32-pipewire vulkan-mesa-layers
    lib32-vulkan-mesa-layers intel-media-driver libva-utils mesa-utils
    ffmpeg gst-plugins-good gst-plugins-bad gst-plugins-ugly gst-libav
    android-tools avahi nss-mdns steam-devices snap-pac
    obs-studio vlc krita blender gimp kdenlive inkscape
    discord telegram-desktop wireguard-tools switcheroo-control
)

AUR_PKGS=(
    ttf-ms-fonts yandex-browser yandex-music onlyoffice-bin
    amneziavpn-bin powershell-bin monado-git envision-xr-git
    waywallen waywallen-display protonup-qt xpadneo-dkms
    game-devices-udev python-gevent-eventemitter
    xrizer-git xrizer-common-git cnmatrix libuvc openhmd
    xr-hardware openxr-loader-git portproton wivrn-dashboard
    wivrn-server resolve-update
)

installed() { pacman -Qq "$1" >/dev/null 2>&1; }
ask_retry() {
    local answer
    read -r -p "$1 [y/N]: " answer || answer=n
    [[ $answer == y || $answer == Y || $answer == yes || $answer == YES || $answer == Yes ]]
}

install_official_optional() {
    local -a pending=() failed=()
    local p answer attempt=1 rc
    while :; do
        pending=()
        for p in "${EXTRA_PKGS[@]}"; do installed "$p" || pending+=("$p"); done
        if ((${#pending[@]} == 0)); then
            rm -f "$STATE/official-failed.txt"
            touch "$STATE/official-complete"
            echo 'Все дополнительные официальные пакеты установлены.'
            return 0
        fi

        echo
        echo "Официальные дополнительные пакеты: попытка $attempt"
        rc=0
        sudo pacman -S --needed "${pending[@]}" || rc=$?
        if (( rc != 0 )); then
            echo 'Групповая установка не завершилась; проверяю пакеты по одному.'
            for p in "${pending[@]}"; do
                installed "$p" && continue
                sudo pacman -S --needed "$p" || true
            done
        fi

        failed=()
        for p in "${EXTRA_PKGS[@]}"; do installed "$p" || failed+=("$p"); done
        if ((${#failed[@]} == 0)); then
            rm -f "$STATE/official-failed.txt"
            touch "$STATE/official-complete"
            return 0
        fi
        printf '%s\n' "${failed[@]}" > "$STATE/official-failed.txt"
        echo 'Не все официальные дополнительные пакеты установлены:'
        printf '  - %s\n' "${failed[@]}"
        if ask_retry 'Попробовать снова установить недостающие пакеты?'; then
            ((attempt += 1))
        else
            echo 'Официальные дополнительные пакеты отложены; основной Arch остаётся установленным.'
            return 2
        fi
    done
}

install_yay() {
    if command -v yay >/dev/null 2>&1; then
        echo 'yay уже установлен.'
        return 0
    fi

    local build_dir attempt=1 rc
    mkdir -p "$HOME/.cache"
    while :; do
        rc=0
        build_dir=$(mktemp -d "$HOME/.cache/aurora-yay.XXXXXX") || rc=1

        if (( rc == 0 )); then
            if ! git clone --depth=1 https://aur.archlinux.org/yay-bin.git "$build_dir/yay-bin"; then
                rc=1
            elif ! (cd "$build_dir/yay-bin" && makepkg -si); then
                rc=1
            fi
            rm -rf -- "$build_dir"
        fi

        if (( rc == 0 )) && command -v yay >/dev/null 2>&1; then
            return 0
        fi

        echo "Не удалось установить yay (попытка $attempt)."
        if ask_retry 'Повторить установку yay?'; then
            ((attempt += 1))
        else
            return 1
        fi
    done
}

install_aur_optional() {
    local -a pending=() failed=()
    local p answer attempt=1 rc
    install_yay || {
        echo 'Не удалось установить yay. AUR-этап отложен.' >&2
        return 2
    }

    while :; do
        pending=()
        for p in "${AUR_PKGS[@]}"; do installed "$p" || pending+=("$p"); done
        if ((${#pending[@]} == 0)); then
            rm -f "$STATE/aur-failed.txt"
            touch "$STATE/aur-complete"
            echo 'Все AUR-пакеты установлены.'
            return 0
        fi

        echo
        echo "AUR: попытка $attempt. Осталось пакетов: ${#pending[@]}"
        for p in "${pending[@]}"; do
            echo "=== $p ==="
            installed "$p" && continue
            yay -S --needed "$p" || true
        done

        failed=()
        for p in "${AUR_PKGS[@]}"; do installed "$p" || failed+=("$p"); done
        if ((${#failed[@]} == 0)); then
            rm -f "$STATE/aur-failed.txt"
            touch "$STATE/aur-complete"
            return 0
        fi
        printf '%s\n' "${failed[@]}" > "$STATE/aur-failed.txt"
        echo
        echo 'Не все AUR-пакеты установлены:'
        printf '  - %s\n' "${failed[@]}"
        if ask_retry 'Попробовать снова установить недостающие AUR-пакеты?'; then
            ((attempt += 1))
        else
            echo 'AUR-этап отложен. Список сохранён в ~/.local/state/aurora/aur-failed.txt.'
            return 2
        fi
    done
}

main() {
    local official_rc=0 aur_rc=0
    echo '=== Aurora 10.0 Postinstall ==='
    if [[ ! -f "$STATE/official-complete" ]]; then
        install_official_optional || official_rc=$?
    fi
    if [[ ! -f "$STATE/aur-complete" ]]; then
        install_aur_optional || aur_rc=$?
    fi
    if (( official_rc == 2 || aur_rc == 2 )); then
        rm -f "$STATE/postinstall-complete"
        echo 'Postinstall остановлен с необязательными пакетами в списке повторов.'
        echo 'Повторный запуск: bash ~/aurora-postinstall.sh'
        exit 2
    fi
    touch "$STATE/postinstall-complete"
    echo 'Aurora Postinstall завершён.'
}
main "$@"
POSTINSTALL
    chmod 755 "$home/aurora-postinstall.sh"
    chown "$LOGIN:$LOGIN" "$home/aurora-postinstall.sh"

    cat > "$home/install-davinci-resolve.sh" <<'DAVINCI'
#!/usr/bin/env bash
set -Eeuo pipefail
if ! command -v resolve-update >/dev/null 2>&1; then
    echo 'resolve-update не установлен. Сначала выполни bash ~/aurora-postinstall.sh.' >&2
    exit 1
fi
resolve-update
DAVINCI
    chmod 755 "$home/install-davinci-resolve.sh"
    chown "$LOGIN:$LOGIN" "$home/install-davinci-resolve.sh"
}


update_target_repositories() {
    if stage_done target-repository-sync; then
        return 0
    fi
    local attempt=1 rc
    while :; do
        say "Обновление баз пакетов целевой системы (попытка $attempt)"
        rc=0
        arch-chroot "$ROOT" pacman -Syu --noconfirm || rc=$?
        if (( rc == 0 )); then
            stage_mark target-repository-sync
            return 0
        fi
        warn "Обновление целевой системы завершилось с кодом $rc."
        if retry_prompt 'Повторить обновление базовой системы?'; then
            ((attempt += 1))
        else
            die 'Обновление обязательной системы не завершено. Повтори через --resume.'
        fi
    done
}

install_required_desktop() {
    local -a required=("${DESKTOP_PKGS[@]}")
    case "$GPU_PROFILE" in
        nvidia-open)
            required+=(nvidia-open-dkms nvidia-utils lib32-nvidia-utils nvidia-prime nvidia-settings)
            ;;
        intel)
            required+=(intel-media-driver)
            ;;
    esac
    install_package_group desktop-required required "${required[@]}"
}

configure_snapshots_mount() {
    if [[ -s "$ROOT/etc/snapper/configs/root" ]]; then
        info 'Конфигурация Snapper уже существует.'
    else
        # Snapper create-config creates its own .snapshots subvolume. Replace it
        # with the pre-created @snapshots subvolume after creating the config.
        umount "$ROOT/.snapshots"
        rmdir "$ROOT/.snapshots"
        arch-chroot "$ROOT" snapper --no-dbus -c root create-config /
        [[ -d "$ROOT/.snapshots" ]] || die 'Snapper не создал /.snapshots.'
        btrfs subvolume delete "$ROOT/.snapshots"
        mkdir -m 750 "$ROOT/.snapshots"
        mount -o noatime,compress=zstd:3,subvol=@snapshots "$DATA_DEV" "$ROOT/.snapshots"
    fi
    mountpoint -q "$ROOT/.snapshots" || die '@snapshots не смонтирован.'
    arch-chroot "$ROOT" snapper --no-dbus -c root set-config \
        TIMELINE_CREATE=yes TIMELINE_CLEANUP=yes \
        TIMELINE_MIN_AGE=1800 TIMELINE_LIMIT_HOURLY=6 \
        TIMELINE_LIMIT_DAILY=7 TIMELINE_LIMIT_WEEKLY=4 \
        TIMELINE_LIMIT_MONTHLY=3 TIMELINE_LIMIT_YEARLY=0 \
        NUMBER_CLEANUP=yes NUMBER_LIMIT=12 NUMBER_LIMIT_IMPORTANT=5 \
        NUMBER_MIN_AGE=1800
    arch-chroot "$ROOT" systemctl enable snapper-timeline.timer snapper-cleanup.timer
    arch-chroot "$ROOT" snapper --no-dbus -c root list >/dev/null || die 'Snapper root config не работает.'
    stage_mark snapper
}

configure_target() {
    if stage_done target-config; then
        info 'Конфигурация целевой системы уже завершена.'
        return 0
    fi
    write_chroot_stage
    arch-chroot "$ROOT" /usr/bin/bash /root/aurora/chroot-stage.sh
    if ! arch-chroot "$ROOT" id "$LOGIN" >/dev/null 2>&1; then
        die "Пользователь $LOGIN не создан."
    fi
    if [[ ! -s "$STATE_DIR/user-password-set" ]]; then
        say "Задай пароль пользователя $LOGIN"
        arch-chroot "$ROOT" passwd "$LOGIN"
        printf '%s\n' "$(date -Is)" > "$STATE_DIR/user-password-set"
    fi
    write_postinstall_script
    stage_mark target-config
}

write_boot_entries() {
    local opts="root=UUID=$FS_UUID rootfstype=btrfs rootflags=subvol=@ rw"
    if (( ENC )); then
        [[ -n $LUKS_UUID ]] || die 'Для LUKS отсутствует UUID.'
        opts="rd.luks.name=$LUKS_UUID=$MAPPER $opts"
    fi
    if [[ $GPU_PROFILE == nvidia-open ]]; then
        opts+=' nvidia_drm.modeset=1'
    fi

    install -d -m 755 "$ROOT/boot/loader/entries"
    cat > "$ROOT/boot/loader/loader.conf" <<'LOADER'
timeout 5
default aurora-zen.conf
editor no
auto-entries no
LOADER
    cat > "$ROOT/boot/loader/entries/aurora-zen.conf" <<EOF
title Aurora $VERSION — linux-zen
linux /vmlinuz-linux-zen
initrd /initramfs-linux-zen.img
options $opts
EOF
    cat > "$ROOT/boot/loader/entries/aurora-lts.conf" <<EOF
title Aurora $VERSION — linux-lts (fallback)
linux /vmlinuz-linux-lts
initrd /initramfs-linux-lts.img
options $opts
EOF
    cat > "$ROOT/boot/loader/entries/aurora-rescue.conf" <<EOF
title Aurora $VERSION — LTS rescue console
linux /vmlinuz-linux-lts
initrd /initramfs-linux-lts.img
options $opts nomodeset systemd.unit=multi-user.target
EOF
    arch-chroot "$ROOT" bootctl --esp-path=/boot --no-variables install
    for f in \
        "$ROOT/boot/EFI/BOOT/BOOTX64.EFI" \
        "$ROOT/boot/loader/loader.conf" \
        "$ROOT/boot/loader/entries/aurora-zen.conf" \
        "$ROOT/boot/loader/entries/aurora-lts.conf" \
        "$ROOT/boot/loader/entries/aurora-rescue.conf"; do
        [[ -s $f ]] || die "Не создан загрузочный файл: $f"
    done
    stage_mark bootloader
}

create_initial_backup() {
    local dest f
    dest="$ROOT/var/lib/aurora/boot-backups/$(date -u +%Y%m%dT%H%M%SZ)"
    install -d -m 700 "$dest/loader/entries" "$dest/EFI/BOOT"
    for f in vmlinuz-linux-zen vmlinuz-linux-lts initramfs-linux-zen.img initramfs-linux-lts.img; do
        [[ -s "$ROOT/boot/$f" ]] || die "Не найден загрузочный файл $f."
        cp -a "$ROOT/boot/$f" "$dest/"
    done
    cp -a "$ROOT/boot/loader/loader.conf" "$dest/loader/"
    cp -a "$ROOT/boot/loader/entries/"aurora-*.conf "$dest/loader/entries/"
    [[ -s "$ROOT/boot/EFI/BOOT/BOOTX64.EFI" ]] &&
        cp -a "$ROOT/boot/EFI/BOOT/BOOTX64.EFI" "$dest/EFI/BOOT/"
    printf '%s\n' "${dest##*/}" > "$ROOT/var/lib/aurora/boot-backup-id"
    stage_mark initial-backup
}

verify_core() {
    local file kernel release module_dir
    say 'Проверка основной системы'

    for file in /etc/fstab /etc/hostname /etc/mkinitcpio.conf \
        /etc/snapper/configs/root; do
        [[ -s "$ROOT$file" ]] || die "Отсутствует обязательный файл $file"
    done

    mountpoint -q "$ROOT/.snapshots" || die 'Отдельный subvolume @snapshots не смонтирован.'
    mountpoint -q "$ROOT/var/lib/aurora" || die 'Отдельный subvolume @aurora не смонтирован.'
    mountpoint -q "$ROOT/boot" || die 'ESP не смонтирован.'
    local root_fsroot
    root_fsroot=$(findmnt -n -o FSROOT "$ROOT")
    [[ $root_fsroot == /@ || $root_fsroot == @ ]] || die "Корень смонтирован не из @ (найдено: $root_fsroot)."
    [[ $(findmnt -n -o FSTYPE "$ROOT/boot") == vfat ]] || die 'ESP не является FAT.'

    for kernel in linux-zen linux-lts; do
        [[ -s "$ROOT/boot/vmlinuz-$kernel" ]] || die "Нет ядра $kernel на ESP."
        [[ -s "$ROOT/boot/initramfs-$kernel.img" ]] || die "Нет initramfs для $kernel."
        arch-chroot "$ROOT" lsinitcpio "/boot/initramfs-$kernel.img" >/dev/null ||
            die "Не удалось прочитать initramfs $kernel."
    done

    arch-chroot "$ROOT" pacman -Q base base-devel linux-zen linux-zen-headers \
        linux-lts linux-lts-headers linux-firmware mkinitcpio snapper >/dev/null ||
        die 'Не установлены обязательные системные пакеты.'
    arch-chroot "$ROOT" test -x /usr/bin/makepkg ||
        die 'В установленной системе отсутствует makepkg.'
    if (( ENC )); then
        grep -Eq '^HOOKS=.*sd-encrypt' "$ROOT/etc/mkinitcpio.conf" ||
            die 'В mkinitcpio.conf отсутствует sd-encrypt для LUKS2.'
    fi
    arch-chroot "$ROOT" systemctl is-enabled NetworkManager.service sddm.service \
        snapper-timeline.timer snapper-cleanup.timer >/dev/null ||
        die 'NetworkManager, SDDM или Snapper timers не включены.'
    arch-chroot "$ROOT" id "$LOGIN" >/dev/null || die "Пользователь $LOGIN не создан."
    for file in aurora-zen.conf aurora-lts.conf aurora-rescue.conf; do
        [[ -s "$ROOT/boot/loader/entries/$file" ]] || die "Отсутствует запись загрузчика $file."
    done

    if [[ $GPU_PROFILE == nvidia-open ]]; then
        arch-chroot "$ROOT" dkms status | grep -q nvidia || die 'NVIDIA DKMS не зарегистрирован.'
        for module_dir in "$ROOT"/usr/lib/modules/*; do
            [[ -f "$module_dir/pkgbase" ]] || continue
            case $(<"$module_dir/pkgbase") in
                linux-zen|linux-lts)
                    release=${module_dir##*/}
                    arch-chroot "$ROOT" modinfo -k "$release" nvidia >/dev/null 2>&1 ||
                        die "Нет NVIDIA-модуля для $release."
                    ;;
            esac
        done
    fi

    # Check UUIDs and the root subvolume mount description.
    grep -Fq "UUID=$FS_UUID / btrfs" "$ROOT/etc/fstab" || die 'Неверная запись root в fstab.'
    grep -Fq "UUID=$FS_UUID /var/lib/aurora btrfs" "$ROOT/etc/fstab" || die 'Неверная запись @aurora в fstab.'
    grep -Fq "UUID=$ESP_UUID /boot vfat" "$ROOT/etc/fstab" || die 'Неверная запись ESP в fstab.'

    if ! stage_done baseline-snapshot; then
        arch-chroot "$ROOT" snapper --no-dbus -c root create --type single \
            --cleanup-algorithm number --description "Aurora $VERSION installation baseline"
        stage_mark baseline-snapshot
    fi
    stage_mark core-verify
    echo 'Основная система прошла статическую проверку.'
}

run_postinstall() {
    local rc=0 home_script="/home/$LOGIN/aurora-postinstall.sh"
    [[ -s "$ROOT$home_script" ]] || write_postinstall_script
    if [[ -s "$ROOT/home/$LOGIN/.local/state/aurora/postinstall-complete" ]]; then
        info 'Дополнительные приложения уже установлены.'
        stage_mark official-extra
        stage_mark aur
        return 0
    fi
    say 'Дополнительные официальные пакеты и AUR'
    arch-chroot -u "$LOGIN" "$ROOT" /usr/bin/env \
        HOME="/home/$LOGIN" USER="$LOGIN" LOGNAME="$LOGIN" \
        /usr/bin/bash "$home_script" || rc=$?
    if [[ -s "$ROOT/home/$LOGIN/.local/state/aurora/official-complete" ]]; then
        stage_mark official-extra
    else
        stage_pending official-extra 'optional-official-packages-pending'
    fi
    if [[ -s "$ROOT/home/$LOGIN/.local/state/aurora/aur-complete" ]]; then
        stage_mark aur
    else
        stage_pending aur 'optional-aur-packages-pending'
    fi
    case "$rc" in
        0) info 'Postinstall завершён.' ;;
        2) warn 'Часть дополнительных приложений отложена. Основная система готова.' ;;
        *) stage_pending postinstall "exit-$rc"; warn "Postinstall завершился с кодом $rc. Повтори после загрузки: bash ~/aurora-postinstall.sh" ;;
    esac
    return 0
}

verify_resume_mount() {
    local mounted_fs mounted_root
    mounted_fs=$(blkid -s UUID -o value "$DATA_DEV")
    [[ $mounted_fs == "$FS_UUID" ]] || die 'UUID раздела данных отличается от сохранённого состояния.'
    [[ $(blkid -s UUID -o value "$ESP_PART") == "$ESP_UUID" ]] || die 'UUID ESP отличается от сохранённого состояния.'
    mounted_root=$(findmnt -n -o FSROOT "$ROOT")
    [[ $mounted_root == /@ || $mounted_root == @ ]] || die "Смонтирован неправильный Btrfs subvolume: $mounted_root"
}

collect_login_timezone() {
    read -r -p 'Логин пользователя (латиница): ' LOGIN
    [[ $LOGIN =~ ^[a-z][a-z0-9_-]{0,30}$ ]] || die 'Некорректный логин.'
    case "$LOGIN" in root|daemon|bin|sys|nobody|ftp|dbus|mail|games|systemd*|sddm|avahi|polkitd|http|userdb)
        die 'Это системное имя пользователя.' ;;
    esac
    read -r -p 'Часовой пояс [Europe/Helsinki]: ' answer || answer=''
    ZONE=${answer:-Europe/Helsinki}
    [[ $ZONE =~ ^[A-Za-z0-9_+/-]+$ && -f "/usr/share/zoneinfo/$ZONE" ]] || die 'Неизвестный часовой пояс.'
}

persist_installer() {
    local dest src_id dest_id
    [[ -n $SCRIPT_FILE && -r $SCRIPT_FILE ]] || die 'Не удалось определить исходный файл установщика.'

    install -d -m 700 "$ROOT/root/aurora"
    install -d -m 755 "$ROOT/boot/EFI/AURORA"

    for dest in \
        "$ROOT/root/aurora/aurora_v10.0.sh" \
        "$ROOT/boot/EFI/AURORA/aurora_v10.0.sh"; do
        if [[ -e $dest ]]; then
            src_id=$(stat -c '%d:%i' "$SCRIPT_FILE")
            dest_id=$(stat -c '%d:%i' "$dest")
            [[ $src_id == "$dest_id" ]] && continue
        fi
        install -m 700 "$SCRIPT_FILE" "$dest"
    done
}

prepare_work() {
    WORK=$(mktemp -d /run/aurora.XXXXXXXX)
    chmod 711 "$WORK"
    ROOT=/mnt
    TOP="$WORK/top"
    CONF="$WORK/pacman.conf"
    mkdir -p "$ROOT" "$TOP"
    cp /etc/pacman.conf "$CONF"
    ensure_multilib "$CONF"
}

run_install() {
    package_groups
    check_secure_boot
    network_preflight || die 'Исправь сеть и снова запусти Aurora.'
    select_disk
    check_disk_unmounted
    collect_login_timezone
    get_gpu_profile
    collect_swap_size
    preflight_required_packages
    create_partition_table

    # Keep a copy in the installed root and on the unencrypted ESP so --resume
    # remains available after reboot, even if the Live ISO RAM session is gone.
    persist_installer
    cp "$CONF" "$ROOT/etc/pacman.conf"
    ensure_multilib "$ROOT/etc/pacman.conf"

    install_base_with_pacstrap
    stage_mark base-system
    ensure_multilib "$ROOT/etc/pacman.conf"
    update_target_repositories

    # Required desktop + hardware driver packages must succeed before boot setup.
    install_required_desktop

    configure_target
    configure_snapshots_mount
    write_boot_entries
    create_initial_backup
    verify_core

    # Optional official software and AUR are installed by the saved home postinstaller.
    run_postinstall

    say 'Финальный статус Aurora'
    echo 'Обязательная базовая система: установлена и проверена.'
    if stage_done official-extra; then
        echo 'Дополнительные официальные пакеты: установлены.'
    else
        echo 'Дополнительные официальные пакеты: есть отложенные задачи.'
    fi
    if stage_done aur; then
        echo 'AUR: завершён.'
    else
        echo 'AUR: есть отложенные задачи или postinstall ещё не завершён.'
    fi
    printf '%s\n' "$(date -Is)" > "$STATE_DIR/install-session-finished"
    echo 'Для повторной попытки из Arch Live ISO: bash aurora_v10.0.sh --resume'
    echo 'После первой загрузки: bash ~/aurora-postinstall.sh'
    echo 'После выхода установщика SSD будет размонтирован. Перезагрузи ПК и выбери Aurora в Boot Menu.'
}

run_resume() {
    package_groups
    check_secure_boot
    network_preflight || warn 'Сеть пока недоступна; сетевые этапы будут запрошены повторно.'
    select_disk
    mount_resume_target
    verify_resume_mount

    # Refresh the root and ESP copies of the installer for future recovery.
    persist_installer

    if ! stage_done base-system; then
        install_base_with_pacstrap
    fi
    if [[ ! -s "$ROOT/etc/pacman.conf" ]]; then
        cp "$CONF" "$ROOT/etc/pacman.conf"
    fi
    ensure_multilib "$ROOT/etc/pacman.conf"
    update_target_repositories

    install_required_desktop

    configure_target
    configure_snapshots_mount
    if ! stage_done bootloader; then write_boot_entries; fi
    if ! stage_done initial-backup; then create_initial_backup; fi
    verify_core

    run_postinstall

    say 'Возобновление Aurora завершено'
    echo 'Разметка и форматирование диска не выполнялись.'
    echo 'Основная система проверена; необязательные пакеты можно повторить позднее.'
}

run_check() {
    package_groups
    check_secure_boot
    network_preflight || die 'Проверка сети не пройдена.'
    say 'Проверка пакетов в репозиториях'
    preflight_required_packages
    echo 'Live ISO, сеть и обязательные пакеты проверены. Диск не изменялся.'
}

main() {
    local mode="${1:---help}"
    case "$mode" in
        --help|-h) usage; return 0 ;;
        --plan) show_plan; return 0 ;;
        --check|--install|--resume) [[ $# == 1 ]] || die 'Лишние аргументы.' ;;
        *) usage; exit 2 ;;
    esac

    require_live_iso
    SCRIPT_FILE=$(readlink -f -- "${BASH_SOURCE[0]}")
    [[ -s $SCRIPT_FILE ]] || die 'Не удалось прочитать файл установщика.'
    trap cleanup EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap on_error ERR
    setfont cyr-sun16 2>/dev/null || true
    loadkeys us 2>/dev/null || true

    prepare_work
    if [[ $mode == --check ]]; then
        run_check
        return 0
    fi

    if [[ $mode == --install ]]; then
        run_install
    else
        run_resume
    fi
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
fi

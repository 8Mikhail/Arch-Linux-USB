#!/usr/bin/env bash
# Aurora Universal USB v9.0
# Persistent Arch Linux gaming system for USB SSDs, designed for booting
# across different x86_64 PCs (Intel/AMD CPUs; Intel/AMD/NVIDIA GPUs).
set -Eeuo pipefail

RED=$'\e[31m'; YELLOW=$'\e[33m'; CYAN=$'\e[36m'; RESET=$'\e[0m'
LOG_FILE="/tmp/aurora-universal-$(date +%Y%m%d-%H%M%S).log"
exec > >(tee -a "$LOG_FILE") 2>&1

info(){ printf '%s[INFO]%s %s\n' "$CYAN" "$RESET" "$*"; }
warn(){ printf '%s[WARN]%s %s\n' "$YELLOW" "$RESET" "$*" >&2; }
die(){ printf '%s[ERROR]%s %s\n' "$RED" "$RESET" "$*" >&2; exit 1; }

trap 'rc=$?; warn "Ошибка в строке $LINENO (код $rc). Лог: $LOG_FILE"; if [[ -f /mnt/continue1.sh ]]; then shred -u /mnt/continue1.sh 2>/dev/null || rm -f /mnt/continue1.sh; fi; exit "$rc"' ERR

[[ $EUID -eq 0 ]] || die 'Запустите установщик от root из Arch Linux Live.'
command -v pacstrap >/dev/null || die 'Это не Arch Linux Live или отсутствует pacstrap.'

info 'Aurora Universal USB v9.0 — установка переносимой системы на USB SSD.'
echo 'Важно: используйте USB SSD, а не дешёвую флешку. Все данные выбранного диска будут уничтожены.'

# Determine the physical disk from which the current Arch ISO was booted.
LIVE_SOURCE=''
for p in /run/archiso/bootmnt /run/archiso/airootfs; do
  src=$(findmnt -nro SOURCE "$p" 2>/dev/null | head -n1 || true)
  [[ -n "$src" ]] && LIVE_SOURCE="$src" && break
done

LIVE_PARENT=''
if [[ -n "$LIVE_SOURCE" ]]; then
  LIVE_DEVICE=$(findfs "$LIVE_SOURCE" 2>/dev/null || true)
  [[ -n "$LIVE_DEVICE" ]] || LIVE_DEVICE="$LIVE_SOURCE"

  if [[ -b "$LIVE_DEVICE" ]]; then
    live_pk=$(lsblk -no PKNAME "$LIVE_DEVICE" 2>/dev/null | head -n1 || true)
    [[ -n "$live_pk" ]] && LIVE_PARENT="/dev/$live_pk" || LIVE_PARENT="$LIVE_DEVICE"
  fi
fi

info 'Физические диски:'
lsblk -e7 -d -o NAME,PATH,SIZE,MODEL,TRAN,ROTA,TYPE
printf '\n'

read -rp 'Устройство назначения (например /dev/sda или /dev/nvme1n1): ' DISK
[[ "$DISK" == /dev/* ]] || DISK="/dev/$DISK"
[[ -b "$DISK" ]] || die "Диск $DISK не найден."
[[ "$(lsblk -dnro TYPE "$DISK")" == disk ]] || die 'Выберите целый физический диск, а не раздел.'

DISK_REAL=$(readlink -f "$DISK")
[[ -z "$LIVE_PARENT" || "$DISK_REAL" != "$(readlink -f "$LIVE_PARENT")" ]] || die 'Выбран диск, с которого запущен Live USB. Установка на него запрещена.'

# Refuse disks with mounted partitions; never unmount arbitrary user filesystems silently.
while read -r node; do
  mounted=$(lsblk -nrpo MOUNTPOINT "$node" | sed '/^[[:space:]]*$/d')

  if [[ -n "$mounted" ]] || findmnt -rn -S "$node" >/dev/null 2>&1; then
    lsblk -o NAME,SIZE,FSTYPE,MOUNTPOINT "$node"
    die "На $node есть смонтированная файловая система. Размонтируйте её вручную и повторите запуск."
  fi
done < <(lsblk -nrpo NAME "$DISK")

SIZE_BYTES=$(lsblk -bndo SIZE "$DISK")
(( SIZE_BYTES >= 40*1024*1024*1024 )) || warn 'Для Aurora с KDE и игровыми пакетами рекомендуется USB SSD от 128 ГБ.'

echo
warn "БУДУТ ПОЛНОСТЬЮ УДАЛЕНЫ ВСЕ РАЗДЕЛЫ И ДАННЫЕ НА $DISK ($(lsblk -dnro SIZE,MODEL "$DISK"))"

TRANSPORT=$(lsblk -dnro TRAN "$DISK")
[[ "$TRANSPORT" == usb ]] || warn "Контроллер сообщает TRAN='$TRANSPORT', а не usb. Убедитесь, что выбран именно переносной накопитель."

read -rp 'Для подтверждения введите ERASE: ' CONFIRM
[[ "$CONFIRM" == ERASE ]] || die 'Отменено пользователем.'

read -rp 'Имя пользователя (латиница): ' USERNAME
[[ "$USERNAME" =~ ^[a-z_][a-z0-9_-]*$ ]] || die 'Некорректное имя пользователя.'

read -rsp "Пароль пользователя $USERNAME: " USER_PASS
echo
read -rsp 'Повторите пароль: ' USER_PASS2
echo
[[ "$USER_PASS" == "$USER_PASS2" ]] || die 'Пароли не совпадают.'

read -rsp 'Пароль root: ' ROOT_PASS
echo
read -rsp 'Повторите пароль root: ' ROOT_PASS2
echo
[[ "$ROOT_PASS" == "$ROOT_PASS2" ]] || die 'Пароли root не совпадают.'

read -rp 'Часовой пояс (например Europe/Helsinki, Europe/Moscow, Asia/Novokuznetsk) [Europe/Helsinki]: ' TIMEZONE
TIMEZONE=${TIMEZONE:-Europe/Helsinki}
[[ -e "/usr/share/zoneinfo/$TIMEZONE" ]] || die "Неизвестный часовой пояс: $TIMEZONE"

read -rp 'Имя компьютера [aurora-usb]: ' HOSTNAME
HOSTNAME=${HOSTNAME:-aurora-usb}
[[ "$HOSTNAME" =~ ^[a-zA-Z0-9][a-zA-Z0-9.-]*$ ]] || die 'Некорректное имя компьютера.'

# Network and mirrors. Reflector is optional on the ISO; pacman remains the fallback.
if ! ping -c1 -W3 archlinux.org >/dev/null 2>&1; then
  warn 'Нет ответа от archlinux.org. Проверьте сеть (iwctl / nmcli); установка пакетов может не пройти.'
fi

if command -v reflector >/dev/null 2>&1; then
  timeout 30 reflector --latest 20 --protocol https --sort rate --save /etc/pacman.d/mirrorlist || warn 'Reflector не смог обновить зеркала; используются зеркала ISO.'
fi

info 'Разметка GPT для загрузки UEFI и Legacy BIOS…'

for part in $(lsblk -nrpo NAME "$DISK" | tail -n +2); do
  swapoff "$part" 2>/dev/null || true
done

wipefs -af "$DISK"
parted -s "$DISK" mklabel gpt
parted -s "$DISK" mkpart BIOS_GRUB 1MiB 3MiB
parted -s "$DISK" set 1 bios_grub on
parted -s "$DISK" mkpart ESP fat32 3MiB 1027MiB
parted -s "$DISK" set 2 esp on
parted -s "$DISK" mkpart AURORA btrfs 1027MiB 100%

partprobe "$DISK" || true
udevadm settle

if [[ "$DISK" =~ nvme|mmcblk ]]; then
  PART_ESP="${DISK}p2"
  PART_ROOT="${DISK}p3"
else
  PART_ESP="${DISK}2"
  PART_ROOT="${DISK}3"
fi

for _ in {1..20}; do
  [[ -b "$PART_ESP" && -b "$PART_ROOT" ]] && break
  sleep 0.5
done

[[ -b "$PART_ESP" && -b "$PART_ROOT" ]] || die 'Ядро не создало разделы после partprobe.'

mkfs.fat -F32 -n AURORA_EFI "$PART_ESP"
mkfs.btrfs -f -L AURORA_USB "$PART_ROOT"

info 'Создание Btrfs subvolumes…'

mount "$PART_ROOT" /mnt

for sub in @ @home @var_log @var_cache @snapshots @swap; do
  btrfs subvolume create "/mnt/$sub"
done

umount /mnt

# No forced ssd/discard flags: the same filesystem may be on SATA/NVMe/USB bridges.
BTRFS_OPTS='noatime,compress=zstd:3,space_cache=v2'

mount -o "$BTRFS_OPTS,subvol=@" "$PART_ROOT" /mnt

mkdir -p /mnt/{home,var/log,var/cache,swap,.snapshots,boot/efi}

mount -o "$BTRFS_OPTS,subvol=@home" "$PART_ROOT" /mnt/home
mount -o "$BTRFS_OPTS,subvol=@var_log" "$PART_ROOT" /mnt/var/log
mount -o "$BTRFS_OPTS,subvol=@var_cache" "$PART_ROOT" /mnt/var/cache
mount -o "$BTRFS_OPTS,subvol=@swap" "$PART_ROOT" /mnt/swap
mount -o "$BTRFS_OPTS,subvol=@snapshots" "$PART_ROOT" /mnt/.snapshots
mount "$PART_ESP" /mnt/boot/efi

info 'Установка базовой системы и двух универсальных ядер…'

pacstrap -K /mnt \
  base base-devel linux linux-headers linux-lts linux-lts-headers \
  linux-firmware amd-ucode intel-ucode mkinitcpio btrfs-progs \
  grub efibootmgr dosfstools mtools sudo networkmanager iwd pciutils \
  bluez bluez-utils git curl wget rsync reflector nano vim wpa_supplicant \
  zsh snapper snap-pac grub-btrfs inotify-tools

genfstab -U /mnt >> /mnt/etc/fstab
sed -i 's/^#\?ParallelDownloads.*/ParallelDownloads = 10/' /mnt/etc/pacman.conf

# Generate chroot continuation with safely quoted values (including passwords).
info 'Создание /mnt/continue1.sh…'

{
  printf '#!/usr/bin/env bash\nset -Eeuo pipefail\n'
  printf 'USERNAME=%q\nUSER_PASS=%q\nROOT_PASS=%q\nTIMEZONE=%q\nHOSTNAME=%q\nDISK=%q\n' \
    "$USERNAME" "$USER_PASS" "$ROOT_PASS" "$TIMEZONE" "$HOSTNAME" "$DISK"

  cat <<'CHROOT'
info(){ echo "[INFO] $*"; }
warn(){ echo "[WARN] $*" >&2; }
die(){ echo "[ERROR] $*" >&2; exit 1; }

PACMAN_FAILED=()
AUR_FAILED=()

# These variables are initialized only after the user and home directory exist.
HOME_DIR=''
REINSTALL_FILE=''

write_reinstall_file() {
  local tmp
  local user_group

  # Do not create reinstall.sh before the home directory exists.
  [[ -n "$HOME_DIR" && -d "$HOME_DIR" ]] || return 0

  user_group=$(id -gn "$USERNAME") || {
    warn "Не удалось определить группу пользователя $USERNAME."
    return 0
  }

  REINSTALL_FILE="${HOME_DIR}/reinstall.sh"

  # Create the temporary file in the same directory for atomic replacement.
  tmp=$(mktemp "${HOME_DIR}/.reinstall.sh.XXXXXX") || {
    warn 'Не удалось создать временный файл reinstall.sh.'
    return 0
  }

  if ! {
    printf '#!/usr/bin/env bash\nset -uo pipefail\n'
    printf 'USER_NAME=%q\n' "$USERNAME"
    printf 'USER_HOME=%q\n' "$HOME_DIR"

    if ((${#PACMAN_FAILED[@]} || ${#AUR_FAILED[@]})); then
      printf 'HAS_FAILURES=true\n'
    else
      printf 'HAS_FAILURES=false\n'
    fi

    printf 'PACMAN_FAILED=('
    for pkg in "${PACMAN_FAILED[@]}"; do
      printf ' %q' "$pkg"
    done
    printf ' )\n'

    printf 'AUR_FAILED=('
    for pkg in "${AUR_FAILED[@]}"; do
      printf ' %q' "$pkg"
    done
    printf ' )\n'

    cat <<'RETRY'
[[ $EUID -eq 0 ]] || {
  echo 'Запустите через sudo.'
  exit 1
}

echo '[INFO] Обновление базы пакетов…'
pacman -Syu --noconfirm || true

if ((${#PACMAN_FAILED[@]})); then
  echo '[INFO] Повторная установка официальных пакетов…'
  pacman -S --needed --noconfirm "${PACMAN_FAILED[@]}" || true
fi

if ((${#AUR_FAILED[@]})); then
  echo '[INFO] Повторная установка AUR-пакетов…'

  if command -v yay >/dev/null 2>&1 &&
     id "$USER_NAME" >/dev/null 2>&1; then

    runuser -u "$USER_NAME" -- \
      env HOME="$USER_HOME" \
      yay -S --needed --noconfirm "${AUR_FAILED[@]}" || true
  else
    echo 'yay или пользователь не найден; AUR-пакеты пропущены.'
  fi
fi

echo 'Повторная попытка завершена. Проверьте сообщения выше.'
RETRY
  } > "$tmp"; then
    rm -f -- "$tmp"
    warn 'Не удалось записать содержимое reinstall.sh.'
    return 0
  fi

  if ! chmod 750 "$tmp" ||
     ! chown "${USERNAME}:${user_group}" "$tmp"; then
    rm -f -- "$tmp"
    warn 'Не удалось установить права или владельца reinstall.sh.'
    return 0
  fi

  if ! mv -f -- "$tmp" "$REINSTALL_FILE"; then
    rm -f -- "$tmp"
    warn 'Не удалось установить обновлённый reinstall.sh.'
    return 0
  fi
}

add_pacman_failed() {
  PACMAN_FAILED+=("$1")
  write_reinstall_file
}

add_aur_failed() {
  AUR_FAILED+=("$1")
  write_reinstall_file
}

install_one() {
  local p="$1"

  if ! pacman -S --needed --noconfirm "$p"; then
    warn "Не установлен пакет: $p"
    add_pacman_failed "$p"
  fi
}

install_group_or_packages() {
  local group="$1"
  shift

  if pacman -S --needed --noconfirm "$group"; then
    return 0
  fi

  warn "Группа/набор $group не установлена целиком; пробую пакеты по одному."

  for p in "$@"; do
    install_one "$p"
  done
}

# Locale, timezone and host identity.
ln -sf "/usr/share/zoneinfo/${TIMEZONE}" /etc/localtime
hwclock --systohc || true

sed -i -E 's/^#(ru_RU.UTF-8 UTF-8)/\1/; s/^#(en_US.UTF-8 UTF-8)/\1/' /etc/locale.gen
locale-gen

printf 'LANG=ru_RU.UTF-8\n' > /etc/locale.conf
printf 'KEYMAP=ru\nFONT=cyr-sun16\n' > /etc/vconsole.conf

echo "$HOSTNAME" > /etc/hostname

cat > /etc/hosts <<EOF
127.0.0.1 localhost
::1 localhost
127.0.1.1 ${HOSTNAME}.localdomain ${HOSTNAME}
EOF

printf 'root:%s\n' "$ROOT_PASS" | chpasswd

for g in wheel audio video storage input; do
  getent group "$g" >/dev/null 2>&1 || groupadd "$g"
done

# Create the user before writing reinstall.sh.
if ! id "$USERNAME" >/dev/null 2>&1; then
  useradd -m -G wheel,audio,video,storage,input -s /usr/bin/zsh "$USERNAME"
fi

printf '%s:%s\n' "$USERNAME" "$USER_PASS" | chpasswd

# Determine the actual home directory from the passwd database.
PASSWD_ENTRY=$(getent passwd "$USERNAME") || die "Пользователь $USERNAME не найден."

IFS=: read -r _ _ _ _ _ HOME_DIR _ <<< "$PASSWD_ENTRY"

[[ "$HOME_DIR" == /* ]] || die "Некорректный домашний каталог: $HOME_DIR"

USER_GROUP=$(id -gn "$USERNAME") || die "Не удалось определить группу пользователя."

mkdir -p -- "$HOME_DIR"
chown "$USERNAME:$USER_GROUP" "$HOME_DIR"

# The home directory now exists. Create reinstall.sh immediately.
REINSTALL_FILE="${HOME_DIR}/reinstall.sh"
write_reinstall_file

info "reinstall.sh создан: $REINSTALL_FILE"

install -d -m 750 /etc/sudoers.d
echo '%wheel ALL=(ALL:ALL) ALL' > /etc/sudoers.d/10-wheel
chmod 440 /etc/sudoers.d/10-wheel
visudo -cf /etc/sudoers >/dev/null

# Multilib and generic graphics stack. These drivers cover Intel/AMD and Nouveau fallback.
sed -i '/^#\[multilib\]/,/^#Include/ s/^#//' /etc/pacman.conf

pacman -Syu --noconfirm

for p in mesa lib32-mesa vulkan-radeon lib32-vulkan-radeon \
  vulkan-intel lib32-vulkan-intel vulkan-nouveau \
  lib32-vulkan-nouveau vulkan-tools zsh-autosuggestions \
  zsh-syntax-highlighting; do
  install_one "$p"
done

# Full initramfs: no hardware-specific autodetect.
if [[ -f /etc/mkinitcpio.conf ]]; then
  sed -i -E \
    's/^MODULES=.*/MODULES=()/; s/^HOOKS=.*/HOOKS=(base udev microcode modconf keyboard keymap consolefont block filesystems fsck)/' \
    /etc/mkinitcpio.conf
fi

mkinitcpio -P

# Install both UEFI removable-media fallback and Legacy BIOS GRUB.
# No NVRAM boot entry is created on the installation PC.
grub-install --target=x86_64-efi --efi-directory=/boot/efi --removable --no-nvram --recheck

# Legacy BIOS boot on GPT uses the dedicated BIOS boot partition.
grub-install --target=i386-pc --recheck "$DISK" || warn "BIOS GRUB не установлен; UEFI-загрузка остаётся доступной."

sed -i -E \
  's/^GRUB_CMDLINE_LINUX_DEFAULT=.*/GRUB_CMDLINE_LINUX_DEFAULT="loglevel=3 quiet"/; s/^GRUB_CMDLINE_LINUX=.*/GRUB_CMDLINE_LINUX="rootflags=subvol=@"/' \
  /etc/default/grub

grep -q '^GRUB_CMDLINE_LINUX=' /etc/default/grub || \
  echo 'GRUB_CMDLINE_LINUX="rootflags=subvol=@"' >> /etc/default/grub

grub-mkconfig -o /boot/grub/grub.cfg

# Core services.
systemctl enable NetworkManager bluetooth

# Desktop, audio, games and utilities.
for p in plasma-meta sddm konsole dolphin ark partitionmanager plasma-nm bluedevil \
  pipewire pipewire-alsa pipewire-pulse wireplumber pavucontrol \
  noto-fonts noto-fonts-cjk noto-fonts-emoji ttf-liberation \
  steam gamemode lib32-gamemode mangohud lib32-mangohud gamescope \
  lutris wine wine-mono wine-gecko winetricks \
  discord telegram-desktop obs-studio vlc unrar 7zip gvfs-mtp \
  xdotool sshfs python-websockets libxcrypt-compat; do
  install_one "$p"
done

systemctl enable sddm

# zsh + Oh My Zsh + requested plugins. Do not overwrite an existing user config.
if [[ ! -d "${HOME_DIR}/.oh-my-zsh" ]]; then
  runuser -u "$USERNAME" -- env HOME="$HOME_DIR" RUNZSH=no CHSH=no \
    sh -c 'curl -fsSL https://raw.githubusercontent.com/ohmyzsh/ohmyzsh/master/tools/install.sh | sh' || \
    warn 'Oh My Zsh не установлен (можно повторить после подключения к интернету).'
fi

ZSH_CUSTOM="${HOME_DIR}/.oh-my-zsh/custom"

install -d -o "$USERNAME" -g "$USER_GROUP" "$ZSH_CUSTOM/plugins"

for repo in zsh-users/zsh-autosuggestions zsh-users/zsh-syntax-highlighting; do
  name=${repo##*/}

  if [[ ! -d "$ZSH_CUSTOM/plugins/$name" ]]; then
    runuser -u "$USERNAME" -- \
      git clone --depth=1 "https://github.com/${repo}.git" \
      "$ZSH_CUSTOM/plugins/$name" || warn "Не удалось получить $name."
  fi
done

if [[ -f "${HOME_DIR}/.zshrc" ]]; then
  sed -i 's/^plugins=.*/plugins=(git sudo zsh-autosuggestions zsh-syntax-highlighting)/' "${HOME_DIR}/.zshrc"

  grep -q '^plugins=' "${HOME_DIR}/.zshrc" || \
    echo 'plugins=(git sudo zsh-autosuggestions zsh-syntax-highlighting)' >> "${HOME_DIR}/.zshrc"

  chown "$USERNAME:$USER_GROUP" "${HOME_DIR}/.zshrc"
fi

chsh -s /usr/bin/zsh "$USERNAME"

# Snapper configs are created on first boot after the system is mounted normally.

# NVIDIA is deliberately NOT forced into initramfs and is configured on the actual
# machine at first boot. Generic Mesa/Nouveau remains available if proprietary modules fail.
install -d /usr/local/lib/aurora /var/lib/aurora

cat > /usr/local/lib/aurora/auto-gpu.sh <<'GPU'
#!/usr/bin/env bash
set -u

LOG=/var/log/aurora-auto-gpu.log
exec >>"$LOG" 2>&1

echo "===== GPU detection $(date -Is) ====="

command -v lspci >/dev/null || pacman -S --needed --noconfirm pciutils || exit 1

GPU_ID=$(lspci -Dn | awk '$2 ~ /^03/ {print $3}' | sort | tr '\n' ' ')

STATE=/var/lib/aurora/gpu-hardware-id
MODE=/var/lib/aurora/gpu-driver-mode

HAS_NVIDIA=0

lspci -Dn | awk '$2 ~ /^03/ && $3 ~ /^10de:/ {found=1} END {exit !found}' && HAS_NVIDIA=1 || true

if [[ -f "$STATE" && "$(cat "$STATE")" == "$GPU_ID" ]]; then
  if [[ "$HAS_NVIDIA" -eq 0 ]]; then
    echo 'GPU set unchanged; Mesa stack remains active.'
    exit 0
  fi

  if [[ -f "$MODE" && "$(cat "$MODE")" == nvidia-open ]] && command -v nvidia-smi >/dev/null && nvidia-smi >/dev/null 2>&1; then
    echo 'GPU set unchanged; NVIDIA driver is already working.'
    exit 0
  fi

  if [[ -f "$MODE" && "$(cat "$MODE")" == nouveau ]]; then
    echo 'This GPU previously used Nouveau fallback; skipping repeated driver installation.'
    exit 0
  fi
fi

if [[ "$HAS_NVIDIA" -eq 0 ]]; then
  echo 'NVIDIA GPU not found; Intel/AMD/Mesa stack is ready.'
  printf '%s\n' "$GPU_ID" > "$STATE"
  echo mesa > "$MODE"
  exit 0
fi

if ! ping -c1 -W3 archlinux.org >/dev/null 2>&1; then
  echo 'No network: keep Nouveau fallback and retry NVIDIA setup on next boot.'
  exit 0
fi

# Current Arch open kernel modules support Turing and newer.
pacman -Syu --noconfirm || {
  echo 'Update unavailable; keep Nouveau and retry next boot.'
  exit 0
}

if pacman -S --needed --noconfirm dkms linux-headers linux-lts-headers nvidia-open-dkms nvidia-utils lib32-nvidia-utils nvidia-settings; then
  depmod -a || true
  modprobe -r nouveau 2>/dev/null || true
  modprobe nvidia || true

  if command -v nvidia-smi >/dev/null && nvidia-smi >/dev/null 2>&1; then
    pacman -Rns --noconfirm vulkan-nouveau lib32-vulkan-nouveau || true
    mkinitcpio -P || true

    echo 'NVIDIA open driver initialized successfully.'

    pacman -S --needed --noconfirm cuda || echo 'CUDA toolkit не установился; драйвер продолжает работать.'

    printf '%s\n' "$GPU_ID" > "$STATE"
    echo nvidia-open > "$MODE"
    exit 0
  fi

  echo 'Open driver did not initialize this GPU; reverting to Nouveau.'

  pacman -Rns --noconfirm nvidia-open-dkms nvidia-utils lib32-nvidia-utils nvidia-settings || true
  pacman -S --needed --noconfirm vulkan-nouveau lib32-vulkan-nouveau || true

  rm -f /etc/modprobe.d/*nvidia*.conf /etc/modprobe.d/nvidia*.conf
  mkinitcpio -P || true
else
  echo 'Could not install NVIDIA open driver; using Nouveau fallback.'
  pacman -S --needed --noconfirm vulkan-nouveau lib32-vulkan-nouveau || true
fi

printf '%s\n' "$GPU_ID" > "$STATE"
echo nouveau > "$MODE"
GPU

chmod 755 /usr/local/lib/aurora/auto-gpu.sh

cat > /etc/systemd/system/aurora-auto-gpu.service <<'UNIT'
[Unit]
Description=Detect destination PC GPU and configure compatible driver
Wants=network-online.target
After=network-online.target
Before=display-manager.service

[Service]
Type=oneshot
ExecStart=/usr/local/lib/aurora/auto-gpu.sh
RemainAfterExit=yes
Restart=on-failure
RestartSec=45

[Install]
WantedBy=multi-user.target
UNIT

systemctl enable aurora-auto-gpu.service

# First-boot continuation: Snapper, timers, OpenXR runtime if installed, cleanup.
{
  printf '#!/usr/bin/env bash\nset -Eeuo pipefail\n'
  printf 'USER_NAME=%q\n' "$USERNAME"

  cat <<'FIRSTBOOT'
echo '[INFO] Настройка Snapper…'

# Snapper must create its config while /.snapshots is not mounted and does not exist.
if ! snapper list-configs 2>/dev/null | grep -q '^root[[:space:]]'; then
  if mountpoint -q /.snapshots; then
    umount /.snapshots
  fi

  rm -rf /.snapshots
  snapper -c root create-config /

  if btrfs subvolume show /.snapshots >/dev/null 2>&1; then
    btrfs subvolume delete /.snapshots
  fi

  mkdir -p /.snapshots
  mount /.snapshots
  chmod 750 /.snapshots
fi

if ! snapper list-configs 2>/dev/null | grep -q '^home[[:space:]]'; then
  snapper -c home create-config /home || echo 'Snapper home config не создан.'
fi

systemctl enable --now snapper-timeline.timer snapper-cleanup.timer || true
systemctl enable --now grub-btrfsd.service 2>/dev/null || true

# Activate WiVRn only if its runtime library is actually installed.
if [[ -f /usr/lib/wivrn/libopenxr_wivrn.so ]]; then
  install -d -o "$USER_NAME" -g "$USER_NAME" "/home/$USER_NAME/.config/openxr/1"

  cat > "/home/$USER_NAME/.config/openxr/1/active_runtime.json" <<'OXR'
{"file_format_version":"1.0.0","runtime":{"name":"WiVRn","library_path":"/usr/lib/wivrn/libopenxr_wivrn.so"}}
OXR

  chown -R "$USER_NAME:$USER_NAME" "/home/$USER_NAME/.config/openxr"
fi

systemctl disable snapper-firstboot.service 2>/dev/null || true
rm -f "/home/$USER_NAME/continue2.sh"

echo '[INFO] Первый запуск завершён.'
FIRSTBOOT
} > "${HOME_DIR}/continue2.sh"

chmod 750 "${HOME_DIR}/continue2.sh"
chown "$USERNAME:$USER_GROUP" "${HOME_DIR}/continue2.sh"

cat > /etc/systemd/system/snapper-firstboot.service <<UNIT
[Unit]
Description=Aurora first boot setup
After=local-fs.target network-online.target
Wants=network-online.target
ConditionPathExists=${HOME_DIR}/continue2.sh

[Service]
Type=oneshot
ExecStart=${HOME_DIR}/continue2.sh

[Install]
WantedBy=multi-user.target
UNIT

systemctl enable snapper-firstboot.service

# Optional AUR software. Failed packages are recorded safely for reinstall.sh.
if ! pacman -Q yay-bin >/dev/null 2>&1; then
  if runuser -u "$USERNAME" -- env HOME="$HOME_DIR" \
    bash -c 'cd /tmp && rm -rf yay-bin && git clone https://aur.archlinux.org/yay-bin.git yay-bin && cd yay-bin && makepkg -f --noconfirm' &&
    pacman -U --noconfirm /tmp/yay-bin/yay-bin-*.pkg.tar.zst; then
    :
  else
    warn 'yay-bin не собрался; AUR-пакеты будут пропущены.'
  fi
fi

if command -v yay >/dev/null 2>&1; then
  AUR_PACKAGES=(
    portproton monado-git envision-xr-git wivrn-dashboard wivrn-server
    waywallen waywallen-display xr-hardware openhmd libuvc cnmatrix lito
    opencomposite-git openxr-loader-git xrizer-common-git xrizer-git
    game-devices-udev xpadneo-dkms protonup-qt onlyoffice-bin
    yandex-music yandex-browser amneziavpn-bin
    python-gevent-eventemitter ttf-ms-fonts davinci-resolve powershell-bin
  )

  for pkg in "${AUR_PACKAGES[@]}"; do
    info "AUR: $pkg"

    if ! runuser -u "$USERNAME" -- env HOME="$HOME_DIR" \
      yay -S --needed --noconfirm "$pkg" </dev/null; then
      warn "Не установлен AUR-пакет: $pkg"
      add_aur_failed "$pkg"
    fi
  done
fi

systemctl enable AmneziaVPN.service 2>/dev/null || true

# Final user permissions and cleanup.
chown -R "$USERNAME:$USER_GROUP" "$HOME_DIR"

rm -f /continue1.sh

info 'Этап chroot завершён.'
echo 'Перезагрузите компьютер. На первом запуске Aurora выполнит настройку Snapper и определит GPU.'
CHROOT
} > /mnt/continue1.sh

chmod 700 /mnt/continue1.sh

info 'Выполнение chroot-этапа…'
arch-chroot /mnt /bin/bash /continue1.sh

# Ask about failed packages only after the chroot script has generated reinstall.sh.
REINSTALL_HOST="/mnt/home/${USERNAME}/reinstall.sh"

if [[ -s "$REINSTALL_HOST" ]] && grep -q '^HAS_FAILURES=true$' "$REINSTALL_HOST"; then
  echo
  info 'Есть пакеты, которые не удалось установить.'

  read -rp 'Сразу запустить повторную установку из Live-среды? [YES/NO]: ' ANSWER

  if [[ "$ANSWER" == YES ]]; then
    arch-chroot /mnt /bin/bash "/home/${USERNAME}/reinstall.sh" || warn 'Повторная установка завершилась с ошибками.'
  fi
fi

sync
umount -R /mnt

info 'Aurora Universal USB v9.0 установлена.'

echo 'Загрузка: выбирайте USB SSD в Boot Menu; установлены UEFI removable fallback и Legacy BIOS GRUB.'
echo 'Переносимость: система использует UUID файловых систем и EFI removable fallback.'
echo 'GPU: Intel/AMD работают на Mesa; NVIDIA на целевом ПК настраивается сервисом aurora-auto-gpu.'
echo 'Ядра: linux и linux-lts; initramfs собран без autodetect для разных USB/SATA/NVMe контроллеров.'
echo 'Ограничение: поддерживаются x86_64 Intel/AMD; ARM и 32-битные UEFI не поддерживаются.'
echo 'Примечание: Secure Boot должен быть отключён, если вы не настраивали собственную подпись загрузчика.'
#!/usr/bin/env bash
# =============================================================================
#  Arch Gaming Installer "Aurora" v8.5-r2
#  CachyOS kernel + KDE Plasma + Btrfs/Snapper + NVIDIA + Steam/PortProton
#  WiVRn/Pico 4 + Waywallen + CUDA + DaVinci Resolve + русский язык
#  UEFI/GPT, /boot/efi, efibootmgr "Arch Linux" первым
#  v8.5-r2: fixes, progress TTY, measured mirrors, USB safeguards
# =============================================================================
set -euo pipefail

loadkeys ru 2>/dev/null || true
setfont cyr-sun16 2>/dev/null || true

RED=$'\e[31m'; GRN=$'\e[32m'; YLW=$'\e[33m'; CYN=$'\e[36m'; RST=$'\e[0m'
LOG_FILE="/tmp/arch_install_$(date +%Y%m%d_%H%M%S).log"

# Сохраняем настоящий TTY через util-linux script: pacman/yay показывают
# индикаторы прогресса только при наличии терминала. script пишет лог и
# одновременно оставляет интерактивный терминал доступным.
if [[ -z "${AURORA_SCRIPT_SESSION:-}" ]] && command -v script &>/dev/null; then
  export AURORA_SCRIPT_SESSION=1 LOG_FILE
  SCRIPT_SELF=$(readlink -f -- "$0")
  SCRIPT_COMMAND=$(printf 'bash %q' "$SCRIPT_SELF")
  exec script -q -e -f -c "$SCRIPT_COMMAND" "$LOG_FILE"
fi
if [[ -z "${AURORA_SCRIPT_SESSION:-}" ]]; then
  warn_log="util-linux script не найден: логирование отключено, чтобы не терять TTY-прогресс pacman/yay."
  printf '[WARN] %s\n' "$warn_log" >&2
fi

# Включаем цвет и индикатор прогресса pacman в Live CD.
enable_pacman_progress() {
  local conf="$1"
  [[ -f "$conf" ]] || return 0
  grep -qE '^[[:space:]]*Color([[:space:]]|$)' "$conf" ||
    sed -i '/^\[options\]/a Color' "$conf"
  grep -qE '^[[:space:]]*ILoveCandy([[:space:]]|$)' "$conf" ||
    sed -i '/^\[options\]/a ILoveCandy' "$conf"
}
if [[ $EUID -ne 0 ]]; then
  printf '[ERROR] Запустите от root (Live CD).\n' >&2
  exit 1
fi
enable_pacman_progress /etc/pacman.conf

info()  { echo -e "${CYN}[INFO]${RST} $*"; }
warn()  { echo -e "${YLW}[WARN]${RST} $*"; }
error() { echo -e "${RED}[ERROR]${RST} $*" >&2; exit 1; }

# ---------- Проверки ----------
[[ $EUID -eq 0 ]] || error "Запустите от root (Live CD)."
[[ -d /sys/firmware/efi ]] || error "Нужен UEFI. Включите UEFI, отключите CSM."
ping -c1 -W3 archlinux.org &>/dev/null || warn "Интернет не отвечает (iwctl / nmcli)."

# ---------- Безопасность USB и функции зеркал ----------
get_parent_disk() {
  local dev="$1" parent
  [[ -b "$dev" ]] || return 1
  parent=$(lsblk -ndo PKNAME "$dev" 2>/dev/null | head -n1)
  if [[ -n "$parent" ]]; then
    printf '/dev/%s\n' "$parent"
  else
    lsblk -ndo NAME "$dev" | head -n1 | sed 's#^#/dev/#'
  fi
}

# Не позволяем случайно стереть USB-носитель, с которого загружен Archiso.
LIVE_DISK=""
for live_mount in /run/archiso/bootmnt /run/archiso/airootfs; do
  live_src=$(findmnt -nro SOURCE --target "$live_mount" 2>/dev/null | head -n1 || true)
  live_src=${live_src%%[*}
  if [[ "$live_src" == /dev/* ]]; then
    LIVE_DISK=$(get_parent_disk "$live_src" 2>/dev/null || true)
    [[ -n "$LIVE_DISK" ]] && break
  fi
done

# ---------- Ввод ----------
echo; info "Доступные диски:"
lsblk -e7 -o NAME,SIZE,MODEL,TRAN,TYPE,MOUNTPOINTS
echo
read -rp "Диск для УДАЛЕНИЯ (например sda / nvme0n1): " DISK
DISK="/dev/${DISK#/dev/}"
[[ -b "$DISK" ]] || error "Устройство $DISK не найдено."
[[ "$(lsblk -ndo TYPE "$DISK")" == "disk" ]] || error "$DISK не является целым диском. Выберите диск, а не раздел."
if [[ -n "$LIVE_DISK" && "$DISK" == "$LIVE_DISK" ]]; then
  error "$DISK — носитель, с которого загружен Live CD. Стирание запрещено."
fi
if lsblk -nrpo MOUNTPOINT "$DISK" | grep -q '[^[:space:]]'; then
  error "На $DISK есть смонтированные разделы. Размонтируйте их и запустите установщик заново."
fi
warn "ВСЕ ДАННЫЕ НА $DISK БУДУТ УНИЧТОЖЕНЫ!"
read -rp "Введите YES заглавными: " CONFIRM
[[ "$CONFIRM" == "YES" ]] || error "Отменено."

read -rp "Имя пользователя (латиница): " USERNAME
[[ "$USERNAME" =~ ^[a-z_][a-z0-9_-]*$ ]] || error "Некорректное имя. Используйте латиницу, цифры, _ или -; первый символ — буква или _."
(( ${#USERNAME} <= 32 )) || error "Имя пользователя не должно быть длиннее 32 символов."
read -rsp "Пароль $USERNAME: " USER_PASS; echo
read -rsp "Повторите пароль $USERNAME: " USER_PASS2; echo
[[ -n "$USER_PASS" ]] || error "Пароль пользователя не может быть пустым."
[[ "$USER_PASS" == "$USER_PASS2" ]] || error "Пароли не совпадают."
read -rsp "Пароль root: " ROOT_PASS; echo
read -rsp "Повторите пароль root: " ROOT_PASS2; echo
[[ -n "$ROOT_PASS" ]] || error "Пароль root не может быть пустым."
[[ "$ROOT_PASS" == "$ROOT_PASS2" ]] || error "Пароли root не совпадают."

# ---------- Диагностика USB/xHCI до любых операций записи ----------
if dmesg --color=never 2>/dev/null | grep -Eiq 'xhci_hcd.*(error|timeout|not responding|host controller died)|Buffer I/O error|I/O error, dev'; then
  warn "В журнале ядра уже есть USB/xHCI или I/O ошибки. Это может быть флешка Live CD, порт, кабель, питание, накопитель или USB-контроллер."
  warn "Скрипт не может универсально исправить сбой xHCI: параметр quirks без точного PCI ID/лога может усугубить проблему."
  warn "Проверьте: dmesg -T; lsblk -o NAME,MODEL,SERIAL,TRAN,SIZE,MOUNTPOINTS; smartctl -a /dev/ЦЕЛЕВОЙ_ДИСК (если поддерживается)."
  read -rp "Продолжить несмотря на предупреждения? Введите YES: " USB_CONTINUE
  [[ "$USB_CONTINUE" == "YES" ]] || error "Установка остановлена из-за ошибок USB/I/O."
fi

# ---------- Функции зеркал ----------
fix_mirrors() {
  local f
  for f in /etc/pacman.d/mirrorlist /etc/pacman.d/cachyos-mirrorlist \
           /etc/pacman.d/cachyos-v3-mirrorlist /etc/pacman.d/cachyos-v4-mirrorlist; do
    [[ -f "$f" ]] || continue
    sed -i '/repository\.su/d' "$f" 2>/dev/null || true
  done
}

write_fallback_mirrors() {
  cat > /etc/pacman.d/mirrorlist <<'MIRR'
Server = https://mirror.yandex.ru/archlinux/$repo/os/$arch
Server = https://mirrors.kernel.org/archlinux/$repo/os/$arch
Server = https://ord.mirror.rackspace.com/archlinux/$repo/os/$arch
MIRR
}

sync_with_retry() {
  if ! pacman -Syy --noconfirm; then
    warn "pacman -Syy не сработал — переключаюсь на резервные зеркала."
    write_fallback_mirrors
    pacman -Syy --noconfirm || error "Не удалось синхронизировать базы даже с резервными зеркалами. Лог: $LOG_FILE"
  fi
}

# ---------- Автоподбор быстрых зеркал ДО pacstrap ----------
select_fast_mirrors() {
  local tmp ranked countries selected=0
  tmp=$(mktemp /tmp/aurora-mirrors.XXXXXX)
  ranked=$(mktemp /tmp/aurora-ranked.XXXXXX)
  # Для России включены ближайшие европейские регионы; реальные скорости
  # измеряются из текущей сети, а не выводятся только из географии.
  countries="Russia,Finland,Poland,Germany,Netherlands,Sweden,France,Estonia,Latvia,Lithuania"

  info "Подбираю актуальные HTTPS-зеркала (Россия и ближайшие страны)..."
  if ! command -v reflector &>/dev/null; then
    warn "Reflector отсутствует в Live ISO. Пробую получить официальный список зеркал через Arch Linux API."
    if command -v curl &>/dev/null && curl -4fsSL --connect-timeout 8 --max-time 25 \
      'https://archlinux.org/mirrorlist/?country=RU&country=FI&country=PL&country=DE&country=NL&country=SE&country=EE&country=LV&country=LT&protocol=https&ip_version=4' \
      | sed 's/^#Server/Server/' > "$tmp" && grep -q '^Server = https://' "$tmp"; then
      selected=1
    fi
  else
    if timeout 100 reflector --country "$countries" --latest 30 --age 24 \
      --protocol https --ipv4 --sort rate --save "$tmp" 2>/dev/null \
      && grep -q '^Server = https://' "$tmp"; then
      selected=1
    fi
  fi

  # Если в региональном наборе нет доступных зеркал — берём глобальный список.
  if [[ "$selected" -eq 0 ]] && command -v reflector &>/dev/null; then
    warn "Региональный список пуст/недоступен. Ищу быстрые зеркала по всему миру..."
    if timeout 100 reflector --latest 30 --age 24 --protocol https --ipv4 \
      --sort rate --save "$tmp" 2>/dev/null && grep -q '^Server = https://' "$tmp"; then
      selected=1
    elif timeout 100 reflector --latest 30 --protocol https --ipv4 \
      --sort rate --save "$tmp" 2>/dev/null && grep -q '^Server = https://' "$tmp"; then
      selected=1
    fi
  fi

  if [[ "$selected" -eq 1 ]]; then
    # Измеряем доступность и скорость из сети пользователя. rankmirrors
    # намеренно не используем: его поведение с HTTPS зависит от версии.
    local speed_file="${ranked}.speed" url line speed
    : > "$speed_file"
    if command -v curl &>/dev/null; then
      info "Проверяю скорость core.db (до 15 зеркал, до 10 секунд на каждое)..."
      while IFS= read -r line; do
        [[ "$line" =~ ^Server[[:space:]]*=[[:space:]]*(https://.*)$ ]] || continue
        url="${BASH_REMATCH[1]}"
        url="${url//\$repo/core}"
        url="${url//\$arch/x86_64}"
        speed=$(curl -4fsSL --range 0-262143 --connect-timeout 4 --max-time 10 \
          -o /dev/null -w '%{speed_download}' "${url%/}/core.db" 2>/dev/null || printf '0')
        if [[ "$speed" =~ ^[0-9]+([.][0-9]+)?$ ]] && awk -v n="$speed" 'BEGIN { exit !(n > 0) }'; then
          printf '%s\t%s\n' "$speed" "$line" >> "$speed_file"
        fi
      done < <(grep -E '^Server[[:space:]]*=[[:space:]]*https://' "$tmp" | head -15)
    fi
    if [[ -s "$speed_file" ]]; then
      sort -rn -k1,1 "$speed_file" | cut -f2- > "$ranked"
      install -m 644 "$ranked" /etc/pacman.d/mirrorlist
    else
      warn "Локальный тест скорости не дал результатов; сохраняю список Reflector/API."
      install -m 644 "$tmp" /etc/pacman.d/mirrorlist
    fi
    rm -f "$speed_file"
  else
    warn "Автоподбор зеркал не удался. Использую резервный список."
    write_fallback_mirrors
  fi

  rm -f "$tmp" "$ranked"
  info "Итоговые зеркала (первые 10):"
  grep '^Server = ' /etc/pacman.d/mirrorlist | head -10 || true
}

select_fast_mirrors
fix_mirrors
sync_with_retry

# Отключаем USB autosuspend в Live-среде на время установки. Это может
# предотвратить часть сбоев энергосбережения USB, но не лечит неисправную
# флешку, кабель, порт или сам xHCI-контроллер.
if [[ -w /sys/module/usbcore/parameters/autosuspend ]]; then
  echo -1 > /sys/module/usbcore/parameters/autosuspend || true
fi

# ---------- Разметка GPT/UEFI ----------
[[ -f /etc/pacman.d/mirrorlist ]] && grep -Eq '^Server[[:space:]]*=[[:space:]]*https://' /etc/pacman.d/mirrorlist \
  || error "Нет ни одного HTTPS-зеркала. Разметка диска отменена."
mountpoint -q /mnt && error "/mnt уже смонтирован. Размонтируйте его перед запуском установщика."
info "Разметка $DISK..."
parted -s "$DISK" mklabel gpt
parted -s "$DISK" mkpart ESP fat32 1MiB 512MiB
parted -s "$DISK" set 1 esp on
parted -s "$DISK" mkpart primary btrfs 512MiB 100%
partprobe "$DISK" || true
udevadm settle || true

mapfile -t DISK_PARTITIONS < <(lsblk -nrpo PATH,TYPE "$DISK" | awk '$2 == "part" {print $1}')
[[ ${#DISK_PARTITIONS[@]} -eq 2 ]] || error "Не удалось однозначно определить два созданных раздела на $DISK."
PART_ESP="${DISK_PARTITIONS[0]}"
PART_ROOT="${DISK_PARTITIONS[1]}"

mkfs.fat -F32 -n ESP "$PART_ESP"
mkfs.btrfs -f -L ARCH "$PART_ROOT"

# ---------- Btrfs subvolumes ----------
info "Создание subvolumes..."
mount "$PART_ROOT" /mnt
for sub in @ @home @var_log @var_cache @swap; do
  btrfs subvolume create "/mnt/$sub"
done
umount /mnt

MOUNT_OPTS="noatime,compress=zstd:3,ssd,discard=async,space_cache=v2"
mount -o "${MOUNT_OPTS},subvol=@" "$PART_ROOT" /mnt
mkdir -p /mnt/{home,var/log,var/cache,swap,boot/efi}
mount -o "${MOUNT_OPTS},subvol=@home" "$PART_ROOT" /mnt/home
mount -o "${MOUNT_OPTS},subvol=@var_log" "$PART_ROOT" /mnt/var/log
mount -o "${MOUNT_OPTS},subvol=@var_cache" "$PART_ROOT" /mnt/var/cache
mount -o "${MOUNT_OPTS},subvol=@swap" "$PART_ROOT" /mnt/swap
mount "$PART_ESP" /mnt/boot/efi

# ---------- База ----------
info "pacstrap (база)..."
if ! pacstrap -K /mnt \
  base base-devel sudo \
  btrfs-progs \
  linux-firmware amd-ucode intel-ucode \
  networkmanager bluez bluez-utils \
  nano vim git curl wget kbd dosfstools \
  reflector snapper snap-pac grub-btrfs inotify-tools \
  efibootmgr grub os-prober; then
  error "pacstrap завершился с ошибкой. Проверьте dmesg (USB/xHCI/I/O), целевой диск и зеркала. Лог: $LOG_FILE"
fi

# Переносим подобранные в Live CD зеркала в установленную систему.
install -Dm644 /etc/pacman.d/mirrorlist /mnt/etc/pacman.d/mirrorlist

genfstab -U /mnt >> /mnt/etc/fstab
if grep -q '^#\?ParallelDownloads' /mnt/etc/pacman.conf; then
  sed -i 's/^#\?ParallelDownloads.*/ParallelDownloads = 10/' /mnt/etc/pacman.conf
else
  sed -i '/^\[options\]/a ParallelDownloads = 10' /mnt/etc/pacman.conf
fi
enable_pacman_progress /mnt/etc/pacman.conf

# =============================================================================
#  /mnt/continue1.sh
# =============================================================================
info "Генерация /mnt/continue1.sh..."
{
  echo '#!/usr/bin/env bash'
  echo 'set -euo pipefail'
  echo 'trap "rm -f /etc/sudoers.d/99-install-temp" EXIT'
  echo 'info()  { echo "[INFO] $*"; }'
  echo 'warn()  { echo "[WARN] $*" >&2; }'
  echo 'error() { echo "[ERROR] $*" >&2; exit 1; }'
  printf 'USERNAME=%q\n' "$USERNAME"
  printf 'USER_PASS=%q\n' "$USER_PASS"
  printf 'ROOT_PASS=%q\n' "$ROOT_PASS"
  printf 'DISK=%q\n' "$DISK"
  cat <<'BODY'

# ---------- reinstall.sh: отложенная доустановка ----------
REINSTALL_FILE="/home/${USERNAME}/reinstall.sh"
PACMAN_FAILED=()
AUR_FAILED=()

write_reinstall_file() {
  cat > "$REINSTALL_FILE" <<EOF
#!/usr/bin/env bash
set -uo pipefail
USER_NAME="${USERNAME}"
PACMAN_FAILED=(${PACMAN_FAILED[*]})
AUR_FAILED=(${AUR_FAILED[*]})

info()  { echo "[INFO] \$*"; }
warn()  { echo "[WARN] \$*" >&2; }

if [[ \$EUID -ne 0 ]]; then
  echo "Запустите от root: sudo \$0" >&2
  exit 1
fi

pacman -Syy --noconfirm || true

if [[ \${#PACMAN_FAILED[@]} -gt 0 ]]; then
  info "Переустановка pacman-пакетов: \${PACMAN_FAILED[*]}"
  pacman -S --needed --noconfirm "\${PACMAN_FAILED[@]}" || warn "Часть pacman-пакетов не установилась"
fi

if [[ \${#AUR_FAILED[@]} -gt 0 ]]; then
  if ! command -v yay &>/dev/null; then
    warn "yay не найден — пробую собрать yay-bin автоматически"
    runuser -u "\$USER_NAME" -- bash -c 'cd /tmp && rm -rf yay-bin && git clone https://aur.archlinux.org/yay-bin.git && cd yay-bin && makepkg -si --noconfirm' || true
  fi
  if command -v yay &>/dev/null; then
    info "Переустановка AUR-пакетов: \${AUR_FAILED[*]}"
    runuser -u "\$USER_NAME" -- yay -S --needed --noconfirm "\${AUR_FAILED[@]}" || warn "Часть AUR-пакетов не установилась"
  else
    warn "yay всё ещё недоступен. Установите yay-bin вручную и повторите запуск reinstall.sh."
  fi
fi

info "Готово. Проверьте вывод выше."
EOF
  chmod 755 "$REINSTALL_FILE"
  chown "${USERNAME}:${USERNAME}" "$REINSTALL_FILE"
}

add_pacman_failed() {
  local pkg="$1"
  PACMAN_FAILED+=("$pkg")
  write_reinstall_file
}

add_aur_failed() {
  local pkg="$1"
  AUR_FAILED+=("$pkg")
  write_reinstall_file
}

pacman_install_group() {
  local pkgs=("$@")
  if pacman -S --noconfirm --needed "${pkgs[@]}"; then
    return 0
  fi
  warn "Групповая установка не удалась — пробую по одному..."
  for p in "${pkgs[@]}"; do
    if pacman -Sgq "$p" &>/dev/null; then
      while IFS= read -r gp; do
        if ! pacman -S --noconfirm --needed "$gp"; then
          warn "Не удалось: $gp"
          add_pacman_failed "$gp"
        fi
      done < <(pacman -Sgq "$p")
    else
      if ! pacman -S --noconfirm --needed "$p"; then
        warn "Не удалось: $p"
        add_pacman_failed "$p"
      fi
    fi
  done
  return 0
}

# ---------- Локаль, время, консоль ----------
ln -sf /usr/share/zoneinfo/Asia/Novokuznetsk /etc/localtime
hwclock --systohc || warn "Не удалось синхронизировать аппаратные часы; продолжаю."
sed -i 's/^#ru_RU.UTF-8 UTF-8/ru_RU.UTF-8 UTF-8/' /etc/locale.gen
sed -i 's/^#en_US.UTF-8 UTF-8/en_US.UTF-8 UTF-8/' /etc/locale.gen
locale-gen
echo "LANG=ru_RU.UTF-8" > /etc/locale.conf
cat > /etc/vconsole.conf <<'VCON'
KEYMAP=ru
FONT=cyr-sun16
VCON

# ---------- Хост ----------
echo "arch-gaming" > /etc/hostname
cat > /etc/hosts <<'HOSTS'
127.0.0.1 localhost
::1       localhost
127.0.1.1 arch-gaming.localdomain arch-gaming
HOSTS

# ---------- Пользователи ----------
echo "root:${ROOT_PASS}" | chpasswd
if ! id -u "${USERNAME}" &>/dev/null; then
  useradd -m -G wheel -s /bin/bash "${USERNAME}"
fi
install -d -m 750 -o "${USERNAME}" -g "${USERNAME}" "/home/${USERNAME}"
echo "${USERNAME}:${USER_PASS}" | chpasswd
cat > /etc/sudoers.d/10-wheel <<'SUDOERS'
%wheel ALL=(ALL:ALL) ALL
SUDOERS
chmod 440 /etc/sudoers.d/10-wheel
visudo -cf /etc/sudoers >/dev/null || error "Ошибка конфигурации sudoers."
usermod -aG input "${USERNAME}" || true

# Теперь домашний каталог уже существует — создаём начальный reinstall.sh.
write_reinstall_file

# ---------- Multilib ----------
sed -i '/^#\[multilib\]/,/^#Include/{s/^#//;}' /etc/pacman.conf
grep -q '^\[multilib\]' /etc/pacman.conf || { echo "multilib не включён"; exit 1; }

# ---------- Функции зеркал ----------
fix_mirrors() {
  local f
  for f in /etc/pacman.d/mirrorlist /etc/pacman.d/cachyos-mirrorlist \
           /etc/pacman.d/cachyos-v3-mirrorlist /etc/pacman.d/cachyos-v4-mirrorlist; do
    [[ -f "$f" ]] || continue
    sed -i '/repository\.su/d' "$f" 2>/dev/null || true
  done
}
force_mirrorlist() {
  cat > /etc/pacman.d/mirrorlist <<'MIRR'
Server = https://mirror.yandex.ru/archlinux/$repo/os/$arch
Server = https://mirrors.kernel.org/archlinux/$repo/os/$arch
Server = https://ord.mirror.rackspace.com/archlinux/$repo/os/$arch
MIRR
}
sync_with_retry() {
  if ! pacman -Syy --noconfirm; then
    warn "pacman -Syy упал — fallback"
    force_mirrorlist
    pacman -Syy --noconfirm || { echo "Syy не работает"; exit 1; }
  fi
}

# ---------- Зеркала ----------
# Используем список, подобранный и проверенный по скорости в Live CD.
# Повторный запуск reflector здесь не нужен: он мог бы заменить локально
# измеренный порядок зеркал на общий рейтинг Mirror Status.
fix_mirrors
sync_with_retry

# ---------- CachyOS repo ----------
if ! grep -q '^\[cachyos' /etc/pacman.conf; then
  info "Подключение CachyOS repo..."
  cd /tmp
  curl -L --fail -o cachyos-repo.tar.xz https://mirror.cachyos.org/cachyos-repo.tar.xz
  tar xf cachyos-repo.tar.xz
  cd cachyos-repo
  yes | ./cachyos-repo.sh || true
  cd /
  rm -rf /tmp/cachyos-repo /tmp/cachyos-repo.tar.xz
fi
fix_mirrors
sync_with_retry

# ---------- Ядро CachyOS (критично) ----------
pacman_install_group linux-cachyos linux-cachyos-headers
if ! pacman -Q linux-cachyos &>/dev/null; then
  error "Критично: ядро linux-cachyos не установлено. Установка прервана."
fi
mkinitcpio -P

# ---------- NVIDIA + CUDA ----------
pacman_install_group \
  nvidia-open-dkms nvidia-utils lib32-nvidia-utils \
  nvidia-settings opencl-nvidia cuda \
  mesa lib32-mesa \
  vulkan-radeon lib32-vulkan-radeon \
  vulkan-intel lib32-vulkan-intel vulkan-tools

# Если NVIDIA DKMS установлен, включаем раннюю загрузку модулей для KMS/Wayland.
if pacman -Q nvidia-open-dkms &>/dev/null; then
  sed -i 's/^MODULES=.*/MODULES=(nvidia nvidia_modeset nvidia_uvm nvidia_drm)/' /etc/mkinitcpio.conf
  mkinitcpio -P || warn "Не удалось пересобрать initramfs с модулями NVIDIA; проверьте DKMS и заголовки ядра."
fi

# ---------- KDE Plasma ----------
pacman_install_group \
  plasma-meta sddm kde-applications \
  konsole dolphin sddm-kcm \
  networkmanager plasma-nm \
  bluez bluez-utils bluedevil \
  avahi \
  pipewire pipewire-pulse wireplumber \
  noto-fonts noto-fonts-cjk noto-fonts-emoji

systemctl enable sddm NetworkManager bluetooth avahi-daemon || true

# ---------- Игры ----------
pacman_install_group \
  steam gamemode lib32-gamemode \
  mangohud lib32-mangohud gamescope \
  lutris wine wine-mono wine-gecko winetricks

# ---------- Приложения ----------
pacman_install_group \
  discord telegram-desktop obs-studio vlc \
  xdotool unrar sshfs gvfs-mtp python-websockets \
  libxcrypt-compat libc++ libc++abi \
  zsh zsh-completions zsh-autosuggestions zsh-syntax-highlighting

# ---------- CUDA env ----------
cat > /etc/profile.d/cuda.sh <<'CUDA'
export CUDA_PATH=/opt/cuda
export PATH=/opt/cuda/bin:$PATH
CUDA
chmod 644 /etc/profile.d/cuda.sh

# ---------- Клавиатура X11 ----------
mkdir -p /etc/X11/xorg.conf.d
cat > /etc/X11/xorg.conf.d/00-keyboard.conf <<'XKB'
Section "InputClass"
    Identifier "system-keyboard"
    MatchIsKeyboard "on"
    Option "XkbLayout" "us,ru"
    Option "XkbOptions" "grp:alt_shift_toggle"
EndSection
XKB

# ---------- KDE: раскладка/русский ----------
if ! runuser -u "${USERNAME}" -- env HOME="/home/${USERNAME}" bash -c '
  kwriteconfig6 --file kxkbrc --group Layout --key LayoutList "us,ru"
  kwriteconfig6 --file kxkbrc --group Layout --key Use true
  kwriteconfig6 --file kxkbrc --group Layout --key VariantList ","
  kwriteconfig6 --file kxkbrc --group Layout --key Options "grp:alt_shift_toggle"
  kwriteconfig6 --file plasma-localerc --group Translations --key LANGUAGE "ru:en_US"
  kwriteconfig6 --file plasma-localerc --group Formats --key LANG "ru_RU.UTF-8"
'; then
  warn "Не удалось применить пользовательские настройки KDE; их можно настроить после входа."
fi

# ---------- NVIDIA + Wayland ----------
# В установленной системе оставляем только параметр NVIDIA DRM.
# Глобальное отключение USB autosuspend не закрепляем навсегда: оно повышает
# энергопотребление и не исправляет физические ошибки USB/xHCI.
sed -i 's/^GRUB_CMDLINE_LINUX_DEFAULT=.*/GRUB_CMDLINE_LINUX_DEFAULT="loglevel=3 quiet nvidia-drm.modeset=1"/' /etc/default/grub

# ---------- GRUB ----------
grub-install --target=x86_64-efi --efi-directory=/boot/efi --bootloader-id=ARCH --recheck
grub-install --target=x86_64-efi --efi-directory=/boot/efi --removable
grub-mkconfig -o /boot/grub/grub.cfg

# ---------- UEFI-запись Arch Linux первой ----------
efibootmgr --create --disk "${DISK}" --part 1 --label "Arch Linux" --loader '\EFI\ARCH\grubx64.efi' || true
NEW_NUM=$(efibootmgr | sed -n 's/^Boot\([0-9A-F]\{4\}\)\*\? Arch Linux.*/\1/p' | head -1)
if [[ -n "${NEW_NUM}" ]]; then
  REST=$(efibootmgr | sed -n 's/^BootOrder: //p' | tr ',' '\n' | awk -v n="${NEW_NUM}" '$0 != n' | paste -sd, -)
  efibootmgr -o "${NEW_NUM}${REST:+,$REST}" >/dev/null || true
fi

# ---------- Bluetooth LE ----------
if [[ -f /etc/bluetooth/main.conf ]] && ! grep -q '^MinConnectionInterval=' /etc/bluetooth/main.conf; then
  sed -i '/^\[LE\]/a MinConnectionInterval=7\nMaxConnectionInterval=9\nConnectionLatency=0' /etc/bluetooth/main.conf
fi

# ---------- uinput ----------
echo 'KERNEL=="uinput", GROUP="input", MODE="0660", OPTIONS+="static_node=uinput"' > /etc/udev/rules.d/99-uinput.rules

# ---------- plasmashell: Vulkan ----------
mkdir -p "/home/${USERNAME}/.config/systemd/user/plasma-plasmashell.service.d"
cat > "/home/${USERNAME}/.config/systemd/user/plasma-plasmashell.service.d/override.conf" <<'OVR'
[Service]
Environment=QSG_RHI_BACKEND=vulkan
OVR
chown -R "${USERNAME}:${USERNAME}" "/home/${USERNAME}/.config/systemd"

# ---------- Временный NOPASSWD ----------
echo "${USERNAME} ALL=(ALL) NOPASSWD: ALL" > /etc/sudoers.d/99-install-temp
chmod 440 /etc/sudoers.d/99-install-temp

# ---------- yay-bin ----------
if ! command -v yay &>/dev/null; then
  info "Сборка yay-bin..."
  runuser -u "${USERNAME}" -- env HOME="/home/${USERNAME}" bash -c '
    cd /tmp && rm -rf yay-bin
    git clone https://aur.archlinux.org/yay-bin.git
    cd yay-bin && makepkg -si --noconfirm
  ' </dev/null || warn "yay-bin не установлен"
fi

# ---------- Zsh + Oh My Zsh ----------
if command -v zsh &>/dev/null; then
  if [[ ! -d "/home/${USERNAME}/.oh-my-zsh" ]]; then
    OMZ_INSTALLER=$(mktemp /tmp/aurora-ohmyzsh.XXXXXX)
    if curl -4fsSL --connect-timeout 10 --max-time 120 \
      https://raw.githubusercontent.com/ohmyzsh/ohmyzsh/master/tools/install.sh \
      -o "$OMZ_INSTALLER"; then
      runuser -u "${USERNAME}" -- env HOME="/home/${USERNAME}" \
        RUNZSH=no CHSH=no KEEP_ZSHRC=yes bash "$OMZ_INSTALLER" \
        || warn "Oh My Zsh не удалось установить автоматически."
    else
      warn "Не удалось скачать установщик Oh My Zsh."
    fi
    rm -f "$OMZ_INSTALLER"
  fi
  if [[ -d "/home/${USERNAME}/.oh-my-zsh" ]]; then
    cat > "/home/${USERNAME}/.zshrc" <<'ZSHRC'
export ZSH="$HOME/.oh-my-zsh"
ZSH_THEME="robbyrussell"
plugins=(git sudo)
source "$ZSH/oh-my-zsh.sh"
source /usr/share/zsh/plugins/zsh-autosuggestions/zsh-autosuggestions.zsh 2>/dev/null || true
source /usr/share/zsh/plugins/zsh-syntax-highlighting/zsh-syntax-highlighting.zsh 2>/dev/null || true
ZSHRC
    chown "${USERNAME}:${USERNAME}" "/home/${USERNAME}/.zshrc"
  fi
  chsh -s /bin/zsh "${USERNAME}" || warn "Не удалось назначить zsh оболочкой пользователя."
fi

# ---------- AUR ----------
AUR_PACKAGES=(
  portproton
  monado-git
  envision-xr-git
  wivrn-dashboard
  wivrn-server
  waywallen
  waywallen-display
  xr-hardware
  openhmd
  libuvc
  cnmatrix
  lito
  opencomposite-git
  openxr-loader-git
  xrizer-common-git
  xrizer-git
  game-devices-udev
  xpadneo-dkms
  protonup-qt
  onlyoffice-bin
  yandex-music
  yandex-browser
  amneziavpn-bin
  python-gevent-eventemitter
  ttf-ms-fonts
  davinci-resolve
  powershell-bin
)
if command -v yay &>/dev/null; then
  for pkg in "${AUR_PACKAGES[@]}"; do
    info "AUR: $pkg"
    if ! runuser -u "${USERNAME}" -- env HOME="/home/${USERNAME}" yay -S --noconfirm --needed "$pkg" </dev/null; then
      warn "Не удалось: $pkg"
      add_aur_failed "$pkg"
    fi
  done
else
  warn "yay недоступен: записываю все AUR-пакеты в reinstall.sh для повторной попытки."
  for pkg in "${AUR_PACKAGES[@]}"; do
    add_aur_failed "$pkg"
  done
fi
if [[ ${#AUR_FAILED[@]} -gt 0 ]]; then
  warn "Не установлены AUR-пакеты: ${AUR_FAILED[*]}"
  warn "Запустите позже: sudo /home/${USERNAME}/reinstall.sh"
fi

# ---------- OpenXR (WiVRn) ----------
# Создаём пользовательский runtime только после установки wivrn-server,
# чтобы не оставить ссылку на ещё не установленную библиотеку.
if [[ -f /usr/lib/wivrn/libopenxr_wivrn.so ]]; then
  mkdir -p "/home/${USERNAME}/.config/openxr/1"
  if [[ -f /usr/lib/wivrn/libmonado_wivrn.so ]]; then
    cat > "/home/${USERNAME}/.config/openxr/1/active_runtime.json" <<'OXR'
{
    "file_format_version": "1.0.0",
    "runtime": {
        "name": "WiVRn",
        "library_path": "/usr/lib/wivrn/libopenxr_wivrn.so",
        "MND_libmonado_path": "/usr/lib/wivrn/libmonado_wivrn.so"
    }
}
OXR
  else
    cat > "/home/${USERNAME}/.config/openxr/1/active_runtime.json" <<'OXR'
{
    "file_format_version": "1.0.0",
    "runtime": {
        "name": "WiVRn",
        "library_path": "/usr/lib/wivrn/libopenxr_wivrn.so"
    }
}
OXR
  fi
  chown -R "${USERNAME}:${USERNAME}" "/home/${USERNAME}/.config/openxr"
  mkdir -p /etc/environment.d
  echo 'PRESSURE_VESSEL_IMPORT_OPENXR_1_RUNTIMES=1' > /etc/environment.d/90-wivrn-openxr.conf
else
  warn "WiVRn runtime не найден; OpenXR будет настроен после успешной установки wivrn-server."
fi

rm -f /etc/sudoers.d/99-install-temp
systemctl enable AmneziaVPN.service 2>/dev/null || true

# ---------- Boot-Saviour ----------
curl -L --fail -o /usr/local/sbin/grub-auto-recovery.sh \
  https://raw.githubusercontent.com/BreachFinder777/Boot-Saviour/refs/heads/main/grub-auto-recovery.sh || true
chmod +x /usr/local/sbin/grub-auto-recovery.sh 2>/dev/null || true

# ---------- continue2.sh ----------
{
  echo '#!/usr/bin/env bash'
  echo 'set -euo pipefail'
  echo 'trap "rm -f /etc/sudoers.d/99-install-temp" EXIT'
  echo 'info() { echo "[INFO] $*"; }'
  echo 'warn() { echo "[WARN] $*" >&2; }'
  printf 'USER_NAME=%q\n' "${USERNAME}"
  cat <<'CONT2'

# 1) Полное обновление
info "Полное обновление системы..."
pacman -Syu --noconfirm || warn "Syu завершился с предупреждениями (это норма, если версии новее)"

# 2) Snapper root
if mountpoint -q /.snapshots 2>/dev/null; then umount /.snapshots || true; fi
if [ -e /.snapshots ]; then
  if btrfs subvolume show /.snapshots &>/dev/null; then
    if [ -e /.snapshots_old ]; then
      mv /.snapshots_old "/.snapshots_old.$(date +%Y%m%d%H%M%S)"
    fi
    mv /.snapshots /.snapshots_old
  else
    rm -rf /.snapshots
  fi
fi
if ! snapper list-configs 2>/dev/null | grep -q '^root[[:space:]]'; then
  snapper -c root create-config / || warn "root config"
fi
if ! snapper list-configs 2>/dev/null | grep -q '^home[[:space:]]'; then
  snapper -c home create-config /home || warn "home config"
fi

# 3) fstab для @/.snapshots
ROOT_UUID=$(findmnt -no UUID /)
if [[ -n "${ROOT_UUID}" ]] && ! grep -q ' /.snapshots ' /etc/fstab; then
  echo "UUID=${ROOT_UUID} /.snapshots btrfs rw,noatime,compress=zstd:3,ssd,discard=async,space_cache=v2,subvol=/@/.snapshots 0 0" >> /etc/fstab
  systemctl daemon-reload
fi
mkdir -p /.snapshots
mount -a 2>/dev/null || true
mountpoint -q /.snapshots || mount -o subvol=/@/.snapshots "UUID=${ROOT_UUID}" /.snapshots || true
chmod 750 /.snapshots || true

systemctl enable --now snapper-timeline.timer || true
systemctl enable --now snapper-cleanup.timer || true
systemctl enable --now grub-btrfsd.service || true
grub-mkconfig -o /boot/grub/grub.cfg || true

# 4) DNS
systemctl enable systemd-resolved || true
ln -sf /run/systemd/resolve/stub-resolv.conf /etc/resolv.conf || true
systemctl restart systemd-resolved || true

# 5) Boot-Saviour
if [ -x /usr/local/sbin/grub-auto-recovery.sh ]; then
  /usr/local/sbin/grub-auto-recovery.sh --setup-service || true
fi

# 6) Подсказка про reinstall.sh
if [ -f "/home/${USER_NAME}/reinstall.sh" ]; then
  if grep -qE 'PACMAN_FAILED=\([^)]' "/home/${USER_NAME}/reinstall.sh" || grep -qE 'AUR_FAILED=\([^)]' "/home/${USER_NAME}/reinstall.sh"; then
    info "Есть неустановленные пакеты. Запустите: sudo /home/${USER_NAME}/reinstall.sh"
  fi
fi

systemctl disable snapper-firstboot.service 2>/dev/null || true
rm -f "/home/${USER_NAME}/continue2.sh"
info "Snapper/OpenXR/DNS настроены."
CONT2
} > "/home/${USERNAME}/continue2.sh"
chmod 755 "/home/${USERNAME}/continue2.sh"
chown "${USERNAME}:${USERNAME}" "/home/${USERNAME}/continue2.sh"

cat > /etc/systemd/system/snapper-firstboot.service <<SVC
[Unit]
Description=Run continue2.sh after first boot
After=local-fs.target network-online.target
Wants=network-online.target
ConditionPathExists=/home/${USERNAME}/continue2.sh

[Service]
Type=oneshot
ExecStart=/home/${USERNAME}/continue2.sh
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
SVC
systemctl enable snapper-firstboot.service

echo ""
echo "=========================================="
echo "  CHROOT-ЭТАП ЗАВЕРШЁН УСПЕШНО"
echo "=========================================="
BODY
} > /mnt/continue1.sh
chmod 700 /mnt/continue1.sh

# =============================================================================
#  chroot
# =============================================================================
info "Выполнение: arch-chroot /mnt /continue1.sh"
if arch-chroot /mnt /continue1.sh; then
  rm -f /mnt/continue1.sh

  # ---------- Проверка reinstall.sh ----------
  REINSTALL_IN_CHROOT="/home/${USERNAME}/reinstall.sh"
  REINSTALL_HOST="/mnt${REINSTALL_IN_CHROOT}"

  if [[ -f "$REINSTALL_HOST" ]] && grep -qE 'PACMAN_FAILED=\([^)]|AUR_FAILED=\([^)]' "$REINSTALL_HOST"; then
    echo
    echo "=================================================="
    echo "  Есть неустановленные приложения."
    echo "  Запустить reinstall.sh? [YES/NO]"
    echo "=================================================="
    read -rp "Введите YES для повторной попытки: " REINSTALL_ANSWER
    if [[ "$REINSTALL_ANSWER" == "YES" ]]; then
      info "Запуск reinstall.sh внутри chroot..."
      if arch-chroot /mnt /bin/bash "$REINSTALL_IN_CHROOT"; then
        info "reinstall.sh завершён. Проверьте вывод выше."
      else
        warn "reinstall.sh завершился с ошибками. Проверьте вывод."
      fi
    else
      info "reinstall.sh не запущен. Вы можете запустить его позже:"
      info "  sudo ${REINSTALL_IN_CHROOT}"
    fi
  fi

  echo
  echo "=================================================="
  echo "  УСТАНОВКА AURORA v8.5 ЗАВЕРШЕНА. REBOOT"
  echo "=================================================="
  echo "  1. Извлеките Live CD"
  echo "  2. reboot"
  echo "  3. При первой загрузке continue2.sh обновит систему,"
  echo "     настроит Snapper, DNS, Boot-Saviour и удалится."
  echo "  4. Если что-то не установилось — запустите:"
  echo "     sudo /home/$USERNAME/reinstall.sh"
  echo "  5. Zsh + Oh My Zsh настроены (если загрузка прошла успешно)."
  echo "  6. PowerShell 7 установлен: 'pwsh --version'."
  echo "     Для PCVR Mods Installer Hub (Linux Edition):"
  echo "       - скачайте PCVR-Mods-Hub.zip с GitHub"
  echo "       - распакуйте и запустите ./Core/Utils/pcvr-hub"
  echo "=================================================="
else
  error "Сбой в /mnt/continue1.sh. Отладка:
  1. cat /mnt/continue1.sh
  2. arch-chroot /mnt /continue1.sh
  3. После успеха: rm -f /mnt/continue1.sh
  /mnt/continue1.sh содержит пароли!"
fi
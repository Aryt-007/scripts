#!/usr/bin/env bash
set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
  echo "Ошибка: запустите скрипт от имени root (например, через sudo)." >&2
  exit 1
fi

echo "--- 1. Hostname и /etc/resolv.conf ---"
hostnamectl set-hostname br-srv.au-team.irpo

cat <<'EOF' > /etc/resolv.conf
nameserver 8.8.8.8
nameserver 192.168.1.2
EOF

echo "--- 2. Настройки интерфейса /etc/net/iface/enp0s3 ---"
IFACE_DIR="/etc/net/iface/enp0s3"
mkdir -p "$IFACE_DIR"
echo "default via 192.168.3.1" > "${IFACE_DIR}/ipv4route"
echo "nameserver 127.0.0.1" > "${IFACE_DIR}/resolv.conf"

echo "--- 3. Задача @reboot в crontab (с шапкой) ---"
REBOOT_JOBS=(
  "#minute (0-59),"
  $'#|\thour (0-23),'
  $'#|\t|\tday of the month (1-31),'
  $'#|\t|\t|\tmonth of the year (1-12),'
  $'#|\t|\t|\t|\tday of the week (0-6 with 0=Sunday).'
  $'#|\t|\t|\t|\t|\tcommands'
  "@reboot /bin/systemctl restart network"
)

NEW_CRON_TMP="$(mktemp)"
OLD_CRON_TMP="$(mktemp)"

for job in "${REBOOT_JOBS[@]}"; do
  printf '%s\n' "$job" >> "$NEW_CRON_TMP"
done

if crontab -l > "$OLD_CRON_TMP" 2>/dev/null; then
  grep -vFxf "$NEW_CRON_TMP" "$OLD_CRON_TMP" > "${OLD_CRON_TMP}.clean" || true
  if [[ -s "${OLD_CRON_TMP}.clean" ]]; then
    echo "" >> "$NEW_CRON_TMP"
    cat "${OLD_CRON_TMP}.clean" >> "$NEW_CRON_TMP"
  fi
fi

crontab "$NEW_CRON_TMP"
rm -f "$NEW_CRON_TMP" "$OLD_CRON_TMP" "${OLD_CRON_TMP}.clean"

echo "--- 4. Пользователь sshuser (UID 2027), группа wheel и sudoers ---"
if ! id "sshuser" &>/dev/null; then
  useradd sshuser -u 2027 -m -s /bin/bash
fi
echo "sshuser:P@ssw0rd" | chpasswd

getent group wheel >/dev/null || groupadd wheel
usermod -aG wheel sshuser

SUDOERS_FILE="/etc/sudoers"
SUDO_LINE="WHEEL_USERS ALL=(ALL:ALL) NOPASSWD:ALL"

if ! grep -Fqx "$SUDO_LINE" "$SUDOERS_FILE"; then
  SUDO_TMP="$(mktemp)"

  {
    printf '%s\n\n' "$SUDO_LINE"
    cat "$SUDOERS_FILE"
  } > "$SUDO_TMP"

  visudo -cf "$SUDO_TMP"
  cat "$SUDO_TMP" > "$SUDOERS_FILE"
  rm -f "$SUDO_TMP"
fi

echo "--- 5. Установка и настройка OpenSSH Server ---"
export DEBIAN_FRONTEND=noninteractive
apt-get update -y
apt-get install -y openssh-server

echo "Authorized access only" > /root/banner

SSHD_CONFIG="/etc/openssh/sshd_config"
if [[ ! -f "$SSHD_CONFIG" && -f /etc/ssh/sshd_config ]]; then
  mkdir -p /etc/openssh
  cp /etc/ssh/sshd_config "$SSHD_CONFIG"
fi

apply_sshd_top_block() {
  local tmp_clean tmp_new
  tmp_clean="$(mktemp)"
  tmp_new="$(mktemp)"

  grep -vE '^\s*#?\s*(Port|MaxAuthTries|AllowUsers|PermitRootLogin|Banner)\b' "$SSHD_CONFIG" > "$tmp_clean"

  cat <<'EOF' > "$tmp_new"
Port 2027
MaxAuthTries 2
AllowUsers sshuser
PermitRootLogin no
Banner /root/banner

EOF

  cat "$tmp_clean" >> "$tmp_new"
  cat "$tmp_new" > "$SSHD_CONFIG"
  rm -f "$tmp_clean" "$tmp_new"
}

apply_sshd_top_block

sshd -t
systemctl enable --now sshd
systemctl restart sshd

echo "Готово! Настройка br-srv.au-team.irpo завершена."

# Очистка истории команд
history -c || true
history -w || true
rm -f /root/.bash_history
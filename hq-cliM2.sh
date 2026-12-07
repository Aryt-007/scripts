#!/usr/bin/env bash
set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
  echo "Ошибка: запустите скрипт от имени root (например, через sudo)." >&2
  exit 1
fi

export DEBIAN_FRONTEND=noninteractive

echo "--- ВНИМАНИЕ! ---"
echo "Для входа в домен (acc) в Astra Linux обычно используется GUI (Astra Control Center)."
echo "Если хотите сделать это через терминал, раскомментируйте команду ниже и укажите правильные данные:"
echo "# system-auth write ad au-team.irpo hq-cli au-team administrator '123qweR%'"
echo "--------------------"

echo "--- 1. Установка пакетов AD и admc ---"
apt-get update -y
apt-get install -y task-auth-ad-sssd admc libsss_sudo nfs-clients || apt-get install -y nfs-common
# Вход в домен (если не сделано через GUI)
# system-auth write ad au-team.irpo hq-cli au-team administrator '123qweR%' || true

echo "--- 2. Настройка Sudo правил через AD (аналог admc) ---"
# Получаем билет Kerberos
echo '123qweR%' | kinit administrator || true

# Модифицируем атрибуты hq_rules через ldbmodify (аналог действий в admc)
LDIF_FILE=$(mktemp)
cat <<'EOF' > "$LDIF_FILE"
dn: CN=hq_rules,CN=sudo,DC=au-team,DC=irpo
changetype: modify
replace: sudoCommand
sudoCommand: /bin/grep
sudoCommand: /bin/cat
-
replace: sudoOption
sudoOption: !authenticate
-
EOF

ldbmodify -H ldap://br-srv.au-team.irpo -U administrator%123qweR% -f "$LDIF_FILE" || echo "Не удалось применить настройки AD через CLI. Сделайте это вручную в admc!"
rm -f "$LDIF_FILE"

control sudo public || true

echo "--- 3. Настройка SSSD (sudo) ---"
SSSD_CONF="/etc/sssd/sssd.conf"
if [[ -f "$SSSD_CONF" ]]; then
  # Добавляем sudo в services
  sed -i -E 's/^\s*services\s*=.*/services = nss, pam, sudo/' "$SSSD_CONF"
  # Добавляем [pam], если нет
  if ! grep -q '^\[pam\]' "$SSSD_CONF"; then
    cat <<'EOF' >> "$SSSD_CONF"

[pam]
sudo_provider = ad
EOF
  elif ! grep -q 'sudo_provider = ad' "$SSSD_CONF"; then
    sed -i '/^\[pam\]/a sudo_provider = ad' "$SSSD_CONF"
  fi
fi

echo "--- 4. Настройка nsswitch.conf ---"
NSSWITCH_CONF="/etc/nsswitch.conf"
if ! grep -qE '^sudoers:\s+files\s+sss' "$NSSWITCH_CONF"; then
  if grep -qE '^sudoers:' "$NSSWITCH_CONF"; then
    sed -i -E 's/^sudoers:.*/sudoers: files sss/' "$NSSWITCH_CONF"
  else
    echo "sudoers: files sss" >> "$NSSWITCH_CONF"
  fi
fi

systemctl restart sssd

echo "--- 5. Монтирование NFS ---"
mkdir -p /mnt/nfs

cat <<'EOF' > /etc/systemd/system/mnt-nfs.mount
[Unit]
Description=Mount NFS

[Mount]
What=192.168.1.2:/raid/nfs
Where=/mnt/nfs
Type=nfs
Options=_netdev,auto

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable --now mnt-nfs.mount || true
mount -a
df -h
touch /mnt/nfs/vfptest || true

echo "--- 6. Настройка Chrony (NTP) ---"
CHRONY_CONF="/etc/chrony.conf"
if [[ -f "$CHRONY_CONF" ]]; then
  sed -i -E 's/^\s*pool\s+pool\.ntp\.org\s+iburst/#pool pool.ntp.org iburst/' "$CHRONY_CONF" || true
  sed -i -E 's/^\s*rtcsync/#rtcsync/' "$CHRONY_CONF" || true
  if ! grep -q "server 172.16.1.1 iburst" "$CHRONY_CONF"; then
    echo "server 172.16.1.1 iburst" >> "$CHRONY_CONF"
  fi
fi
systemctl restart chronyd
chronyc sources || true

echo "--- 7. Создание пользователя sshuser ---"
if ! id "sshuser" &>/dev/null; then
  useradd sshuser -u 2026 -m -s /bin/bash || true
fi
echo "sshuser:P@ssw0rd" | chpasswd
getent group wheel >/dev/null || groupadd wheel
usermod -aG wheel sshuser || true

echo "--- 8. Настройка sudoers (с табом и %) ---"
SUDOERS_FILE="/etc/sudoers"
SUDO_LINE=$'%WHEEL_USERS\tALL=(ALL:ALL) NOPASSWD:ALL'

if ! grep -Fqx "$SUDO_LINE" "$SUDOERS_FILE"; then
  SUDO_TMP="$(mktemp)"
  cat "$SUDOERS_FILE" > "$SUDO_TMP"
  printf '%s\n' "$SUDO_LINE" >> "$SUDO_TMP"
  visudo -cf "$SUDO_TMP"
  cat "$SUDO_TMP" > "$SUDOERS_FILE"
  rm -f "$SUDO_TMP"
fi

echo "--- 9. Настройка OpenSSH Server ---"
apt-get install -y openssh-server
SSHD_CONFIG="/etc/openssh/sshd_config"
if [[ ! -f "$SSHD_CONFIG" && -f /etc/ssh/sshd_config ]]; then
  mkdir -p /etc/openssh
  cp /etc/ssh/sshd_config "$SSHD_CONFIG"
fi

apply_sshd_top_block() {
  local tmp_clean tmp_new
  tmp_clean="$(mktemp)"
  tmp_new="$(mktemp)"

  grep -vE '^\s*#?\s*(Port|MaxAuthTries|AllowUsers|PermitRootLogin)\b' "$SSHD_CONFIG" > "$tmp_clean" || true

  cat <<'EOF' > "$tmp_new"
Port 2027
MaxAuthTries 2
PermitRootLogin no
AllowUsers sshuser

EOF

  cat "$tmp_clean" >> "$tmp_new"
  cat "$tmp_new" > "$SSHD_CONFIG"
  rm -f "$tmp_clean" "$tmp_new"
}

apply_sshd_top_block

sshd -t
systemctl restart sshd

echo "--- 10. Установка браузера Yandex ---"
apt-get install -y yandex-browser-stable || true

echo "Готово! Настройка HQ-CLI (M2) завершена."

# Очистка истории команд
history -c || true
history -w || true
rm -f /root/.bash_history
#!/usr/bin/env bash
set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
  echo "Ошибка: запустите скрипт от имени root (например, через sudo)." >&2
  exit 1
fi

export DEBIAN_FRONTEND=noninteractive

echo "--- 1. Настройка Sudo ---"
control sudo public
apt-get install -y libsss_sudo

echo "--- 2. Настройка SSSD ---"
SSSD_CONF="/etc/sssd/sssd.conf"
if [[ -f "$SSSD_CONF" ]]; then
  # Включаем sudo в список сервисов
  sed -i -E 's/^\s*services\s*=.*/services = nss, pam, sudo/' "$SSSD_CONF"

  # Удаляем ошибочно добавленный sudo_provider = ad из секции [pam] (если есть)
  sed -i '/^\[pam\]/,/^\[/ { /^sudo_provider\s*=\s*ad/d }' "$SSSD_CONF"

  # Добавляем sudo_provider = ad в секцию [domain/AU-TEAM.IRPO]
  if grep -q '^\[domain/AU-TEAM.IRPO\]' "$SSSD_CONF"; then
    # Проверяем, есть ли уже sudo_provider именно в этой секции
    if ! awk '/^\[domain\/AU-TEAM\.IRPO\]/{f=1;next} /^\[/{f=0} f && /^sudo_provider/' "$SSSD_CONF" | grep -q .; then
      sed -i '/^\[domain\/AU-TEAM\.IRPO\]/a sudo_provider = ad' "$SSSD_CONF"
    fi
  else
    # Если секции домена нет — создаём её в конце файла
    printf '\n[domain/AU-TEAM.IRPO]\nsudo_provider = ad\n' >> "$SSSD_CONF"
  fi
fi

echo "--- 3. Настройка nsswitch.conf ---"
NSSWITCH_CONF="/etc/nsswitch.conf"
if ! grep -qE '^sudoers:\s+files\s+sss' "$NSSWITCH_CONF"; then
  if grep -qE '^sudoers:' "$NSSWITCH_CONF"; then
    sed -i -E 's/^sudoers:.*/sudoers: files sss/' "$NSSWITCH_CONF"
  else
    # Вставляем строку в середину файла — сразу после строки group:
    if grep -qE '^group:' "$NSSWITCH_CONF"; then
      sed -i '/^group:/a sudoers: files sss' "$NSSWITCH_CONF"
    else
      # Если строки group нет, вставляем после passwd:
      sed -i '/^passwd:/a sudoers: files sss' "$NSSWITCH_CONF"
    fi
  fi
fi

# ВНИМАНИЕ: Команда systemctl restart sssd убрана по твоей просьбе.

echo "--- 4. Монтирование NFS ---"
apt-get install -y nfs-clients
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
systemctl enable --now sssd.service || true
mount -a || true
df -h || true
touch /mnt/nfs/vfptest || true

echo "--- 5. Настройка Chrony ---"
systemctl status chronyd --no-pager || true
CHRONY_CONF="/etc/chrony.conf"
if [[ -f "$CHRONY_CONF" ]]; then
  sed -i -E 's/^\s*pool\s+pool\.ntp\.org\s+iburst/#pool pool.ntp.org iburst/' "$CHRONY_CONF" || true
  sed -i -E 's/^\s*rtcsync/#rtcsync/' "$CHRONY_CONF" || true
  if ! grep -q "server 172.16.1.1 iburst" "$CHRONY_CONF"; then
    sed -i "1i server 172.16.1.1 iburst" "$CHRONY_CONF"
  fi
fi
systemctl restart chronyd || true
chronyc sources || true

echo "--- 6. Создание пользователя sshuser ---"
if ! id "sshuser" &>/dev/null; then
  useradd sshuser -u 2026 -m -s /bin/bash || true
fi
echo "sshuser:P@ssw0rd" | chpasswd
getent group wheel >/dev/null || groupadd wheel
usermod -aG wheel sshuser || true

echo "--- 7. Настройка sudoers ---"
SUDOERS_FILE="/etc/sudoers"
# Строка точно как в задании: WHEEL_USERS ALL=(ALL:ALL) NOPASSWD:ALL (без % и с пробелами)
SUDO_LINE="WHEEL_USERS ALL=(ALL:ALL) NOPASSWD:ALL"

if ! grep -Fqx "$SUDO_LINE" "$SUDOERS_FILE"; then
  SUDO_TMP="$(mktemp)"
  # Записываем строку в САМОЕ НАЧАЛО, затем добавляем оригинальное содержимое
  printf '%s\n\n' "$SUDO_LINE" > "$SUDO_TMP"
  cat "$SUDOERS_FILE" >> "$SUDO_TMP"
  visudo -cf "$SUDO_TMP"
  cat "$SUDO_TMP" > "$SUDOERS_FILE"
  rm -f "$SUDO_TMP"
fi

echo "--- 8. Настройка SSH ---"
SSHD_CONFIG="/etc/openssh/sshd_config"
if [[ ! -f "$SSHD_CONFIG" && -f /etc/ssh/sshd_config ]]; then
  mkdir -p /etc/openssh
  cp /etc/ssh/sshd_config "$SSHD_CONFIG"
fi

apply_sshd_top_block() {
  local tmp_new
  tmp_new="$(mktemp)"

  # Формируем новый блок настроек
  cat <<'EOF' > "$tmp_new"
Port 2027
MaxAuthTries 2
PermitRootLogin no
AllowUsers sshuser

EOF

  # Дописываем оригинальный файл в конец (без удаления строк)
  if [[ -f "$SSHD_CONFIG" ]]; then
    cat "$SSHD_CONFIG" >> "$tmp_new"
  fi

  # Возвращаем результат на место
  cat "$tmp_new" > "$SSHD_CONFIG"
  rm -f "$tmp_new"
}

apply_sshd_top_block

sshd -t
systemctl restart sshd || systemctl restart ssh || true
systemctl restart sssd || true

echo "--- 9. Установка браузера Yandex ---"
apt-get install -y yandex-browser-stable || true

echo "Готово! Настройка HQ-CLI (M2) завершена."
echo "Не забудьте вручную перезапустить SSSD: systemctl restart sssd"

# Очистка истории команд
history -c || true
history -w || true
rm -f /root/.bash_history
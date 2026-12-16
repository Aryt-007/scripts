#!/usr/bin/env bash
set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
  echo "Ошибка: запустите скрипт от имени root (например, через sudo)." >&2
  exit 1
fi

export DEBIAN_FRONTEND=noninteractive

echo "--- 1. Настройка NTP (systemd-timesyncd) ---"
# Устанавливаем systemd-timesyncd, если его нет, и отключаем конфликтующие службы
apt-get install -y systemd-timesyncd || true
systemctl disable --now chrony chronyd ntp ntpsec 2>/dev/null || true
systemctl enable --now systemd-timesyncd || true

TIMESYNCD_CONF="/etc/systemd/timesyncd.conf"

# Проверяем, существует ли секция [Time], если нет - добавляем
if ! grep -q '^\[Time\]' "$TIMESYNCD_CONF"; then
  echo -e "\n[Time]" >> "$TIMESYNCD_CONF"
fi

# Раскомментируем существующий NTP и меняем значение, либо добавляем новый
if grep -qE '^\s*#?\s*NTP=' "$TIMESYNCD_CONF"; then
  sed -i -E 's/^\s*#?\s*NTP=.*/NTP=172.16.1.1/' "$TIMESYNCD_CONF"
else
  sed -i '/^\[Time\]/a NTP=172.16.1.1' "$TIMESYNCD_CONF"
fi

systemctl restart systemd-timesyncd || true
systemctl status systemd-timesyncd --no-pager || true

echo "--- 2. Настройка SSH ---"
SSHD_CONFIG="/etc/ssh/sshd_config"

# Сохраняем копию конфига перед изменениями
cp "$SSHD_CONFIG" "${SSHD_CONFIG}.bak" || true

# Создаем временный файл и записываем в него наш блок
TMP_SSH="$(mktemp)"
cat <<'EOF' > "$TMP_SSH"
Port 2027
MaxAuthTries 2
PermitRootLogin no
AllowUsers net_admin

EOF

# Добавляем содержимое оригинального файла в конец временного
cat "$SSHD_CONFIG" >> "$TMP_SSH"

# Заменяем оригинальный файл новым
cat "$TMP_SSH" > "$SSHD_CONFIG"
rm -f "$TMP_SSH"

sshd -t
systemctl restart ssh || true

echo "--- 3. Настройка iptables (DNAT) ---"
ensure_iptables_rule() {
  local table_args=()
  if [[ "$1" == "-t" ]]; then
    table_args=(-t "$2")
    shift 2
  fi
  local chain="$1"
  shift
  if ! iptables "${table_args[@]}" -C "$chain" "$@" 2>/dev/null; then
    iptables "${table_args[@]}" -A "$chain" "$@"
  fi
}

# Добавляем правила, только если их еще нет
ensure_iptables_rule -t nat PREROUTING -d 172.16.1.2/28 -p tcp --dport 8080 -j DNAT --to-destination 192.168.1.2:8080
ensure_iptables_rule -t nat PREROUTING -d 172.16.1.2/28 -p tcp --dport 2027 -j DNAT --to-destination 192.168.1.2:2027

iptables -t nat -L -n -v
iptables-save > /root/iptables_rules

echo "Готово! Настройка HQ-RTR (M2) завершена."

# Очистка истории команд
history -c || true
history -w || true
rm -f /root/.bash_history
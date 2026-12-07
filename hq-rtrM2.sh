#!/usr/bin/env bash
set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
  echo "Ошибка: запустите скрипт от имени root (например, через sudo)." >&2
  exit 1
fi

echo "--- 1. Настройка NTP (systemd-timesyncd) ---"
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

systemctl restart systemd-timesyncd || systemctl restart systemd-timesyncd.service || true
systemctl status systemd-timesyncd --no-pager || true

echo "--- 2. Настройка SSH ---"
SSHD_CONFIG="/etc/ssh/sshd_config"

apply_sshd_top_block() {
  local tmp_clean tmp_new
  tmp_clean="$(mktemp)"
  tmp_new="$(mktemp)"

  # Удаляем старые активные строки этих параметров, чтобы избежать конфликтов
  grep -vE '^\s*#?\s*(Port|MaxAuthTries|AllowUsers|PermitRootLogin)\b' "$SSHD_CONFIG" > "$tmp_clean" || true

  # Формируем новый блок настроек
  cat <<'EOF' > "$tmp_new"
Port 2027
MaxAuthTries 2
PermitRootLogin no
AllowUsers net_admin

EOF

  cat "$tmp_clean" >> "$tmp_new"
  cat "$tmp_new" > "$SSHD_CONFIG"
  rm -f "$tmp_clean" "$tmp_new"
}

apply_sshd_top_block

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
ensure_iptables_rule -t nat PREROUTING -d 172.16.1.2 -p tcp --dport 8080 -j DNAT --to-destination 192.168.1.2:80
ensure_iptables_rule -t nat PREROUTING -d 172.16.1.2 -p tcp --dport 2026 -j DNAT --to-destination 192.168.1.2:2027

# Выводим список правил (опционально, для проверки)
iptables -t nat -L -n -v

# Сохраняем правила
iptables-save > /root/iptables_rules

echo "Готово! Настройка HQ-RTR (M2) завершена."

# Очистка истории команд
history -c || true
history -w || true
rm -f /root/.bash_history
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

# Если NTP уже есть, заменяем, если нет — добавляем в секцию [Time]
if grep -q '^NTP=' "$TIMESYNCD_CONF"; then
  sed -i 's/^NTP=.*/NTP=172.16.2.1/' "$TIMESYNCD_CONF"
else
  sed -i '/^\[Time\]/a NTP=172.16.2.1' "$TIMESYNCD_CONF"
fi

systemctl restart systemd-timesyncd || systemctl restart systemd-timesyncd.service || true
systemctl status systemd-timesyncd --no-pager || true

echo "--- 2. Настройка OpenSSH Server ---"
SSHD_CONFIG="/etc/openssh/sshd_config"
if [[ ! -f "$SSHD_CONFIG" && -f /etc/ssh/sshd_config ]]; then
  mkdir -p /etc/openssh
  cp /etc/ssh/sshd_config "$SSHD_CONFIG"
fi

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
systemctl restart sshd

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
ensure_iptables_rule -t nat PREROUTING -d 172.16.2.2 -p tcp --dport 8080 -j DNAT --to-destination 192.168.3.2:8080
ensure_iptables_rule -t nat PREROUTING -d 172.16.2.2 -p tcp --dport 2026 -j DNAT --to-destination 192.168.3.2:2026

# Выводим список правил (опционально, для проверки)
iptables -t nat -L -n -v

# Сохраняем правила
iptables-save > /root/iptables_rules

echo "Готово! Настройка BR-RTR (M2) завершена."

# Очистка истории команд
history -c || true
history -w || true
rm -f /root/.bash_history
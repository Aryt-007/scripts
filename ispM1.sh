#!/usr/bin/env bash
set -euo pipefail

# Проверяем, что скрипт запущен от root
if [[ "${EUID}" -ne 0 ]]; then
  echo "Ошибка: запустите скрипт от имени root (например, через sudo)." >&2
  exit 1
fi

# 0. Задаём имя хоста и DNS-серверы в /etc/resolv.conf
hostnamectl set-hostname isp.au-team.irpo

RESOLV_FILE="/etc/resolv.conf"
cat <<'EOF' > "$RESOLV_FILE"
nameserver 8.8.8.8
nameserver 192.168.1.2
EOF

# 1. Включаем net.ipv4.ip_forward=1 в /etc/sysctl.conf (если ещё не включено)
SYSCTL_FILE="/etc/sysctl.conf"
if grep -qE '^\s*#?\s*net\.ipv4\.ip_forward\s*=' "$SYSCTL_FILE"; then
  sed -i -E 's/^\s*#?\s*net\.ipv4\.ip_forward\s*=.*/net.ipv4.ip_forward=1/' "$SYSCTL_FILE"
else
  echo "net.ipv4.ip_forward=1" >> "$SYSCTL_FILE"
fi

# Применяем настройки sysctl
sysctl -p

# 2. Добавляем правила iptables (проверяем наличие, чтобы не дублировать при повторном запуске)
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

ensure_iptables_rule FORWARD -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
ensure_iptables_rule FORWARD -m conntrack --ctstate INVALID -j DROP
ensure_iptables_rule -t nat POSTROUTING -o eth0 -j MASQUERADE

# Сохраняем правила
iptables-save > /root/iptables_rules

# 3. Добавляем @reboot задачи в crontab (без дублирования, в конец файла)
echo "--- Задачи @reboot в crontab ---"
REBOOT_JOBS=(
  "@reboot /bin/systemctl restart networking"
  "@reboot /sbin/iptables-restore < /root/iptables_rules"
  "@reboot /sbin/sysctl -p"
)

CRON_TMP="$(mktemp)"
crontab -l > "$CRON_TMP" 2>/dev/null || true

for job in "${REBOOT_JOBS[@]}"; do
  if ! grep -Fqx "$job" "$CRON_TMP"; then
    printf '%s\n' "$job" >> "$CRON_TMP"
  fi
done

crontab "$CRON_TMP"
rm -f "$CRON_TMP"

echo "Готово: hostname isp.au-team.irpo задан, /etc/resolv.conf обновлён, ip_forward включён, правила iptables сохранены, задачи @reboot добавлены в cron."

# Очистка истории команд
history -c || true
history -w || true
rm -f /root/.bash_history
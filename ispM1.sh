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

# 3. Добавляем @reboot задачи и комментарии в crontab
REBOOT_JOBS=(
  "# Edit this file to introduce tasks to be run by cron."
  "# "
  "# Each task to run has to be defined through a single line"
  "# indicating with different fields when the task will be run"
  "# and what command to run for the task"
  "# "
  "# To define the time you can provide concrete values for"
  "# minute (m), hour (h), day of month (dom), month (mon),"
  "# and day of week (dow) or use '*' in these fields (for 'any').# "
  "# Notice that tasks will be started based on the cron's system"
  "# daemon's notion of time and timezones."
  "# "
  "# Output of the crontab jobs (including errors) is sent through"
  "# email to the user the crontab file belongs to (unless redirected)."
  "# "
  "# For example, you can run a backup of all your user accounts"
  "# at 5 a.m every week with:"
  "# 0 5 * * 1 tar -zcf /var/backups/home.tgz /home/"
  "# "
  "# For more information see the manual pages of crontab(5) and cron(8)"
  "# "
  "# m h  dom mon dow   command"
  "@reboot /bin/systemctl restart networking"
  "@reboot /sbin/iptables-restore < /root/iptables_rules"
  "@reboot /sbin/sysctl -p"
)

NEW_CRON_TMP="$(mktemp)"
OLD_CRON_TMP="$(mktemp)"

# 1. Записываем наш массив (с комментариями и задачами) во временный файл
for job in "${REBOOT_JOBS[@]}"; do
  printf '%s\n' "$job" >> "$NEW_CRON_TMP"
done

# 2. Читаем текущий crontab и УДАЛЯЕМ из него все строки, которые уже есть в нашем массиве
# (это уберет старые дубликаты @reboot и старые комментарии, если они там были)
if crontab -l > "$OLD_CRON_TMP" 2>/dev/null; then
  grep -vFxf "$NEW_CRON_TMP" "$OLD_CRON_TMP" > "${OLD_CRON_TMP}.clean" || true
  
  # 3. Если в старом crontab остались какие-то другие задачи (не из нашего массива), 
  # добавляем их в конец через пустую строку
  if [[ -s "${OLD_CRON_TMP}.clean" ]]; then
    echo "" >> "$NEW_CRON_TMP"
    cat "${OLD_CRON_TMP}.clean" >> "$NEW_CRON_TMP"
  fi
fi

# 4. Применяем новый crontab
crontab "$NEW_CRON_TMP"

# Убираем временные файлы
rm -f "$NEW_CRON_TMP" "$OLD_CRON_TMP" "${OLD_CRON_TMP}.clean"

echo "Готово: hostname isp.au-team.irpo задан, /etc/resolv.conf обновлён, ip_forward включён, правила iptables сохранены, задачи @reboot добавлены в cron."

# Очистка истории команд
history -c || true
history -w || true
rm -f /root/.bash_history
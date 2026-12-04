#!/usr/bin/env bash
set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
  echo "Ошибка: запустите скрипт от имени root (например, через sudo)." >&2
  exit 1
fi

echo "--- 1. Hostname ---"
hostnamectl set-hostname hq-cli.au-team.irpo

echo "--- 2. Каталог /etc/net/iface и состояние интерфейсов ---"
mkdir -p /etc/net/iface
cd /etc/net/iface
ip --br a

echo "--- 3. Редактор по умолчанию и задача @reboot в crontab ---"
export EDITOR=mcedit

PROFILE_FILE="/etc/profile.d/editor.sh"
if [[ ! -f "$PROFILE_FILE" ]] || ! grep -Fqx 'export EDITOR=mcedit' "$PROFILE_FILE"; then
  echo 'export EDITOR=mcedit' > "$PROFILE_FILE"
fi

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

echo "Готово! Настройка hq-cli.au-team.irpo завершена."

# Очистка истории команд
history -c || true
history -w || true
rm -f /root/.bash_history
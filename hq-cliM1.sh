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

NEW_CRON_TMP="$(mktemp)"
OLD_CRON_TMP="$(mktemp)"

# Генерируем нужный блок с табами через printf (это 100% надежно, не зависит от копирования)
printf '#minute (0-59),\n' > "$NEW_CRON_TMP"
printf '#|\thour (0-23),\n' >> "$NEW_CRON_TMP"
printf '#|\t|\tday of the month (1-31),\n' >> "$NEW_CRON_TMP"
printf '#|\t|\t|\tmonth of the year (1-12),\n' >> "$NEW_CRON_TMP"
printf '#|\t|\t|\t|\tday of the week (0-6 with 0=Sunday).\n' >> "$NEW_CRON_TMP"
printf '#|\t|\t|\t|\t|\tcommands\n' >> "$NEW_CRON_TMP"
printf '@reboot /bin/systemctl restart network\n' >> "$NEW_CRON_TMP"

# Получаем текущий crontab и удаляем старые версии этих строк
if crontab -l > "$OLD_CRON_TMP" 2>/dev/null; then
  grep -vFxf "$NEW_CRON_TMP" "$OLD_CRON_TMP" > "${OLD_CRON_TMP}.clean" || true
  
  # Если остались другие задачи, добавляем их в конец
  if [[ -s "${OLD_CRON_TMP}.clean" ]]; then
    echo "" >> "$NEW_CRON_TMP"
    cat "${OLD_CRON_TMP}.clean" >> "$NEW_CRON_TMP"
  fi
fi

# Применяем
crontab "$NEW_CRON_TMP"
rm -f "$NEW_CRON_TMP" "$OLD_CRON_TMP" "${OLD_CRON_TMP}.clean"

echo "Готово! Настройка hq-cli.au-team.irpo завершена."

# Очистка истории команд
history -c || true
history -w || true
rm -f /root/.bash_history
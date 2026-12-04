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

REBOOT_JOB="@reboot /bin/systemctl restart network"
CURRENT_CRON="$(crontab -l 2>/dev/null || true)"

if ! grep -Fqx "$REBOOT_JOB" <<< "$CURRENT_CRON"; then
  if [[ -n "$CURRENT_CRON" ]]; then
    printf '%s\n%s\n' "$CURRENT_CRON" "$REBOOT_JOB" | crontab -
  else
    printf '%s\n' "$REBOOT_JOB" | crontab -
  fi
fi

echo "Готово! Настройка hq-cli.au-team.irpo завершена."

# Очистка истории команд
history -c || true
history -w || true
rm -f /root/.bash_history

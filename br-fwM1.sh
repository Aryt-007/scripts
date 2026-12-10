#!/usr/bin/env bash
set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
  echo "Ошибка: запустите скрипт от имени root (например, через sudo)." >&2
  exit 1
fi

echo "--- 1. Hostname и /etc/resolv.conf ---"
hostnamectl set-hostname br-fw.au-team.irpo

cat <<'EOF' > /etc/resolv.conf
nameserver 8.8.8.8
nameserver 192.168.1.2
EOF

echo "--- 2. Задачи @reboot в crontab ---"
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
  "@reboot /bin/systemctl restart frr"
  "@reboot /sbin/sysctl -p"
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

echo "--- 3. sysctl ---"
SYSCTL_FILE="/etc/sysctl.conf"
if grep -qE '^\s*#?\s*net\.ipv4\.ip_forward\s*=' "$SYSCTL_FILE"; then
  sed -i -E 's/^\s*#?\s*net\.ipv4\.ip_forward\s*=.*/net.ipv4.ip_forward=1/' "$SYSCTL_FILE"
else
  echo "net.ipv4.ip_forward=1" >> "$SYSCTL_FILE"
fi
sysctl -p


echo "--- 4. Репозиторий для FRR и настройка OSPF ---"
cat <<'EOF' > /etc/apt/sources.list
#deb https://dl.astralinux.ru/astra/stable/2.12_x86-64/repository/ orel main contrib non-free 
deb [trusted=yes] https://archive.debian.org/debian buster main
EOF

export DEBIAN_FRONTEND=noninteractive
apt-get update -y
apt-get install -y frr

DAEMONS_FILE="/etc/frr/daemons"
if grep -qE '^\s*#?\s*ospfd\s*=' "$DAEMONS_FILE"; then
  sed -i -E 's/^\s*#?\s*ospfd\s*=.*/ospfd=yes/' "$DAEMONS_FILE"
else
  echo "ospfd=yes" >> "$DAEMONS_FILE"
fi

systemctl restart frr

vtysh <<'EOF'
configure terminal
router ospf
 network 192.168.10.0/28 area 0
 network 192.168.3.0/28 area 0
exit
interface gre1
 ip ospf authentication message-digest
 ip ospf message-digest-key 1 md5 P@ssw0rd
exit
do write memory
quit
EOF

echo "--- 5. Возврат основного репозитория ---"
cat <<'EOF' > /etc/apt/sources.list
deb https://dl.astralinux.ru/astra/stable/2.12_x86-64/repository/ orel main contrib non-free 
#deb [trusted=yes] https://archive.debian.org/debian buster main
EOF

echo "Готово! Настройка br-rtr.au-team.irpo завершена."

# Очистка истории команд
history -c || true
history -w || true
rm -f /root/.bash_history
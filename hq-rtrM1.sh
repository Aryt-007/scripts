#!/usr/bin/env bash
set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
  echo "Ошибка: запустите скрипт от имени root (например, через sudo)." >&2
  exit 1
fi

echo "--- 1. Hostname и /etc/resolv.conf ---"
hostnamectl set-hostname hq-rtr.au-team.irpo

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
  "@reboot /bin/systemctl restart isc-dhcp-server"
  "@reboot /sbin/iptables-restore < /root/iptables_rules"
  "@reboot /sbin/sysctl -p"
)

NEW_CRON_TMP="$(mktemp)"
OLD_CRON_TMP="$(mktemp)"

# Записываем наш массив во временный файл
for job in "${REBOOT_JOBS[@]}"; do
  printf '%s\n' "$job" >> "$NEW_CRON_TMP"
done

# Удаляем старые дубликаты из текущего crontab
if crontab -l > "$OLD_CRON_TMP" 2>/dev/null; then
  grep -vFxf "$NEW_CRON_TMP" "$OLD_CRON_TMP" > "${OLD_CRON_TMP}.clean" || true
  
  # Если остались другие задачи, добавляем их в конец
  if [[ -s "${OLD_CRON_TMP}.clean" ]]; then
    echo "" >> "$NEW_CRON_TMP"
    cat "${OLD_CRON_TMP}.clean" >> "$NEW_CRON_TMP"
  fi
fi

crontab "$NEW_CRON_TMP"
rm -f "$NEW_CRON_TMP" "$OLD_CRON_TMP" "${OLD_CRON_TMP}.clean"

echo "--- 3. sysctl и iptables ---"
SYSCTL_FILE="/etc/sysctl.conf"
if grep -qE '^\s*#?\s*net\.ipv4\.ip_forward\s*=' "$SYSCTL_FILE"; then
  sed -i -E 's/^\s*#?\s*net\.ipv4\.ip_forward\s*=.*/net.ipv4.ip_forward=1/' "$SYSCTL_FILE"
else
  echo "net.ipv4.ip_forward=1" >> "$SYSCTL_FILE"
fi
sysctl -p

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
iptables-save > /root/iptables_rules

echo "--- 4. Пользователь net_admin и sudoers ---"
if ! id "net_admin" &>/dev/null; then
  useradd net_admin -m -s /bin/bash
fi
echo "net_admin:P@ssw0rd" | chpasswd

SUDOERS_FILE="/etc/sudoers"
SUDO_LINE=$'%net_admin\tALL=(ALL:ALL) NOPASSWD: ALL'

if ! grep -Fqx "$SUDO_LINE" "$SUDOERS_FILE"; then
  SUDO_TMP="$(mktemp)"
  cat "$SUDOERS_FILE" > "$SUDO_TMP"
  printf '%s\n' "$SUDO_LINE" >> "$SUDO_TMP"
  visudo -cf "$SUDO_TMP"
  cat "$SUDO_TMP" > "$SUDOERS_FILE"
  rm -f "$SUDO_TMP"
fi

echo "--- 5. Репозиторий для FRR и установка FRR ---"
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
 network 10.10.10.0/30 area 0
 network 192.168.1.0/27 area 0
 network 192.168.2.0/28 area 0
 network 192.168.99.0/29 area 0
exit
interface gre1
 ip ospf authentication message-digest
 ip ospf message-digest-key 1 md5 P@ssw0rd
exit
do write memory
quit
EOF

echo "--- 6. Возврат основного репозитория и установка isc-dhcp-server ---"
cat <<'EOF' > /etc/apt/sources.list
deb https://dl.astralinux.ru/astra/stable/2.12_x86-64/repository/ orel main contrib non-free 
#deb [trusted=yes] https://archive.debian.org/debian buster main
EOF

apt-get update -y
apt-get install -y isc-dhcp-server

DHCPD_CONF="/etc/dhcp/dhcpd.conf"
DHCPD_MARKER="subnet 192.168.2.0 netmask 255.255.255.240 {"

if ! grep -Fq "$DHCPD_MARKER" "$DHCPD_CONF" 2>/dev/null; then
  DHCPD_TMP="$(mktemp)"

  cat <<'EOF' > "$DHCPD_TMP"
subnet 192.168.2.0 netmask 255.255.255.240 {
  range 192.168.2.2 192.168.2.14;
  option domain-name-servers 192.168.1.2;
  option domain-search "au-team.irpo";
  option routers 192.168.2.1;
}
EOF

  if [[ -f "$DHCPD_CONF" ]]; then
    cat "$DHCPD_CONF" >> "$DHCPD_TMP"
  fi

  cat "$DHCPD_TMP" > "$DHCPD_CONF"
  rm -f "$DHCPD_TMP"
fi

DHCP_DEFAULT="/etc/default/isc-dhcp-server"
if grep -qE '^\s*#?\s*DHCPDv4_CONF\s*=' "$DHCP_DEFAULT"; then
  sed -i -E 's|^\s*#?\s*DHCPDv4_CONF\s*=.*|DHCPDv4_CONF=/etc/dhcp/dhcpd.conf|' "$DHCP_DEFAULT"
else
  echo "DHCPDv4_CONF=/etc/dhcp/dhcpd.conf" >> "$DHCP_DEFAULT"
fi

if grep -qE '^\s*#?\s*DHCPDv4_PID\s*=' "$DHCP_DEFAULT"; then
  sed -i -E 's|^\s*#?\s*DHCPDv4_PID\s*=.*|DHCPDv4_PID=/var/run/dhcpd.pid|' "$DHCP_DEFAULT"
else
  echo "DHCPDv4_PID=/var/run/dhcpd.pid" >> "$DHCP_DEFAULT"
fi

if grep -qE '^\s*#?\s*INTERFACESv4\s*=' "$DHCP_DEFAULT"; then
  sed -i -E 's/^\s*#?\s*INTERFACESv4\s*=.*/INTERFACESv4="eth1.200"/' "$DHCP_DEFAULT"
else
  echo 'INTERFACESv4="eth1.200"' >> "$DHCP_DEFAULT"
fi

rm -f /var/run/dhcpd.pid
systemctl restart isc-dhcp-server || true
dhcpd -4 || true

echo "Готово! Настройка hq-rtr.au-team.irpo завершена."

# Очистка истории команд
history -c || true
history -w || true
rm -f /root/.bash_history
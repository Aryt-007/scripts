#!/usr/bin/env bash
set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
  echo "Ошибка: запустите скрипт от имени root (например, через sudo)." >&2
  exit 1
fi

echo "--- 1. Hostname и /etc/resolv.conf ---"
hostnamectl set-hostname hq-srv.au-team.irpo

cat <<'EOF' > /etc/resolv.conf
nameserver 77.88.8.8
nameserver 192.168.1.2
EOF

echo "--- 2. Настройки в /etc/net/iface ---"
mkdir -p /etc/net/iface
echo "default via 192.168.1.1" > /etc/net/iface/ipv4route
echo "nameserver 127.0.0.1" > /etc/net/iface/resolv.conf

echo "--- 3. Задача @reboot в crontab ---"
REBOOT_JOB="@reboot /bin/systemctl restart network"
CURRENT_CRON="$(crontab -l 2>/dev/null || true)"

if ! grep -Fqx "$REBOOT_JOB" <<< "$CURRENT_CRON"; then
  if [[ -n "$CURRENT_CRON" ]]; then
    printf '%s\n%s\n' "$CURRENT_CRON" "$REBOOT_JOB" | crontab -
  else
    printf '%s\n' "$REBOOT_JOB" | crontab -
  fi
fi

echo "--- 4. Пользователь sshuser (UID 2027), группа wheel и sudoers ---"
if ! id "sshuser" &>/dev/null; then
  useradd sshuser -u 2027 -m -s /bin/bash
fi
echo "sshuser:P@ssw0rd" | chpasswd

getent group wheel >/dev/null || groupadd wheel
usermod -aG wheel sshuser

apply_sudoers_top_line() {
  local sudoers_file="/etc/sudoers"
  local sudo_line="WHEEL_USERS ALL=(ALL:ALL) NOPASSWD:ALL"
  local tmp_clean tmp_new
  tmp_clean="$(mktemp)"
  tmp_new="$(mktemp)"

  grep -vE '^\s*#?\s*WHEEL_USERS\s+ALL=\(ALL:ALL\)\s+NOPASSWD:\s*ALL\s*$' "$sudoers_file" > "$tmp_clean" || true

  {
    printf '%s\n\n' "$sudo_line"
    cat "$tmp_clean"
  } > "$tmp_new"

  visudo -cf "$tmp_new"
  cat "$tmp_new" > "$sudoers_file"
  rm -f "$tmp_clean" "$tmp_new"
}

apply_sudoers_top_line

echo "--- 5. Установка и настройка OpenSSH Server ---"
export DEBIAN_FRONTEND=noninteractive
apt-get update -y
apt-get install -y openssh-server

echo "Authorized access only" > /root/banner

SSHD_CONFIG="/etc/openssh/sshd_config"
if [[ ! -f "$SSHD_CONFIG" && -f /etc/ssh/sshd_config ]]; then
  mkdir -p /etc/openssh
  cp /etc/ssh/sshd_config "$SSHD_CONFIG"
fi

apply_sshd_top_block() {
  local tmp_clean tmp_new
  tmp_clean="$(mktemp)"
  tmp_new="$(mktemp)"

  grep -vE '^\s*#?\s*(Port|MaxAuthTries|AllowUsers|PermitRootLogin|Banner)\b' "$SSHD_CONFIG" > "$tmp_clean"

  cat <<'EOF' > "$tmp_new"
Port 2027
MaxAuthTries 2
AllowUsers sshuser
PermitRootLogin no
Banner /root/banner

EOF

  cat "$tmp_clean" >> "$tmp_new"
  cat "$tmp_new" > "$SSHD_CONFIG"
  rm -f "$tmp_clean" "$tmp_new"
}

apply_sshd_top_block

sshd -t
systemctl enable --now sshd
systemctl restart sshd

echo "--- 6. Установка и настройка dnsmasq ---"
apt-get install -y dnsmasq

apply_dnsmasq_top_block() {
  local dnsmasq_conf="/etc/dnsmasq.conf"
  local tmp_clean tmp_new
  tmp_clean="$(mktemp)"
  tmp_new="$(mktemp)"

  touch "$dnsmasq_conf"

  grep -vE '^\s*#?\s*(interface=|server=|domain=|listen-address=|no-resolv|no-hosts|address=/|ptr-record=)' "$dnsmasq_conf" > "$tmp_clean" || true

  cat <<'EOF' > "$tmp_new"
interface=enp0s3.100
server=77.88.8.8
domain=au-team.irpo
listen-address=192.168.1.2
no-resolv
no-hosts

address=/docker.au-team.irpo/172.16.1.1
address=/web.au-team.irpo/172.16.2.1
address=/br-rtr.au-team.irpo/192.168.3.1

address=/hq-rtr.au-team.irpo/192.168.1.1
ptr-record=1.1.168.192.in-addr.arpa,hq-rtr.au-team.irpo

address=/hq-srv.au-team.irpo/192.168.1.2
ptr-record=2.1.168.192.in-addr.arpa,hq-srv.au-team.irpo

address=/hq-cli.au-team.irpo/192.168.2.2
ptr-record=2.2.168.192.in-addr.arpa,hq-cli.au-team.irpo

address=/br-srv.au-team.irpo/192.168.3.2
ptr-record=2.3.168.192.in-addr.arpa,br-srv.au-team.irpo

EOF

  cat "$tmp_clean" >> "$tmp_new"
  cat "$tmp_new" > "$dnsmasq_conf"
  rm -f "$tmp_clean" "$tmp_new"
}

apply_dnsmasq_top_block

dnsmasq --test
systemctl restart dnsmasq

echo "Готово! Настройка hq-srv.au-team.irpo завершена."
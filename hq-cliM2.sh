#!/usr/bin/env bash
set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
  echo "Ошибка: запустите скрипт от имени root (например, через sudo)." >&2
  exit 1
fi

export DEBIAN_FRONTEND=noninteractive

# Параметры домена
DOMAIN="au-team.irpo"
REALM="AU-TEAM.IRPO"
WORKGROUP="au-team"
HOSTNAME="hq-cli"
ADMIN_USER="administrator"
ADMIN_PASS="123qweR%"
DC_IP="192.168.3.2" # IP-адрес BR-SRV (контроллера домена)

echo "--- 0. Подготовка системы (FQDN, hosts, krb5.conf) ---"
# Устанавливаем полное имя хоста (FQDN)
hostnamectl set-hostname "${HOSTNAME}.${DOMAIN}"

# Добавляем запись в /etc/hosts, чтобы система знала, где искать контроллер домена
if ! grep -q "${DC_IP}.*${DOMAIN}" /etc/hosts; then
    echo "${DC_IP} ${DOMAIN} br-srv" >> /etc/hosts
fi

# Создаем правильный конфиг Kerberos, иначе kinit не сможет найти домен
cat <<EOF > /etc/krb5.conf
[libdefaults]
    default_realm = ${REALM}
    dns_lookup_realm = false
    dns_lookup_kdc = false
    ticket_lifetime = 24h
    renew_lifetime = 7d
    forwardable = true

[realms]
    ${REALM} = {
        kdc = ${DC_IP}
        admin_server = ${DC_IP}
    }

[domain_realm]
    .${DOMAIN} = ${REALM}
    ${DOMAIN} = ${REALM}
EOF

echo "--- 1. Установка пакетов ---"
apt-get update -y
apt-get remove -y alterator-datetime || true
apt-get dist-upgrade -y || true
apt-get install -f -y || true

# Устанавливаем всё необходимое для AD, Sudo, NFS и Samba-утилиты (ldbmodify)
apt-get install -y task-auth-ad-sssd admc libsss_sudo nfs-clients ldb-tools

echo "--- 2. Ввод в домен ---"
# Выполняем ввод в домен. Если машина уже введена, ошибка игнорируется.
echo "Ввод в домен ${DOMAIN}..."
system-auth write ad "${DOMAIN}" "${HOSTNAME}" "${WORKGROUP}" "${ADMIN_USER}" "${ADMIN_PASS}" || true

echo "--- 3. Настройка Sudo правил через AD (аналог admc) ---"
# Получаем билет Kerberos
echo "${ADMIN_PASS}" | kinit "${ADMIN_USER}" || true

# Модифицируем атрибуты hq_rules через ldbmodify
LDIF_FILE=$(mktemp)
cat <<EOF > "$LDIF_FILE"
dn: CN=hq_rules,CN=sudo,DC=au-team,DC=irpo
changetype: modify
replace: sudoCommand
sudoCommand: /bin/grep
sudoCommand: /bin/cat
-
replace: sudoOption
sudoOption: !authenticate
-
EOF

# Используем ldbmodify с указанием сервера
ldbmodify -H ldap://br-srv.au-team.irpo -U "${ADMIN_USER}%${ADMIN_PASS}" -f "$LDIF_FILE" || echo "Не удалось применить настройки AD через CLI. Сделайте это вручную в admc!"
rm -f "$LDIF_FILE"

control sudo public || true

echo "--- 4. Настройка SSSD (sudo) ---"
SSSD_CONF="/etc/sssd/sssd.conf"
if [[ -f "$SSSD_CONF" ]]; then
  sed -i -E 's/^\s*services\s*=.*/services = nss, pam, sudo/' "$SSSD_CONF"
  if ! grep -q '^\[pam\]' "$SSSD_CONF"; then
    printf '\n[pam]\nsudo_provider = ad\n' >> "$SSSD_CONF"
  elif ! grep -q 'sudo_provider = ad' "$SSSD_CONF"; then
    sed -i '/^\[pam\]/a sudo_provider = ad' "$SSSD_CONF"
  fi
fi

echo "--- 5. Настройка nsswitch.conf ---"
NSSWITCH_CONF="/etc/nsswitch.conf"
if ! grep -qE '^sudoers:\s+files\s+sss' "$NSSWITCH_CONF"; then
  if grep -qE '^sudoers:' "$NSSWITCH_CONF"; then
    sed -i -E 's/^sudoers:.*/sudoers: files sss/' "$NSSWITCH_CONF"
  else
    echo "sudoers: files sss" >> "$NSSWITCH_CONF"
  fi
fi

# Перезапускаем SSSD, чтобы применить настройки
systemctl restart sssd || true

echo "--- 6. Монтирование NFS ---"
mkdir -p /mnt/nfs

cat <<'EOF' > /etc/systemd/system/mnt-nfs.mount
[Unit]
Description=Mount NFS

[Mount]
What=192.168.1.2:/raid/nfs
Where=/mnt/nfs
Type=nfs
Options=_netdev,auto

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable --now mnt-nfs.mount || true
mount -a
df -h || true
touch /mnt/nfs/vfptest || true

echo "--- 7. Настройка Chrony (NTP) ---"
CHRONY_CONF="/etc/chrony.conf"
if [[ -f "$CHRONY_CONF" ]]; then
  sed -i -E 's/^\s*pool\s+pool\.ntp\.org\s+iburst/#pool pool.ntp.org iburst/' "$CHRONY_CONF" || true
  sed -i -E 's/^\s*rtcsync/#rtcsync/' "$CHRONY_CONF" || true
  if ! grep -q "server 172.16.1.1 iburst" "$CHRONY_CONF"; then
    sed -i "1i server 172.16.1.1 iburst" "$CHRONY_CONF"
  fi
fi
systemctl restart chronyd
chronyc sources || true

echo "--- 8. Создание пользователя sshuser ---"
if ! id "sshuser" &>/dev/null; then
  useradd sshuser -u 2026 -m -s /bin/bash || true
fi
echo "sshuser:P@ssw0rd" | chpasswd
getent group wheel >/dev/null || groupadd wheel
usermod -aG wheel sshuser || true

echo "--- 9. Настройка sudoers (с табом и %) ---"
SUDOERS_FILE="/etc/sudoers"
SUDO_LINE=$'%WHEEL_USERS\tALL=(ALL:ALL) NOPASSWD:ALL'
SUDO_LINE2=$'%wheel\tALL=(ALL:ALL) NOPASSWD:ALL'

for line in "$SUDO_LINE" "$SUDO_LINE2"; do
  if ! grep -Fqx "$line" "$SUDOERS_FILE"; then
    SUDO_TMP="$(mktemp)"
    cat "$SUDOERS_FILE" > "$SUDO_TMP"
    printf '%s\n' "$line" >> "$SUDO_TMP"
    visudo -cf "$SUDO_TMP"
    cat "$SUDO_TMP" > "$SUDOERS_FILE"
    rm -f "$SUDO_TMP"
  fi
done

echo "--- 10. Настройка SSH Server ---"
SSHD_CONFIG="/etc/openssh/sshd_config"
if [[ ! -f "$SSHD_CONFIG" && -f /etc/ssh/sshd_config ]]; then
  mkdir -p /etc/openssh
  cp /etc/ssh/sshd_config "$SSHD_CONFIG"
fi

apply_sshd_top_block() {
  local tmp_clean tmp_new
  tmp_clean="$(mktemp)"
  tmp_new="$(mktemp)"

  grep -vE '^\s*#?\s*(Port|MaxAuthTries|AllowUsers|PermitRootLogin)\b' "$SSHD_CONFIG" > "$tmp_clean" || true

  cat <<'EOF' > "$tmp_new"
Port 2027
MaxAuthTries 2
PermitRootLogin no
AllowUsers sshuser

EOF

  cat "$tmp_clean" >> "$tmp_new"
  cat "$tmp_new" > "$SSHD_CONFIG"
  rm -f "$tmp_clean" "$tmp_new"
}

apply_sshd_top_block

sshd -t
systemctl restart sshd || systemctl restart ssh || true

echo "--- 11. Установка браузера Yandex ---"
apt-get install -y yandex-browser-stable || true

echo "Готово! Настройка HQ-CLI (M2) завершена. Рекомендуется перезагрузить машину."

# Очистка истории команд
history -c || true
history -w || true
rm -f /root/.bash_history
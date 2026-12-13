#!/usr/bin/env bash
set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
  echo "Ошибка: запустите скрипт от имени root (например, через sudo)." >&2
  exit 1
fi

export DEBIAN_FRONTEND=noninteractive

echo "--- 1. Настройка dnsmasq ---"
DNSMASQ_CONF="/etc/dnsmasq.conf"
if ! grep -q "server=/au-team.irpo/192.168.3.2" "$DNSMASQ_CONF"; then
  DNSMASQ_TMP="$(mktemp)"
  printf 'server=/au-team.irpo/192.168.3.2\n\n' > "$DNSMASQ_TMP"
  if [[ -f "$DNSMASQ_CONF" ]]; then
    cat "$DNSMASQ_CONF" >> "$DNSMASQ_TMP"
  fi
  cat "$DNSMASQ_TMP" > "$DNSMASQ_CONF"
  rm -f "$DNSMASQ_TMP"
fi
systemctl restart dnsmasq

echo "--- 2. Поиск диска объемом ~930 МБ (Additional.iso) ---"
ADD_CD_DEV=$(lsblk -dpno NAME,SIZE | awk '$2 ~ /^9[0-9][0-9](\.[0-9])?M$/ {print $1; exit}')

if [[ -n "$ADD_CD_DEV" ]]; then
  echo "Найден диск с Additional.iso: $ADD_CD_DEV"
  mkdir -p /mnt/add_cd
  # Если диск уже смонтирован, ошибка проигнорируется
  mount "$ADD_CD_DEV" /mnt/add_cd 2>/dev/null || true
else
  echo "Диск объемом ~930 МБ не найден. Пропускаем монтирование."
fi

echo "--- 3. Автопоиск дисков по 1 ГБ и создание RAID 0 ---"
# Загружаем модуль RAID
modprobe md_mod || true

# Ищем диски строго по 1G
DISKS=$(lsblk -dpno NAME,SIZE | awk '$2 ~ /^1G/ {print $1}')
DISK_COUNT=$(echo "$DISKS" | wc -w)

if [[ "$DISK_COUNT" -lt 2 ]]; then
  echo "ВНИМАНИЕ: Найдено менее 2 дисков по 1 ГБ (найдено: $DISK_COUNT). Пропускаем RAID."
  mkdir -p /raid
else
  DISK1=$(echo "$DISKS" | awk 'NR==1')
  DISK2=$(echo "$DISKS" | awk 'NR==2')
  echo "Создаем RAID 0 из: $DISK1 и $DISK2"

  # Ждем, пока udev создаст файлы устройств (максимум 10 секунд)
  for d in "$DISK1" "$DISK2"; do
    for i in {1..10}; do
      if [ -b "$d" ]; then break; fi
      udevadm trigger
      udevadm settle
      sleep 1
    done
  done

  if [ ! -b "$DISK1" ] || [ ! -b "$DISK2" ]; then
    echo "ОШИБКА: Устройства не появились в /dev! Перезагрузите виртуальную машину."
    exit 1
  fi

  # Очищаем старые следы RAID, если скрипт запускается повторно
  mdadm --stop /dev/md0 2>/dev/null || true
  wipefs -a "$DISK1" || true
  wipefs -a "$DISK2" || true

  # Создаем RAID
  mdadm --create /dev/md0 --level=0 --raid-devices=2 "$DISK1" "$DISK2" --force || true

  # Ждем создания /dev/md0
  for i in {1..10}; do
    if [ -b "/dev/md0" ]; then break; fi
    sleep 1
  done

  mdadm --detail --scan > /etc/mdadm.conf

  # Автоматическое создание раздела
  echo -e "n\np\n1\n\n\nw" | fdisk /dev/md0 || true
  sleep 2
  udevadm trigger
  udevadm settle
  partprobe /dev/md0 || true

  # Форматируем и монтируем
  mkfs.ext4 -F /dev/md0p1 || true

  mkdir -p /raid
  mount /dev/md0p1 /raid || true

  cat <<'EOF' > /etc/systemd/system/raid.mount
[Unit]
Description=Mount RAID

[Mount]
What=/dev/md0p1
Where=/raid
Type=ext4
Options=defaults

[Install]
WantedBy=multi-user.target
EOF

  systemctl daemon-reload
  systemctl enable --now raid.mount || true
  mount -a
  df -h
fi

echo "--- 4. Настройка NFS Server ---"
apt-get update -y
apt-get install -y nfs-server

mkdir -p /raid/nfs
chmod 777 /raid/nfs

EXPORTS_FILE="/etc/exports"
if ! grep -q "^/raid/nfs" "$EXPORTS_FILE" 2>/dev/null; then
  echo -e "/raid/nfs\t192.168.2.0/28(rw,no_subtree_check)" >> "$EXPORTS_FILE"
fi

exportfs -a
exportfs -v
systemctl enable --now nfs-server
systemctl status nfs-server --no-pager || true

echo "--- 5. Настройка Chrony (NTP) ---"
CHRONY_CONF="/etc/chrony.conf"
if [[ -f "$CHRONY_CONF" ]]; then
  sed -i -E 's/^\s*pool\s+pool\.ntp\.org\s+iburst/#pool pool.ntp.org iburst/' "$CHRONY_CONF" || true
  sed -i -E 's/^\s*rtcsync/#rtcsync/' "$CHRONY_CONF" || true
  if ! grep -q "server 172.16.1.1 iburst" "$CHRONY_CONF"; then
    echo "server 172.16.1.1 iburst" >> "$CHRONY_CONF"
  fi
fi
systemctl restart chronyd
chronyc sources || true

echo "--- 6. Установка и настройка Web и DB (Apache + MariaDB) ---"
apt-get install -y apache2 mariadb php8.2 apache2-mod_php8.2 php8.2-mysqli
systemctl enable --now httpd2
systemctl enable --now mariadb

# Копируем сайт из примонтированного диска
if [[ -d /mnt/add_cd/web ]]; then
  cp -r /mnt/add_cd/web /root/web || true
else
  echo "ВНИМАНИЕ: Папка /mnt/add_cd/web не найдена. Сайт не будет скопирован."
fi

echo "--- 7. Настройка MariaDB (по инструкции) ---"
mysql -e "CREATE DATABASE IF NOT EXISTS webdb;" || true
mysql webdb < /root/web/dump.sql || true
mysql -e "CREATE USER IF NOT EXISTS 'web'@'%' IDENTIFIED BY 'P@ssw0rd';" || true
mysql -e "GRANT ALL PRIVILEGES ON webdb.* TO 'web'@'%';" || true
mysql -e "FLUSH PRIVILEGES;" || true

echo "--- 8. Настройка PHP приложения ---"
if [[ -f /root/web/index.php ]]; then
  sed -i 's/\$servername = .*/\$servername = "localhost";/' /root/web/index.php
  sed -i 's/\$username = .*/\$username = "web";/' /root/web/index.php
  sed -i 's/\$password = .*/\$password = "P@ssw0rd";/' /root/web/index.php
  sed -i 's/\$dbname = .*/\$dbname = "webdb";/' /root/web/index.php
fi

cp /root/web/index.php /var/www/html/ || true
rm -f /var/www/index.html
cp /root/web/logo.png /var/www/html/logo.png || true

a2enmod mod_php8.2 || true
systemctl restart httpd2

echo "Готово! Настройка HQ-SRV (M2) завершена."
echo "Проверка: на HQ-CLI введите http://192.168.1.2"

history -c || true
history -w || true
rm -f /root/.bash_history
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
  sed -i "1i server=/au-team.irpo/192.168.3.2" "$DNSMASQ_CONF"
fi
systemctl restart dnsmasq

echo "--- 2. Создание RAID 0 ---"
# Загружаем модуль RAID и ждем устройства
modprobe md_mod || true
sleep 2

# Останавливаем старый RAID, если был
mdadm --stop /dev/md0 2>/dev/null || true
# Очищаем суперблоки
wipefs -a /dev/sdb 2>/dev/null || true
wipefs -a /dev/sdc 2>/dev/null || true

# Создаем RAID
mdadm --create /dev/md0 --level=0 --raid-devices=2 /dev/sdb /dev/sdc --force || true
mdadm --detail --scan > /etc/mdadm.conf || true

# Разметка
echo -e "n\np\n1\n\n\nw" | fdisk /dev/md0 || true
sleep 2
mkfs.ext4 -F /dev/md0p1 || true

mkdir -p /raid
mount /dev/md0p1 /raid || true

echo "--- 3. Настройка automount ---"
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
df -h || true

echo "--- 4. Настройка NFS ---"
apt-get install -y nfs-server
mkdir -p /raid/nfs
chmod 777 /raid/nfs

EXPORTS_FILE="/etc/exports"
if ! grep -q "/raid/nfs" "$EXPORTS_FILE" 2>/dev/null; then
  echo -e "/raid/nfs\t192.168.2.0/28(rw,sync,no_subtree_check,no_root_squash)" >> "$EXPORTS_FILE"
fi

exportfs -a
systemctl enable --now nfs-server

echo "--- 5. Настройка Chrony ---"
CHRONY_CONF="/etc/chrony.conf"
if [[ -f "$CHRONY_CONF" ]]; then
  sed -i -E 's/^\s*pool\s+pool\.ntp\.org\s+iburst/#pool pool.ntp.org iburst/' "$CHRONY_CONF" || true
  sed -i -E 's/^\s*rtcsync/#rtcsync/' "$CHRONY_CONF" || true
  if ! grep -q "server 172.16.1.1 iburst" "$CHRONY_CONF"; then
    sed -i "1i server 172.16.1.1 iburst" "$CHRONY_CONF"
  fi
fi
systemctl restart chronyd

echo "--- 6. Установка Web и DB ---"
apt-get install -y apache2 mariadb php8.2 apache2-mod_php8.2 php8.2-mysqli
systemctl enable --now httpd2
systemctl enable --now mariadb

echo "--- 7. Настройка MariaDB ---"
# Инициализация базы, если она пустая (частая проблема в ALT Linux)
if [ ! -d "/var/lib/mysql/mysql" ]; then
    systemctl stop mariadb 2>/dev/null || true
    mysql_install_db --user=mysql --datadir=/var/lib/mysql --force || true
    chown -R mysql:mysql /var/lib/mysql
    systemctl start mariadb
fi

# Ждем полного запуска MariaDB
sleep 4

# Создаем базу данных
mysql -e "CREATE DATABASE IF NOT EXISTS webdb;" || true

echo "--- 8. Монтирование диска и копирование сайта ---"
mkdir -p /mnt/add_cd
mount /dev/sr0 /mnt/add_cd 2>/dev/null || true

if [[ -d /mnt/add_cd/web ]]; then
  rm -rf /root/web
  cp -r /mnt/add_cd/web /root/web
else
  echo "ВНИМАНИЕ: Папка /mnt/add_cd/web не найдена! Проверьте образ Additional.iso."
fi

# Импорт базы данных
if [[ -f /root/web/dump.sql ]]; then
  mysql webdb < /root/web/dump.sql || true
fi

# Создание пользователя
mysql -e "CREATE USER IF NOT EXISTS 'web'@'%' IDENTIFIED BY 'P@ssw0rd';" || true
mysql -e "GRANT ALL PRIVILEGES ON webdb.* TO 'web'@'%';" || true
mysql -e "FLUSH PRIVILEGES;" || true

echo "--- 9. Настройка PHP приложения ---"
if [[ -f /root/web/index.php ]]; then
  # Подставляем правильные данные для БД
  sed -i 's/\$servername = .*/\$servername = "localhost";/' /root/web/index.php
  sed -i 's/\$username = .*/\$username = "web";/' /root/web/index.php
  sed -i 's/\$password = .*/\$password = "P@ssw0rd";/' /root/web/index.php
  sed -i 's/\$dbname = .*/\$dbname = "webdb";/' /root/web/index.php

  # Копируем сайт в директорию Apache
  rm -f /var/www/html/index.html
  cp /root/web/index.php /var/www/html/index.php
  cp /root/web/logo.png /var/www/html/logo.png 2>/dev/null || true
  
  # Выдаем права, чтобы Apache мог прочитать файлы
  chown -R apache:apache /var/www/html 2>/dev/null || chown -R www-data:www-data /var/www/html 2>/dev/null || true
  chmod -R 755 /var/www/html
else
  echo "ОШИБКА: Файл /root/web/index.php не найден!"
fi

# Включаем PHP и перезапускаем Apache
a2enmod mod_php8.2 || true
systemctl restart httpd2

echo "Готово! Настройка HQ-SRV (M2) завершена."
echo "Проверка: на HQ-CLI введите http://192.168.1.2"

# Очистка истории
history -c || true
history -w || true
rm -f /root/.bash_history
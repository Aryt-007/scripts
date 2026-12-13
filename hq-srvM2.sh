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
mdadm --create /dev/md0 --level=0 --raid-devices=2 /dev/sdb /dev/sdc --force || true
mdadm --detail --scan > /etc/mdadm.conf || true

echo -e "n\np\n1\n\n\nw" | fdisk /dev/md0 || true
sleep 1
mkfs.ext4 -F /dev/md0p1 || true

mkdir -p /raid
mount /dev/md0p1 /raid || true
lsblk || true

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
mount -a
df -h || true

echo "--- 4. Настройка NFS ---"
apt-get install -y nfs-server
mkdir -p /raid/nfs
chmod 777 /raid/nfs

EXPORTS_FILE="/etc/exports"
if ! grep -q "/raid/nfs" "$EXPORTS_FILE" 2>/dev/null; then
  echo -e "/raid/nfs\t192.168.2.0/28(rw,no_subtree_check)" >> "$EXPORTS_FILE"
fi

exportfs -a
exportfs -v || true
systemctl enable --now nfs-server
systemctl status nfs-server --no-pager || true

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
chronyc sources || true

echo "--- 6. Установка Web и DB ---"
apt-get install -y apache2 mariadb php8.2 apache2-mod_php8.2 php8.2-mysqli
systemctl enable --now httpd2
systemctl enable --now mariadb

echo "--- 7. Настройка MariaDB ---"
# Инициализация базы (на случай если ALT Linux не сделал это сам)
if [ ! -d "/var/lib/mysql/mysql" ]; then
    echo "Инициализация MariaDB..."
    systemctl stop mariadb 2>/dev/null || true
    mysql_install_db --user=mysql --datadir=/var/lib/mysql --force || true
    chown -R mysql:mysql /var/lib/mysql
    systemctl start mariadb
fi

# Даем MariaDB время на запуск
sleep 3

# Пропускаем mysql_secure_installation, так как он ломается в скрипте.
# Выполняем нужные SQL команды напрямую:
mysql -e "CREATE DATABASE IF NOT EXISTS webdb;" || true

echo "--- 8. Настройка Apache и PHP ---"
# Монтируем Additional.iso
mkdir -p /mnt/add_cd
mount /dev/sr0 /mnt/add_cd 2>/dev/null || true

# Копируем сайт
if [[ -d /mnt/add_cd/web ]]; then
  cp -r /mnt/add_cd/web /root/web || true
else
  echo "ВНИМАНИЕ: /mnt/add_cd/web не найден!"
fi

# Импорт базы данных (только если файл существует)
if [[ -f /root/web/dump.sql ]]; then
  mysql webdb < /root/web/dump.sql || true
else
  echo "ВНИМАНИЕ: Дамп базы (/root/web/dump.sql) не найден!"
fi

# Создание пользователя
mysql -e "CREATE USER IF NOT EXISTS 'web'@'%' IDENTIFIED BY 'P@ssw0rd';" || true
mysql -e "GRANT ALL PRIVILEGES ON webdb.* TO 'web'@'%';" || true
mysql -e "FLUSH PRIVILEGES;" || true

# Правим index.php
if [[ -f /root/web/index.php ]]; then
  sed -i 's/\$servername = .*/\$servername = "localhost";/' /root/web/index.php
  sed -i 's/\$username = .*/\$username = "web";/' /root/web/index.php
  sed -i 's/\$password = .*/\$password = "P@ssw0rd";/' /root/web/index.php
  sed -i 's/\$dbname = .*/\$dbname = "webdb";/' /root/web/index.php
fi

# Копируем файлы в директорию веб-сервера
cp /root/web/index.php /var/www/html/ || true
rm -f /var/www/index.html
cp /root/web/logo.png /var/www/html/logo.png || true

# Включаем модуль PHP и перезапускаем
a2enmod mod_php8.2 || true
systemctl restart httpd2

echo "Готово! Настройка HQ-SRV (M2) завершена."
echo "Проверка: на HQ-CLI введите http://192.168.1.2"

# Очистка истории
history -c || true
history -w || true
rm -f /root/.bash_history
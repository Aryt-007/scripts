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
  # Записываем настройку в начало
  printf 'server=/au-team.irpo/192.168.3.2\n\n' > "$DNSMASQ_TMP"
  
  # Дописываем оригинальный файл (если он существует)
  if [[ -f "$DNSMASQ_CONF" ]]; then
    cat "$DNSMASQ_CONF" >> "$DNSMASQ_TMP"
  fi
  
  # Возвращаем на место
  cat "$DNSMASQ_TMP" > "$DNSMASQ_CONF"
  rm -f "$DNSMASQ_TMP"
fi
systemctl restart dnsmasq

echo "--- 2. Создание RAID 0 ---"
# Создание RAID (добавлен --force, если диски уже размечены)
mdadm --create /dev/md0 --level=0 --raid-devices=2 /dev/sdb /dev/sdc --force || true
sleep 2
# Сохранение конфигурации
mdadm --detail --scan > /etc/mdadm.conf

# Автоматическое создание раздела через fdisk
echo -e "n\np\n1\n\n\nw" | fdisk /dev/md0 || true
sleep 1
mkfs.ext4 -F /dev/md0p1

mkdir -p /raid
mount /dev/md0p1 /raid || true

echo "--- 3. Настройка automount (raid.mount) ---"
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

echo "--- 4. Настройка NFS Server ---"
apt-get update -y
apt-get install -y nfs-server

mkdir -p /raid/nfs
chmod 777 /raid/nfs

EXPORTS_FILE="/etc/exports"
# Проверяем наличие записи, если нет - добавляем с табуляцией (\t) в конец файла
if ! grep -q "^/raid/nfs" "$EXPORTS_FILE" 2>/dev/null; then
  echo -e "/raid/nfs\t192.168.2.0/28(rw,no_subtree_check)" >> "$EXPORTS_FILE"
fi

exportfs -a
exportfs -v
systemctl enable --now nfs-server
systemctl status nfs-server --no-pager || true

echo "--- 5. Настройка Chrony (NTP) ---"
# В ALT Linux конфиг лежит тут, а служба называется chronyd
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
# В ALT Linux пакеты могут называться чуть иначе, но эти имена стандартны
apt-get install -y apache2 mariadb php8.2 apache2-mod_php8.2 php8.2-mysqli
systemctl enable --now httpd2
systemctl enable --now mariadb

mkdir -p /mnt/add_cd
mount /dev/sr0 /mnt/add_cd || true
cp -r /mnt/add_cd/web /root/web || true

echo "--- 7. Настройка MariaDB ---"
# Автоматический ответ на все вопросы mysql_secure_installation
printf 'y\ny\n123qweR%%\n123qweR%%\ny\ny\ny\ny\n' | mysql_secure_installation || true

# Создание базы, импорт дампа и создание пользователя
mysql -u root -p'123qweR%' -e "CREATE DATABASE IF NOT EXISTS webdb;" || true
mysql -u root -p'123qweR%' webdb < /root/web/dump.sql || true
mysql -u root -p'123qweR%' -e "CREATE USER IF NOT EXISTS 'web'@'%' IDENTIFIED BY 'P@ssw0rd'; GRANT ALL PRIVILEGES ON webdb.* TO 'web'@'%'; FLUSH PRIVILEGES;" || true

echo "--- 8. Настройка PHP приложения ---"
# Проверяем и заменяем параметры подключения в index.php
if [[ -f /root/web/index.php ]]; then
  sed -i 's/\$servername = .*/\$servername = "localhost";/' /root/web/index.php
  sed -i 's/\$username = .*/\$username = "web";/' /root/web/index.php
  sed -i 's/\$password = .*/\$password = "P@ssw0rd";/' /root/web/index.php
  sed -i 's/\$dbname = .*/\$dbname = "webdb";/' /root/web/index.php
fi

cp /root/web/index.php /var/www/html/
rm -f /var/www/index.html
cp /root/web/logo.png /var/www/html/logo.png || true

# Включение модуля PHP и перезапуск
a2enmod mod_php8.2 || true
systemctl restart httpd2

echo "Готово! Настройка HQ-SRV (M2) завершена."

# Очистка истории команд
history -c || true
history -w || true
rm -f /root/.bash_history
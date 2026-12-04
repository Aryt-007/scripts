#!/usr/bin/env bash
set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
  echo "Ошибка: запустите скрипт от имени root (например, через sudo)." >&2
  exit 1
fi

export DEBIAN_FRONTEND=noninteractive

echo "--- 1. Установка и настройка chrony (NTP) ---"
apt-get update -y
apt-get install -y chrony

CHRONY_CONF="/etc/chrony/chrony.conf"

# Комментируем pool и rtcsync (заменяем строку на закомментированную, не удаляя)
sed -i -E 's/^\s*pool\s+2\.debian\.pool\.ntp\.org\s+iburst/#pool 2.debian.pool.ntp.org iburst/' "$CHRONY_CONF" || true
sed -i -E 's/^\s*rtcsync/#rtcsync/' "$CHRONY_CONF" || true

# Добавляем настройки в конец файла, если их там еще нет
if ! grep -q "local stratum 5" "$CHRONY_CONF"; then
  cat <<'EOF' >> "$CHRONY_CONF"

local stratum 5
allow 172.16.1.0/28
allow 172.16.2.0/28
allow 192.168.1.0/27
allow 192.168.2.0/28
allow 192.168.3.0/28
EOF
fi

systemctl restart chronyd
systemctl enable chronyd
timedatectl set-ntp 0 || true
timedatectl

echo "--- 2. Установка и настройка Nginx (Reverse Proxy) ---"
apt-get install -y nginx

# В Astra Linux (Debian) гарантируем наличие нужных директорий
mkdir -p /etc/nginx/sites-available
mkdir -p /etc/nginx/sites-enabled

NGINX_CONF="/etc/nginx/sites-available/nginx-proxy"

# Создаем конфиг, если его нет
if [[ ! -f "$NGINX_CONF" ]]; then
  cat <<'EOF' > "$NGINX_CONF"
server {
    listen 80;
    server_name web.au-team.irpo;

    location / {
        proxy_pass http://172.16.1.2:8080;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarder-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarder-Proto $scheme;
    }
}

server {
    listen 80;
    server_name docker.au-team.irpo;

    location / {
        proxy_pass http://172.16.2.2:8080;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarder-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarder-Proto $scheme;
    }
}
EOF
fi

# Проверяем, что главный конфиг nginx подхватывает папку sites-enabled
if ! grep -q "include /etc/nginx/sites-enabled/\*;" /etc/nginx/nginx.conf; then
  sed -i '/http {/a \        include /etc/nginx/sites-enabled/*;' /etc/nginx/nginx.conf
fi

# Создаем симлинк (ln -s)
if [[ ! -L /etc/nginx/sites-enabled/nginx-proxy ]]; then
  ln -s "$NGINX_CONF" /etc/nginx/sites-enabled/nginx-proxy
fi

systemctl restart nginx
systemctl enable nginx

echo "--- 3. Установка Basic Authentication ---"
# В Astra Linux пакет называется так же
apt-get install -y apache2-utils

# Создаем файл паролей с пользователем WEB и паролем P@ssw0rd (-b для неинтерактивного режима)
htpasswd -bc /etc/nginx/.htpasswd WEB 'P@ssw0rd'

# Внедряем директивы auth_basic в блок web.au-team.irpo
if ! grep -q "auth_basic \"Web-authentication\";" "$NGINX_CONF"; then
  awk '
    /server_name web.au-team.irpo;/ { in_web=1 }
    in_web && /location \/ \{/ {
      print $0
      print "        auth_basic \"Web-authentication\";"
      print "        auth_basic_user_file /etc/nginx/.htpasswd;"
      in_web=0
      next
    }
    { print $0 }
  ' "$NGINX_CONF" > "${NGINX_CONF}.tmp" && mv "${NGINX_CONF}.tmp" "$NGINX_CONF"
fi

nginx -t
systemctl restart nginx

echo "Готово! Настройка ISP (M2) завершена."
echo "Для проверки с HQ-CLI можно использовать браузер или команду:"
echo "curl -u WEB:P@ssw0rd http://web.au-team.irpo"

# Очистка истории команд
history -c || true
history -w || true
rm -f /root/.bash_history
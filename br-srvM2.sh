#!/usr/bin/env bash
set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
  echo "Ошибка: запустите скрипт от имени root (например, через sudo)." >&2
  exit 1
fi

export DEBIAN_FRONTEND=noninteractive

echo "--- 1. Установка и настройка Samba DC ---"
apt-get update -y
apt-get install -y task-samba-dc chrony ansible docker-engine docker-compose sshpass expect

# Бэкап старого конфига
if [[ -f /etc/samba/smb.conf ]]; then
  cp /etc/samba/smb.conf /etc/samba/smb.conf.bak
  rm -rf /etc/samba/smb.conf
fi

# Автоматический провижининг домена
samba-tool domain provision \
  --realm=AU-TEAM.IRPO \
  --domain=AU-TEAM \
  --adminpass='P@ssw0rd' \
  --dns-backend=SAMBA_INTERNAL \
  --option="dns forwarder=192.168.1.2" \
  --use-rfc2307

# Создание правильного krb5.conf
cat <<'EOF' > /etc/krb5.conf
[libdefaults]
    default_realm = AU-TEAM.IRPO
    dns_lookup_realm = false
    dns_lookup_kdc = false
    ticket_lifetime = 24h
    renew_lifetime = 7d
    forwardable = true

[realms]
    AU-TEAM.IRPO = {
        kdc = 192.168.3.2
        admin_server = 192.168.3.2
    }

[domain_realm]
    .au-team.irpo = AU-TEAM.IRPO
    au-team.irpo = AU-TEAM.IRPO
EOF

systemctl enable --now samba

# Добавляем интерфейсы в [global] с ДВУМЯ ТАБАМИ
if ! grep -q "interfaces = lo enp0s3" /etc/samba/smb.conf; then
  sed -i "/^\[global\]/a \\\tinterfaces = lo enp0s3\n\tbind interfaces only = yes" /etc/samba/smb.conf
fi
systemctl restart samba
samba-tool domain info 127.0.0.1 || true

# Безопасное добавление в /etc/hosts (используем printf для табуляции)
if ! grep -q "br-srv.au-team.irpo" /etc/hosts; then
  printf "127.0.0.1\tbr-srv.au-team.irpo\n" >> /etc/hosts
fi

echo "--- 1.1 Настройка политики блокировки учётных записей ---"
# Блокировка учётной записи после 5 неудачных попыток входа
samba-tool domain passwordsettings set --account-lockout-threshold=5
# Сброс счётчика неудачных попыток через 1 минуты
samba-tool domain passwordsettings set --reset-account-lockout-after=1
# Показать текущие настройки для проверки
samba-tool domain passwordsettings show

echo "--- 2. Создание пользователей и групп Samba ---"
for i in {1..5}; do
  samba-tool user create hquser$i 'P@ssw0rd' || true
done
samba-tool group add hq || true
samba-tool group addmembers hq hquser1,hquser2,hquser3,hquser4,hquser5 || true

echo "--- 3. Установка Sudo Schema ---"
apt-repo add rpm http://altrepo.ru/local-p10 noarch local-p10 || true
apt-get update -y
apt-get install -y sudo-samba-schema

# ВАЖНО: Эти команды требуют интерактивного ввода, поэтому || true
sudo-schema-apply || true
create-sudo-rule || true

echo "--- 4. Настройка Chrony (NTP) ---"
CHRONY_CONF="/etc/chrony.conf"
if [[ -f "$CHRONY_CONF" ]]; then
  sed -i -E 's/^\s*pool\s+pool\.ntp\.org\s+iburst/#pool pool.ntp.org iburst/' "$CHRONY_CONF" || true
  sed -i -E 's/^\s*rtcsync/#rtcsync/' "$CHRONY_CONF" || true
  
  # Добавляем server в самое начало, если его нет
  if ! grep -q "server 172.16.2.1 iburst" "$CHRONY_CONF"; then
    sed -i "1i server 172.16.2.1 iburst" "$CHRONY_CONF"
  fi
fi
systemctl restart chronyd
chronyc sources || true

echo "--- 5. Настройка Ansible ---"
ANSIBLE_HOSTS="/etc/ansible/hosts"
mkdir -p /etc/ansible

if ! grep -q "^\[clients\]" "$ANSIBLE_HOSTS" 2>/dev/null; then
  if [[ -s "$ANSIBLE_HOSTS" ]] && [[ $(tail -c 1 "$ANSIBLE_HOSTS" | wc -l) -eq 0 ]]; then
    echo "" >> "$ANSIBLE_HOSTS"
  fi

  cat <<'EOF' >> "$ANSIBLE_HOSTS"
[clients]
hq-rtr ansible_host=192.168.1.1 ansible_user=net_admin ansible_port=2027
br-rtr ansible_host=192.168.10.1 ansible_user=net_admin ansible_port=2027
hq-srv ansible_host=192.168.1.2 ansible_user=sshuser ansible_port=2027
hq-cli ansible_host=192.168.2.2 ansible_user=sshuser ansible_port=2027
EOF
fi

ssh-keygen -t rsa -N "" -f /root/.ssh/id_rsa || true
sshpass -p 'P@ssw0rd' ssh-copy-id -o StrictHostKeyChecking=no -p 2027 net_admin@192.168.1.1 || true
sshpass -p 'P@ssw0rd' ssh-copy-id -o StrictHostKeyChecking=no -p 2027 net_admin@192.168.10.1 || true
sshpass -p 'P@ssw0rd' ssh-copy-id -o StrictHostKeyChecking=no -p 2027 sshuser@192.168.1.2 || true
sshpass -p 'P@ssw0rd' ssh-copy-id -o StrictHostKeyChecking=no -p 2027 sshuser@192.168.2.2 || true

read -r

ANSIBLE_CFG="/etc/ansible/ansible.cfg"
mkdir -p /etc/ansible

if ! grep -qE '^\s*interpreter_python\s*=' "$ANSIBLE_CFG" 2>/dev/null; then
  if grep -qE '^\s*\[defaults\]' "$ANSIBLE_CFG" 2>/dev/null; then
    sed -i '/^\s*\[defaults\]/a interpreter_python = python3' "$ANSIBLE_CFG"
  else
    TMP_CFG="$(mktemp)"
    cat <<'EOF' > "$TMP_CFG"
[defaults]
interpreter_python = python3

EOF
    if [[ -f "$ANSIBLE_CFG" ]]; then
      cat "$ANSIBLE_CFG" >> "$TMP_CFG"
    fi
    cat "$TMP_CFG" > "$ANSIBLE_CFG"
    rm -f "$TMP_CFG"
  fi
fi

ansible all -m ping || true

echo "--- 6. Настройка Docker и развертывание приложения ---"
systemctl enable --now docker
systemctl status docker --no-pager || true

# Ищем диск объемом ~930 МБ (Additional.iso)
ADD_CD_DEV=$(lsblk -dpno NAME,SIZE | awk '$2 ~ /^9[0-9][0-9](\.[0-9])?M$/ {print $1; exit}')

if [[ -n "$ADD_CD_DEV" ]]; then
  echo "Найден диск с Additional.iso: $ADD_CD_DEV"
  mkdir -p /mnt/add_cd
  mount "$ADD_CD_DEV" /mnt/add_cd || true
else
  echo "ВНИМАНИЕ: Диск объемом ~930 МБ не найден. Образы Docker не будут скопированы."
fi

mkdir -p /root/docker
if [[ -d /mnt/add_cd/docker ]]; then
  cp -r /mnt/add_cd/docker/* /root/docker/ || true
fi

# Загрузка образов
if [[ -f /root/docker/site_latest.tar ]]; then
  docker image load -i /root/docker/site_latest.tar || true
fi

if [[ -f /root/docker/mariadb_latest.tar ]]; then
  docker image load -i /root/docker/mariadb_latest.tar || true
fi

docker images

mkdir -p /root/testapp
cat <<'EOF' > /root/testapp/docker-compose.yaml
services:
  testapp:
    image: site:latest
    container_name: testapp
    restart: always
    depends_on:
      - db
    ports:
      - 8080:8000
    environment:
      DB_TYPE: maria
      DB_HOST: db
      DB_NAME: testdb
      DB_PORT: 3306
      DB_USER: test
      DB_PASS: P@ssw0rd

  db:
    image: mariadb:10.11
    container_name: db
    restart: always
    environment:
      MARIADB_DATABASE: testdb
      MARIADB_USER: test
      MARIADB_PASSWORD: P@ssw0rd
      MARIADB_ROOT_PASSWORD: P@ssw0rd
    volumes:
      - /root/testapp/db_data:/var/lib/mysql

volumes:
  db_data:
EOF

cd /root/testapp
docker compose up -d || true
docker ps

echo "Готово! Настройка BR-SRV (M2) завершена."

# Очистка истории команд
history -c || true
history -w || true
rm -f /root/.bash_history
#!/usr/bin/env bash
# AtherNodes Installer — Pterodactyl Panel 2.0 + Wings for Ubuntu 24.04
# Review this script before running it. Use on a fresh VPS only.

set -Eeuo pipefail
trap 'echo; echo "[ERROR] Installer stopped at line $LINENO. Check the message above."; exit 1' ERR

PANEL_DOMAIN="panel.athernodes.bond"
PANEL_DIR="/var/www/pterodactyl"
PANEL_VERSION="2.0.0"
DB_NAME="panel"
DB_USER="pterodactyl"
LOG_FILE="/var/log/athernodes-installer.log"

exec > >(tee -a "$LOG_FILE") 2>&1

green() { echo -e "\033[1;32m$*\033[0m"; }
yellow() { echo -e "\033[1;33m$*\033[0m"; }
red() { echo -e "\033[1;31m$*\033[0m"; }
die() { red "[ERROR] $*"; exit 1; }

clear || true
echo "=================================================="
echo "             ATHERNODES INSTALLER"
echo "       Pterodactyl Panel 2.0 + Wings"
echo "=================================================="
echo

[[ $EUID -eq 0 ]] || die "Run as root: sudo -i"
. /etc/os-release
[[ "${ID:-}" == "ubuntu" && "${VERSION_ID:-}" == "24.04" ]] || die "This installer supports Ubuntu 24.04 only."

if [[ -e "$PANEL_DIR/.env" ]]; then
  die "An existing Panel was detected at $PANEL_DIR. Use a fresh VPS; this script will not overwrite it."
fi

VIRT="$(systemd-detect-virt 2>/dev/null || true)"
if [[ "$VIRT" == "lxc" || "$VIRT" == "openvz" ]]; then
  yellow "WARNING: Virtualization is $VIRT. Wings/Docker may not work unless nesting is enabled by your VPS provider."
fi

echo "Panel domain: $PANEL_DOMAIN"
read -rp "Enter the Wings/node domain (example: node1.athernodes.bond): " WINGS_DOMAIN
[[ "$WINGS_DOMAIN" =~ ^[A-Za-z0-9.-]+\.[A-Za-z]{2,}$ ]] || die "That does not look like a valid domain."
[[ "$WINGS_DOMAIN" != "$PANEL_DOMAIN" ]] || die "Use a separate domain for Wings, such as node1.athernodes.bond."

read -rp "Admin email address: " ADMIN_EMAIL
[[ "$ADMIN_EMAIL" =~ ^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$ ]] || die "Invalid email address."

echo
yellow "IMPORTANT: Both DNS A records must point to this VPS public IPv4:"
echo "  $PANEL_DOMAIN"
echo "  $WINGS_DOMAIN"
read -rp "Have you pointed both DNS records to this VPS and opened ports 80, 443, 8080, 2022 plus your game ports? (yes/no): " DNS_OK
[[ "$DNS_OK" == "yes" ]] || die "Create the DNS records and open the required ports, then run this installer again."

PUBLIC_IP="$(curl -4fsS --max-time 10 https://api.ipify.org || true)"
[[ -n "$PUBLIC_IP" ]] || die "Could not determine this VPS public IPv4."
for host in "$PANEL_DOMAIN" "$WINGS_DOMAIN"; do
  RESOLVED="$(getent ahostsv4 "$host" | awk 'NR==1 {print $1}')"
  [[ "$RESOLVED" == "$PUBLIC_IP" ]] || die "$host currently resolves to '$RESOLVED', expected '$PUBLIC_IP'. Wait for DNS propagation and retry."
done

echo
yellow "This will install software and change Nginx, PHP, MariaDB, Redis, Docker and firewall settings."
read -rp "Continue on this fresh VPS? Type INSTALL to proceed: " CONFIRM
[[ "$CONFIRM" == "INSTALL" ]] || exit 0

export DEBIAN_FRONTEND=noninteractive
green "[1/9] Updating Ubuntu and installing dependencies..."
apt-get update
apt-get upgrade -y
apt-get install -y \
  ca-certificates curl gnupg unzip tar xz-utils git cron \
  nginx mariadb-server redis-server \
  php8.3 php8.3-cli php8.3-common php8.3-gd php8.3-mysql \
  php8.3-mbstring php8.3-bcmath php8.3-xml php8.3-fpm \
  php8.3-curl php8.3-zip php8.3-intl php8.3-sqlite3 \
  certbot python3-certbot-nginx

green "[2/9] Installing Composer..."
if ! command -v composer >/dev/null 2>&1; then
  EXPECTED_CHECKSUM="$(php -r 'copy("https://composer.github.io/installer.sig", "php://stdout");')"
  php -r "copy('https://getcomposer.org/installer', 'composer-setup.php');"
  ACTUAL_CHECKSUM="$(php -r "echo hash_file('sha384', 'composer-setup.php');")"
  [[ "$EXPECTED_CHECKSUM" == "$ACTUAL_CHECKSUM" ]] || die "Composer installer checksum mismatch."
  php composer-setup.php --install-dir=/usr/local/bin --filename=composer
  rm -f composer-setup.php
fi

green "[3/9] Installing MariaDB and Redis..."
systemctl enable --now mariadb redis-server
DB_PASS="$(openssl rand -hex 24)"
mariadb <<SQL
CREATE DATABASE IF NOT EXISTS \`${DB_NAME}\`;
CREATE USER IF NOT EXISTS '${DB_USER}'@'127.0.0.1' IDENTIFIED BY '${DB_PASS}';
ALTER USER '${DB_USER}'@'127.0.0.1' IDENTIFIED BY '${DB_PASS}';
GRANT ALL PRIVILEGES ON \`${DB_NAME}\`.* TO '${DB_USER}'@'127.0.0.1';
FLUSH PRIVILEGES;
SQL

green "[4/9] Downloading Pterodactyl Panel ${PANEL_VERSION}..."
mkdir -p "$PANEL_DIR"
cd "$PANEL_DIR"
curl -fL --retry 3 -o panel.tar.gz "https://github.com/pterodactyl/panel/releases/download/v${PANEL_VERSION}/panel.tar.gz"
tar -xzf panel.tar.gz
rm -f panel.tar.gz
cp .env.example .env
COMPOSER_ALLOW_SUPERUSER=1 composer install --no-dev --optimize-autoloader --no-interaction
php artisan key:generate --force

green "[5/9] Configuring Panel environment..."
# The official artisan setup commands are interactive by design.
php artisan p:environment:setup
# Set database values automatically; the generated password is never printed.
set_env() {
  local key="$1" value="$2"
  if grep -q "^${key}=" .env; then
    sed -i "s|^${key}=.*|${key}=${value}|" .env
  else
    printf '%s=%s\\n' "$key" "$value" >> .env
  fi
}
set_env DB_CONNECTION mysql
set_env DB_HOST 127.0.0.1
set_env DB_PORT 3306
set_env DB_DATABASE "$DB_NAME"
set_env DB_USERNAME "$DB_USER"
set_env DB_PASSWORD "$DB_PASS"
php artisan p:environment:mail
php artisan migrate --seed --force
php artisan p:user:make

green "[6/9] Setting permissions, scheduler and queue worker..."
chown -R www-data:www-data "$PANEL_DIR"
chmod -R 755 "$PANEL_DIR/storage" "$PANEL_DIR/bootstrap/cache"

cat > /etc/systemd/system/pteroq.service <<'SERVICE'
[Unit]
Description=Pterodactyl Queue Worker
After=redis-server.service

[Service]
User=www-data
Group=www-data
Restart=always
ExecStart=/usr/bin/php /var/www/pterodactyl/artisan queue:work --queue=high,standard,low --sleep=3 --tries=3
StartLimitInterval=180
StartLimitBurst=30
RestartSec=5s

[Install]
WantedBy=multi-user.target
SERVICE

systemctl daemon-reload
systemctl enable --now pteroq.service
( crontab -l 2>/dev/null | grep -vF "$PANEL_DIR/artisan schedule:run" || true
  echo "* * * * * php $PANEL_DIR/artisan schedule:run >> /dev/null 2>&1" ) | crontab -

green "[7/9] Configuring Nginx..."
cat > /etc/nginx/sites-available/pterodactyl.conf <<NGINX
server {
    listen 80;
    listen [::]:80;
    server_name ${PANEL_DOMAIN};
    root ${PANEL_DIR}/public;
    index index.php;
    client_max_body_size 100m;

    location / {
        try_files \$uri \$uri/ /index.php?\$query_string;
    }

    location ~ \\.php\$ {
        fastcgi_split_path_info ^(.+\\.php)(/.+)\$;
        fastcgi_pass unix:/run/php/php8.3-fpm.sock;
        fastcgi_index index.php;
        include fastcgi_params;
        fastcgi_param PHP_VALUE "upload_max_filesize=100M \n post_max_size=100M";
        fastcgi_param SCRIPT_FILENAME \$document_root\$fastcgi_script_name;
        fastcgi_param HTTP_PROXY "";
    }

    location ~ /\\. {
        deny all;
    }
}
NGINX
ln -sfn /etc/nginx/sites-available/pterodactyl.conf /etc/nginx/sites-enabled/pterodactyl.conf
rm -f /etc/nginx/sites-enabled/default
nginx -t
systemctl enable --now nginx php8.3-fpm
systemctl reload nginx

green "[8/9] Requesting HTTPS certificate for Panel..."
certbot --nginx --non-interactive --agree-tos --redirect -m "$ADMIN_EMAIL" -d "$PANEL_DOMAIN"

green "[9/9] Installing Docker and Wings..."
if ! command -v docker >/dev/null 2>&1; then
  curl -fsSL https://get.docker.com | sh
fi
systemctl enable --now docker
mkdir -p /etc/pterodactyl
ARCH="$(uname -m)"
case "$ARCH" in
  x86_64) WINGS_ARCH="amd64" ;;
  aarch64|arm64) WINGS_ARCH="arm64" ;;
  *) die "Unsupported CPU architecture: $ARCH" ;;
esac
curl -fL --retry 3 -o /usr/local/bin/wings "https://github.com/pterodactyl/wings/releases/latest/download/wings_linux_${WINGS_ARCH}"
chmod 755 /usr/local/bin/wings

# Obtain the node hostname certificate; Wings will use it after its config is generated.
systemctl stop nginx
certbot certonly --standalone --non-interactive --agree-tos -m "$ADMIN_EMAIL" -d "$WINGS_DOMAIN"
systemctl start nginx

cat > /etc/systemd/system/wings.service <<'SERVICE'
[Unit]
Description=Pterodactyl Wings Daemon
After=docker.service
Requires=docker.service

[Service]
User=root
WorkingDirectory=/etc/pterodactyl
LimitNOFILE=4096
ExecStart=/usr/local/bin/wings
Restart=on-failure
RestartSec=5s

[Install]
WantedBy=multi-user.target
SERVICE
systemctl daemon-reload
systemctl enable wings

# Save database details with restrictive permissions.
install -m 600 /dev/null /root/athernodes-installer-credentials.txt
cat > /root/athernodes-installer-credentials.txt <<CREDS
AtherNodes Installer database credentials
Database: ${DB_NAME}
Database user: ${DB_USER}
Database password: ${DB_PASS}
Panel URL: https://${PANEL_DOMAIN}
Wings domain: ${WINGS_DOMAIN}
Keep this file private and store a secure backup.
CREDS

echo
green "=================================================="
green " ATHERNODES PANEL INSTALLATION FINISHED"
green "=================================================="
echo "Panel URL: https://${PANEL_DOMAIN}"
echo "Wings domain: ${WINGS_DOMAIN}"
echo
yellow "FINAL WINGS CONFIGURATION IS REQUIRED:"
echo "1. Sign in to the Panel and open Admin → Nodes → Create New."
echo "2. Set the node FQDN to: ${WINGS_DOMAIN}"
echo "3. Enable SSL for the node and use port 8080."
echo "4. Open the node's Configuration tab and copy its generated Auto-Deploy command."
echo "5. Run that command on this VPS as root. It creates /etc/pterodactyl/config.yml."
echo "6. Then run: systemctl start wings && systemctl status wings"
echo
yellow "Database credentials saved privately in /root/athernodes-installer-credentials.txt"
yellow "Back up the Panel APP_KEY from ${PANEL_DIR}/.env and keep it private."
echo "Installer log: ${LOG_FILE}"
echo
echo "Firewall: allow TCP 80, 443, 8080, 2022 and the game allocation ports you plan to use."
echo "Do not expose MariaDB or Redis publicly."
echo "Official docs: https://docs.pterodactyl.io/"

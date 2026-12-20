#!/bin/bash
# Pterodactyl Panel + Wings installer (Ubuntu 22.04, Arm/x86). Idempotent: har step ek baar. Log: /var/log/ptero-install.log
export DEBIAN_FRONTEND=noninteractive
export COMPOSER_ALLOW_SUPERUSER=1
. /etc/ptero-install.env
LOG=/var/log/ptero-install.log
STATE=/var/lib/ptero-install
mkdir -p "$STATE"
exec >>"$LOG" 2>&1
DOMAIN="${DUCK_NAME}.duckdns.org"
PFQDN="panel.${DOMAIN}"
NFQDN="node.${DOMAIN}"
PANEL=/var/www/pterodactyl
SEC=/root/ptero-secrets.env
CRED=/root/ptero-creds.env
touch "$SEC" "$CRED"; chmod 600 "$SEC" "$CRED"

step() { local n="$1"; shift
  if [ -f "$STATE/$n.done" ]; then echo "[skip] $n"; return 0; fi
  echo "[run] $n $(date +%T)"
  if "$@"; then touch "$STATE/$n.done"; echo "[ok] $n"; return 0; fi
  echo "[FAIL] $n"; return 1; }

s_dns() {
  for i in $(seq 1 60); do
    curl -s "https://www.duckdns.org/update?domains=${DUCK_NAME}&token=${DUCKDNS_TOKEN}&ip=" | grep -q OK
    MYIP=$(curl -s https://api.ipify.org)
    A=$(getent hosts "$PFQDN" | awk '{print $1}' | head -1)
    B=$(getent hosts "$NFQDN" | awk '{print $1}' | head -1)
    [ -n "$MYIP" ] && [ "$A" = "$MYIP" ] && [ "$B" = "$MYIP" ] && return 0
    sleep 10
  done
  return 1
}

s_pkgs() {
  apt-get update -y || return 1
  apt-get install -y nginx mariadb-server redis-server php8.1-cli php8.1-fpm php8.1-common php8.1-gd php8.1-mysql \
    php8.1-mbstring php8.1-bcmath php8.1-xml php8.1-curl php8.1-zip php8.1-intl php8.1-redis composer certbot \
    python3-certbot-nginx docker.io tar unzip git curl jq zip iptables-persistent openssl || return 1
  systemctl enable --now mariadb redis-server php8.1-fpm nginx
}

s_fw() {
  for p in 80 443 8080 2022; do iptables -C INPUT -p tcp --dport $p -j ACCEPT 2>/dev/null || iptables -I INPUT -p tcp --dport $p -j ACCEPT; done
  iptables -C INPUT -p tcp --dport 25565:25600 -j ACCEPT 2>/dev/null || iptables -I INPUT -p tcp --dport 25565:25600 -j ACCEPT
  iptables -C INPUT -p udp --dport 25565:25600 -j ACCEPT 2>/dev/null || iptables -I INPUT -p udp --dport 25565:25600 -j ACCEPT
  iptables -C INPUT -p udp --dport 19132 -j ACCEPT 2>/dev/null || iptables -I INPUT -p udp --dport 19132 -j ACCEPT
  netfilter-persistent save
}

s_db() {
  DBPASS=$(openssl rand -hex 16)
  mysql -u root <<SQL || return 1
CREATE DATABASE IF NOT EXISTS panel;
CREATE USER IF NOT EXISTS 'pterodactyl'@'127.0.0.1' IDENTIFIED BY '${DBPASS}';
ALTER USER 'pterodactyl'@'127.0.0.1' IDENTIFIED BY '${DBPASS}';
GRANT ALL PRIVILEGES ON panel.* TO 'pterodactyl'@'127.0.0.1' WITH GRANT OPTION;
FLUSH PRIVILEGES;
SQL
  echo "DBPASS=${DBPASS}" >> "$SEC"
}

setenv() { local f="$PANEL/.env"; if grep -q "^$1=" "$f"; then sed -i "s|^$1=.*|$1=$2|" "$f"; else echo "$1=$2" >> "$f"; fi; }

s_panel() {
  . "$SEC"
  mkdir -p "$PANEL" && cd "$PANEL" || return 1
  curl -fsSL --retry 5 -o panel.tar.gz https://github.com/pterodactyl/panel/releases/latest/download/panel.tar.gz || return 1
  tar -xzf panel.tar.gz && chmod -R 755 storage/* bootstrap/cache/
  cp -n .env.example .env
  composer install --no-dev --optimize-autoloader --no-interaction || return 1
  php artisan key:generate --force
  setenv APP_URL "https://${PFQDN}"; setenv APP_TIMEZONE "Asia/Kolkata"; setenv APP_ENVIRONMENT_ONLY false
  setenv DB_HOST 127.0.0.1; setenv DB_PORT 3306; setenv DB_DATABASE panel; setenv DB_USERNAME pterodactyl; setenv DB_PASSWORD "$DBPASS"
  setenv CACHE_DRIVER redis; setenv SESSION_DRIVER redis; setenv QUEUE_CONNECTION redis
  setenv REDIS_HOST 127.0.0.1; setenv REDIS_PASSWORD null; setenv REDIS_PORT 6379
  setenv APP_SERVICE_AUTHOR "$ADMIN_EMAIL"; setenv PTERODACTYL_TELEMETRY_ENABLED false
  php artisan migrate --seed --force || return 1
  php artisan p:user:make --email="$ADMIN_EMAIL" --username=admin --name-first=Lendi --name-last=Admin --password="$ADMIN_PASS" --admin=1 --no-interaction || return 1
  chown -R www-data:www-data "$PANEL"
}

s_nginx() {
  rm -f /etc/nginx/sites-enabled/default
  cat > /etc/nginx/sites-available/pterodactyl.conf <<'NGX'
server {
    listen 80;
    server_name PFQDN_X;
    root /var/www/pterodactyl/public;
    index index.html index.htm index.php;
    charset utf-8;
    location / { try_files $uri $uri/ /index.php?$query_string; }
    location = /favicon.ico { access_log off; log_not_found off; }
    location = /robots.txt  { access_log off; log_not_found off; }
    access_log off;
    error_log  /var/log/nginx/pterodactyl.app-error.log error;
    client_max_body_size 100m;
    client_body_timeout 120s;
    sendfile off;
    location ~ \.php$ {
        fastcgi_split_path_info ^(.+\.php)(/.+)$;
        fastcgi_pass unix:/run/php/php8.1-fpm.sock;
        fastcgi_index index.php;
        include fastcgi_params;
        fastcgi_param PHP_VALUE "upload_max_filesize = 100M \n post_max_size=100M";
        fastcgi_param SCRIPT_FILENAME $document_root$fastcgi_script_name;
        fastcgi_param HTTP_PROXY "";
        fastcgi_intercept_errors off;
        fastcgi_buffer_size 16k;
        fastcgi_buffers 4 16k;
        fastcgi_connect_timeout 300;
        fastcgi_send_timeout 300;
        fastcgi_read_timeout 300;
    }
    location ~ /\.ht { deny all; }
}
server { listen 80; server_name NFQDN_X; root /var/www/html; }
NGX
  sed -i "s|PFQDN_X|$PFQDN|; s|NFQDN_X|$NFQDN|" /etc/nginx/sites-available/pterodactyl.conf
  ln -sf /etc/nginx/sites-available/pterodactyl.conf /etc/nginx/sites-enabled/pterodactyl.conf
  nginx -t && systemctl reload nginx || return 1
  certbot --nginx -d "$PFQDN" -m "$ADMIN_EMAIL" --agree-tos --no-eff-email --redirect --non-interactive || return 1
  certbot certonly --nginx -d "$NFQDN" -m "$ADMIN_EMAIL" --agree-tos --no-eff-email --non-interactive || return 1
  mkdir -p /etc/letsencrypt/renewal-hooks/deploy
  printf '#!/bin/bash\nsystemctl restart wings 2>/dev/null || true\n' > /etc/letsencrypt/renewal-hooks/deploy/wings.sh
  chmod +x /etc/letsencrypt/renewal-hooks/deploy/wings.sh
}

s_queue() {
  (crontab -l 2>/dev/null | grep -v 'artisan schedule:run'; echo "* * * * * php $PANEL/artisan schedule:run >> /dev/null 2>&1") | crontab -
  cat > /etc/systemd/system/pteroq.service <<UNIT
[Unit]
Description=Pterodactyl Queue Worker
After=redis-server.service
[Service]
User=www-data
Group=www-data
Restart=always
ExecStart=/usr/bin/php $PANEL/artisan queue:work --queue=high,standard,low --sleep=3 --tries=3
StartLimitInterval=180
StartLimitBurst=30
RestartSec=5s
[Install]
WantedBy=multi-user.target
UNIT
  systemctl daemon-reload; systemctl enable --now pteroq
}

s_wings() {
  systemctl enable --now docker || return 1
  mkdir -p /etc/pterodactyl /var/lib/pterodactyl/volumes
  ARCH=amd64; [ "$(uname -m)" = "aarch64" ] && ARCH=arm64
  curl -fsSL --retry 5 -o /usr/local/bin/wings "https://github.com/pterodactyl/wings/releases/latest/download/wings_linux_${ARCH}" || return 1
  chmod +x /usr/local/bin/wings
  cat > /etc/systemd/system/wings.service <<UNIT
[Unit]
Description=Pterodactyl Wings Daemon
After=docker.service
Requires=docker.service
PartOf=docker.service
[Service]
User=root
WorkingDirectory=/etc/pterodactyl
LimitNOFILE=4096
PIDFile=/var/run/wings/daemon.pid
ExecStart=/usr/local/bin/wings
Restart=on-failure
StartLimitInterval=180
StartLimitBurst=30
RestartSec=5s
[Install]
WantedBy=multi-user.target
UNIT
  systemctl daemon-reload
}

s_hosts() { grep -q "$PFQDN" /etc/hosts || echo "127.0.0.1 $PFQDN $NFQDN" >> /etc/hosts; }

s_node() {
  cd "$PANEL" || return 1
  MEM=$(free -m | awk '/Mem:/{print $2}'); DISK=$(df -m --output=size / | tail -1 | tr -d ' ')
  MAXMEM=$((MEM-2500)); [ "$MAXMEM" -lt 2000 ] && MAXMEM=2000
  MAXDISK=$((DISK-12000)); [ "$MAXDISK" -lt 10000 ] && MAXDISK=10000
  echo "MAXMEM=$MAXMEM" >> "$SEC"
  php artisan p:location:make --short=in --long="Oracle Mumbai" --no-interaction || return 1
  php artisan p:node:make --name="Oracle" --description="Always Free Arm" --locationId=1 --fqdn="$NFQDN" --public=1 --scheme=https --proxy=0 --maintenance=0 \
    --maxMemory=$MAXMEM --overallocateMemory=0 --maxDisk=$MAXDISK --overallocateDisk=0 --uploadSize=1000 \
    --daemonListeningPort=8080 --daemonSFTPPort=2022 --daemonBase=/var/lib/pterodactyl/volumes --no-interaction || return 1
  php artisan p:node:configuration 1 > /etc/pterodactyl/config.yml || return 1
  chown -R www-data:www-data "$PANEL"
  systemctl enable --now wings
}

s_allocs() {
  cd "$PANEL" || return 1
  php artisan tinker --execute='foreach (range(25565,25600) as $p) { \Pterodactyl\Models\Allocation::firstOrCreate(["node_id"=>1,"ip"=>"0.0.0.0","port"=>$p],["ip_alias"=>"'"$DOMAIN"'"]); } echo "ALLOCS_OK\n";' | grep -q ALLOCS_OK
  local rc=$?; chown -R www-data:www-data "$PANEL"; return $rc
}

s_keys() {
  cd "$PANEL" || return 1
  OUT=$(php artisan tinker --execute='$u=\Pterodactyl\Models\User::first(); $s=app(\Pterodactyl\Services\Api\KeyCreationService::class); $perm=["r_allocations"=>3,"r_database_hosts"=>3,"r_eggs"=>3,"r_locations"=>3,"r_nests"=>3,"r_nodes"=>3,"r_server_databases"=>3,"r_servers"=>3,"r_users"=>3]; $a=$s->setKeyType(\Pterodactyl\Models\ApiKey::TYPE_APPLICATION)->handle(["user_id"=>$u->id,"memo"=>"lendi-app"],$perm); $c=$s->setKeyType(\Pterodactyl\Models\ApiKey::TYPE_ACCOUNT)->handle(["user_id"=>$u->id,"memo"=>"lendi-panel"]); echo "APPKEY=".$a->identifier.decrypt($a->token)."\n"; echo "CLIENTKEY=".$c->identifier.decrypt($c->token)."\n";')
  APPK=$(echo "$OUT" | grep -oE 'APPKEY=[A-Za-z0-9_]+' | head -1)
  CLK=$(echo "$OUT" | grep -oE 'CLIENTKEY=[A-Za-z0-9_]+' | head -1)
  chown -R www-data:www-data "$PANEL"
  [ -n "$APPK" ] && [ -n "$CLK" ] || return 1
  { echo "PANEL_URL=https://$PFQDN"; echo "ADMIN_EMAIL=$ADMIN_EMAIL"; echo "$APPK"; echo "$CLK"; } >> "$CRED"
}

s_server() {
  . "$CRED"; . "$SEC"
  for i in $(seq 1 36); do (echo > /dev/tcp/127.0.0.1/8080) 2>/dev/null && break; sleep 5; done
  API="https://$PFQDN/api/application"
  HD=(-H "Authorization: Bearer $APPKEY" -H "Accept: application/json" -H "Content-Type: application/json")
  NEST=$(curl -s "${HD[@]}" "$API/nests" | jq -r '.data[] | select(.attributes.name=="Minecraft") | .attributes.id')
  EGGID=$(curl -s "${HD[@]}" "$API/nests/$NEST/eggs" | jq -r '.data[] | select(.attributes.name=="Paper") | .attributes.id')
  EGG=$(curl -s "${HD[@]}" "$API/nests/$NEST/eggs/$EGGID?include=variables")
  STARTUP=$(echo "$EGG" | jq -r '.attributes.startup')
  IMG=$(echo "$EGG" | jq -r '[.attributes.docker_images | to_entries[] | .value] | map(select(test("java_21"))) | .[0] // .[0]')
  [ -z "$IMG" ] || [ "$IMG" = "null" ] && IMG=$(echo "$EGG" | jq -r '.attributes.docker_image')
  ENVJ=$(echo "$EGG" | jq -c '[.attributes.relationships.variables.data[].attributes | {(.env_variable): .default_value}] | add')
  ALLOC=$(curl -s "${HD[@]}" "$API/nodes/1/allocations" | jq -r '.data[0].attributes.id')
  SRVMEM=$((MAXMEM*70/100))
  BODY=$(jq -n --arg st "$STARTUP" --arg img "$IMG" --argjson env "$ENVJ" --argjson alloc "$ALLOC" --argjson mem "$SRVMEM" --argjson egg "$EGGID" \
    '{name:"Lendi SMP",user:1,egg:$egg,docker_image:$img,startup:$st,environment:$env,limits:{memory:$mem,swap:0,disk:0,io:500,cpu:0},feature_limits:{databases:2,allocations:5,backups:10},allocation:{default:$alloc},start_on_completion:true}')
  for i in $(seq 1 12); do
    RES=$(curl -s -X POST "${HD[@]}" -d "$BODY" "$API/servers")
    SID=$(echo "$RES" | jq -r '.attributes.identifier // empty')
    if [ -n "$SID" ]; then
      { echo "SERVER_ID=$SID"; echo "SERVER_UUID=$(echo "$RES" | jq -r '.attributes.uuid')"; } >> "$CRED"; return 0
    fi
    echo "server create retry $i: $(echo "$RES" | head -c 300)"; sleep 20
  done
  return 1
}

main() {
  step dns s_dns && step pkgs s_pkgs && step fw s_fw && step db s_db && step panel s_panel && step nginx s_nginx \
  && step queue s_queue && step wings s_wings && step hosts s_hosts && step node s_node && step allocs s_allocs \
  && step keys s_keys && step server s_server
}
for try in 1 2 3 4; do
  if main; then touch "$STATE/ALL_DONE"; echo "=== INSTALL COMPLETE ==="; exit 0; fi
  echo "=== retry in 5 min (attempt $try) ==="; sleep 300
done
echo "=== INSTALL INCOMPLETE ==="; exit 1

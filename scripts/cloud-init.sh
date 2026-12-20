#!/bin/bash
cat > /etc/ptero-install.env <<EOF
DUCKDNS_TOKEN=__DUCKDNS_TOKEN__
DUCK_NAME=redoxsmp
ADMIN_EMAIL=mk9939516314@gmail.com
ADMIN_PASS=__ADMIN_PASS__
EOF
chmod 600 /etc/ptero-install.env
curl -fsSL --retry 10 --retry-delay 10 -o /root/ptero-install.sh https://raw.githubusercontent.com/mk9939516314-art/mc-oracle/main/scripts/ptero-install.sh
nohup bash /root/ptero-install.sh >/var/log/ptero-boot.log 2>&1 &

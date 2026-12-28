#!/usr/bin/env bash
# =============================================================================
# ARTEX — root-only setup: docker group + TLS/nginx vhost for artex.zocial.live
#
# Run:  sudo bash /home/hermes/projects/artex/deploy/setup-root-artex.sh
#
# Does:
#   1. adds the deploy user (hermes) to the docker group
#   2. obtains a Let's Encrypt certificate for artex.zocial.live via webroot
#   3. installs an nginx vhost: :80 ACME + redirect, :443 and :8443 TLS proxying
#      to 127.0.0.1:8787 (where the ARTEX container publishes its console)
#
# With an existing certificate, pass --renew to force a reissue
# (Let's Encrypt duplicate-certificate rate limits apply).
#
# It does NOT build/start the stack. After it finishes, as hermes (no sudo):
#   cd /home/hermes/projects/artex
#   docker compose build artex artex-runner
#   docker compose --profile build-only build artex-worker artex-egress-proxy
#   docker compose up -d
# =============================================================================
set -euo pipefail

[ "$(id -u)" -eq 0 ] || { echo "run with sudo"; exit 1; }

RENEW=0
[ "${1:-}" = "--renew" ] && RENEW=1

APP=/home/hermes/projects/artex
DEPLOY_USER=${DEPLOY_USER:-hermes}
DOMAIN=artex.zocial.live
EMAIL=${ACME_EMAIL:-admin@zocial.live}
SITE=/etc/nginx/sites-available/artex
ENABLED=/etc/nginx/sites-enabled/artex
MAP=/etc/nginx/conf.d/artex-upgrade-map.conf
CERT=/etc/letsencrypt/live/$DOMAIN/fullchain.pem
KEY=/etc/letsencrypt/live/$DOMAIN/privkey.pem
WEBROOT=/var/www/certbot

echo "== [1/5] docker group for $DEPLOY_USER =="
if id -nG "$DEPLOY_USER" | grep -qw docker; then
    echo "already a member"
else
    usermod -aG docker "$DEPLOY_USER"
    echo "added $DEPLOY_USER to docker group"
fi

echo "== [2/5] certbot webroot =="
mkdir -p "$WEBROOT"

write_http_block() {
    cat > "$SITE" <<EOF
# ARTEX — managed by deploy/setup-root-artex.sh — $DOMAIN (HTTP/ACME)
server {
    listen 80;
    listen [::]:80;
    server_name $DOMAIN;

    location ^~ /.well-known/acme-challenge/ {
        root $WEBROOT;
        default_type "text/plain";
    }
    location / {
        return 301 https://\$host\$request_uri;
    }
}
EOF
    ln -sfn "$SITE" "$ENABLED"
}

write_full_vhost() {
    cat > "$SITE" <<EOF
# ARTEX — managed by deploy/setup-root-artex.sh — $DOMAIN
# HTTP/ACME
server {
    listen 80;
    listen [::]:80;
    server_name $DOMAIN;

    location ^~ /.well-known/acme-challenge/ {
        root $WEBROOT;
        default_type "text/plain";
    }
    location / {
        return 301 https://\$host\$request_uri;
    }
}

# HTTPS :443
server {
    listen 443 ssl;
    listen [::]:443 ssl;
    http2 on;
    server_name $DOMAIN;

    ssl_certificate     $CERT;
    ssl_certificate_key $KEY;
    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_prefer_server_ciphers on;
    ssl_session_cache shared:ARTEX:10m;
    ssl_session_timeout 10m;

    client_max_body_size 200M;

    add_header Strict-Transport-Security "max-age=31536000" always;
    add_header X-Content-Type-Options "nosniff" always;
    add_header Referrer-Policy "strict-origin-when-cross-origin" always;

    location / {
        proxy_pass http://127.0.0.1:8787;
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_set_header X-Forwarded-Host \$host;
        proxy_set_header X-Forwarded-Port \$server_port;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection \$artex_connection_upgrade;
        proxy_read_timeout 3600s;
        proxy_send_timeout 3600s;
        proxy_buffering off;
    }
}

# HTTPS :8443 (same app; keeps parity with the zocial vhost convention)
server {
    listen 8443 ssl;
    listen [::]:8443 ssl;
    http2 on;
    server_name $DOMAIN;

    ssl_certificate     $CERT;
    ssl_certificate_key $KEY;
    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_prefer_server_ciphers on;
    ssl_session_cache shared:ARTEX8443:10m;
    ssl_session_timeout 10m;

    client_max_body_size 200M;

    add_header Strict-Transport-Security "max-age=31536000" always;
    add_header X-Content-Type-Options "nosniff" always;
    add_header Referrer-Policy "strict-origin-when-cross-origin" always;

    location / {
        proxy_pass http://127.0.0.1:8787;
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_set_header X-Forwarded-Host \$host;
        proxy_set_header X-Forwarded-Port \$server_port;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection \$artex_connection_upgrade;
        proxy_read_timeout 3600s;
        proxy_send_timeout 3600s;
        proxy_buffering off;
    }
}
EOF
}

echo "== [3/5] HTTP vhost for ACME =="
write_http_block
nginx -t
systemctl reload nginx

echo "== [4/5] Let's Encrypt certificate for $DOMAIN =="
CERTBOT_ARGS=(--webroot -w "$WEBROOT" -d "$DOMAIN" --email "$EMAIL" --agree-tos -n --keep-until-expiring)
if [ "$RENEW" = 1 ]; then
    CERTBOT_ARGS+=(--force-renewal)
fi

if [ "$RENEW" != 1 ] && [ -f "$CERT" ] && [ -f "$KEY" ]; then
    echo "certificate exists (skip; use --renew to reissue)"
else
    command -v certbot >/dev/null || { apt-get update -qq && apt-get install -y -qq certbot; }
    certbot certonly "${CERTBOT_ARGS[@]}"
fi
[ -f "$CERT" ] && [ -f "$KEY" ] || { echo "!! certificate missing after issuance"; exit 1; }

# Reload nginx after certificate renewals
mkdir -p /etc/letsencrypt/renewal-hooks/deploy
cat > /etc/letsencrypt/renewal-hooks/deploy/artex-reload.sh <<'HOOK'
#!/usr/bin/env bash
nginx -t && systemctl reload nginx
HOOK
chmod +x /etc/letsencrypt/renewal-hooks/deploy/artex-reload.sh
systemctl is-enabled certbot.timer >/dev/null 2>&1 || systemctl enable --now certbot.timer

echo "== [5/5] HTTPS vhost (443 + 8443 -> 127.0.0.1:8787) =="
cat > "$MAP" <<'EOF'
# ARTEX — WebSocket upgrade handling (unique name; no clash with zocial vhosts)
map $http_upgrade $artex_connection_upgrade {
    default upgrade;
    ''      close;
}
EOF
write_full_vhost
nginx -t
systemctl reload nginx

echo
echo "== done =="
echo "nginx: https://$DOMAIN/  ->  127.0.0.1:8787  (also https://$DOMAIN:8443/)"
echo "Next, as $DEPLOY_USER (no sudo needed):"
echo "  cd $APP"
echo "  docker compose build artex artex-runner"
echo "  docker compose --profile build-only build artex-worker artex-egress-proxy"
echo "  docker compose up -d"
echo "If a shell predates the group change: sg docker -c 'docker info'"
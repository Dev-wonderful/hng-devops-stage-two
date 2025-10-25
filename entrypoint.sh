#!/bin/sh
set -eu

# This script generates /etc/nginx/nginx.conf from environment variables
# and starts nginx in the foreground. It also supports SIGHUP to regenerate
# the config and do `nginx -s reload`.

NGINX_CONF=/etc/nginx/nginx.conf

generate_conf() {
  echo "Generating nginx config at ${NGINX_CONF} (ACTIVE_POOL=${ACTIVE_POOL})" >&2

  # Choose primary and backup order based on ACTIVE_POOL
  if [ "${ACTIVE_POOL:-blue}" = "green" ]; then
    PRIMARY_HOST="${APP_GREEN_HOST:-app_green}"
    PRIMARY_PORT="${APP_GREEN_PORT:-3000}"
    BACKUP_HOST="${APP_BLUE_HOST:-app_blue}"
    BACKUP_PORT="${APP_BLUE_PORT:-3000}"
  else
    PRIMARY_HOST="${APP_BLUE_HOST:-app_blue}"
    PRIMARY_PORT="${APP_BLUE_PORT:-3000}"
    BACKUP_HOST="${APP_GREEN_HOST:-app_green}"
    BACKUP_PORT="${APP_GREEN_PORT:-3000}"
  fi

  cat > "${NGINX_CONF}" <<EOF
# Auto-generated nginx.conf
worker_processes  auto;
events { worker_connections 1024; }

http {
  # Increase proxy buffer/limits if necessary (defaults often OK)

  upstream backend {
    # Primary first with aggressive fail detection
    server ${PRIMARY_HOST}:${PRIMARY_PORT} max_fails=1 fail_timeout=5s;
    # Backup server — used when primary marked down
    server ${BACKUP_HOST}:${BACKUP_PORT} backup;
  }

  server {
    listen ${NGINX_LISTEN_PORT:-8080} ;

    # Forward upstream headers unchanged — do not hide headers
    # Add our own helpful headers (if you want), but do not drop app headers.
    # (By default nginx passes upstream response headers to clients.)

    # Global proxy settings tuned for rapid failover and retry:
    location / {
      proxy_set_header Host \$host;
      proxy_set_header X-Real-IP \$remote_addr;
      proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
      # Timeouts are intentionally tight to discover failures fast.
      proxy_connect_timeout 1s;
      proxy_send_timeout 2s;
      proxy_read_timeout 3s;

      # Retries within the same client request:
      # Retry on network error, timeout, and 5xx responses.
      proxy_next_upstream error timeout http_500 http_502 http_503 http_504;
      # Number of attempts (primary then backup)
      proxy_next_upstream_tries 2;
      # Maximum time for upstream retries
      proxy_next_upstream_timeout 6s;

      # Proxy pass to the upstream group
      proxy_pass http://backend;
    }

    # (Optional) a very small health endpoint proxy passthrough to upstream /healthz
    location = /healthz {
      proxy_pass http://backend/healthz;
      proxy_connect_timeout 1s;
      proxy_read_timeout 2s;
      proxy_send_timeout 2s;
      proxy_next_upstream error timeout http_500 http_502 http_503 http_504;
      proxy_next_upstream_tries 2;
    }

    # Make sure we don't hide upstream headers:
    # do NOT include proxy_hide_header for X-App-Pool or X-Release-Id
  }
}
EOF

  echo "### nginx.conf generated ###" >&2
  cat "${NGINX_CONF}" >&2
}

# Initial generation
generate_conf

# Start nginx in foreground (so container stays up)
nginx -g 'daemon off;' &
NGINX_PID=$!

# Provide reload on SIGHUP: regenerate config and reload nginx
trap 'echo "SIGHUP received: regenerating config and reloading..." >&2; generate_conf; nginx -s reload' HUP

# On TERM/INT forward and exit
term_handler() {
  echo "Term signal received, shutting down nginx..." >&2
  nginx -s quit
  wait "${NGINX_PID}" || true
  exit 0
}
trap 'term_handler' TERM INT

# Wait for nginx process
wait "${NGINX_PID}"

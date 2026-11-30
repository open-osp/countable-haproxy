#!/bin/bash
# This is a safe, hot-reload script that will minimize downtime between reloads and check your config changes.

set -e

CONFIG="haproxy.cfg"
CONTAINER_CONFIG="/usr/local/etc/haproxy/haproxy.cfg"
TEMP_CONFIG="/usr/local/etc/haproxy/haproxy_new.cfg"
BACKUP_CONFIG="haproxy.cfg.$(date +%Y%m%d_%H%M%S).bak"

echo "Checking HAProxy configuration..."

# Step 1: Validate the new configuration
if ! docker compose run --rm --no-deps \
    -v "$(pwd)/${CONFIG}:/tmp/haproxy.cfg:ro" \
    -v "$(pwd)/openosp.pem:/openosp.pem:ro" \
    --entrypoint haproxy proxy-checker \
    -c -f /tmp/haproxy.cfg
then
    echo "Configuration validation failed. Aborting reload."
    exit 1
fi

echo "Configuration is valid."

# Step 2: Backup current running configuration locally
echo "Backing up current HAProxy configuration to ${BACKUP_CONFIG}..."

docker compose cp proxy:"$CONTAINER_CONFIG" "./$BACKUP_CONFIG"

echo "Backup completed."

# Step 3: Copy new configuration into proxy
echo "Deploying new configuration..."

docker compose cp "$CONFIG" proxy:"$TEMP_CONFIG"

# Step 4: Replace active configuration (as root)
docker compose exec -u root proxy cp "$TEMP_CONFIG" "$CONTAINER_CONFIG"

# Step 5: Gracefully reload HAProxy
echo "Reloading HAProxy..."

docker compose kill -s HUP proxy

echo "HAProxy configuration successfully reloaded."

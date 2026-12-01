#!/bin/bash
# This is a safe, hot-reload script that will minimize downtime between reloads and check your config changes.

set -e

CONFIG="haproxy.cfg"
CONTAINER_CONFIG="/usr/local/etc/haproxy/haproxy.cfg"
TEMP_CONFIG="/usr/local/etc/haproxy/haproxy_new.cfg"
BACKUP_CONFIG="haproxy.cfg.$(date +%Y%m%d_%H%M%S).bak"
CURRENT_CONFIG=".haproxy.current.cfg"

FORCE=false

# Parse arguments
for arg in "$@"; do
    case "$arg" in
        --force|-f)
            FORCE=true
            ;;
        --help|-h)
            echo "Usage: $0 [--force]"
            echo ""
            echo "  --force, -f   Bypass the no-change check and reload even if the"
            echo "                configuration is identical to the running one."
            exit 0
            ;;
        *)
            echo "Unknown option: $arg"
            echo "Usage: $0 [--force]"
            exit 1
            ;;
    esac
done

# Remove the temporary copy of the running configuration on exit
cleanup() { rm -f "$CURRENT_CONFIG"; }
trap cleanup EXIT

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

# Step 1.5: Check whether the running configuration is already identical
if [ "$FORCE" = false ]; then
    echo "Checking if configuration has changed..."

    # Fetch the running configuration from the proxy container
    docker compose cp proxy:"$CONTAINER_CONFIG" "./$CURRENT_CONFIG"

    if diff -q "$CONFIG" "$CURRENT_CONFIG" > /dev/null; then
        echo "No changes detected: ${CONFIG} is identical to the running configuration."
        echo "Skipping backup and reload."
        exit 0
    fi

    echo "Configuration differs: proceeding with backup and reload."
else
    echo "--force set: bypassing the no-change check."
fi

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

#!/bin/bash
# This is a safe, hot-reload script that will minimize downtime between reloads and check your config changes.

set -e

# Backup names are compared and sorted as strings to establish age, so pin the collation.
export LC_ALL=C

# Everything below is resolved relative to this script so the bind mounts and local
# bookkeeping files land in the right place even when invoked from another directory
# (e.g. updates/update-2025-03-20.sh runs this from updates/).
cd "$(dirname "$0")"

CONFIG="haproxy.cfg"
CONTAINER_CONFIG="/usr/local/etc/haproxy/haproxy.cfg"
TEMP_CONFIG="/usr/local/etc/haproxy/haproxy_new.cfg"
CERT="openosp.pem"
# Byte-exact copy of the configuration confirmed to be running. Doubles as the no-change
# check and as the first rollback target.
CURRENT_CONFIG="haproxy.cfg.current"
# Backup ring: configs displaced by verified deploys, named with a timestamp so a plain
# sort is chronological. The newest entry is the config that ran before the current one.
BACKUP_GLOB="haproxy.cfg.*.bak"
BACKUP_NOW="haproxy.cfg.$(date +%Y%m%d_%H%M%S).bak"
REJECTED_CONFIG="haproxy.cfg.rejected"
KEEP_BACKUPS=3

FORCE=false
ROLLBACK=false
ROLLBACK_FILE=""
ROLLBACK_FROM=""

usage() {
    cat <<'EOF'
Usage: reload.sh [--force] [--rollback [FILE]]

  --force, -f        Reload even when the configuration matches the last verified deploy.
  --rollback, -r     Restore a previous configuration and reload it. FILE may be any
                     config file, usually a haproxy.cfg.<timestamp>.bak. Without FILE the
                     newest backup is used, except when haproxy.cfg differs from what is
                     running, in which case the running configuration is restored. The
                     discarded config is kept in haproxy.cfg.rejected. Backups at or after
                     the restored one are dropped, so repeating --rollback goes further back.
                     A FILE given without --rollback implies it.
EOF
}

# Parse arguments
while [ $# -gt 0 ]; do
    case "$1" in
        --force|-f)
            FORCE=true
            ;;
        --rollback|-r)
            ROLLBACK=true
            ;;
        --rollback=*)
            ROLLBACK=true
            ROLLBACK_FILE="${1#*=}"
            ;;
        --help|-h)
            usage
            exit 0
            ;;
        -*)
            echo "Unknown option: $1"
            usage
            exit 1
            ;;
        *)
            # A bare argument is the rollback target, so "reload.sh -r haproxy.cfg.<ts>.bak"
            # and "reload.sh haproxy.cfg.<ts>.bak" both work.
            if [ -z "$ROLLBACK_FILE" ]; then
                ROLLBACK=true
                ROLLBACK_FILE="$1"
            else
                echo "Unexpected argument: $1"
                usage
                exit 1
            fi
            ;;
    esac
    shift
done

list_backups() {
    find . -maxdepth 1 -name "$BACKUP_GLOB" 2>/dev/null | sed 's|^\./||' | sort
}

newest_backup() {
    list_backups | tail -n 1
}

prune_backups() {
    local count
    count="$(list_backups | wc -l)"
    if [ "$count" -le "$KEEP_BACKUPS" ]; then
        return 0
    fi
    list_backups | head -n "$((count - KEEP_BACKUPS))" | while read -r old; do
        rm -f "$old"
    done
    return 0
}

# Everything in the ring at or after a restored backup is superseded by that decision: newer
# entries are configs the operator just rejected, and the restored file itself has become a
# duplicate of ${CURRENT_CONFIG}. Dropping them makes a second rollback walk further back in
# history instead of handing back the config that was just rejected.
drop_superseded_backups() {
    local target
    # Only a path already in the ring (no directory component) can be ordered against
    # the other entries by name; a same-named file from elsewhere says nothing about
    # the ring's ages, so leave the ring alone.
    target="${1#./}"
    case "$target" in
        haproxy.cfg.*.bak) ;;
        *) return 0 ;;
    esac
    list_backups | while read -r backup; do
        if [[ "$backup" > "$target" || "$backup" == "$target" ]]; then
            rm -f "$backup"
        fi
    done
    return 0
}

# Rollback mode: put a previous configuration into ${CONFIG}, then fall through to the normal
# validate / deploy / verify path so a rollback cannot drift from a regular deploy.
if [ "$ROLLBACK" = true ]; then
    if [ -n "$ROLLBACK_FILE" ]; then
        if [ ! -f "$ROLLBACK_FILE" ]; then
            echo "Rollback file not found: ${ROLLBACK_FILE}" >&2
            exit 1
        fi
        ROLLBACK_FROM="$ROLLBACK_FILE"
    elif [ -f "$CURRENT_CONFIG" ] && { [ ! -f "$CONFIG" ] || ! cmp -s "$CONFIG" "$CURRENT_CONFIG"; }; then
        # ${CONFIG} was changed but never made it into a verified deploy, so the config
        # HAProxy is running right now is the one to go back to, not an older backup.
        ROLLBACK_FROM="$CURRENT_CONFIG"
    else
        ROLLBACK_FROM="$(newest_backup)"
        if [ -z "$ROLLBACK_FROM" ]; then
            if [ -f "$CURRENT_CONFIG" ]; then
                echo "No backups older than the running configuration: nothing to roll back." >&2
            else
                echo "No ${BACKUP_GLOB} backups found: nothing to roll back." >&2
            fi
            exit 1
        fi
    fi

    echo "Rolling back ${CONFIG} to ${ROLLBACK_FROM}"
    if [ -f "$CONFIG" ]; then
        echo "  (< discarded, > restored)"
        diff "$CONFIG" "$ROLLBACK_FROM" | sed 's/^/  /'
    fi

    if [ -f "$CONFIG" ] && ! cmp -s "$CONFIG" "$ROLLBACK_FROM"; then
        cp "$CONFIG" "$REJECTED_CONFIG"
        echo "Discarded config kept in ${REJECTED_CONFIG} (replaced on the next rollback)."
    fi

    # cp, not mv: writing through the existing inode also keeps any single-file bind mount
    # of this path pointed at live content.
    cp "$ROLLBACK_FROM" "$CONFIG"
    echo "${CONFIG} restored from ${ROLLBACK_FROM}."

    if [ -f "$CURRENT_CONFIG" ] && cmp -s "$CONFIG" "$CURRENT_CONFIG"; then
        drop_superseded_backups "$ROLLBACK_FROM"
        echo "HAProxy is already running this configuration; no reload needed."
        exit 0
    fi
fi

# haproxy.cfg and openosp.pem are bind-mounted from this directory. If either is missing,
# Docker quietly creates an empty directory at that path and validation then fails with a
# confusing syntax or certificate error, so check up front.
if [ ! -f "$CONFIG" ]; then
    echo "${CONFIG} not found in $(pwd). Nothing to reload." >&2
    exit 1
fi

if [ ! -f "$CERT" ]; then
    echo "${CERT} not found in $(pwd); the config terminates TLS with it. Aborting." >&2
    exit 1
fi

echo "Checking HAProxy configuration..."

# Step 1: Validate the new configuration
if ! docker compose run --rm --no-deps \
    -v "$(pwd)/${CONFIG}:/tmp/haproxy.cfg:ro" \
    -v "$(pwd)/${CERT}:/openosp.pem:ro" \
    --entrypoint haproxy proxy-checker \
    -c -f /tmp/haproxy.cfg
then
    echo "Configuration validation failed. Aborting reload."
    exit 1
fi

echo "Configuration is valid."

# Step 2: Skip the reload when this exact configuration is already deployed and was verified.
# The running config cannot be read back through the container: ./haproxy.cfg is bind-mounted
# there, so copying it out just returns the host file and the comparison would always match.
# The copy saved after a verified reload is the record of what is actually deployed.
if [ "$FORCE" = false ] && [ "$ROLLBACK" = false ] && [ -f "$CURRENT_CONFIG" ] && cmp -s "$CONFIG" "$CURRENT_CONFIG"; then
    echo "No changes detected: ${CONFIG} matches the last verified deploy."
    echo "Skipping reload (use --force to reload anyway)."
    exit 0
fi

if [ "$FORCE" = false ] && [ "$ROLLBACK" = false ]; then
    echo "Configuration differs from the last verified deploy: proceeding."
elif [ "$ROLLBACK" = true ]; then
    echo "--rollback set: deploying the restored configuration."
else
    echo "--force set: bypassing the no-change check."
fi

# With no baseline there is no record of what is deployed, and the deploy below writes
# through the container's inode, so this is the last moment to capture a running config
# that is still recoverable: a rename-based save (vim, VSCode atomic save, sed -i) leaves
# the container's single-file bind mount pinned to the old inode, which then holds exactly
# the bytes HAProxy is running. Reading it out now is the only way to keep it as history;
# an in-place edit has already overwritten it for both sides, and nothing here can help.
if [ "$ROLLBACK" = false ] && [ ! -f "$CURRENT_CONFIG" ]; then
    salvaged="$(mktemp)"
    if docker compose exec -T proxy cat "$CONTAINER_CONFIG" >"$salvaged" 2>/dev/null && [ -s "$salvaged" ]; then
        if cmp -s "$salvaged" "$CONFIG"; then
            echo "Note: the container's copy matches ${CONFIG} and there is no baseline yet;"
            echo "no pre-edit copy exists anywhere to back up."
        else
            mv "$salvaged" "$CURRENT_CONFIG"
            echo "Salvaged the configuration the container is running into ${CURRENT_CONFIG};"
            echo "it will enter the backup ring below."
        fi
    fi
    rm -f "$salvaged"
fi

# Steps 3-4: Deploy the configuration into the proxy container.
# With the config bind-mounted this usually copies identical bytes, but it is not redundant:
# editors and `sed -i` often save by writing a temp file and renaming it over the original,
# which leaves the container's single-file bind mount pinned to the old inode, so HAProxy
# would reload stale content. `cp` writes through to the bound inode, so the container and
# the host file converge before the reload.
echo "Deploying new configuration..."

docker compose cp "$CONFIG" proxy:"$TEMP_CONFIG"

docker compose exec -u root proxy cp "$TEMP_CONFIG" "$CONTAINER_CONFIG"

# Best-effort: drop the staging copy so it does not linger in the container layer.
docker compose exec -u root proxy rm -f "$TEMP_CONFIG" || true

# Step 5: Gracefully reload HAProxy; the master process re-reads the config on SIGHUP.
echo "Reloading HAProxy..."

docker compose kill -s HUP proxy

# Step 6: Confirm the reload took effect before recording it as deployed. These checks are
# intentionally conservative: a false failure only means the next run reloads again, while a
# false success would let the no-change check hide a broken deploy.
echo "Verifying reload..."

sleep 2

if ! docker compose ps --status running --services | grep -qx proxy; then
    echo "Reload verification failed: proxy is not running." >&2
    echo "Inspect 'docker compose ps' and 'docker compose logs proxy'." >&2
    echo "${CONFIG} was NOT recorded as deployed, so the next run will retry." >&2
    exit 1
fi

# Look at the most recent log lines: HAProxy reports config and startup failures during a
# reload at ALERT, CRIT or EMERG level. Unrelated older entries can trip this, which is safe
# (it only costs a redundant reload), and access-log volume can push them out instead.
if docker compose logs --tail 25 proxy 2>&1 | grep -Eq '\[(ALERT|CRIT|EMERG)\]'; then
    echo "Reload verification failed: HAProxy logged a fatal error while reloading." >&2
    echo "The previous workers are probably still serving." >&2
    echo "${CONFIG} was NOT recorded as deployed, so the next run will retry." >&2
    docker compose logs --tail 25 proxy || true
    exit 1
fi

# Step 7: Record the deploy and rotate the backup ring. Because ./haproxy.cfg is bind-mounted,
# a "backup of the running config" taken after editing is just a copy of the new file, so the
# only usable history is what this script keeps here, from configs that were confirmed good.
if [ "$ROLLBACK" = true ]; then
    # The config this rollback displaced is already kept in ${REJECTED_CONFIG}, so it is not
    # added to the ring; the ring keeps older history so rollbacks walk backwards.
    drop_superseded_backups "$ROLLBACK_FROM"
elif [ -f "$CURRENT_CONFIG" ] && ! cmp -s "$CURRENT_CONFIG" "$CONFIG"; then
    newest="$(newest_backup)"
    if [ -z "$newest" ] || ! cmp -s "$newest" "$CURRENT_CONFIG"; then
        cp "$CURRENT_CONFIG" "$BACKUP_NOW"
        echo "Replaced config kept in ${BACKUP_NOW}."
    fi
fi

cp "$CONFIG" "$CURRENT_CONFIG"
prune_backups

echo "HAProxy configuration successfully reloaded."

#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

usage() {
    cat <<'EOF'
Usage: restore-monitoring.sh <BACKUP_DIR>

Restores prometheus-data and grafana-data Docker volumes from archives
created by backup-monitoring.sh.

Stops 'prometheus' and 'grafana' containers if currently running before
restoring, creates volumes if missing, and extracts the archives.

Arguments:
  BACKUP_DIR  Directory containing prometheus-data.tar.gz and grafana-data.tar.gz

Example:
  ./restore-monitoring.sh ./backups/monitoring-20261118-120000
  ./setup-monitoring.sh --target 192.168.1.10
EOF
}

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
    usage
    exit 0
fi

if [[ $# -ne 1 ]]; then
    usage >&2
    exit 1
fi

BACKUP_DIR="$1"
if [[ ! -d "$BACKUP_DIR" ]]; then
    echo "Error: backup directory '$BACKUP_DIR' not found." >&2
    exit 1
fi
BACKUP_DIR="$(cd "$BACKUP_DIR" && pwd)"

for archive in prometheus-data.tar.gz grafana-data.tar.gz; do
    if [[ ! -f "$BACKUP_DIR/$archive" ]]; then
        echo "Error: missing '$BACKUP_DIR/$archive'" >&2
        exit 1
    fi
done

if ! docker info >/dev/null 2>&1; then
    echo "Error: Docker daemon is not running or inaccessible." >&2
    exit 1
fi

for c in prometheus grafana; do
    if docker ps --format '{{.Names}}' | grep -qx "$c"; then
        echo "Stopping running container: $c"
        docker stop "$c" >/dev/null
    fi
done

for vol in prometheus-data grafana-data; do
    if ! docker volume inspect "$vol" >/dev/null 2>&1; then
        echo "Creating volume: $vol"
        docker volume create "$vol" >/dev/null
    fi
    echo "Restoring '$BACKUP_DIR/${vol}.tar.gz' -> volume '$vol' ..."
    docker run --rm \
        -v "${vol}:/target" \
        -v "${BACKUP_DIR}:/backup:ro" \
        alpine:latest \
        sh -c "rm -rf /target/* /target/.[!.]* /target/..?* 2>/dev/null || true; tar -xzf /backup/${vol}.tar.gz -C /target"
done

echo
echo "=== Restore Complete ==="
echo "Next, configure the game host target IP and start Prometheus + Grafana:"
echo "  ./setup-monitoring.sh --target <GAME_HOST_IP>"


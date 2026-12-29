#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

usage() {
    cat <<'EOF'
Usage: backup-monitoring.sh [OUTPUT_DIR]

Creates a consistent backup of the Prometheus and Grafana Docker volumes
(prometheus-data and grafana-data) plus prometheus/prometheus.yml.

Temporarily stops the 'prometheus' container (if running) while archiving
prometheus-data so the TSDB copy is consistent, then restarts it.
Does NOT remove any containers or volumes.

Arguments:
  OUTPUT_DIR  Directory to write backup files into.
              Defaults to ./backups/monitoring-YYYYMMDD-HHMMSS

Examples:
  ./backup-monitoring.sh
  ./backup-monitoring.sh /tmp/daemon-monitoring-backup
EOF
}

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
    usage
    exit 0
fi

if [[ $# -gt 1 ]]; then
    usage >&2
    exit 1
fi

if ! docker info >/dev/null 2>&1; then
    echo "Error: Docker daemon is not running or inaccessible." >&2
    exit 1
fi

TIMESTAMP="$(date +%Y%m%d-%H%M%S)"
BACKUP_DIR="${1:-$SCRIPT_DIR/backups/monitoring-$TIMESTAMP}"
mkdir -p "$BACKUP_DIR"
BACKUP_DIR="$(cd "$BACKUP_DIR" && pwd)"

PROM_WAS_RUNNING=false
if docker ps --format '{{.Names}}' | grep -qx prometheus; then
    PROM_WAS_RUNNING=true
    echo "Stopping prometheus container temporarily for consistent TSDB backup..."
    docker stop prometheus >/dev/null
fi

cleanup() {
    if [[ "$PROM_WAS_RUNNING" == true ]]; then
        echo "Restarting prometheus container..."
        docker start prometheus >/dev/null || true
    fi
}
trap cleanup EXIT

for vol in prometheus-data grafana-data; do
    if ! docker volume inspect "$vol" >/dev/null 2>&1; then
        echo "Error: Docker volume '$vol' does not exist on this host." >&2
        exit 1
    fi
    echo "Backing up volume '$vol' -> $BACKUP_DIR/${vol}.tar.gz ..."
    docker run --rm \
        -v "${vol}:/source:ro" \
        -v "${BACKUP_DIR}:/backup" \
        alpine:latest \
        tar -czf "/backup/${vol}.tar.gz" -C /source .
done

if [[ -f "$SCRIPT_DIR/prometheus/prometheus.yml" ]]; then
    cp "$SCRIPT_DIR/prometheus/prometheus.yml" "$BACKUP_DIR/prometheus.yml"
fi

echo
echo "=== Backup Complete ==="
ls -lh "$BACKUP_DIR"
echo
echo "Copy '$BACKUP_DIR' to Host B and run:"
echo "  ./restore-monitoring.sh <path-to-backup-dir>"


#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROM_CFG="$SCRIPT_DIR/prometheus/prometheus.yml"

usage() {
    cat <<'EOF'
Usage: setup-monitoring.sh [OPTIONS]

Sets up Prometheus and Grafana on the monitoring host (Host B) or locally:
  1. Updates prometheus/prometheus.yml with the game host target IP
  2. Creates persistent Docker volumes: prometheus-data and grafana-data
  3. Starts Prometheus (:9090) and Grafana (:3000) via Docker Compose
     with provisioned datasource, dashboards, and alert rules

Options:
  --target <GAME_HOST_IP>  IPv4 address of the Fedora game host (Host A).
                           Uses bridge networking (Grafana -> http://prometheus:9090).
  --local                  Single-host mode: scrapes 127.0.0.1:9100 and 127.0.0.1:8080
                           using docker-compose.local.yml (host network mode).
  --no-up                  Only write prometheus.yml and create Docker volumes;
                           do not start containers.
  -h, --help               Show this help message.

Examples:
  ./setup-monitoring.sh --target 192.168.1.10
  ./setup-monitoring.sh --local
EOF
}

is_valid_ipv4() {
    local ip="$1"
    local IFS='.'
    local -a octets
    [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
    read -ra octets <<< "$ip"
    for octet in "${octets[@]}"; do
        (( 10#$octet >= 0 && 10#$octet <= 255 )) || return 1
    done
    return 0
}

TARGET_IP=""
LOCAL_MODE=false
NO_UP=false

while [[ $# -gt 0 ]]; do
    case "$1" in
        --target)
            [[ $# -ge 2 ]] || { echo "Error: --target requires an IPv4 argument" >&2; exit 1; }
            TARGET_IP="$2"
            shift 2
            ;;
        --local)
            LOCAL_MODE=true
            shift
            ;;
        --no-up)
            NO_UP=true
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "Error: unknown option '$1'" >&2
            usage >&2
            exit 1
            ;;
    esac
done

if [[ "$LOCAL_MODE" == true && -n "$TARGET_IP" ]]; then
    echo "Error: --local and --target cannot be combined" >&2
    exit 1
fi

if [[ "$LOCAL_MODE" == false && -z "$TARGET_IP" ]]; then
    echo "Error: specify either --target <GAME_HOST_IP> or --local" >&2
    usage >&2
    exit 1
fi

if [[ "$LOCAL_MODE" == true ]]; then
    TARGET_IP="127.0.0.1"
elif ! is_valid_ipv4 "$TARGET_IP"; then
    echo "Error: invalid --target IPv4 '$TARGET_IP'" >&2
    exit 1
fi

if ! docker info >/dev/null 2>&1; then
    echo "Error: Docker daemon is not running or inaccessible." >&2
    exit 1
fi

if ! docker compose version >/dev/null 2>&1; then
    echo "Error: 'docker compose' plugin is required." >&2
    exit 1
fi

echo "[1/3] Writing $PROM_CFG for target ${TARGET_IP}..."
mkdir -p "$(dirname "$PROM_CFG")"
cat > "$PROM_CFG" <<EOF
global:
  scrape_interval: 5s
  evaluation_interval: 5s

scrape_configs:
  - job_name: "node-exporter"
    static_configs:
      - targets: ["${TARGET_IP}:9100"]

  - job_name: "cadvisor"
    static_configs:
      - targets: ["${TARGET_IP}:8080"]
EOF

echo "[2/3] Ensuring persistent Docker volumes exist..."
for vol in prometheus-data grafana-data; do
    if docker volume inspect "$vol" >/dev/null 2>&1; then
        echo "  Volume exists: $vol"
    else
        docker volume create "$vol" >/dev/null
        echo "  Created volume: $vol"
    fi
done

if [[ "$NO_UP" == true ]]; then
    echo "[3/3] Skipping container startup (--no-up)."
    exit 0
fi

if [[ "$LOCAL_MODE" == false ]]; then
    for port in 9100 8080; do
        if ! timeout 2 bash -c "</dev/tcp/${TARGET_IP}/${port}" 2>/dev/null; then
            echo "Warning: ${TARGET_IP}:${port} is not currently reachable from this host."
            echo "         Ensure expose-metrics.sh or setup-game-host.sh has been run on Host A."
        fi
    done
fi

echo "[3/3] Starting Prometheus and Grafana via Docker Compose..."
COMPOSE_ARGS=(-f "$SCRIPT_DIR/docker-compose.yml")
if [[ "$LOCAL_MODE" == true ]]; then
    COMPOSE_ARGS+=(-f "$SCRIPT_DIR/docker-compose.local.yml")
fi

docker compose "${COMPOSE_ARGS[@]}" up -d --force-recreate

echo
echo "=== Monitoring Stack Status ==="
docker compose "${COMPOSE_ARGS[@]}" ps
echo
echo "Prometheus UI: http://localhost:${PROMETHEUS_PORT:-9090}"
echo "Grafana UI:    http://localhost:${GRAFANA_PORT:-3000} (default user/pass: admin/admin unless overridden)"
echo "Targets:       ${TARGET_IP}:9100 (node-exporter), ${TARGET_IP}:8080 (cadvisor)"


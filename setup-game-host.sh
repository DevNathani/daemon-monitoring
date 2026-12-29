#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

usage() {
    cat <<'EOF'
Usage: setup-game-host.sh [OPTIONS]

Sets up the Fedora game host (Host A) monitoring components:
  1. Installs /usr/local/bin/daemon-ssh-metrics.sh and textfile collector dir
  2. Installs and enables daemon-ssh-metrics.service and daemon-ssh-metrics.timer
  3. Starts/recreates node-exporter (:9100) and cadvisor (:8080)

Options:
  --monitoring-ip <IP>  IPv4 of the remote Prometheus/Grafana host (Host B).
                        Runs expose-metrics.sh to bind exporters to the LAN IP
                        and restrict access via firewalld and DOCKER-USER.
  --bind-ip <IP>        Optional local IPv4 to bind exporters to (with --monitoring-ip).
                        Defaults to auto-detecting the source IP toward --monitoring-ip.
  --local               Bind node-exporter and cadvisor to 127.0.0.1 only
                        (for single-host monitoring on this machine).
  --skip-exporters      Only install/update the SSH metrics collector & systemd timer.
  -h, --help            Show this help message.

Examples:
  sudo ./setup-game-host.sh --monitoring-ip 192.168.1.20
  sudo ./setup-game-host.sh --monitoring-ip 192.168.1.20 --bind-ip 192.168.1.10
  sudo ./setup-game-host.sh --local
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

MONITORING_IP=""
BIND_IP=""
MODE=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        --monitoring-ip)
            [[ $# -ge 2 ]] || { echo "Error: --monitoring-ip requires an argument" >&2; exit 1; }
            [[ -z "$MODE" || "$MODE" == "remote" ]] || { echo "Error: conflicting mode flags" >&2; exit 1; }
            MODE="remote"
            MONITORING_IP="$2"
            shift 2
            ;;
        --bind-ip)
            [[ $# -ge 2 ]] || { echo "Error: --bind-ip requires an argument" >&2; exit 1; }
            BIND_IP="$2"
            shift 2
            ;;
        --local)
            [[ -z "$MODE" ]] || { echo "Error: conflicting mode flags" >&2; exit 1; }
            MODE="local"
            shift
            ;;
        --skip-exporters)
            [[ -z "$MODE" ]] || { echo "Error: conflicting mode flags" >&2; exit 1; }
            MODE="skip"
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

if [[ -z "$MODE" ]]; then
    echo "Error: specify one of --monitoring-ip <IP>, --local, or --skip-exporters" >&2
    usage >&2
    exit 1
fi

if [[ "$MODE" == "remote" ]] && ! is_valid_ipv4 "$MONITORING_IP"; then
    echo "Error: invalid --monitoring-ip '$MONITORING_IP'" >&2
    exit 1
fi

if [[ -n "$BIND_IP" ]]; then
    if [[ "$MODE" != "remote" ]]; then
        echo "Error: --bind-ip can only be used with --monitoring-ip" >&2
        exit 1
    fi
    if ! is_valid_ipv4 "$BIND_IP"; then
        echo "Error: invalid --bind-ip '$BIND_IP'" >&2
        exit 1
    fi
fi

if [[ $EUID -ne 0 ]]; then
    exec sudo -- "$0" "$@"
fi

if ! docker info >/dev/null 2>&1; then
    echo "Error: Docker daemon is not running or inaccessible." >&2
    exit 1
fi

TEXTFILE_DIR="/var/lib/node_exporter/textfile_collector"
SSH_SCRIPT_SRC="$SCRIPT_DIR/game-host/daemon-ssh-metrics.sh"
SERVICE_SRC="$SCRIPT_DIR/game-host/systemd/daemon-ssh-metrics.service"
TIMER_SRC="$SCRIPT_DIR/game-host/systemd/daemon-ssh-metrics.timer"

for f in "$SSH_SCRIPT_SRC" "$SERVICE_SRC" "$TIMER_SRC"; do
    [[ -f "$f" ]] || { echo "Error: missing required file '$f'" >&2; exit 1; }
done

echo "[1/4] Creating textfile collector directory: $TEXTFILE_DIR"
install -d -m 755 "$TEXTFILE_DIR"

echo "[2/4] Installing /usr/local/bin/daemon-ssh-metrics.sh..."
install -m 755 "$SSH_SCRIPT_SRC" /usr/local/bin/daemon-ssh-metrics.sh

echo "[3/4] Installing and enabling systemd service & timer..."
install -m 644 "$SERVICE_SRC" /etc/systemd/system/daemon-ssh-metrics.service
install -m 644 "$TIMER_SRC" /etc/systemd/system/daemon-ssh-metrics.timer
systemctl daemon-reload
systemctl enable --now daemon-ssh-metrics.timer
systemctl start daemon-ssh-metrics.service

echo "[4/4] Setting up exporters (mode: $MODE)..."
if [[ "$MODE" == "remote" ]]; then
    if [[ -n "$BIND_IP" ]]; then
        "$SCRIPT_DIR/expose-metrics.sh" "$MONITORING_IP" "$BIND_IP"
    else
        "$SCRIPT_DIR/expose-metrics.sh" "$MONITORING_IP"
    fi
elif [[ "$MODE" == "local" ]]; then
    for name in node-exporter cadvisor; do
        if docker ps -a --format '{{.Names}}' | grep -qx "$name"; then
            echo "Stopping and removing existing container: $name"
            docker stop "$name" >/dev/null
            docker rm "$name" >/dev/null
        fi
    done

    echo "Starting node-exporter on 127.0.0.1:9100..."
    docker run -d \
        --name node-exporter \
        --restart unless-stopped \
        --network host \
        -v /:/host:ro,rslave \
        -v /var/lib/node_exporter/textfile_collector:/textfile_collector:ro \
        quay.io/prometheus/node-exporter:latest \
        --path.rootfs=/host \
        --web.listen-address="127.0.0.1:9100" \
        --collector.textfile.directory=/textfile_collector >/dev/null

    echo "Starting cadvisor on 127.0.0.1:8080..."
    docker run -d \
        --name cadvisor \
        --restart unless-stopped \
        -p "127.0.0.1:8080:8080" \
        -v /dev/disk:/dev/disk:ro \
        -v /:/rootfs:ro \
        -v /var/run:/var/run:ro \
        -v /sys:/sys:ro \
        -v /var/lib/docker:/var/lib/docker:ro \
        ghcr.io/google/cadvisor:latest >/dev/null
else
    echo "Skipping exporter container setup (--skip-exporters)."
fi

echo
echo "=== Game Host Setup Complete ==="
echo "SSH metrics timer status:"
systemctl is-active daemon-ssh-metrics.timer
echo "Latest metric file ($TEXTFILE_DIR/daemon_ssh.prom):"
cat "$TEXTFILE_DIR/daemon_ssh.prom" || true


#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'EOF'
Usage: expose-metrics.sh <ARCH_IP> [BIND_IP]

Recreates node-exporter (:9100) and cadvisor (:8080) bound to BIND_IP
(leaving game-server and daemon-ssh-metrics.timer untouched), and restricts
access on both ports to ARCH_IP only via firewalld and DOCKER-USER.

Arguments:
  ARCH_IP   IPv4 address of the Prometheus/Grafana host to allow (required)
  BIND_IP   Local IPv4 address on this host to bind to (optional).
            If omitted, auto-detects the local source IP used to reach ARCH_IP.
            Pass 0.0.0.0 to bind all interfaces.

Examples:
  sudo ./expose-metrics.sh 10.235.152.86
  sudo ./expose-metrics.sh 10.235.152.86 10.235.152.158
  sudo ./expose-metrics.sh 192.168.1.50 0.0.0.0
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

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
    usage
    exit 0
fi

if [[ $# -lt 1 || $# -gt 2 ]]; then
    usage >&2
    exit 1
fi

ARCH_IP="$1"
BIND_IP="${2:-}"

if ! is_valid_ipv4 "$ARCH_IP"; then
    echo "Error: invalid ARCH_IP '$ARCH_IP'" >&2
    exit 1
fi

if [[ -n "$BIND_IP" ]] && ! is_valid_ipv4 "$BIND_IP"; then
    echo "Error: invalid BIND_IP '$BIND_IP'" >&2
    exit 1
fi

if [[ $EUID -ne 0 ]]; then
    exec sudo -- "$0" "$@"
fi

if ! docker info >/dev/null 2>&1; then
    echo "Error: Docker daemon is not running or inaccessible." >&2
    exit 1
fi

ROUTE_LINE="$(ip -4 route get "$ARCH_IP" 2>/dev/null | head -n 1 || true)"
OUT_IFACE="$(awk '{for (i=1; i<=NF; i++) if ($i == "dev") {print $(i+1); exit}}' <<< "$ROUTE_LINE")"
DETECTED_SRC_IP="$(awk '{for (i=1; i<=NF; i++) if ($i == "src") {print $(i+1); exit}}' <<< "$ROUTE_LINE")"

if [[ -z "$BIND_IP" ]]; then
    BIND_IP="$DETECTED_SRC_IP"
    if [[ -z "$BIND_IP" ]] || ! is_valid_ipv4 "$BIND_IP"; then
        echo "Error: could not auto-detect local BIND_IP for route to $ARCH_IP. Pass BIND_IP explicitly." >&2
        exit 1
    fi
fi

ZONE=""
if [[ -n "$OUT_IFACE" ]]; then
    ZONE="$(firewall-cmd --get-zone-of-interface="$OUT_IFACE" 2>/dev/null || true)"
fi
if [[ -z "$ZONE" ]]; then
    ZONE="$(firewall-cmd --get-default-zone 2>/dev/null || echo "FedoraWorkstation")"
fi

echo "Configuration:"
echo "  Allowed Prometheus IP (ARCH_IP): $ARCH_IP"
echo "  Local bind IP (BIND_IP):         $BIND_IP"
echo "  Firewalld zone:                  $ZONE${OUT_IFACE:+ (interface: $OUT_IFACE)}"
echo

recreate_container_if_exists() {
    local name="$1"
    if docker ps -a --format '{{.Names}}' | grep -qx "$name"; then
        echo "Stopping and removing existing container: $name"
        docker stop "$name" >/dev/null
        docker rm "$name" >/dev/null
    fi
}

echo "[1/4] Recreating node-exporter on ${BIND_IP}:9100..."
recreate_container_if_exists "node-exporter"
docker run -d \
    --name node-exporter \
    --restart unless-stopped \
    --network host \
    -v /:/host:ro,rslave \
    -v /var/lib/node_exporter/textfile_collector:/textfile_collector:ro \
    quay.io/prometheus/node-exporter:latest \
    --path.rootfs=/host \
    --web.listen-address="${BIND_IP}:9100" \
    --collector.textfile.directory=/textfile_collector >/dev/null

echo "[2/4] Recreating cadvisor on ${BIND_IP}:8080..."
recreate_container_if_exists "cadvisor"
docker run -d \
    --name cadvisor \
    --restart unless-stopped \
    -p "${BIND_IP}:8080:8080" \
    -v /dev/disk:/dev/disk:ro \
    -v /:/rootfs:ro \
    -v /var/run:/var/run:ro \
    -v /sys:/sys:ro \
    -v /var/lib/docker:/var/lib/docker:ro \
    ghcr.io/google/cadvisor:latest >/dev/null

echo "[3/4] Updating firewalld rich rule (port 9100 -> allow only $ARCH_IP)..."
while IFS= read -r existing_rule; do
    [[ -z "$existing_rule" ]] && continue
    if [[ "$existing_rule" == *'port port="9100"'* && "$existing_rule" == *'invert="true"'* && "$existing_rule" == *'drop'* ]]; then
        firewall-cmd --zone="$ZONE" --remove-rich-rule="$existing_rule" >/dev/null
    fi
done < <(firewall-cmd --zone="$ZONE" --list-rich-rules)

firewall-cmd --zone="$ZONE" --add-rich-rule="rule priority=\"-10\" family=\"ipv4\" source address=\"${ARCH_IP}\" invert=\"true\" port port=\"9100\" protocol=\"tcp\" drop" >/dev/null

echo "[4/4] Updating DOCKER-USER iptables rule (port 8080 -> allow only $ARCH_IP)..."
rule_num=0
declare -a to_delete=()
while IFS= read -r line; do
    if [[ "$line" == "-A DOCKER-USER "* ]]; then
        rule_num=$((rule_num + 1))
        if [[ "$line" == *"--ctorigdstport 8080"* && "$line" == *"-j DROP"* ]]; then
            to_delete+=("$rule_num")
        fi
    fi
done < <(iptables -S DOCKER-USER)

for (( idx=${#to_delete[@]}-1; idx>=0; idx-- )); do
    iptables -D DOCKER-USER "${to_delete[$idx]}"
done

iptables -I DOCKER-USER 1 ! -i docker0 -p tcp -m conntrack --ctorigdstport 8080 --ctdir ORIGINAL ! -s "${ARCH_IP}" -j DROP

echo
echo "=== Verification ==="
docker ps --filter "name=^node-exporter$" --filter "name=^cadvisor$" --format "table {{.Names}}\t{{.Status}}\t{{.Ports}}"
echo
ss -tulnp | grep -E '9100|8080' || true
echo
echo "Firewalld rich rules ($ZONE):"
firewall-cmd --zone="$ZONE" --list-rich-rules | grep -E '9100' || true
echo
echo "DOCKER-USER rules:"
iptables -S DOCKER-USER
echo
TARGET_IP="$BIND_IP"
if [[ "$TARGET_IP" == "0.0.0.0" && -n "$DETECTED_SRC_IP" ]]; then
    TARGET_IP="$DETECTED_SRC_IP"
fi
echo "Done. On your Arch Prometheus host, point targets to ${TARGET_IP}:9100 and ${TARGET_IP}:8080."

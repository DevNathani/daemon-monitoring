#!/usr/bin/env bash
set -euo pipefail

OUT_DIR="/var/lib/node_exporter/textfile_collector"
OUTPUT="$OUT_DIR/daemon_ssh.prom"

mkdir -p "$OUT_DIR"
TMP=$(mktemp "$OUT_DIR/daemon_ssh.prom.XXXXXX")
trap 'rm -f "$TMP"' EXIT

if docker inspect -f '{{.State.Running}}' game-server 2>/dev/null | grep -qx true; then
    COUNT=$(docker exec game-server \
        ss -Htn state established '( sport = :22 )' | wc -l)
else
    COUNT=0
fi

cat > "$TMP" <<EOF
# HELP daemon_ssh_established_connections Established TCP connections to the game-server SSH port.
# TYPE daemon_ssh_established_connections gauge
daemon_ssh_established_connections{container="game-server"} $COUNT
EOF

chmod 644 "$TMP"
mv "$TMP" "$OUTPUT"
trap - EXIT


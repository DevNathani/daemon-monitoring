# daemon-monitoring

Monitoring stack, exporter setup, and migration scripts for **The Daemon** (Fedora-based, Dockerized SSH Linux wargame running in the `game-server` container).

It monitors host resources, `game-server` container cgroup/network/CPU-throttling metrics, and active SSH connections using **Node Exporter**, **cAdvisor**, a custom **systemd textfile collector**, **Prometheus**, and **Grafana** (with pre-provisioned dashboards and alert rules).

---

## Architecture

The stack supports two deployment modes:

1. **Two-Host Distributed Setup (Recommended)** — offloads Prometheus and Grafana (~687 MiB RAM combined) off the game server onto a separate monitoring laptop on the same LAN/Wi-Fi.
   - **Host A (Fedora Game Host):** runs `game-server`, `node-exporter` (`:9100`), `cadvisor` (`:8080`), and `daemon-ssh-metrics.timer` (writing `daemon_ssh_established_connections` every 5s). Ports `9100` and `8080` are firewalled (`firewalld` + `DOCKER-USER` iptables) to allow **only Host B's IP**.
   - **Host B (Monitoring Host — e.g. Arch Linux / Docker host):** runs `prometheus` (`:9090`) and `grafana` (`:3000`) via Docker Compose with persistent volumes `prometheus-data` and `grafana-data`.
2. **Single-Host Local Setup** — runs exporters (`127.0.0.1:9100`, `127.0.0.1:8080`), Prometheus, and Grafana on the same host using `host` networking.

| Port | Service | Direction | Auth / Exposure |
| --- | --- | --- | --- |
| TCP `9100` | Node Exporter | Host B → Host A | Restricted to Host B IP via `firewalld` |
| TCP `8080` | cAdvisor | Host B → Host A | Restricted to Host B IP via `DOCKER-USER` iptables |
| TCP `9090` | Prometheus UI / API | Admin → Host B | Local / LAN admin access |
| TCP `3000` | Grafana UI | Admin → Host B | Local / LAN admin access (`admin`/`admin` by default) |

---

## Repository Layout

```text
.
├── setup-game-host.sh          # Host A: installs SSH metrics collector, systemd timer, and exporters
├── expose-metrics.sh           # Host A: binds node-exporter (:9100) & cadvisor (:8080) to LAN IP and locks firewall to Host B
├── setup-monitoring.sh         # Host B / local: configures prometheus.yml, creates volumes, starts Prometheus + Grafana
├── backup-monitoring.sh        # Archives prometheus-data and grafana-data volumes for migration/backup
├── restore-monitoring.sh       # Restores prometheus-data and grafana-data volumes onto Host B
├── docker-compose.yml          # Prometheus + Grafana stack (bridge network, external volumes)
├── docker-compose.local.yml    # Compose override for single-host local mode (network_mode: host)
├── .env.example                # Optional environment overrides (Grafana credentials & ports)
├── game-host/
│   ├── daemon-ssh-metrics.sh   # Collects established TCP port 22 count from game-server
│   └── systemd/
│       ├── daemon-ssh-metrics.service
│       └── daemon-ssh-metrics.timer
├── prometheus/
│   └── prometheus.yml          # Prometheus scrape config (5s interval)
└── grafana/
    ├── dashboards/
    │   └── the-daemon.json     # Pre-built 9-panel dashboard ("The Daemon — Infrastructure & Game Server")
    └── provisioning/
        ├── datasources/
        │   └── datasource.yml  # Prometheus datasource (uid: prometheus)
        ├── dashboards/
        │   └── dashboards.yml  # File dashboard provider
        └── alerting/
            ├── alerts.yml      # 5 provisioned Grafana alert rules (folder: "The Daemon")
            └── contact-points.yml.example
```

---

## Prerequisites

- **Host A (Game Host — Fedora):**
  - Docker Engine running with the `game-server` container
  - `systemd`, `firewalld`, `iptables`, `iproute` (`ip`, `ss`)
- **Host B (Monitoring Host — Arch / Linux):**
  - Docker Engine with the `docker compose` plugin (`docker compose version`)
  - Same LAN/Wi-Fi subnet as Host A (with AP/client isolation disabled and stable/reserved DHCP IPs recommended)

---

## Quick Start

### Option A: Two-Host Setup (Game Host + Separate Monitoring Host)

1. **Discover LAN IPs** on both machines:
   ```bash
   hostname -I
   ip route
   ```
   Assume `<GAME_HOST_IP>` = Host A (e.g. `192.168.1.10`) and `<MONITORING_IP>` = Host B (e.g. `192.168.1.20`).

2. **On Host A (Fedora Game Host):** install the SSH metrics collector, systemd timer, and firewall-restricted exporters:
   ```bash
   sudo ./setup-game-host.sh --monitoring-ip <MONITORING_IP>
   ```
   *(If the SSH collector is already installed and you only need to rebind/restrict exporters, run `sudo ./expose-metrics.sh <MONITORING_IP>`.)*

3. **On Host B (Monitoring Host):** configure Prometheus to scrape Host A and launch Prometheus + Grafana:
   ```bash
   # Optional: customize admin password / ports
   cp .env.example .env

   ./setup-monitoring.sh --target <GAME_HOST_IP>
   ```

4. **Open UIs on Host B:**
   - Grafana: `http://localhost:3000` (default login: `admin` / `admin`)
   - Prometheus: `http://localhost:9090`

---

### Option B: Single-Host Setup (Everything on One Machine)

1. **Install SSH metrics collector and localhost-only exporters:**
   ```bash
   sudo ./setup-game-host.sh --local
   ```

2. **Start Prometheus and Grafana in host-network mode:**
   ```bash
   ./setup-monitoring.sh --local
   ```

---

## Migrating an Existing Monitoring Stack (Host A → Host B)

If Prometheus and Grafana are already running on Host A with historical `prometheus-data` and `grafana-data` volumes:

1. **On Host A:** back up the volumes (this briefly stops `prometheus` for a consistent TSDB archive, restarts it, and leaves all containers/volumes intact):
   ```bash
   ./backup-monitoring.sh
   ```
   This creates `./backups/monitoring-<TIMESTAMP>/` containing `prometheus-data.tar.gz`, `grafana-data.tar.gz`, and `prometheus.yml`.

2. **Copy the backup directory to Host B** (e.g., via `scp`):
   ```bash
   scp -r ./backups/monitoring-<TIMESTAMP> <user>@<MONITORING_IP>:~/daemon-monitoring/backups/
   ```

3. **On Host A:** rebind exporters to the LAN IP and allow only Host B:
   ```bash
   sudo ./expose-metrics.sh <MONITORING_IP>
   ```

4. **On Host B:** restore the volumes, update the scrape target, and start the stack:
   ```bash
   ./restore-monitoring.sh ./backups/monitoring-<TIMESTAMP>
   ./setup-monitoring.sh --target <GAME_HOST_IP>
   ```

5. **Verify on Host B before removing old containers on Host A:**
   - Check `http://localhost:9090/targets` — both `node-exporter` and `cadvisor` should be `UP`.
   - Check Grafana dashboards and historical data at `http://localhost:3000`.
   - Check Grafana Alert Rules (`The Daemon` / `daemon-health`) and confirm `daemon_ssh_established_connections` is updating.
   - Only after everything is verified, stop/remove the old `prometheus` and `grafana` containers on Host A.

---

## Scripts Reference

### `setup-game-host.sh`
Installs and configures all monitoring components on the Fedora game host:
- Creates `/var/lib/node_exporter/textfile_collector`
- Installs `game-host/daemon-ssh-metrics.sh` to `/usr/local/bin/daemon-ssh-metrics.sh`
- Installs and enables `daemon-ssh-metrics.service` and `daemon-ssh-metrics.timer` (runs every 5s)
- Starts `node-exporter` and `cadvisor` via either:
  - `--monitoring-ip <IP> [--bind-ip <IP>]` (delegates to `expose-metrics.sh`)
  - `--local` (binds to `127.0.0.1` only)
  - `--skip-exporters` (only sets up the SSH collector & timer)

### `expose-metrics.sh`
```bash
sudo ./expose-metrics.sh <ARCH_IP> [BIND_IP]
```
Recreates `node-exporter` (`:9100`) and `cadvisor` (`:8080`) bound to `BIND_IP` (auto-detected from the route to `ARCH_IP` if omitted, or `0.0.0.0` for all interfaces), and restricts inbound access on both ports to `ARCH_IP` only via `firewalld` rich rules (`9100`) and `DOCKER-USER` iptables (`8080`). Leaves `game-server` and `daemon-ssh-metrics.timer` untouched.

### `setup-monitoring.sh`
```bash
./setup-monitoring.sh --target <GAME_HOST_IP>   # Two-host bridge mode
./setup-monitoring.sh --local                   # Single-host mode
```
Writes `prometheus/prometheus.yml` (5s scrape/evaluation interval), ensures external volumes `prometheus-data` and `grafana-data` exist, checks exporter connectivity (in `--target` mode), and starts Prometheus + Grafana with Docker Compose. Pass `--no-up` to prepare configs and volumes without starting containers.

### `backup-monitoring.sh` & `restore-monitoring.sh`
- `./backup-monitoring.sh [OUTPUT_DIR]` — stops `prometheus` briefly for a consistent TSDB snapshot, archives `prometheus-data` and `grafana-data` to `.tar.gz`, and restarts `prometheus`.
- `./restore-monitoring.sh <BACKUP_DIR>` — stops running `prometheus`/`grafana` containers, creates volumes if missing, and extracts the backed-up archives into `prometheus-data` and `grafana-data`.

---

## Provisioned Grafana Dashboard & Metrics

The dashboard **The Daemon — Infrastructure & Game Server** (`grafana/dashboards/the-daemon.json`) is provisioned automatically into folder **`The Daemon`** with a 5s refresh rate and `Last 15 minutes` default range:

| Panel | PromQL |
| --- | --- |
| **Established SSH Connections** | `daemon_ssh_established_connections{container="game-server"}` |
| **Game-Server CPU (% of 3-core quota)** | `100 * rate(container_cpu_usage_seconds_total{name="game-server"}[1m]) / 3` |
| **CPU Throttling (% of CFS periods)** | `100 * rate(container_cpu_cfs_throttled_periods_total{name="game-server"}[1m]) / rate(container_cpu_cfs_periods_total{name="game-server"}[1m])` |
| **Game-Server Memory (MiB)** | `container_memory_working_set_bytes{name="game-server"} / 1024^2` |
| **Memory Limit Utilization (%)** | `100 * container_memory_working_set_bytes{name="game-server"} / container_spec_memory_limit_bytes{name="game-server"}` |
| **Network RX** | `sum(rate(container_network_receive_bytes_total{name="game-server"}[1m]))` |
| **Network TX** | `sum(rate(container_network_transmit_bytes_total{name="game-server"}[1m]))` |
| **Host CPU (%)** | `100 * (1 - avg(rate(node_cpu_seconds_total{mode="idle"}[1m])))` |
| **Host Memory (GiB)** | `(node_memory_MemTotal_bytes - node_memory_MemAvailable_bytes) / 1024^3` |

> **SSH Metric Caveat:** `daemon_ssh_established_connections` counts established TCP connections to container port `22`, not strictly unique authenticated players (SSH supports multiplexed channels over one connection, and connections can exist prior to authentication). Because of Docker bridge proxying, container SSH logs may show `172.17.0.1` as the peer address.

---

## Provisioned Alert Rules

Alert rules are provisioned via `grafana/provisioning/alerting/alerts.yml` under folder **`The Daemon`**, evaluation group **`daemon-health`** (`30s` interval):

1. **Monitoring Exporter Down** — `up{job=~"node-exporter|cadvisor"} < 1` for `1m` (`NoData` → `Alerting`)
2. **Game Server High CPU** — `100 * rate(container_cpu_usage_seconds_total{name="game-server"}[1m]) / 3 > 85` for `5m`
3. **Game Server High Memory** — `100 * container_memory_working_set_bytes{name="game-server"} / container_spec_memory_limit_bytes{name="game-server"} > 80` for `5m`
4. **Game Server CPU Throttling** — `100 * rate(container_cpu_cfs_throttled_periods_total{name="game-server"}[1m]) / rate(container_cpu_cfs_periods_total{name="game-server"}[1m]) > 20` for `5m`
5. **Game Server Container Down** — `(count(container_last_seen{name="game-server"}) or vector(0)) < 1` for `1m` (`NoData` → `Alerting`)

To enable email notifications via the `daemon-admin` contact point, copy `grafana/provisioning/alerting/contact-points.yml.example` to `grafana/provisioning/alerting/contact-points.yml`, set your recipient email, and add `GF_SMTP_*` environment variables to the `grafana` service in `docker-compose.yml`.

---

## Verification & Troubleshooting

- **On Host A (check SSH metric collector & exporters):**
  ```bash
  systemctl status daemon-ssh-metrics.timer
  cat /var/lib/node_exporter/textfile_collector/daemon_ssh.prom
  docker ps --filter name=node-exporter --filter name=cadvisor
  sudo firewall-cmd --list-rich-rules
  sudo iptables -S DOCKER-USER
  ```
- **From Host B (test exporter reachability before/after opening firewall):**
  ```bash
  curl -sf http://<GAME_HOST_IP>:9100/metrics | grep daemon_ssh_established_connections
  curl -sf http://<GAME_HOST_IP>:8080/metrics | head -n 20
  ```
- **Check Prometheus & Grafana logs on Host B:**
  ```bash
  docker compose logs -f prometheus grafana
  ```
- **Reload Prometheus config without restarting container:**
  ```bash
  curl -X POST http://localhost:9090/-/reload
  ```

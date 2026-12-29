# the-daemon-monitoring-migration-context

# The Daemon — Monitoring Migration Context

**Last updated:** 18 November 2026

**Purpose:** Upload this file in a future chat and say: “Continue The
Daemon monitoring migration from this context. Resume at Stage 1 and do
not repeat completed work.”

## 1. Project context

The Daemon is a Fedora-based, Dockerized SSH Linux wargame. Players
connect over SSH, explore a virtual Linux environment and solve
challenges. The target is approximately 150 concurrent players.

A previous event suffered Wi-Fi/router overload, 1–2 second
command-response delays and unexpected SSH disconnects. The current work
is infrastructure reliability: monitoring, load testing, network
capacity and later connection admission/queuing.

### Game host facts

- Fedora host, Docker 29.9.3, cgroup v2.
- Docker container: `game-server`.
- Host TCP port `2222` maps to container SSH port `22`.
- OpenSSH runs as the container’s main process; no systemd inside the
container.
- SQLite is used for player progress/leaderboard.
- Container limits observed: 3 CPU cores (`NanoCpus=3000000000`), 6
GiB RAM (`6442450944` bytes), PIDs limit 9000.
- SSH settings include:
    
    ```
    MaxStartups 50:30:100
    MaxSessions 10
    ```
    
- `MaxStartups` controls unauthenticated/in-progress connections, not
authenticated player count.
- The container bridge IP may change after recreation; don’t assume
old IPs.
- Historical host hardware: Intel i5-12450HX, 12 logical CPUs
reported, 8 physical cores reported, 11 GiB RAM, root filesystem 117
GiB with about 106 GiB free at the time. Recheck before planning.

## 2. Monitoring currently installed on the game host

The monitoring stack is currently on the **same Fedora host** as
`game-server`.

| Component | Current placement | Purpose |
| --- | --- | --- |
| game-server | Game host | SSH wargame |
| Node Exporter | Game host, Docker | Host metrics |
| cAdvisor | Game host, Docker | Container/cgroup metrics |
| Prometheus | Game host, Docker | Scraping and time-series storage |
| Grafana | Game host, Docker | Dashboards and alerting |
| SSH metric script | Game host | Custom established-SSH metric |

Current localhost endpoints: - Node Exporter: `127.0.0.1:9100` -
cAdvisor: `127.0.0.1:8080` - Prometheus: `127.0.0.1:9090` - Grafana:
`127.0.0.1:3000`

Prometheus persistent volume: `prometheus-data`

Grafana persistent volume: `grafana-data`

Prometheus config at `~/daemon-monitoring/prometheus/prometheus.yml`:

```yaml
global:
scrape_interval: 5s
evaluation_interval: 5s

scrape_configs:
-job_name:"node-exporter"
static_configs:
-targets:["127.0.0.1:9100"]
-job_name:"cadvisor"
static_configs:
-targets:["127.0.0.1:8080"]
```

Both targets were verified UP. Grafana’s Prometheus data source
currently uses `http://127.0.0.1:9090`.

Approximate monitoring resource use observed: - Grafana: ~517.5 MiB
RAM, ~197 PIDs - Prometheus: ~169.7 MiB RAM, ~18 PIDs - cAdvisor:
~152.5 MiB RAM, ~23 PIDs - Node Exporter: ~10.65 MiB RAM, ~6 PIDs

This resource overhead is one reason to move Prometheus and Grafana off
the game host.

## 3. Custom SSH metric collector — already working

Script: `/usr/local/bin/daemon-ssh-metrics.sh`

```bash
#!/usr/bin/env bash
set -euo pipefail

OUT_DIR="/var/lib/node_exporter/textfile_collector"
OUTPUT="$OUT_DIR/daemon_ssh.prom"

TMP=$(mktemp "$OUT_DIR/daemon_ssh.prom.XXXXXX")
trap 'rm -f "$TMP"' EXIT

COUNT=$(docker exec game-server \
    ss -Htn state established '( sport = :22 )' | wc -l)

cat > "$TMP" <<EOF
# HELP daemon_ssh_established_connections Established TCP connections to the game-server SSH port.
# TYPE daemon_ssh_established_connections gauge
daemon_ssh_established_connections{container="game-server"}$COUNT
EOF

chmod 644 "$TMP"
mv "$TMP" "$OUTPUT"
trap - EXIT
```

Textfile directory on host: `/var/lib/node_exporter/textfile_collector`

Node Exporter is configured with:
`--collector.textfile.directory=/textfile_collector`

The host directory is mounted read-only at `/textfile_collector` in Node
Exporter.

systemd oneshot service
`/etc/systemd/system/daemon-ssh-metrics.service`:

```
[Unit]
Description=Collect The Daemon SSH connection metrics
After=docker.service
Requires=docker.service

[Service]
Type=oneshot
ExecStart=/usr/local/bin/daemon-ssh-metrics.sh
```

systemd timer `/etc/systemd/system/daemon-ssh-metrics.timer`:

```
[Unit]
Description=Run The Daemon SSH metrics collector periodically

[Timer]
OnBootSec=10s
OnUnitActiveSec=5s
AccuracySec=1s
Unit=daemon-ssh-metrics.service

[Install]
WantedBy=timers.target
```

Enabled with:

```bash
sudo systemctl daemon-reload
sudo systemctl enable --now daemon-ssh-metrics.timer
```

The oneshot service becoming inactive after a successful run is normal;
the timer runs it every five seconds.

**Metric caveat:** `daemon_ssh_established_connections` counts
established TCP connections to container port 22. It is not an exact
authenticated-player count. SSH can multiplex channels over one TCP
connection; connections can exist before authentication. Docker
bridge/proxying caused container SSH logs to show peers as `172.17.0.1`,
so don’t treat that as each player’s physical IP.

## 4. Grafana panels already created

PromQL:

**Host CPU**

```
100 * (1 - avg(rate(node_cpu_seconds_total{mode="idle"}[1m])))
```

**Host memory GiB**

```
(node_memory_MemTotal_bytes - node_memory_MemAvailable_bytes) / 1024^3
```

**Game-server CPU (% of 3-core quota)**

```
100 * rate(container_cpu_usage_seconds_total{name="game-server"}[1m]) / 3
```

**Game-server memory MiB**

```
container_memory_working_set_bytes{name="game-server"} / 1024^2
```

**Network RX**

```
sum(rate(container_network_receive_bytes_total{name="game-server"}[1m]))
```

**Network TX**

```
sum(rate(container_network_transmit_bytes_total{name="game-server"}[1m]))
```

**CPU throttling (% of CFS periods throttled)**

```
100 * rate(container_cpu_cfs_throttled_periods_total{name="game-server"}[1m]) / rate(container_cpu_cfs_periods_total{name="game-server"}[1m])
```

This is the percentage of CFS scheduling periods that experienced
throttling, not percentage of CPU capacity lost.

**Memory limit utilization**

```
100 * container_memory_working_set_bytes{name="game-server"} / container_spec_memory_limit_bytes{name="game-server"}
```

**Established SSH connections**

```
daemon_ssh_established_connections{container="game-server"}
```

Use Grafana time range Last 15 minutes or Last 1 hour for tests.

## 5. Grafana alerts already configured

Folder: `The Daemon`

Evaluation group: `daemon-health`

Evaluation interval: 30 seconds

Contact point: `daemon-admin`

SMTP delivery was not conclusively verified.

1. Monitoring Exporter Down:
    
    ```
    up{job=~"node-exporter|cadvisor"}
    ```
    
    Below 1, pending 1 minute.
    
2. Game Server High CPU:
    
    ```
    100 * rate(container_cpu_usage_seconds_total{name="game-server"}[1m]) / 3
    ```
    
    Above 85, pending 5 minutes.
    
3. Game Server High Memory:
    
    ```
    100 * container_memory_working_set_bytes{name="game-server"} / container_spec_memory_limit_bytes{name="game-server"}
    ```
    
    Above 80, pending 5 minutes.
    
4. Game Server CPU Throttling:
    
    ```
    100 * rate(container_cpu_cfs_throttled_periods_total{name="game-server"}[1m]) / rate(container_cpu_cfs_periods_total{name="game-server"}[1m])
    ```
    
    Above 20, pending 5 minutes.
    
5. Game Server Container Down:
    
    ```
    count(container_last_seen{name="game-server"}) or vector(0)
    ```
    
    Below 1, pending 1 minute.
    

The user stopped/restarted the game container and confirmed the
container-down alert worked after refreshing Grafana. `or vector(0)`
fixed an earlier NoData behavior. cAdvisor failure can also make
container metrics disappear, so retain the exporter-down alert.

## 6. Load tests already completed

Existing Python test script: `daemon-loadtest.py`

Example:

```bash
python daemon-loadtest.py --players 50 --duration 60
```

Test characteristics: - Target: `127.0.0.1:2222` - 60-second duration -
2-second command interval - No delay between SSH login attempts
(simultaneous burst) - SSH key authentication used for benchmark -
Reports include `players.csv` and `docker_samples.csv` - Workload uses
persistent SSH sessions and lightweight Linux commands. - It does
**not** fully reproduce gameplay, filesystem-heavy work or
SQLite/database writes.

### Results

| Metric | 25 players | 50 players | 75 players |
| --- | --- | --- | --- |
| Successful connections | 25 | 50 | 61 |
| Failed connections | 0 | 0 | 14 |
| Detected disconnections | 0 | 0 | 0 |
| Successful commands | 750 | 1,500 | 1,830 |
| Failed/timed-out commands | 0 | 0 | 0 |
| Average latency | 24.26 ms | 33.05 ms | 36.92 ms |
| P50 | 20.54 ms | 20.60 ms | 20.55 ms |
| P95 | 40.54 ms | 85.39 ms | 102.26 ms |
| P99 | 125.68 ms | 390.51 ms | 383.72 ms |
| Maximum | 246.22 ms | 600.40 ms | 864.25 ms |

### 25-player test

- 25/25 connected; 0 failed; 0 detected disconnects.
- 750 commands succeeded; 100% command success.
- Average 24.26 ms; P50 20.54 ms; P95 40.54 ms; P99 125.68 ms; max
246.22 ms.

### 50-player test

- 50/50 connected; 0 failed; 0 detected disconnects.
- 1,500 commands succeeded; 100% command success.
- Average 33.05 ms; P50 20.60 ms; P95 85.39 ms; P99 390.51 ms; max
600.40 ms.

### 75-player test

- 61/75 connected; 14 failed; 0 detected disconnects among established
sessions.
- 1,830 commands succeeded; 100% command success among connected
sessions.
- Average 36.92 ms; P50 20.55 ms; P95 102.26 ms; P99 383.72 ms; max
864.25 ms.
- SSH setting was `MaxStartups 50:30:100`.
- The user already checked SSH logs and confirmed the 14 failures were
due to `MaxStartups` dropping unauthenticated connections. Do not
ask them to repeat this diagnosis.
- Grafana during this test showed approximately: host CPU 22%,
game-server CPU 44% of its 3-core quota, game-server memory 250 MiB,
memory limit utilization 4.03%, 61 established SSH connections,
brief CPU throttling peak around 40%.

### Agreed conclusion

- 25 and 50 simultaneous login bursts passed.
- 75 simultaneous attempts were partially rejected by `MaxStartups`.
- Established sessions had no detected disconnects and commands
succeeded.
- CPU/memory did not appear exhausted in the 75-player test.
- Tail latency rises with concurrency.
- The user decided testing is sufficient and time is limited.
- **Do not spend more time tuning MaxStartups now.** The user wants to
consider a queuing/admission-control mechanism later.
- Do not claim 150-player capacity is proven. Gameplay and SQLite
write contention have not been tested.

## 7. Monitoring migration objective — planned, not started

The user asked whether monitoring can run on a different host on the
same network. Yes.

User’s selected target: - Monitoring host: **another laptop** - OS:
**not yet identified**; user selected “Other”. Ask for exact
distribution/version when resuming. - Network: **same Wi-Fi network** as
game host. - Migration is postponed for later. Nothing has been moved
yet.

### Target architecture

**Host A — existing Fedora game-server host** - `game-server`
container and OpenSSH - Node Exporter - cAdvisor - Custom SSH metrics
script and systemd timer - Node Exporter textfile collector

**Host B — second laptop on same Wi-Fi** - Prometheus - Grafana -
Grafana alerting - Persistent Prometheus and Grafana data

Keep Node Exporter and cAdvisor on Host A because they need to monitor
Host A’s kernel, cgroups and Docker containers. Move only Prometheus and
Grafana to Host B.

Example IPs below are placeholders only: - Host A: `192.168.1.10` - Host
B: `192.168.1.20`

Do not assume these are actual addresses.

### Planned Prometheus scrape config on Host B

```yaml
global:
scrape_interval: 5s
evaluation_interval: 5s

scrape_configs:
-job_name:"game-host"
static_configs:
-targets:
-"192.168.1.10:9100"

-job_name:"game-cadvisor"
static_configs:
-targets:
-"192.168.1.10:8080"
```

### Ports and direction

| Port | Service | Direction |
| --- | --- | --- |
| TCP 9100 | Node Exporter | Host B → Host A |
| TCP 8080 | cAdvisor | Host B → Host A |
| TCP 9090 | Prometheus UI/API | Admin → Host B |
| TCP 3000 | Grafana | Admin → Host B |

Node Exporter and cAdvisor currently listen/publish on localhost only.
They must be made reachable from Host B during migration. Prefer binding
to Host A’s specific LAN IP rather than exposing on all interfaces where
practical. Firewall TCP 9100 and 8080 so only Host B’s IP can access
them. These exporter endpoints generally lack authentication; never
expose them to the public internet.

### Wi-Fi considerations

- Both laptops must be on the same LAN/subnet.
- Check that AP/client isolation is disabled.
- Reserve stable DHCP addresses for both machines, or configure stable
IPs.
- Wi-Fi is acceptable for initial migration/testing, but wired
Ethernet is preferable for event reliability.
- If Wi-Fi/router fails, Host B cannot scrape Host A.
- If Host A crashes, Host B remains alive and can report metrics
unavailable, but cannot collect metrics from a dead host.

## 8. Planned migration stages

**Stage 1 — Network discovery** 1. On Host A:
`bash    hostname -I    ip route` 2. On Host B:
`bash    hostname -I    ip route` 3. Record actual LAN IPs, subnet and
gateway. 4. Test: `bash    ping -c 4 <GAME_HOST_IP>` 5. Check AP/client
isolation and reserve stable DHCP addresses. 6. From Host B, test
exporter ports:
`bash    nc -vz <GAME_HOST_IP> 9100    nc -vz <GAME_HOST_IP> 8080` These
may fail before exporter bindings/firewall are changed; that is
expected.

**Stage 2 — Prepare Host B** 1. Ask/confirm exact OS distribution and
version. 2. Check/install Docker Engine and Compose support appropriate
to that OS. 3. Create persistent volumes:
`bash    docker volume create prometheus-data    docker volume create grafana-data`

**Stage 3 — Back up current monitoring** Preserve: - Prometheus TSDB
historical data. - Prometheus config and any rule files. - Grafana
database, dashboards, data sources, alert rules, contact points and
settings. - Existing Docker volume names and container configuration.

For a consistent Prometheus TSDB copy, stop Prometheus before copying
its volume or use a supported snapshot approach. Verify backups. Do not
remove old containers.

**Stage 4 — Deploy Prometheus and Grafana on Host B** 1. Deploy both
with persistent volumes. 2. Restore backups. 3. Change Prometheus scrape
targets to Host A’s actual LAN IP. 4. Update Grafana’s Prometheus data
source. Do not blindly keep `127.0.0.1:9090` if Grafana and Prometheus
are in different container network namespaces. Use a shared Docker
network/service name or correct Host B endpoint. 5. Preserve dashboards
and alert rules.

**Stage 5 — Expose exporters securely on Host A** 1. Change Node
Exporter listen address from localhost to Host A’s LAN IP, e.g.:
`text    --web.listen-address=<GAME_HOST_IP>:9100` 2. Change cAdvisor
port publication from: `text    127.0.0.1:8080:8080` to a LAN-reachable
binding, preferably: `text    <GAME_HOST_IP>:8080:8080` 3. Configure
Fedora firewall to allow TCP 9100 and 8080 only from Host B’s IP. 4.
Keep custom SSH metric script/timer on Host A. 5. From Host B verify:
`bash    curl http://<GAME_HOST_IP>:9100/metrics    curl http://<GAME_HOST_IP>:8080/metrics`

**Stage 6 — Verify and cut over** 1. Prometheus targets UP. 2. Host
and container metrics updating. 3. `daemon_ssh_established_connections`
present. 4. Grafana dashboards working. 5. Alert rules/contact points
restored. 6. Stop/restart game container and verify container-down
alert. 7. Confirm historical data is present if migrated. 8. Only after
verification, stop/disable old Prometheus and Grafana on Host A. 9. Keep
backups until the new monitoring stack is stable.

Important: simply changing scrape targets does not migrate historical
Prometheus TSDB data. Back up and restore it if historical graphs
matter.

## 9. What is complete vs pending

### Complete

- Monitoring stack installed on game host.
- Prometheus scrapes Node Exporter and cAdvisor.
- Grafana dashboards created.
- Custom SSH metric and systemd timer working.
- Five Grafana alert rules configured; container-down test performed.
- SSH key authentication for benchmark verified.
- 25-player and 50-player load tests passed.
- 75-player failure diagnosed as `MaxStartups` drops.
- Decision: no more `MaxStartups` tuning now; consider queuing later.
- Decision: move Prometheus/Grafana to second laptop on same Wi-Fi.

### Pending

- Monitoring migration has not started.
- Exact OS of second laptop unknown.
- Actual LAN IP addresses unknown.
- Exporters still localhost-bound.
- No monitoring backup made for migration yet.
- No Prometheus/Grafana deployment on Host B.
- No 150-player capacity proof.
- No realistic gameplay/SQLite write-load test.
- Network/AP planning and login queuing are later work.

## 10. Instructions for the next ChatGPT conversation

When this document is uploaded:

1. Recognize this is the ongoing **The Daemon** infrastructure project.
2. Do not ask the user to repeat setup details or test results recorded
here.
3. Do not repeat completed monitoring installation or load tests.
4. The immediate task is **monitoring migration Stage 1 — Network
discovery**.
5. Ask for the exact OS/distribution/version of the second laptop if
still unknown.
6. Guide the user one stage at a time; do not dump all commands for
every stage at once.
7. Do not stop/delete old Prometheus or Grafana until the new host is
verified.
8. Restrict exporter access to Host B’s IP; never expose endpoints
publicly.
9. Be direct and technical; explain what each command verifies.
10. The user wants to move quickly and has limited time. Avoid
unnecessary tuning experiments.
11. Keep login queuing/admission control for a later phase.

## 11. Quick resume prompt

> Continue my **The Daemon** infrastructure project using this context
document. Monitoring is already installed on the Fedora game-server
host and baseline load testing is complete. I want to move Prometheus
and Grafana to a second laptop on the same Wi-Fi, while keeping Node
Exporter, cAdvisor and the custom SSH metric collector on the game
host. Migration has not started. Resume at **Stage 1 — Network
discovery**, ask for the second laptop’s exact OS if needed, and guide
me one stage at a time. Preserve the old monitoring stack until the
new one is verified. Do not repeat completed work.
>
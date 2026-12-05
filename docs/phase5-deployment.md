# Phase 5: Deployment & Monitoring

Goal: Deploy the platform on a cloud VM with reliability, monitoring, and minimal cost.

Duration: 1 week

Implementation Details

1. VM Setup

Provider: Hetzner CX41 (4 vCPU, 16 GB RAM, 160 GB SSD, €10.59/month)
OS: Ubuntu 22.04 LTS
Software: Docker Engine, Docker Compose, Caddy (reverse proxy).

Provisioning via shell script:

```bash
# install-docker.sh + docker-compose.yml
```

2. Application Deployment

docker-compose.yml:

```yaml
version: '3.8'
services:
  api:
    build: ./api
    ports:
      - '3000:3000'
    environment:
      - ENCRYPTION_KEY=${ENCRYPTION_KEY}
    volumes:
      - /var/run/docker.sock:/var/run/docker.sock
      - user_data:/user-home
    restart: unless-stopped
  frontend:
    build: ./frontend
    ports:
      - '8080:80'
    restart: unless-stopped
volumes:
  user_data:
```

**Network-policy environment variables (optional).** A session profile's
`network_policy` maps to the runner container's network access:

- `full` — the dedicated non-internal runner network (`CLOUD_AGENTS_FULL_NETWORK`, `cloud-agents-runner-full`; never the shared default bridge since #1374), full egress; **an explicit per-profile opt-in**
  (a session with no profile gets `CLOUD_AGENTS_DEFAULT_NETWORK_POLICY`, `restricted`
  unless set; see `docs/egress-policy.md`). This network
  doesn't use Docker's embedded DNS (only a user-defined network gets that) —
  it copies the DAEMON HOST's own `/etc/resolv.conf`, so a host whose
  resolver is a loopback stub (e.g. `systemd-resolved`'s 127.0.0.53) leaves
  containers unable to resolve external hosts. `runnerDnsServers`
  (`src/network_policy.l`) pins explicit DNS servers on every `full`-policy
  container to sidestep this — Cloudflare's `1.1.1.1`/`1.0.0.1` by default,
  overridable (or disable-able via `off`, the right choice for a host with
  a working custom/corporate/split-horizon resolver this override would
  otherwise shadow) with **`CLOUD_AGENTS_RUNNER_DNS`** (comma-separated;
  surrounding whitespace around each entry is trimmed). Never applies to
  `restricted`/`none` below — a named network already has its own DNS story.
- `none` — fully isolated, no network.
- `restricted` — joins the Docker network named by **`CLOUD_AGENTS_RESTRICTED_NETWORK`**
  (an `--internal` network with an allowlisting egress proxy as its only route out;
  the compose files in `deploy/` create both). **If this variable is unset, `restricted` fails closed to full isolation
  (`none`)** rather than silently granting full egress — so a `restricted`
  session with no egress network configured will have no network at all (its
  `git clone` will fail). Set `CLOUD_AGENTS_RESTRICTED_NETWORK` before relying on
  the `restricted` policy. `CLOUD_AGENTS_EGRESS_PROXY`, if set, additionally
  passes `HTTP(S)_PROXY` vars into `restricted` containers as a convenience for
  proxy-aware clients (advisory only — the network mode above is the actual
  enforcement).

3. Reverse Proxy & TLS

Caddyfile:

```
agent.example.com {
    reverse_proxy frontend:8080
    handle /api/* {
        reverse_proxy api:3000
    }
}
```

TLS is automatic via Let’s Encrypt.

4. Monitoring & Logging

· Container logs: Docker json-file driver with log rotation.
· API server logs: stdout, captured by Docker.
· Health check: /api/health endpoint that checks Docker connectivity.
· Uptime monitoring: UptimeRobot or Healthchecks.io (free tier).

5. Backup Strategy

Nightly script to back up user credential volume:

```bash
docker run --rm -v user_data:/data alpine tar czf /backup/user-home.tar.gz -C /data .
```

Copy off-server or use Hetzner Volume snapshots (€0.01/GB/month).

6. Cost Analysis

Item Monthly Cost
Hetzner CX41 €10.59
Backup snapshots (50 GB) ~€0.50
Domain name ~€1.00
Total ~€12.09

No API credits used. Unlimited sessions.

7. Constraints

· Single VM = single point of failure; acceptable for personal tool.
· Disk space: prune old workspace volumes if needed.
· Optional: IP whitelist or VPN for extra security.

Rejected Alternatives

· Serverless (AWS Fargate): More expensive, complex networking.
· Kubernetes (k3s): Overkill, higher resource overhead.

Deliverables

· Deployed platform accessible via HTTPS.
· Basic monitoring and alerting.
· Backup script.
· Maintenance runbook.

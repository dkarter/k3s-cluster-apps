# K3S Cluster Apps

Repository for managing apps on my Raspberry Pi K3s bare metal cluster using GitOps with ArgoCD.

## Installation & Setup

### Prerequisites

- Access to a K3s cluster with `kubectl` configured
- [mise](https://mise.jdx.dev/) installed for tool management

### Setup

1. **Clone the repository:**

   ```bash
   git clone https://github.com/dkarter/k3s-cluster-apps.git
   cd k3s-cluster-apps
   ```

1. **Install required tools using mise:**

   ```bash
   mise install
   ```

## Applications

### Infrastructure & Core Services

- **ArgoCD** - GitOps continuous delivery tool managing all applications
- **External Secrets** - Integrates with 1Password Connect for secure secret management
- **Longhorn** - Distributed block storage system for persistent volumes
- **Cert Manager** - Automatic TLS certificate provisioning and management
- **CNPG** - Cloud Native PostgreSQL operator for database management

### Media Management

- **Sonarr** - TV series collection manager and PVR
- **Radarr** - Movie collection manager and PVR
- **Bazarr** - Subtitle management for Sonarr and Radarr
- **Prowlarr** - Indexer manager for Sonarr and Radarr
- **Jellyfin** - Free media server for streaming movies and TV shows
- **Jellyseerr** - Request management and media discovery tool
- **SABnzbd** - Usenet newsreader and downloader
- **Browsarr** - Web browser interface for media management
- **Pinchflat** - YouTube channel archiver and downloader

### Monitoring & Observability

- **Monitoring Stack** - Grafana and Prometheus for metrics and dashboards
- **Uptime Kuma** - Uptime monitoring and status page

### Productivity & Tools

- **Homepage** - Customizable dashboard for accessing all services
- **Linkding** - Bookmark manager with tagging and search
- **Memos** - Lightweight note-taking and memo service
- **FreshRSS** - RSS/Atom feed aggregator and reader
- **Livebook** - Interactive notebooks for Elixir development
- **n8n** - Workflow automation platform
- **Paperless** - Document management system with OCR
- **Changedetection.io** - Website change monitoring and notifications

### Network & Security

- **AdGuard Home** - Network-wide ad blocker and DNS server
- **WG Easy** - Simple WireGuard VPN server management

## Usage

This repository uses [Task](https://taskfile.dev/) for common operations:

```bash
# List all available tasks
task

# Open ArgoCD web interface
task argo:open

# Open Longhorn web interface
task longhorn:open

# Scale down/up all media services (useful for maintenance)
task media:scale_down
task media:scale_up

# List and manage GitHub PRs
task gh:prs:list
task gh:automerge:renovate
```

## Staging

The **Staging** PR check creates a throwaway K3s cluster on a GitHub Actions
arm64 runner, like the Pis. Argo CD reads the PR commit and checks whether
changed apps become Synced and Healthy. A failed app check prints unhealthy
resources, events and pod logs, and uploads details as `staging-diagnostics`.
The check reports results on the PR; make **Deploy changed apps** required in
GitHub before relying on staging to block merges.

Staging stands in for what only production has:

- 1Password: a fake secret store fills every field with the same dummy
  value. Fields that need another format have overrides in
  `staging/staging.sh`.
- Longhorn and the NAS: volumes live on the node's disk under the same
  storage class names, and `staging/fixtures/media/` stubs the media volumes.
- MetalLB: staging installs its CRDs but uses K3s's built-in load balancer.
  It does not allocate addresses from the MetalLB pools.

Apps that need real credentials or hardware, such as Tailscale, Cloudflare
Tunnel and Longhorn, are only rendered by Argo CD, not deployed. The list and
the reason for each is `RENDER_ONLY` in `staging/staging.sh`. A fresh run
catches startup and manifest failures, but can't validate upgrades against
existing data, secret contents in 1Password, NAS access, VPN connectivity,
or Pi-specific hardware. Deleted apps and production pruning are outside the
check. The check warns about changes to standalone Jobs under `apps/media/jobs/`
without deploying them.

Run it locally with Docker, Bash 4.4+ and the mise tools. Argo CD pulls Git
sources from GitHub in this mode, so push your branch first. Delete the local
cluster between runs when you want a clean install.

```bash
task staging:test -- linkding radarr   # deploy these apps
task staging:test -- --changed origin/main
task staging:down
```

In an **Amp orb**, test your working tree without pushing:

```bash
staging/orb.sh test linkding
staging/orb.sh test --changed origin/main
staging/orb.sh down
```

The orb command starts Docker on demand and gives Argo CD a temporary snapshot
of tracked files, including uncommitted changes. For new files, use `git add -N`
or stage them first. The snapshot service is private to the Docker network and
stops when the command ends. The cluster stays available for inspection until
you delete it. The orb uses its native architecture; the PR check covers arm64.

Repeat orb runs reuse the platform when its bootstrap inputs match and its
controllers and core CRDs are ready. Each run still deploys the selected apps
from the latest snapshot. Use `staging/orb.sh down` before testing a clean install.

Staging pins `rancher/k3s:v1.31.4-k3s1` to match the production API server
(`k3s0`) and the worker it models (`k3s2`). Only `k3s6` runs `v1.31.5+k3s1`.
Update the pin after production upgrades and keep `kubectl` within one minor
version of the API server.

Staging starts with one embedded etcd server like production. To test a target
image, set `STAGING_K3S_IMAGE` and use a new `STAGING_CLUSTER` name or run
`staging/orb.sh down` first. A fresh install tests app compatibility only.
For an in-place upgrade or HA rehearsal, start from the default cluster and
preserve its state while upgrading nodes or joining additional servers.

## TODO

- [x] move onepassword-connect to be managed by ArgoCD
- [ ] Setup more apps:
  - [ ] SpeedTestExporter
  - [ ] GlueTun
    - [ ] look into this https://github.com/thavlik/vpn-operator
    - [ ] Route FreshRSS + Arr
- [ ] Set up a backup from longhorn using a NAS + [MinIO](https://min.io/)
  - find out if possible to automate this in the pvc provisioning
- [ ] add redundancy to adguard - can't use the same app due to potential pvc corruption
- [ ] finish adding exportarr to all media services
- [ ] add additional observability
- [ ] look into setting up Tailscale operator

## Maybe

- Add MinIO operator https://github.com/minio/operator
- automate UptimeKuma service discovery
- automate prometheus service discovery

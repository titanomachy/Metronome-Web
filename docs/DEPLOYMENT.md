# Deploy Metronome Web on Linux

Run one instance under a dedicated service account, with Caddy terminating TLS.
The server and scheduler share one dispatcher and one SQLite connection. Jobs
execute trusted shell commands as the service account, so grant that account
only the filesystem and network access its jobs need.

For inventory management, quiet hours, alert testing and workflow replay,
see the [operations guide](OPERATIONS.md).

## Build and stage the release

Build with Nim 2.2.10+, a C compiler, Node.js, npm, and curl. The CSS build
downloads the standalone Tailwind CLI for the build host (glibc Linux on ARM64
or x86-64) on first use. Runtime hosts need `getent`, OpenSSL, and system CA
certificates for webhook delivery. Email channels also require `curl` with
SMTP and TLS support on the service host. Node.js and Nim are only build/test
dependencies. From the repository root:

```sh
nimble install -d
npm ci
npm run build:css
nimble build -d:release
```

Stage `build/metronome_web`, `public/`, and the runtime npm packages
(`node_modules/htmx.org`, `node_modules/echarts`, `node_modules/zrender`,
`node_modules/tslib`) under `/opt/metronome-web` with the same relative paths.
Keep the deployed code/assets owned by root and readable by the service account.
The service's working directory is essential: static paths are relative to it.
SQLite is compiled into the binary. No external database service is needed.

Create the account and directories before installing the service:

```sh
sudo useradd --system --home-dir /var/lib/metronome-web --shell /usr/sbin/nologin metronome
sudo install -d -o metronome -g metronome -m 0700 /var/lib/metronome-web
sudo install -d -o root -g metronome -m 0750 /etc/metronome-web
```

Create `/var/lib/metronome-web/metronome.cfg`, owned by `metronome:metronome`
with mode `0600`. The writable configuration location lets the admin Config
page save atomic changes for restart:

```ini
[server]
host = "127.0.0.1"
port = "8080"
debug = "false"

[database]
path = "/var/lib/metronome-web/metronome.db"
history_days = "7"
history_rows = "10000"

[auth]
file = "/etc/metronome-web/auth.cfg"

[runtime]
max_concurrent_commands = "8"
max_queue_size = "64"
```

To align displayed times and local schedules, set `timezone = "Europe/Amsterdam"`
under `[server]` or choose another IANA timezone for the site. Restart the
service after changing this setting. If omitted, the dashboard displays UTC
and local schedules and quiet hours use the host timezone. Check for
`METRONOME_TIMEZONE` or `--timezone` overrides if the active setting differs
from the file. The coordinator has its own schedule timezone.

Create `/etc/metronome-web/auth.cfg` with at least one named account. Generate
its hash interactively using `./build/metronome_web --hash-password`:

```ini
[alice]
role = "admin"
password_hash = "<paste the complete generated scrypt hash>"
```

Set the account file's ownership to `root:metronome` and mode to `0640`. The
service checks it exists before starting; malformed account data fails startup.
The unit fixes loopback, port 8080, production mode and the auth path through
environment overrides, so those Config page fields require editing the unit.

If using stored secrets, generate a persistent 32-byte key as 64 hex characters
into `/var/lib/metronome-web/secret.key`, owned by `metronome` with mode `0600`.
Set `[secrets] key_file = "/var/lib/metronome-web/secret.key"` in the config.
Never regenerate that key during deployments: existing ciphertext requires it.

## Start the service and TLS proxy

The supplied [systemd unit](systemd/metronome-web.service.example) starts the
binary in `build/`, uses `Restart=always`, and sends SIGTERM to the server first.
The server drains/cancels its jobs and closes SQLite; after 30 seconds systemd
kills any remaining service processes. `UMask=0077` protects new state files and
`NoNewPrivileges=true` applies to the server and its commands. The unit does not
restrict job filesystem access beyond the service account's permissions.

```sh
sudo install -m 0644 docs/systemd/metronome-web.service.example /etc/systemd/system/metronome-web.service
sudo systemd-analyze verify /etc/systemd/system/metronome-web.service
sudo systemctl daemon-reload
sudo systemctl enable --now metronome-web
curl --fail http://127.0.0.1:8080/healthz
sudo journalctl -u metronome-web -f
```

Copy the [Caddy site block](caddy/Caddyfile.example) into your Caddyfile, replace
`scheduler.example.com`, point DNS to the host, and permit ports 80/443. Keep the
HTTP application listener on loopback. Caddy manages certificates, preserves
the public Host, and overwrites `X-Forwarded-Proto` so the application can check
origins and set secure cookies. Validate before reloading:

```sh
sudo caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile
sudo systemctl reload caddy
```

Sign in at `https://scheduler.example.com`. `/healthz` exposes readiness only;
`/metrics` requires a browser session or a viewer-or-higher Bearer token. Never
put a shared token in a proxy config, README or service unit.

If you use email alerts, check `curl --version` on the service host for
`smtp` and, for implicit TLS, `smtps`. Configure a relay in **Notifications → Manage channels**
or supply the [SMTP environment variables](../README.md#channel-types) to
the service. A channel with its own relay uses those settings as a unit.
Verify delivery with [Test Channel](OPERATIONS.md#set-up-and-verify-alerts)
after deployment or credential rotation.

## Install the web app and update releases

On HTTPS (or localhost during development), browsers supporting PWA installation
can install **Metronome Web** through their install menu. The manifest supplies
192/512px icons and standalone display. The worker caches an explicit allowlist
of versioned static assets only. Authenticated pages, login, APIs, exports and
mutations always require a reachable server; there is no offline scheduler UI.

Before deploying changed CSS or scripts, change `public/asset-version.txt`,
rebuild assets and the binary, then deploy them together. The version is embedded
in rendered asset URLs and worker registration. The new worker precaches its
version and deletes prior Metronome static caches on activation. Existing open
pages can be reloaded to pick up the release and new authentication/CSRF cookies.
The worker script itself uses `no-store` and registration bypasses HTTP caches.

Stop the service before replacing binaries/assets or copying SQLite state.
Back up the complete state directory plus account configuration and secret key
with access permissions intact. Copy the database after shutdown/checkpointing,
or use SQLite's online backup API; copying a live `.db` without its WAL can lose
committed writes. Startup applies additive migrations transactionally. Restore
an older binary only alongside a compatible database backup; do not assume a
previous binary understands a newer schema. Test restores before relying on them.

After an upgrade, check `/healthz`, sign in, and verify a known job's ID,
history and next fire time. Check local group badges and quiet hours if used.
A definition export alone cannot restore inventory groups, history or secret
values. See [moving definitions and restoring state](OPERATIONS.md#move-definitions-or-restore-an-instance).

## Multi-site coordination and operations

Metronome Web supports optional multi-site coordination across 1 to 4 enrolled
runners (one primary and up to three secondaries) backed by an external
coordinator binary (`build/metronome_coordinator`). Standalone instances leave
`[cluster] enabled = false` and never require coordinator dependencies.

### Deployment topologies

Choose one of two supported coordinator layouts:

1. **Co-located coordinator (small 2–3 site setups)**: Run
   `metronome_coordinator` on the primary host under a dedicated account
   (`metronome-coord`) listening on `127.0.0.1:8090`, alongside the primary
   `metronome_web` on `127.0.0.1:8080`. Caddy terminates TLS on separate site
   blocks (`scheduler.example.com` and `coordinator.example.com`; see
   [Caddyfile.coordinator.example](caddy/Caddyfile.coordinator.example)).
2. **Independent coordinator (preferred when primary maintenance must not pause
   secondaries)**: Run `metronome_coordinator` + Caddy on its own small Linux VM
   with no runner workload. All runners (primary and secondaries) connect
   outbound over HTTPS (`443/tcp`) to `https://coordinator.example.com`.

Storage, TLS, and network invariants:

- **Local durable SQLite storage**: Store both `coordinator.db` and each
  runner's `metronome.db` on local SSD/NVMe ext4/xfs storage (`PRAGMA
  synchronous = FULL`, WAL). Never place SQLite files on NFS, SMB, or
  replicated network filesystems.
- **TLS trust**: Runners verify both certificate chain and hostname on every
  request and reject all HTTP redirects. Public Let's Encrypt certificates
  served by Caddy work with the host OS trust store; for a private CA, set
  `[cluster] ca_file = "/etc/metronome-web/cluster-ca.pem"`.
- **Outbound-only egress on secondaries**: Secondaries never require inbound
  ports from the primary or coordinator. Allow only outbound TCP `443` from each
  runner to the coordinator hostname.

### Build and start the coordinator

Build the optional coordinator target with the `coordinator` Nimble feature
(requires Nim 2.2.10+ and OpenSSL headers):

```sh
nimble --features:coordinator install -d
nimble buildCoordinator
```

Stage `build/metronome_coordinator` under `/opt/metronome-web/build/` (root-owned),
create its dedicated account and directories, and install the configuration and
unit files:

```sh
sudo useradd --system --home-dir /var/lib/metronome-coordinator --shell /usr/sbin/nologin metronome-coord
sudo install -d -o metronome-coord -g metronome-coord -m 0700 /var/lib/metronome-coordinator
sudo install -d -o root -g metronome-coord -m 0750 /etc/metronome-coordinator
sudo install -o root -g metronome-coord -m 0640 coordinator.toml.example /etc/metronome-coordinator/coordinator.toml
sudo install -m 0644 docs/systemd/metronome-coordinator.service.example /etc/systemd/system/metronome-coordinator.service
```

Edit `/etc/metronome-coordinator/coordinator.toml` to set your immutable
`cluster-id` (for example `prod-eu`), `database-path`, and `timezone` (default
`UTC`). Mint separate capability tokens once (only SHA-256 digests are stored
in SQLite; save each plaintext token in a root-only vault or `0600` secret file):

```sh
ENROLL_TOKEN=$(sudo -u metronome-coord /opt/metronome-web/build/metronome_coordinator \
  --config-file=/etc/metronome-coordinator/coordinator.toml --issue-capability=enroll)
PUBLISH_TOKEN=$(sudo -u metronome-coord /opt/metronome-web/build/metronome_coordinator \
  --config-file=/etc/metronome-coordinator/coordinator.toml --issue-capability=publish)
RECONCILE_TOKEN=$(sudo -u metronome-coord /opt/metronome-web/build/metronome_coordinator \
  --config-file=/etc/metronome-coordinator/coordinator.toml --issue-capability=reconcile)
```

Start the coordinator and Caddy:

```sh
sudo systemctl daemon-reload
sudo systemctl enable --now metronome-coordinator
curl --fail http://127.0.0.1:8090/healthz
```

### Two-runner setup walkthrough (`primary-eu` + `secondary-home`)

1. **Enroll the primary and first secondary** against Caddy's HTTPS endpoint
   using `ENROLL_TOKEN` (save each returned `credential.token` into a `0600`
   file on its target host):

   ```sh
   curl -fsS -X POST https://coordinator.example.com/api/v1/runners \
     -H "X-Cluster-Id: prod-eu" \
     -H "Authorization: Bearer ${ENROLL_TOKEN}" \
     -H "Content-Type: application/json" \
     -d '{"runnerId":"primary-eu","name":"Primary VPS","role":"primary"}'

   curl -fsS -X POST https://coordinator.example.com/api/v1/runners \
     -H "X-Cluster-Id: prod-eu" \
     -H "Authorization: Bearer ${ENROLL_TOKEN}" \
     -H "Content-Type: application/json" \
     -d '{"runnerId":"secondary-home","name":"Home Lab","role":"secondary"}'
   ```

2. **Configure `[cluster]` on the primary** (`/var/lib/metronome-web/metronome.cfg`,
   token files mode `0600` owned by `metronome:metronome`):

   ```ini
   [cluster]
   enabled = true
   cluster_id = "prod-eu"
   role = "primary"
   runner_id = "primary-eu"
   coordinator_url = "https://coordinator.example.com"
   runner_token_file = "/var/lib/metronome-web/runner.token"
   publish_token_file = "/var/lib/metronome-web/publish.token"
   poll_interval_ms = 2000
   max_backoff_ms = 30000
   dispatch_window_seconds = 30
   ```

3. **Configure `[cluster]` on the secondary** (no `publish_token_file` needed):

   ```ini
   [cluster]
   enabled = true
   cluster_id = "prod-eu"
   role = "secondary"
   runner_id = "secondary-home"
   coordinator_url = "https://coordinator.example.com"
   runner_token_file = "/var/lib/metronome-web/runner.token"
   ```

4. **Restart both runners** (`sudo systemctl restart metronome-web`) and open
   the primary dashboard at `https://scheduler.example.com/jobs`. Confirm the
   cluster status banner reports `2/2 runners ready`.

5. **Create three shared command jobs from the primary's Job Editor (`/new`)**:
   - **Primary website check**: placement `primary_only`, interval `60 seconds`,
     command `curl -fsS --max-time 10 https://status.example.com/healthz`. Runs
     only on `primary-eu`.
   - **Named secondary internal-service probe**: placement `named_runner`,
     target runner `Home Lab (secondary-home)`, check **Run once when pinned
     runner comes online**, interval `60 seconds`, command
     `curl -fsS --max-time 10 http://10.20.0.15:9090/-/ready`. Runs only on
     `secondary-home` and fires once automatically when `secondary-home`
     recovers after startup or sustained disconnect.
   - **Any-runner health check**: placement `any_runner`, interval `60 seconds`,
     command `curl -fsS --max-time 10 https://api.example.com/ping`. Claimed
     exclusively by whichever ready runner wins the grant (at most one launch
     per occurrence across the cluster).

### Repeatable enrollment for a third (or fourth) instance

Add another runner to a live cluster without restarting the coordinator or
existing runners:

1. Issue a new runner enrollment with `ENROLL_TOKEN`:

   ```sh
   curl -fsS -X POST https://coordinator.example.com/api/v1/runners \
     -H "X-Cluster-Id: prod-eu" \
     -H "Authorization: Bearer ${ENROLL_TOKEN}" \
     -H "Content-Type: application/json" \
     -d '{"runnerId":"secondary-branch","name":"Branch Office","role":"secondary"}'
   ```

2. Write the returned `credential.token` to `/var/lib/metronome-web/runner.token`
   (mode `0600`, `metronome:metronome`) on the new host, configure `[cluster]`
   with `role = "secondary"` and `runner_id = "secondary-branch"`, and start
   `metronome-web`.
3. Within one poll cycle (`poll_interval_ms`), the new instance downloads the
   full catalog snapshot, reports ready, appears in the primary's **Target
   Runner** dropdown, and becomes eligible for `any_runner` jobs while never
   claiming jobs pinned to other runners.

### Cutover, upgrades, rotation, and recovery runbook

#### Cutover from duplicate local jobs

Before publishing a job to the shared catalog when an identical local copy
already exists on one or more hosts:

1. **Pause** the existing local copies on every host and wait for all active
   local executions to finish (drain).
2. **Delete or rename** the legacy local jobs (a local job with the same ID or
   name blocks snapshot apply on that runner to prevent silent overwrites).
3. **Publish** the shared definition once from the primary dashboard. Verify
   every runner applies the new catalog revision without collision warnings.

#### Mixed-version upgrade order

1. **Coordinator first**: Stop `metronome-coordinator`, back up
   `coordinator.db` cleanly after shutdown, upgrade `build/metronome_coordinator`,
   and restart. Coordinator SQLite migrations are forward-only and backward-safe
   within `/api/v1/`.
2. **Primary runner second**: Stop `metronome-web` on the primary, back up
   `metronome.db`, deploy the new binary and matching `public/` assets, and
   start.
3. **Secondary runners last**: Upgrade secondaries one at a time. Each runner
   drains or cancels active grants on SIGTERM and persists undelivered terminal
   reports to its outbox before exiting.

#### Runner drain, credential rotation, and retirement

- **Drain** (prevent new claims while letting active grants settle):
  ```sh
  curl -fsS -X POST https://coordinator.example.com/api/v1/runners/secondary-home/drain \
    -H "X-Cluster-Id: prod-eu" -H "Authorization: Bearer ${ENROLL_TOKEN}"
  ```
- **Rotate credential** (revokes the old runner token immediately and returns a
  fresh plaintext token once):
  ```sh
  curl -fsS -X POST https://coordinator.example.com/api/v1/runners/secondary-home/rotate \
    -H "X-Cluster-Id: prod-eu" -H "Authorization: Bearer ${ENROLL_TOKEN}"
  ```
  Update `/var/lib/metronome-web/runner.token` on the runner and restart it.
- **Retire** (permanently disables the runner and revokes its credentials):
  ```sh
  curl -fsS -X POST https://coordinator.example.com/api/v1/runners/secondary-home/retire \
    -H "X-Cluster-Id: prod-eu" -H "Authorization: Bearer ${ENROLL_TOKEN}"
  ```
  Any active grant remains tracked against its owner until settled or reconciled.
  Jobs pinned (`named_runner`) to a retired runner stay unavailable until an
  admin explicitly reassigns their target runner on the primary.

#### Managed command process-group requirement

Managed commands **must remain inside the supervised process group** created by
`metronome_web`. Do **not** launch double-forking daemons, `setsid`, `nohup ... &`,
or detached `systemd-run` units from a managed job command; detached descendants
escape SIGTERM/SIGKILL process-group reaping on timeout, coordinator stop
directives, or runner shutdown and can overlap a later grant.

#### Verifying shutdown and clearing an uncertain grant

If a runner crashes or loses power after claiming a grant and before its
completion report reaches the coordinator, the grant enters `uncertain` state
and holds the one-active-grant lock so the job cannot double-run. Before
reconciling:

1. **Verify the runner is stopped or restarted on a new boot session** on the
   affected host (`sudo systemctl status metronome-web`).
2. **Verify complete cgroup cleanup** so no orphaned child process from the
   previous grant is still running:
   ```sh
   systemd-cgls /system.slice/metronome-web.service
   # Confirm zero leftover command processes in the service cgroup (or reboot the host).
   ```
3. **Fence the old boot session** using `RECONCILE_TOKEN` (prevents late reports
   from the old session from modifying settlement):
   ```sh
   curl -fsS -X POST https://coordinator.example.com/api/v1/sessions/fence \
     -H "X-Cluster-Id: prod-eu" -H "Authorization: Bearer ${RECONCILE_TOKEN}" \
     -H "Content-Type: application/json" \
     -d '{"runnerId":"secondary-home","bootSessionId":"boot-old","actor":"alice","reason":"Verified service stopped and cgroup empty"}'
   ```
4. **Reconcile the uncertain grant** to release the job for future runs:
   ```sh
   curl -fsS -X POST https://coordinator.example.com/api/v1/grants/<grant-id>/reconcile \
     -H "X-Cluster-Id: prod-eu" -H "Authorization: Bearer ${RECONCILE_TOKEN}" \
     -H "Content-Type: application/json" \
     -d '{"actor":"alice","reason":"Verified cgroup cleanup prior to clearing uncertain grant"}'
   ```

#### Restoring coordinator authority from backup

Never restore an older `coordinator.db` snapshot while runners still hold live
sessions from after the backup point:

1. Stop `metronome-coordinator` and stop (or disconnect) all enrolled runners so
   no pre-restore grant can keep running concurrently.
2. Restore the consistent SQLite backup (`coordinator.db`) with mode `0600`
   owned by `metronome-coord`.
3. Start `metronome-coordinator` and **fence every prior runner boot session**
   that may have held grants before the restore (`/api/v1/sessions/fence`), and
   inspect `/api/v1/grants/active` to reconcile any restored active/uncertain
   grants after confirming host cgroup cleanup.
4. Start the runners; each runner generates a fresh `bootSessionId`, catches up
   the catalog, and resumes cleanly.

References: [Tailwind standalone CLI](https://tailwindcss.com/blog/standalone-cli),
[Caddy reverse proxy headers](https://caddyserver.com/docs/caddyfile/directives/reverse_proxy#headers),
[systemd service lifecycle](https://www.freedesktop.org/software/systemd/man/latest/systemd.service.html),
[systemd execution environment](https://www.freedesktop.org/software/systemd/man/latest/systemd.exec.html),
[service worker registration](https://developer.mozilla.org/en-US/docs/Web/API/ServiceWorkerContainer/register).

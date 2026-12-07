# Deploy Metronome Web on Linux

Run one instance under a dedicated service account, with Caddy terminating TLS.
The server and scheduler share one dispatcher and one SQLite connection. Jobs
execute trusted shell commands as the service account, so grant that account
only the filesystem and network access its jobs need.

## Build and stage the release

Build with Nim 2.2.10+, a C compiler, npm and the standalone Tailwind CLI. Runtime
hosts need `getent`, OpenSSL and system CA certificates for webhook delivery;
Node.js and Nim are only build/test dependencies. From the repository root:

```sh
nimble install -d
npm ci
mkdir -p build
# Linux x86-64; select the matching release asset for other architectures.
curl -fL https://github.com/tailwindlabs/tailwindcss/releases/download/v4.3.2/tailwindcss-linux-x64 -o build/tailwindcss
chmod +x build/tailwindcss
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

References: [Tailwind standalone CLI](https://tailwindcss.com/blog/standalone-cli),
[Caddy reverse proxy headers](https://caddyserver.com/docs/caddyfile/directives/reverse_proxy#headers),
[systemd service lifecycle](https://www.freedesktop.org/software/systemd/man/latest/systemd.service.html),
[systemd execution environment](https://www.freedesktop.org/software/systemd/man/latest/systemd.exec.html),
[service worker registration](https://developer.mozilla.org/en-US/docs/Web/API/ServiceWorkerContainer/register).

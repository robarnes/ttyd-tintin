# TinTin++ Web Container

A containerized web wrapper around [TinTin++](https://tintin.mudhalla.net), providing browser-based terminal access to the powerful MUD (Multi-User Dungeon) client.

## Features

- **Browser-based access**: Connect to MUDs from any device with a web browser
- **Full TinTin++ functionality**: Aliases, triggers, mapping, scripting, and more
- **User management**: SQLite-based authentication with persistent configuration
- **Multi-session support**: Connect up to 4 simultaneous MUD sessions
- **Auto-save**: Configuration changes are automatically persisted

## Prerequisites

- Docker, with the Compose plugin (`docker compose version`)
- A domain name pointed at the host (needed for automatic HTTPS — see below)

## Quick Start

This repo runs as two containers via `docker-compose.yml`: `tintin` (the TinTin++/ttyd app, not directly reachable from outside the compose network) and `caddy` (a reverse proxy that terminates TLS and is the only thing bound to 80/443).

1. **Point a domain at this host**, then set it:
   ```bash
   cp .env.example .env
   # edit .env and set DOMAIN=your-actual-domain.com
   ```

2. **Bring up the stack:**
   ```bash
   docker compose up -d --build
   ```
   This builds the `tintin` image, starts it with the resource limits and minimal Linux capabilities defined in `docker-compose.yml`, and starts Caddy, which automatically obtains and renews a Let's Encrypt certificate for `DOMAIN` the first time it's reached over port 80/443.

   Persistent data lands in `./data` (the user database) and `./logs`, both bind-mounted by `docker-compose.yml` — back up `./data/tintin_users.db` (see **Backups** below); `./logs` is safe to rotate/delete.

3. **Access the client:**
   Open your browser to `https://your-actual-domain.com/`

4. **Register/Login:**
   Create an account or log in to access your TinTin++ session. Passwords are hashed (SHA-512 crypt) before being stored; if you're upgrading from an older deployment with plaintext passwords, each account is rehashed automatically the next time that user logs in — no reset needed.

**Testing without a domain/TLS:** Caddy's automatic HTTPS requires a real, publicly resolvable domain. To try the stack locally without one, run `DOMAIN=:80 docker compose up -d --build` instead — Caddy then serves plain HTTP on port 80 with no certificate.

## Customization

### Configuring Your MUD Server

The default configuration connects to NukeFire MUD. To customize for your own MUD server, edit the `defaultConfig` file before building:

**Change the server address and port:**

```tintin
#alias {ses1} {#session {ses1} {your-mud-server.com} {port};#split}
#alias {ses2} {#session {ses2} {your-mud-server.com} {port};#split}
#alias {ses3} {#session {ses3} {your-mud-server.com} {port};#split}
#alias {ses4} {#session {ses4} {your-mud-server.com} {port};#split}
```

**Customize welcome messages:**

Edit the `welcomenotice` aliases to display your own branding and instructions:

```tintin
#alias {welcomenotice1} {#show Welcome to Your MUD Name}
#alias {welcomenotice2} {#show {\r};#show Enter '<169>ses1<099>' to connect;#show {\r}}
```

### Configuration File Reference

The `defaultConfig` file uses TinTin++ scripting syntax:

| Command | Description |
|---------|-------------|
| `#alias {name} {commands}` | Define command shortcuts |
| `#session {name} {host} {port}` | Connect to a MUD server |
| `#trigger {pattern} {response}` | Auto-respond to text patterns |
| `#event {EVENT_NAME} {action}` | React to client events |
| `#split` | Enable split-screen mode |

Full documentation: https://tintin.mudhalla.net/manual/

## Architecture

### Container Components

| File | Purpose |
|------|---------|
| `Dockerfile` | Ubuntu 24.04 base, builds TinTin++ from source, serves ttyd on an internal port |
| `docker-compose.yml` | Wires up `tintin` + `caddy`, resource limits, capability restrictions |
| `Caddyfile` | Reverse proxy config: terminates TLS for `DOMAIN`, proxies to `tintin` |
| `entrypoint.sh` | User login/registration (hashed passwords, transparent upgrade from plaintext), launches TinTin++ session |
| `init_db.sh` | Creates SQLite schema for user management |
| `file_watcher.sh` | Monitors config changes, saves to DB as hex-encoded BLOBs |
| `cleanup.sh` | CPU usage monitor, kills runaway processes |
| `defaultConfig` | Default TinTin++ script with connection aliases |
| `deploy/patch-and-redeploy.sh` + `deploy/tintin-patch.{service,timer}` | Weekly automated rebuild/smoke-test/redeploy (see **Automated Patching**) |

### TinTin++ Source

The `tt/src/` directory contains the complete TinTin++ source code (~72K lines of C). Key modules include:

- `main.c` - Entry point
- `session.c`, `port.c` - Connection management
- `parse.c`, `tokenize.c` - Command parsing
- `trigger.c` - Trigger/alias system
- `terminal.c`, `vt102.c`, `screen.c` - Terminal emulation
- `telnet.c`, `ssl.c` - Network protocols
- `mapper.c` - MUD mapping functionality

### Database Schema

User data is stored in SQLite at `/app/data/tintin_users.db`:

```sql
CREATE TABLE users (
    user_id INTEGER PRIMARY KEY,
    username TEXT UNIQUE,
    password TEXT,           -- SHA-512 crypt hash ($6$...); legacy plaintext
                              -- rows are rehashed on that user's next login
    settings BLOB,           -- Hex-encoded config file
    config_id TEXT UNIQUE,   -- UUID for per-user tracking
    last_modified TIMESTAMP
);
```

## Security

Exposing this to the internet calls for a few layers, beyond TLS (above): container-level hardening, host/network lockdown, password storage, backups, and keeping the image patched. Each is independent — use what applies to your setup.

### Container Hardening

`docker-compose.yml` already applies this; no action needed unless you're running it a different way:

- **Resource limits** (`mem_limit`, `cpus`, `pids_limit`) cap the blast radius of a single runaway or compromised session beyond what `cleanup.sh`'s CPU monitor catches on its own.
- **Minimal capabilities**: the container drops every Linux capability except `SETUID`, `SETGID`, `CHOWN`, `DAC_OVERRIDE`, and `FOWNER` — exactly what `entrypoint.sh` needs to create a per-session Linux user (`useradd`), drop into it (`su`), and set ownership/permissions on that user's config file. Nothing else is granted. `security_opt: no-new-privileges` prevents anything inside from escalating via setuid binaries.

### Password Storage

Passwords are stored as SHA-512 crypt hashes (`$6$...`), generated and verified with `openssl passwd -6` in `entrypoint.sh`. If a stored value doesn't look like a hash (an older plaintext row), the user's password is checked the old way once, then immediately rehashed and saved — every account upgrades itself the next time that player logs in, with no forced reset.

### Backups

The only state worth protecting is `/app/data/tintin_users.db` (`./data/tintin_users.db` from the host) — it holds every account and every player's saved TinTin++ config. A simple daily cron:

```bash
# /etc/cron.d/tintin-backup
0 3 * * * root sqlite3 /opt/tintin-web/data/tintin_users.db ".backup /opt/tintin-web/backups/tintin_users-$(date +\%F).db"
```

Copy `backups/` off the host regularly (e.g. to object storage) — a backup that only exists on the box it's protecting against isn't much of a backup.

### Log Rotation

`/app/logs/*.log` (`entrypoint.log`, `cleanup.log`, `patch.log`) grow forever with no rotation. Add a `logrotate` config on the host:

```
# /etc/logrotate.d/tintin-web
/opt/tintin-web/logs/*.log {
    weekly
    rotate 8
    compress
    missingok
    notifempty
}
```

### Automated Patching

Two different things need patching, handled two different ways:

- **Host OS** (kernel, libc, openssl, etc.): install `unattended-upgrades` and enable `Unattended-Upgrade::Automatic-Reboot` with a fixed low-traffic window, so security updates that need a reboot don't just sit there.
- **This image**: it's built from source, not pulled from a registry, so nothing updates it on its own. `deploy/patch-and-redeploy.sh`, run weekly by `deploy/tintin-patch.timer` (a plain systemd timer — install both files to `/etc/systemd/system/` and `systemctl enable --now tintin-patch.timer`), rebuilds the image with `--pull` (picking up a fresh base-image layer and any repo changes), smoke-tests the candidate standalone on a scratch port before touching anything live, and only swaps it in on success. It skips the swap (logging why, up to 3 times in a row) while a player session is active, so patching never kicks someone off the MUD mid-session — but it also won't let patches sit forever just because someone's always connected.

### Network Lockdown with iptables

Install iptables-persistent to save rules across reboots:

```bash
sudo apt update
sudo apt install iptables-persistent
```

### Firewall Configuration Script

Create and run this script to configure iptables rules:

```bash
#!/bin/bash
# ==========================================================
# Combined iptables rules for Docker traffic + Host lockdown
# ==========================================================

# Make sure Docker is running to create its chains
sudo systemctl start docker
sleep 2  # Give Docker time to set up its chains

# -------------------------------
# 1. Create and reset DOCKER-USER chain
# -------------------------------
# This chain exists when Docker is running
if sudo iptables -L DOCKER-USER -n &>/dev/null; then
    sudo iptables -F DOCKER-USER
else
    echo "ERROR: DOCKER-USER chain doesn't exist. Make sure Docker is running."
    exit 1
fi

# -------------------------------
# 2. Set default policies
# -------------------------------
# Host default policies: drop everything by default
sudo iptables -P INPUT DROP
sudo iptables -P FORWARD ACCEPT   # Keep FORWARD open for Docker
sudo iptables -P OUTPUT ACCEPT    # Allow host to make outbound connections

# -------------------------------
# 3. Host-level INPUT rules (traffic destined for the host)
# -------------------------------
# Flush existing INPUT chain rules
sudo iptables -F INPUT

# Accept loopback (localhost) traffic
sudo iptables -A INPUT -i lo -j ACCEPT

# Accept established and related connections
sudo iptables -A INPUT -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT

# Allow SSH to the host (port 22)
sudo iptables -A INPUT -p tcp --dport 22 -j ACCEPT

# Allow HTTP to the host (port 80)
sudo iptables -A INPUT -p tcp --dport 80 -j ACCEPT

# Drop all other inbound traffic to host (already handled by default policy, but explicit is nice)
sudo iptables -A INPUT -j DROP

# -------------------------------
# 4. DOCKER-USER chain (container-specific rules)
# -------------------------------
# Allow established and related connections in DOCKER-USER chain
sudo iptables -A DOCKER-USER -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT

# Allow DNS from containers (UDP port 53)
sudo iptables -A DOCKER-USER -i docker0 -p udp --dport 53 -j ACCEPT

# Allow NTP from containers (UDP port 123)
sudo iptables -A DOCKER-USER -i docker0 -p udp --dport 123 -j ACCEPT

# Allow outbound connections to specific IP ranges and ports
# Customize these for your MUD server(s)
# in this example the 76.17.0.0 is the docker subnets being used
sudo iptables -A DOCKER-USER -i docker0 -p tcp -d 76.17.0.0/16 --dport 4000 -j ACCEPT
sudo iptables -A DOCKER-USER -i docker0 -p tcp -d 76.17.0.0/16 --dport 4001 -j ACCEPT
sudo iptables -A DOCKER-USER -i docker0 -p tcp -d 76.17.0.0/16 --dport 4002 -j ACCEPT
# in this example the 10.0.1.100 is the ip address where the mud lives
sudo iptables -A DOCKER-USER -i docker0 -p tcp -d 10.0.1.100 --dport 4000 -j ACCEPT
sudo iptables -A DOCKER-USER -i docker0 -p tcp -d 10.0.1.100 --dport 4001 -j ACCEPT
sudo iptables -A DOCKER-USER -i docker0 -p tcp -d 10.0.1.100 --dport 4002 -j ACCEPT

# Drop all other outbound traffic from docker0
sudo iptables -A DOCKER-USER -i docker0 -j DROP

# -------------------------------
# 5. Save rules (Ubuntu persistent)
# -------------------------------
sudo netfilter-persistent save
sudo netfilter-persistent reload
```

### What This Configuration Does

**Host Protection:**
- Drops all incoming traffic by default
- Allows SSH (port 22) and HTTP (port 80) only
- Permits established/related connections and localhost traffic

**Container Restrictions:**
- Allows DNS (port 53/UDP) and NTP (port 123/UDP) for basic functionality
- Restricts outbound connections to specific MUD server IPs and ports
- Drops all other outbound traffic from containers

### Customization

Modify the `DOCKER-USER` rules to allow your MUD server(s):

```bash
# Add rules for your MUD server IP and port
sudo iptables -A DOCKER-USER -i docker0 -p tcp -d YOUR.MUD.IP.ADDRESS --dport YOUR_PORT -j ACCEPT
```

## License

This project is licensed under the **GNU General Public License v3.0** (GPL-3.0).

TinTin++ is also GPL-3.0 licensed. The complete source code is included in the `tt/` directory as required by the license.

## Credits

- **TinTin++**: https://tintin.mudhalla.net - The powerful MUD client this project wraps
- **ttyd**: Terminal sharing over the web
- **NukeFire MUD**: Default server configuration (tdome.nukefire.org:4000)

## Resources

- [TinTin++ Manual](https://tintin.mudhalla.net/manual/)
- [TinTin++ Scripts](https://tintin.mudhalla.net/scripts/)
- [MUD Connector](http://www.mudconnect.com/) - Find MUDs to connect to

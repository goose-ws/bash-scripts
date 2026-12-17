# Bash Script Collection

## Table of Contents
- [About](#about)
- [Scripts](#scripts)
- [Dependencies](#dependencies)
- [License](#license)
- [Contributing](#contributing)
- [Captive DNS (`captive-dns.bash`)](#captive-dns-captive-dnsbash)
- [Linode Dynamic DNS (`linode-dynamic-dns.bash`)](#linode-dynamic-dns-linode-dynamic-dnsbash)
- [Plex Update TBA (`plex-update-tba.bash`)](#plex-update-tba-plex-update-tbabash)
- [Sonarr Group Notifications (`sonarr-group-notifications.bash`)](#sonarr-group-notifications-sonarr-group-notificationsbash)
- [Sonarr Update TBA (`sonarr-update-tba.bash`)](#sonarr-update-tba-sonarr-update-tbabash)
- [Unifi Client Monitor (`unifi_client_monitor.bash`)](#unifi-client-monitor-unifi_client_monitorbash)
- [Update Plex in Docker (`update-plex-in-docker.bash`)](#update-plex-in-docker-update-plex-in-dockerbash)
- [Todo](#todo)
- [Done ✓](#done-)

## About

This repository contains a collection of Bash scripts designed for various automation and utility tasks. These scripts are primarily passion projects. I have a moderate amount of skill in bash. I am certainly no expert, but I am no novice either. There are likely better ways to execute the flow of logic I am trying to achieve in these scripts! If you have a suggestion, I would welcome a pull request. All scripts require **Bash version 4 or greater** to run.

**Please do not use or expect anything from the 'testing' branch to work. Only scripts from the 'main' branch are polished enough to be expected to work reliably.**

If you encounter any issues or have questions, please raise an issue on the [GitHub Issues page](https://github.com/goose-ws/bash-scripts/issues) for the repository.

For bugs, feature requests, and enhancements, reach out via the [Issues page](https://github.com/goose-ws/bash-scripts/issues). If you just need support, reach out to me on IRC. I idle in `#goose` on: [ChatSpike](http://www.chatspike.net/), [Libera](https://libera.chat/), [OFTC](https://www.oftc.net/), [SlashNet](http://www.slashnet.org/), and [SnooNet](https://snoonet.org/). I usually respond within a few hours of being highlighted.

## Scripts

Below is a list of scripts available in this repository, along with their descriptions, requirements, and installation instructions.

These scripts generally work by sourcing configuration options from a `.env` file with the same base file name kept in the same directory.

For example, if you want to use `captive-dns.bash`, place `captive-dns.env` in the same directory next to it.

The config file names are dynamic to the invoked script name (supporting symlinks for multi-instance setups). For example, symlinking `sonarr-update-tba-4k.bash -> sonarr-update-tba.bash` will automatically look for `sonarr-update-tba-4k.env` alongside it.

## Dependencies

While dependencies vary by script, XML-heavy scripts (`plex-update-tba.bash`, `unifi_client_monitor.bash`, and `update-plex-in-docker.bash`) use [Mike Farah's `yq`](https://github.com/mikefarah/yq) v4 for both XML and JSON handling. JSON-only scripts (`captive-dns.bash`, `linode-dynamic-dns.bash`, `sonarr-group-notifications.bash`, and `sonarr-update-tba.bash`) use `jq`. Check each script's section below for its full list of required tools.

## License

This project is licensed under the MIT License - see the [LICENSE](LICENSE) file for details.

## Contributing

I welcome any discussion and pull requests, as outlined above. I wrote these scripts for myself, but I'm sharing them with the world in case they can be useful to others. Scripts in this repository will always be freely available.

If you happen to find these scripts particularly helpful and have a few bucks to spare, you can [buy me a drink](https://github.com/sponsors/goose-ws)! No pressure at all, but any support is greatly appreciated!

---

### Captive DNS (`captive-dns.bash`)

* **Purpose**: Manages captive DNS on a UDM Pro, forcing clients to use a specified DNS server via `iptables`/`ip6tables` if they are not querying or originating from the configured `allowedDNS` ranges. Useful for ensuring devices with hard-coded DNS (like Google Home) use your Pi-hole while failing over automatically if the primary server goes down.
* **Requirements**:
    * UDM Pro running UniFi OS v2.4+ (Debian-based)
    * BoostChicken's [on-boot.d](https://github.com/unifi-utilities/unifios-utilities/tree/main/on-boot-script-2.x)
    * Dependencies: `awk`, `basename`, `chmod`, `cp`, `curl`, `date`, `echo`, `grep`, `host`, `ip6tables`, `iptables`, `jq`, `md5sum`, `mktemp`, `ping`, `realpath`, `rm`, `sort`
* **Installation**:
    1. Ensure BoostChicken's on-boot functionality is installed.
    2. Place the script at `/data/scripts/captive-dns.bash` on your UDM Pro.
    3. Make the script executable: `chmod +x /data/scripts/captive-dns.bash`.
    4. Copy `captive-dns.env.example` to `captive-dns.env` in the same directory and customize it.
    5. Run `/data/scripts/captive-dns.bash --install` to set up cron and on-boot execution.
* **Features**:
    * Multi-CIDR `allowedDNS` support via dedicated `CAPTIVE_DNS` NAT chains (IPv4 and IPv6).
    * Redirects both UDP and TCP DNS traffic (`dnsPort`).
    * Optional IPv6 DNS rejection (`CAPTIVE_DNS_BLOCK` chain) or captive redirection.
    * Automatic failover across primary, secondary, and tertiary DNS servers.
    * Self-healing `PREROUTING` jump check after UniFi reloads.
    * Telegram notifications for DNS status changes and errors (with Supergroup thread support).
    * Syntax-checked self-update (`-u` or `--update`).
    * Lockfile management with ownership tracking and signal traps.

---

### Linode Dynamic DNS (`linode-dynamic-dns.bash`)

* **Purpose**: Updates DNS records (`A` and `AAAA`) via Linode's DNS Manager API v4, primarily for keeping dynamic DNS records current.
* **Requirements**:
    * Dependencies: `awk`, `basename`, `chmod`, `cp`, `curl`, `date`, `grep`, `head`, `jq`, `md5sum`, `mktemp`, `ping`, `printf`, `realpath`, `rm`
* **Installation**:
    1. Download `linode-dynamic-dns.bash` and `linode-dynamic-dns.env.example`.
    2. Copy `linode-dynamic-dns.env.example` to `linode-dynamic-dns.env` and configure your Linode API token and record names.
    3. Set the script to run on a cron job at your desired interval.
* **Features**:
    * Updates IPv4 (`A`) and IPv6 (`AAAA`) records, including subdomains and apex/root domains.
    * Automatic API v4 pagination and longest-suffix parent-domain matching.
    * Dynamic creation of missing records and safe cleanup of stale records (only when the peer address family succeeds and no default route exists).
    * Telegram (Supergroup threads, silent notifications, HTML escaping, error alerts) and Apprise notifications.
    * Syntax-checked self-update (`-u` or `--update`).
    * Lockfile management and automatic secret redaction in logs.

---

### Plex Update TBA (`plex-update-tba.bash`)

* **Purpose**: Searches your Plex Media Server for items titled "TBA" or "TBD" and attempts to refresh their metadata to pull actual titles.
* **Requirements**:
    * Dependencies: `awk`, `basename`, `chmod`, `cp`, `curl`, `date`, `grep`, `head`, `md5sum`, `mktemp`, `printf`, `realpath`, `rm`, `yq` (plus `docker` if using `docker:<container_name>`)
* **Installation**:
    1. Download `plex-update-tba.bash` and `plex-update-tba.env.example`.
    2. Copy `plex-update-tba.env.example` to `plex-update-tba.env` and configure your Plex server details.
    3. Set the script to run via a cron job (e.g., hourly).
* **Features**:
    * Deduplicated exact-title matching for "TBA" and "TBD" items across Plex libraries.
    * Includes media library names in update notifications and skips empty, `null`, and `Episode N` placeholder titles.
    * Ignore lists for specific libraries, series, seasons, or individual items.
    * Telegram (Supergroup threads, silent notifications, HTML escaping, error alerts), Discord, and Apprise notifications.
    * Symlink-aware `.env` and lockfile handling for multiple instances.
    * Syntax-checked self-update (`-u` or `--update`).

---

### Sonarr Group Notifications (`sonarr-group-notifications.bash`)

* **Purpose**: Groups "On Import" notifications from Sonarr per series so batch or full-season downloads send one consolidated summary once the series queue drains, rather than flooding chat with individual alerts.
* **Requirements**:
    * Dependencies: `awk`, `basename`, `chmod`, `cp`, `curl`, `date`, `find`, `grep`, `head`, `jq`, `md5sum`, `mkdir`, `mktemp`, `printf`, `realpath`, `rm`, `sort`, `tr` (plus `docker` if running on the host targeting a Dockerized Sonarr; `flock` recommended, with atomic `mkdir` spin-lock fallback)
* **Installation**:
    1. Place `sonarr-group-notifications.bash` and `sonarr-group-notifications.env.example` in a persistent directory (inside `/config/` if running inside Sonarr's Docker container).
    2. Copy `sonarr-group-notifications.env.example` to `sonarr-group-notifications.env` and customize it.
    3. Make the script executable (`chmod +x`) and, for Docker, `chown` both files to match the UID/GID Sonarr runs as.
    4. In Sonarr: **Settings > Connect > Add Connection > Custom Script**:
        * Notification Triggers: check **On Import** (and optionally **On Upgrade** / **On Episode File Import Upgrade**).
        * Path: path to `sonarr-group-notifications.bash` (container-relative if running inside Docker).
        * Test and Save.
* **Features**:
    * Buffers episodes per series until active queue items drain (ignoring failed/paused/warning/delay items and excluding current episode IDs for season packs).
    * Sends individual episode notifications (with titles) when total episodes are `<= maxConcurrent`, and a compact multi-season grouped summary (e.g., `Season 4 Episodes 1,4-6 [WEBDL-1080p]`) when above `maxConcurrent`.
    * `flock`-based concurrency locking (with atomic `mkdir` fallback) and `--flush` / `--flush-all` flags for orphaned batches.
    * Supports Sonarr v3/v4 (API v3), `EnableSsl`/`SslPort`, optional `sonarrBaseUrl`/`sonarrApiKey` overrides, and symlinked multi-instance setups.
    * Telegram (Supergroup threads, silent notifications, HTML escaping, error alerts), Discord, and Apprise notifications.
    * Connectivity test flag (`-t` or `--test`) and syntax-checked self-update (`-u` or `--update`).

---

### Sonarr Update TBA (`sonarr-update-tba.bash`)

* **Purpose**: Checks your Sonarr libraries for video files imported with "TBA" or "TBD" in the filename, refreshes series metadata, and triggers a rename once actual episode titles are available.
* **Requirements**:
    * Dependencies: `awk`, `basename`, `chmod`, `cp`, `curl`, `date`, `grep`, `head`, `jq`, `md5sum`, `mktemp`, `printf`, `realpath`, `rm`, `sort`, `tr` (plus `docker` if targeting Dockerized Sonarr)
    * Sonarr setting **Settings > Media Management > Episode Title Requires** should be set to **Only for Bulk Season Releases** or **Never** to allow importing TBA-titled episodes.
* **Installation**:
    1. Download `sonarr-update-tba.bash` and `sonarr-update-tba.env.example` to your host system.
    2. Copy `sonarr-update-tba.env.example` to `sonarr-update-tba.env` and configure your Sonarr instance(s).
    3. Set the script to run via a cron job (e.g., hourly).
* **Features**:
    * Supports both standard (`SxxExx`) and daily (`YYYY-MM-DD`) episode filename formats with host-side word-boundary regex filtering (BusyBox-safe).
    * Caches `/api/v3/series` and `/api/v3/episode` responses per instance (invalidated after refresh) and checks for updated titles before issuing rename commands.
    * Supports multiple Docker-based Sonarr instances, bare-metal Sonarr, `EnableSsl`/`SslPort`, and symlinked `.bash`/`.env` pairs (e.g., `-4k.bash`).
    * Command polling with timeout and full terminal-state handling.
    * Ignore lists for libraries, series, and episode files.
    * Telegram (Supergroup threads, silent notifications, HTML escaping, error alerts), Discord, and Apprise notifications.
    * Syntax-checked self-update (`-u` or `--update`), lockfile management, and secret redaction.

---

### Unifi Client Monitor (`unifi_client_monitor.bash`)

* **Purpose**: Monitors `/var/log/daemon.log` on a UniFi OS gateway (e.g., UDM Pro) for `DHCPACK` entries, logs new client connections to SQLite, resolves local PTR names, and sends notifications for newly seen clients.
* **Requirements**:
    * Dependencies: `awk`, `basename`, `chmod`, `cp`, `curl`, `date`, `grep`, `head`, `host`, `md5sum`, `mkdir`, `mktemp`, `printf`, `realpath`, `rm`, `sqlite3`, `tail`, `uname`, `yq` (best-effort auto-install of `yq` and `sqlite3` after firmware upgrades)
* **Installation**:
    1. Place `unifi_client_monitor.bash` at `/data/scripts/unifi_client_monitor.bash` and run `chmod +x`.
    2. Copy `unifi_client_monitor.env.example` to `unifi_client_monitor.env` in the same directory and configure it.
    3. Run `/data/scripts/unifi_client_monitor.bash --install` to install the `unifi-client-monitor.service` systemd unit and a non-blocking `/data/on_boot.d/11-unifi-client-monitor.sh` boot wrapper (requires [on-boot.d](https://github.com/unifi-utilities/unifios-utilities/tree/main/on-boot-script-2.x) for firmware persistence).
* **Features**:
    * External `.env` configuration and timestamp-agnostic `DHCPACK` parsing via single-stream `tail -q -n +1 -F`.
    * Logs `(VLAN, MAC, IP, NAME, CREATED)` to SQLite with busy timeout and checks whether each MAC has been seen before.
    * Reverse PTR lookup against your local DNS server (`host -W 5`).
    * Retry-hardened Telegram notifications (Supergroup threads, silent notifications, HTML escaping, fallback `telegramAddr`) and optional Apprise notifications.
    * Dedicated systemd service (`--foreground`, `--install`, `--uninstall`) so startup won't stall `udm-boot.service` and the lockfile tracks the live daemon PID.
    * Syntax-checked self-update (`-u` or `--update`).

---

### Update Plex in Docker (`update-plex-in-docker.bash`)

* **Purpose**: Automates updates for official Plex Media Server Docker containers by comparing the running server version against `plex.tv` and recreating (or restarting) the container when no streams are active.
* **Requirements**:
    * Docker (Docker Compose optional, used automatically for container recreation when labels or compose overrides are present)
    * Dependencies: `awk`, `basename`, `chmod`, `cp`, `curl`, `date`, `docker`, `grep`, `head`, `md5sum`, `mktemp`, `printf`, `realpath`, `rm`, `uname`, `yq`
* **Installation**:
    1. Download `update-plex-in-docker.bash` and `update-plex-in-docker.env.example` to your Docker host.
    2. Copy `update-plex-in-docker.env.example` to `update-plex-in-docker.env` and configure your preferences.
    3. Set the script to run via a cron job (e.g., hourly).
* **Features**:
    * Fetches the latest version for your chosen release channel (`plexpass`, `beta`, or `public`) with segment-wise version comparison.
    * Auto-detects `hostOS` via `uname -s`, and can auto-detect `plexScheme` and `plexAccessToken` from `Preferences.xml`.
    * Double-checks active Plex sessions via `yq` before updating and aborts safely if session status cannot be confirmed.
    * Optional ChuckPA `DBRepair.sh` run (validated on the host before `docker cp`) and `Codecs` directory cleanup.
    * Recreates the container via Docker Compose labels (with optional `pullImage` and graceful `docker restart` fallback).
    * Optional random cron jitter (`cronSleep`) and Telegram (Supergroup threads, silent notifications, HTML escaping, error alerts), Discord, and Apprise notifications.
    * Syntax-checked self-update (`-u` or `--update`), lockfile management, and secret redaction.

---

### Todo

- None currently! Open a [GitHub issue](https://github.com/goose-ws/bash-scripts/issues) or PR if you run into anything or have an idea.

### Done ✓

- [x] Update [captive-dns.bash](https://github.com/goose-ws/bash-scripts/blob/main/captive-dns.bash) to new standard (plus multi-CIDR `CAPTIVE_DNS` chain fix for Issue #14)
- [x] Updated Telegram sending function to support Supergroup threads, silent notifications, HTML escaping, and JSON payloads
- [x] Update Docker container IP address detection to deal with containers with multiple networking types (including hyphenated network names)
- [x] Update [linode-dynamic-dns.bash](https://github.com/goose-ws/bash-scripts/blob/main/linode-dynamic-dns.bash) to new standard
- [x] Update [update-plex-in-docker.bash](https://github.com/goose-ws/bash-scripts/blob/main/update-plex-in-docker.bash) to offer ChuckPA's database repair/optimization tool between updates
- [x] Update [update-plex-in-docker.bash](https://github.com/goose-ws/bash-scripts/blob/main/update-plex-in-docker.bash) to destroy/re-create the container via Docker Compose labels (with restart fallback)
- [x] Update [sonarr-update-tba.bash](https://github.com/goose-ws/bash-scripts/blob/main/sonarr-update-tba.bash) with daily-show (`YYYY-MM-DD`) support and episode/series caching
- [x] Update [plex-update-tba.bash](https://github.com/goose-ws/bash-scripts/blob/main/plex-update-tba.bash) to include library names in notifications and standardize on `yq` v4
- [x] Update [unifi_client_monitor.bash](https://github.com/goose-ws/bash-scripts/blob/main/unifi_client_monitor.bash) with external `.env` support and systemd/`on_boot.d` persistence
- [x] Re-write [sonarr-group-notifications.bash](https://github.com/goose-ws/bash-scripts/blob/main/sonarr-group-notifications.bash) to new standard and fix locking, queue, and multi-season grouping behavior
- [x] Removed deprecated `plex-dlp-mirror.bash` and untracked `youtube_to_podcast.bash`
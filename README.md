# Elasticsearch (ES) Automations

I am using this repo as a base-line for work that I do and I need to automate due to frequent usage. You may use at your own risk.

## Docker

To install docker on a freshly installed Ubuntu:

```bash
./docker/ubuntu/install.sh
```

or

```bash
curl -o- https://raw.githubusercontent.com/adhamsabry-es/es-automations/refs/heads/main/docker/ubuntu/install.sh | bash
```

## Elasticsearch

Interactive installer for Elasticsearch from the Linux archive (`.tar.gz`), following the [official guide](https://www.elastic.co/docs/deploy-manage/deploy/self-managed/install-elasticsearch-from-archive-on-linux-macos).

### Usage

From a checkout:

```bash
./elasticsearch/install/linux.sh
```

or straight from GitHub:

```bash
curl -o- https://raw.githubusercontent.com/adhamsabry-es/es-automations/refs/heads/main/elasticsearch/install/linux.sh | bash
```

To accept every default without prompting, pass `--yes`:

```bash
./elasticsearch/install/linux.sh --yes
# or
curl -o- https://raw.githubusercontent.com/adhamsabry-es/es-automations/refs/heads/main/elasticsearch/install/linux.sh | bash -s -- --yes
```

### Requirements

- Linux (`x86_64` or `aarch64`), run as a **regular user**. Elasticsearch refuses to run as root; `sudo` is requested only for system settings.
- `wget`, `tar` and `curl`.

### How prompts work

Each prompt shows its default in `[brackets]`; press Enter to accept it. If an option has no default, leaving it blank skips it and nothing is written for that setting. Without a terminal, all defaults are used.

The script walks through:

| Step | Options |
| --- | --- |
| Installation | version (default `9.6.0`), download/extract directory (default: current directory) |
| Environment | `ES_PATH_CONF`, `ES_JAVA_HOME`, `ES_TMPDIR` (all optional) |
| `elasticsearch.yml` | `cluster.name`, `node.name`, `node.roles`, `path.data`, `path.logs`, `network.host`, `http.port`, `transport.port`, `discovery.seed_hosts`, `cluster.initial_master_nodes`, `discovery.type` |
| Security & memory | opt-out of security (`xpack.security.enabled: false`, not recommended), `bootstrap.memory_lock` |
| JVM heap | heap size, written as matching `-Xms`/`-Xmx` to `jvm.options.d/heap.options` |
| System settings (sudo) | `vm.max_map_count` (`262144`), `nofile` (`65535`), `nproc` (`4096`), `memlock`, optional `swapoff -a` |
| Auto-start (systemd) | optional service that starts Elasticsearch at boot (default no), with a configurable service name |
| Start | systemd service, or foreground / daemon (with PID file) |

Notes:

- Only answered settings are appended to `elasticsearch.yml`.
- If the script changes `nofile`/`nproc`/`memlock` and you did **not** choose the auto-start service, it does not start Elasticsearch: those limits only apply to new login sessions. It prints the start command and offers to reboot; after rebooting (or logging back in), run the printed command.
- With the auto-start service, Elasticsearch can be started right away: the unit sets its own `LimitNOFILE`/`LimitNPROC`/`LimitMEMLOCK` (systemd ignores `limits.d`). Manage it with `systemctl status|start|stop|restart <name>` and read logs with `journalctl -u <name> -f`. The service runs as the user who ran the installer.
- Setting `network.host` to a non-loopback address enables production bootstrap checks.
- `nofile`/`nproc`/`memlock` changes are written to `/etc/security/limits.d/99-elasticsearch.conf` and need a re-login to take effect. `vm.max_map_count` is persisted in `/etc/sysctl.d/99-elasticsearch.conf`.
- In foreground mode the `elastic` password and enrollment token print on first start. In daemon mode, run `bin/elasticsearch-reset-password -u elastic` and `bin/elasticsearch-create-enrollment-token -s kibana`.
- When piped from curl, the script downloads its shared helpers from `libs/linux/common.sh` in the same repo. Set `ES_AUTOMATIONS_RAW_URL` to use a different branch or fork.

### Reconfigure

Change your choices later without reinstalling:

```bash
./elasticsearch/reconfigure/linux.sh
```

or

```bash
curl -o- https://raw.githubusercontent.com/adhamsabry-es/es-automations/refs/heads/main/elasticsearch/reconfigure/linux.sh | bash
```

It finds the install the same way the uninstaller does (install record, then `./elasticsearch-*`, then asks). Each section is opt-in (default no), so pressing Enter all the way through changes nothing. Every prompt shows the **current** value: Enter keeps it, a new value replaces it, and `-` removes the setting.

| Section | What you can change |
| --- | --- |
| `elasticsearch.yml` | `cluster.name`, `node.name`, `node.roles`, `path.data`, `path.logs`, `network.host`, `http.port`, `transport.port`, `discovery.seed_hosts`, `cluster.initial_master_nodes`, `discovery.type`, `bootstrap.memory_lock` |
| JVM heap | the `-Xms`/`-Xmx` override in `jvm.options.d/heap.options` |
| System settings (sudo) | `vm.max_map_count`, `nofile`, `nproc`, `memlock` |
| Auto-start service | `enable` (create or refresh the unit and start at boot), `disable`, `remove` |

Notes:

- Only the listed keys are edited, in place; other lines are untouched. A timestamped backup (`elasticsearch.yml.bak.*`) is made before editing. `xpack.security.*` is never touched, since auto-configuration manages it.
- Changes apply on restart. If a node is running, the script offers to restart it (via the service if there is one, otherwise as a background process).
- If you change `path.data`, it offers to stop the node and move the existing data to the new location.
- If you change system limits and a service exists, it offers to regenerate the unit so the new limits apply.

### Uninstall

```bash
./elasticsearch/uninstall/linux.sh
```

or

```bash
curl -o- https://raw.githubusercontent.com/adhamsabry-es/es-automations/refs/heads/main/elasticsearch/uninstall/linux.sh | bash
```

The installer saves a record of what it created to `~/.local/state/es-automations/elasticsearch.env`; the reconfigure and uninstall scripts use it to find the install, config, data and logs. Without it, it falls back to the newest `elasticsearch-*` directory in the current directory, or asks you for the path.

It stops any running node (and its systemd service, if any), then asks what to remove. **Data, logs and config are kept by default**; program files are always removed. It can also remove the systemd service (default yes), delete the downloaded archive, and, with `sudo`, remove the `/etc/sysctl.d` and `/etc/security/limits.d` files the installer wrote. Nothing is deleted until you confirm the summary. `--yes` accepts defaults only, so it keeps your data.

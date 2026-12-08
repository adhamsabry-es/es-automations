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
| `elasticsearch.yml` | `cluster.name`, `node.name`, `node.roles`, `path.data`, `path.logs`, `network.host`, `http.port`, `transport.port`, `discovery.seed_hosts`, `cluster.initial_master_nodes` |
| Security & memory | `xpack.security.enabled`, `bootstrap.memory_lock` |
| JVM heap | heap size, written as matching `-Xms`/`-Xmx` to `jvm.options.d/heap.options` |
| System settings (sudo) | `vm.max_map_count` (`262144`), `nofile` (`65535`), `nproc` (`4096`), `memlock`, optional `swapoff -a` |
| Start | foreground or daemon (with PID file) |

Notes:

- Only answered settings are appended to `elasticsearch.yml`.
- Setting `network.host` to a non-loopback address enables production bootstrap checks.
- `nofile`/`nproc`/`memlock` changes are written to `/etc/security/limits.d/99-elasticsearch.conf` and need a re-login to take effect. `vm.max_map_count` is persisted in `/etc/sysctl.d/99-elasticsearch.conf`.
- In foreground mode the `elastic` password and enrollment token print on first start. In daemon mode, run `bin/elasticsearch-reset-password -u elastic` and `bin/elasticsearch-create-enrollment-token -s kibana`.
- When piped from curl, the script downloads its shared helpers from `libs/linux/common.sh` in the same repo. Set `ES_AUTOMATIONS_RAW_URL` to use a different branch or fork.

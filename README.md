# Elasticsearch (ES) Automations

I am using this repo as a base-line for work that I do and I need to automate due to frequent usage. You may use at your own risk.

## Docker

<details>
<summary>Install</summary>

To install docker on a freshly installed Ubuntu:

```bash
./docker/ubuntu/install.sh
```

or

```bash
curl -o- https://raw.githubusercontent.com/adhamsabry-es/es-automations/refs/heads/main/docker/ubuntu/install.sh | bash
```

</details>

## Elasticsearch

Interactive installer for Elasticsearch from the Linux archive (`.tar.gz`), following the [official guide](https://www.elastic.co/docs/deploy-manage/deploy/self-managed/install-elasticsearch-from-archive-on-linux-macos).

<details>
<summary>Requirements</summary>

### Requirements

- Linux (`x86_64` or `aarch64`), run as a **regular user**. Elasticsearch refuses to run as root; `sudo` is requested only for system settings.
- `wget`, `tar` and `curl`.

</details>

<details>
<summary>Install</summary>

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

</details>

<details>
<summary>How prompts works</summary>

### How prompts work

Each prompt shows its default in `[brackets]`; press Enter to accept it. If an option has no default, leaving it blank skips it and nothing is written for that setting. Without a terminal, all defaults are used.

The script walks through:

| Step | Options |
| --- | --- |
| Installation | version (default `9.6.0`), download/extract directory (default: current directory) |
| Environment | `ES_PATH_CONF`, `ES_JAVA_HOME`, `ES_TMPDIR` (all optional) |
| Cluster membership | join an existing cluster as a new node (default no); see [Joining an existing cluster](#joining-an-existing-cluster) |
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

</details>

<details>
<summary>Joining an existing cluster</summary>

### Joining an existing cluster

Answer **yes** to "Join an existing cluster?" to add this machine as another node of a running, security-enabled cluster. It uses an [enrollment token](https://www.elastic.co/docs/deploy-manage/maintenance/add-and-remove-elasticsearch-nodes), so certificates and discovery settings are configured for you.

1. On any existing node, create a token (valid **30 minutes**, one per new node):
   ```bash
   bin/elasticsearch-create-enrollment-token -s node
   ```
2. Run the installer and answer yes. You are asked for the token only right before the first start, so it cannot expire while you answer the other prompts.

What changes in join mode:

- `cluster.name` is **required** and must match the cluster you are joining. Otherwise the handshake fails with `remote cluster name [...] does not match local cluster name [...]`.
- `network.host` defaults to `0.0.0.0` instead of loopback, so the other nodes can reach this one (transport port 9300). `node.roles`, paths and ports are still asked.
- `discovery.seed_hosts`, `cluster.initial_master_nodes`, `discovery.type` and the security question are skipped; the token provides them, and security stays enabled.
- Before starting, the script decodes the token, warns if its version differs from the one you are installing, and checks that the existing node is reachable on its HTTP port (9200).
- With the systemd service, the token is put in the unit only for the first start and removed again afterwards. If you changed system limits and are not using the service, it does not start now (see above); create a **fresh** token after the re-login/reboot and run the printed command.
- The joined node uses the cluster's existing `elastic` password; no new one is generated. Check it joined with `GET _cat/nodes?v`.

Network requirements: the new node must reach the existing node on 9200 (enrollment) and 9300 (transport), and the existing node must listen on a non-loopback address.

</details>

</details>

<details>
<summary>Reconfigure</summary>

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

- Only the listed keys are edited, in place; other lines are untouched. A timestamped backup (`elasticsearch.yml.bak.*`) is made before editing. `xpack.security.*` is only touched by the Security section below.
- **Enable security on an existing node.** Answer **yes** to "Enable / reconfigure security?". The script either generates a CA (`config/certs/elastic-stack-ca.p12`) and a node certificate with `elasticsearch-certutil` (asking for DNS names, IPs, validity and an optional password, stored in the Elasticsearch keystore), or uses a PKCS#12 file you provide. It then sets `xpack.security.enabled`, transport TLS (`verification_mode: certificate`) and, optionally, HTTPS. After the restart it can reset and print the `elastic` and `kibana_system` passwords. In a multi-node cluster enable security on **every** node using certificates from the **same CA** (copy `elastic-stack-ca.p12` to the other nodes and run the section there); then update Kibana, Beats and Logstash to use https, credentials and the CA.
- Changes apply on restart. If a node is running, the script offers to restart it (via the service if there is one, otherwise as a background process).
- If you change `path.data`, it offers to stop the node and move the existing data to the new location.
- If you change system limits and a service exists, it offers to regenerate the unit so the new limits apply.

</details>

<details>
<summary>Uninstall</summary>

### Uninstall

```bash
./elasticsearch/uninstall/linux.sh
```

or

```bash
curl -o- https://raw.githubusercontent.com/adhamsabry-es/es-automations/refs/heads/main/elasticsearch/uninstall/linux.sh | bash
```

The installer saves a record of what it created to `~/.local/state/es-automations/elasticsearch.env`; the reconfigure and uninstall scripts use it to find the install, config, data and logs. Without it, it falls back to the newest `elasticsearch-*` directory in the current directory, or asks you for the path.

Before stopping a running node, it offers to **drain** it: with the cluster URL and `elastic` credentials it excludes the node from shard allocation (`cluster.routing.allocation.exclude._name`) and waits until no shards remain on it (up to `ES_DRAIN_TIMEOUT` seconds, default 1800), so removing a node from a multi-node cluster does not lose shard copies. It is on by default for nodes that joined via the installer's join option, skipped automatically for single-node clusters, and warns when the node is master-eligible (remove those one at a time). The password is entered hidden and never put on a command line. The allocation exclusion is left in place; clear it from a remaining node if you will reuse the node name.

It then stops any running node (and its systemd service, if any), then asks what to remove. **Data, logs and config are kept by default**; program files are always removed. It can also remove the systemd service (default yes), delete the downloaded archive, and, with `sudo`, remove the `/etc/sysctl.d` and `/etc/security/limits.d` files the installer wrote. Nothing is deleted until you confirm the summary. `--yes` accepts defaults only, so it keeps your data.

</details>

## Auto-discovery

Scans a host for running processes that Elastic can observe, tells you what technology each one is (Java, Node.js, Python, .NET, Go, PHP, Ruby, IIS, plus common services such as NGINX, PostgreSQL, Redis, Kafka...) and lists the instrumentation methods that apply (EDOT / Elastic APM agents, Elastic Agent integrations, Universal Profiling), including whether a restart is needed and whether the process is already instrumented. Discovery is **read-only**.

<details>
<summary>Usage</summary>

### Usage

```bash
./auto-discovery/linux.sh            # sudo shows every process' libraries/environment
./auto-discovery/linux.sh --json     # machine-readable
```

```bash
./auto-discovery/macos.sh            # same options; sudo shows every process
```

`linux.sh` and `macos.sh` are thin entry points for the shared [unix.sh](auto-discovery/unix.sh), which falls back to downloading it when run through `curl | bash`. On macOS there is no `/proc`, so processes are identified from `ps` (executable and arguments only): no loaded-library checks, no detection of a runtime-attached Java agent, and the Linux-only eBPF options (Universal Profiling, EDOT Go) are not offered for the host. Docker, Kubernetes/OpenShift discovery and Java injection work the same. Bash 3.2 (the macOS default) is supported.

```powershell
.\auto-discovery\windows.ps1         # elevated PowerShell shows every process' modules/owner
.\auto-discovery\windows.ps1 -Json
```

or straight from GitHub (Linux):

```bash
curl -o- https://raw.githubusercontent.com/adhamsabry-es/es-automations/refs/heads/main/auto-discovery/linux.sh | bash
```

Use `macos.sh` on a Mac

```bash
curl -o- https://raw.githubusercontent.com/adhamsabry-es/es-automations/refs/heads/main/auto-discovery/macos.sh | bash
```

</details>

<details>
<summary>Already-instrumented processes</summary>

### Already-instrumented processes

Processes that already run an Elastic/OTel agent are reported as "already instrumented". At a terminal you are asked up-front whether to include them (together with the scope and namespace questions); use `--show-instrumented` / `--hide-instrumented` (`-ShowInstrumented` / `-HideInstrumented` on Windows) to skip the question. Without a terminal they are shown.

</details>

<details>
<summary>host, Docker, Kubernetes, OpenShift</summary>

### Where discovery runs: host, Docker, Kubernetes, OpenShift

Besides the host, the scripts detect a working `docker` client and a reachable Kubernetes or OpenShift cluster (`kubectl` / `oc`). If more than one place is available and you are at a terminal, you are asked where to run discovery (host, docker, kubernetes, openshift, or all). Without a terminal it defaults to the host and tells you what else was found.

```bash
./auto-discovery/linux.sh --target docker,kubernetes --context my-cluster --namespace shop,payments
```

```powershell
.\auto-discovery\windows.ps1 -Target docker,kubernetes -Context my-cluster -Namespace shop,payments
```

- **Namespaces** (kubernetes/openshift): after you pick the scope you are asked which namespaces to scan. The script lists the namespaces you can see (on OpenShift it tries projects first, which regular users can usually list) and you choose by number or name, or `a` for all. If your account cannot list namespaces, or cluster-wide listing is not permitted, it says so and asks you to type the namespace(s) you have access to (default: your current context's namespace). Skip the question with `--namespace a,b` (`-Namespace a,b`). Without a terminal it scans everything when you have cluster-wide access, otherwise only your current namespace. Namespaces you cannot read are reported and skipped.
- **Docker** lists every running container, classified from its image, entrypoint/command and env var names. `k8s_*` containers are skipped (the count is shown); they belong to the cluster scope.
- **Kubernetes / OpenShift** lists every container of every Deployment, StatefulSet and DaemonSet (and DeploymentConfig on OpenShift) in the chosen namespaces, skipping `kube-*` / `openshift*` unless you name them. Containers whose runtime can't be identified are listed as `unknown` instead of being dropped.
- **Already instrumented** is detected from the *running pods*, not just the workload spec: operator-injected init containers (`opentelemetry-auto-instrumentation-*`), `ELASTIC_APM_*` / `OTEL_*` env vars, a `-javaagent` in `JAVA_TOOL_OPTIONS`, and pod annotations. That is also how the runtime of an unrecognised image is inferred (for example a Node.js app injected by the OTel Operator).
- **Deep inspection** (`--deep` / `-Deep`, or answer `y` when asked; `--no-deep` / `-NoDeep` to never ask): execs a read-only probe (`sh` reading `/proc`) inside each container to see its real processes, loaded runtime libraries and agent env/files. It needs `exec` permission and a shell in the image, shows up in audit logs, and falls back to image/spec detection per container when unavailable. Default is off.
- All discovery is read-only (`get` / `inspect` / `ps`, plus `exec` only with deep inspection).

</details>

<details>
<summary>Automated injection</summary>

### Automated injection

| Scope | What `--inject` / `-Inject` does | Restart |
| --- | --- | --- |
| host | attaches the Elastic APM Java agent to JVMs with `apm-agent-attach-cli` (from Maven Central, checksum-verified) | none |
| docker | `docker cp`s the attacher into the container and runs it there (needs `java` in the image) | none |
| kubernetes / openshift | annotates the workload's pod template for the OpenTelemetry Operator (`instrumentation.opentelemetry.io/inject-<lang>`, Java/Node.js/Python/.NET), **only** when an `Instrumentation` resource exists (in the workload's namespace, or any namespace, referenced as `ns/name`) | rolling restart |

Every other runtime needs a restart with new flags or packages, so the report prints the exact method instead of changing anything. It asks before each target (`--yes` / `-Yes` skips the questions).

```bash
sudo ./auto-discovery/linux.sh --inject --target host,docker \
  --apm-server-url https://my-apm:8200 --apm-api-key XXXX --environment production
```

```powershell
.\auto-discovery\windows.ps1 -Inject -Target host -ApmServerUrl https://my-apm:8200 -ApmApiKey XXXX
```

</details>

<details>
<summary>Notes</summary>

- Host and docker attachment is **not persistent**: after a JVM or container restarts, re-run it or add `-javaagent` permanently. Credentials go through a private config file, not the command line.
- Linux/macOS host: run as root (the attacher switches to the JVM's user) or as the JVM's own user. Windows host: must run as the JVM's own user (SYSTEM services need e.g. `psexec -s`).
- Kubernetes injection needs an `Instrumentation` resource somewhere in the cluster (the workload's own namespace is preferred); the intake URL and credentials live in that resource, so `--apm-server-url` is not used there.
- "Attach succeeded" means the attach call completed; the agent can still refuse to start (for instance on JVM tools such as `javac`), so confirm in Kibana under Observability > APM > Services.
- Limitations: a runtime-attached Java agent is detected on Linux hosts only (not macOS or Windows); Go detection reads the binary for the Go build marker.

</details>

## Rest of the Elastic stack

Kibana, Logstash, Beats and Elastic Agent follow the same conventions as Elasticsearch: an interactive **install**, **reconfigure** and **uninstall** script per component, defaults shown in `[brackets]`, blank = skip, `--yes` to accept defaults, and shared helpers in `libs/linux/common.sh` (downloaded automatically when piped from curl). The common requirements are Linux (`x86_64`/`aarch64`), a regular user with `sudo`, and `wget`, `tar` and `curl`.

Shared behaviour for Kibana, Logstash and Beats:

- The installer downloads the archive, verifies its SHA-512, extracts it, writes the config you answered, then offers a **systemd service** (default no) and starts the product in the foreground, in the background, or as a service.
- A record of the install is saved to `~/.local/state/es-automations/<product>.env`, which reconfigure and uninstall use to find the install. Without it, they use the newest matching directory in the current directory or ask you.
- **Reconfigure** is opt-in per section and shows current values (Enter keeps, a value replaces, `-` removes). It backs up the config file before editing, and offers to restart a running instance.
- **Uninstall** stops the service/process, then asks what to remove. **Data, logs and config are kept by default**; program files are always removed. Nothing is deleted until you confirm the summary.
- Install paths must not contain spaces.

### Kibana

| Action | From a checkout | Straight from GitHub |
| --- | --- | --- |
| Install | `./kibana/install/linux.sh` | `curl -o- https://raw.githubusercontent.com/adhamsabry-es/es-automations/refs/heads/main/kibana/install/linux.sh \| bash` |
| Reconfigure | `./kibana/reconfigure/linux.sh` | `curl -o- https://raw.githubusercontent.com/adhamsabry-es/es-automations/refs/heads/main/kibana/reconfigure/linux.sh \| bash` |
| Uninstall | `./kibana/uninstall/linux.sh` | `curl -o- https://raw.githubusercontent.com/adhamsabry-es/es-automations/refs/heads/main/kibana/uninstall/linux.sh \| bash` |

- **Install** prompts: version (`9.6.0`), directory, `server.port` (`5601`), `server.host` (`localhost`; use `0.0.0.0` for remote access), `server.name`, `server.publicBaseUrl`, and the connection to Elasticsearch: either an **enrollment token** (`bin/elasticsearch-create-enrollment-token -s kibana`, applied with `kibana-setup`) or manual `elasticsearch.hosts` / username (`kibana_system`) / CA. Passwords go into the **Kibana keystore**, not `kibana.yml`. It can enable **HTTPS for browsers** and set up **several instances behind a load balancer** (both below), generate or copy the three encryption keys (default: generate; back them up) and set the Node.js heap (`config/node.options`).
- **Reconfigure** can change the server and Elasticsearch connection settings, store a new password or service account token in the keystore, change the Node.js heap, change **HTTPS**, and manage the service.

**HTTPS for browsers (`server.ssl.*`).** Elasticsearch's auto-configuration and the enrollment token secure the Kibana-to-Elasticsearch link only; they do not make Kibana itself serve HTTPS. To turn it on for an existing install, run `./kibana/reconfigure/linux.sh`, answer **yes** to "Change HTTPS settings?" and pick:

| Action | What it does |
| --- | --- |
| `existing` | Use your own certificate: a PEM certificate + private key, or a PKCS#12 (`.p12`/`.pfx`) keystore. A key passphrase or keystore password is stored in the Kibana keystore (`server.ssl.keyPassphrase` / `server.ssl.keystore.password`), not in `kibana.yml`. |
| `self-signed` | Generates `config/certs/kibana.{crt,key}` with `openssl` (valid 365 days, key mode 600, SAN list you choose). For testing only; browsers will warn. |
| `disable` | Sets `server.ssl.enabled: false` and keeps the certificate settings for later. |

The same choice is offered during install ("HTTPS mode", default `none`). Notes:

- PEM and PKCS#12 settings cannot be combined; the script removes the unused kind when you switch.
- The user running Kibana must be able to read the certificate and key files.
- Enabling HTTPS offers to switch `server.publicBaseUrl` from `http://` to `https://`. Kibana calls its own APIs through that URL when it is set, so a stale `http://` value breaks it.
- Anything that checks Kibana over plain HTTP (health checks, load balancers, bookmarks) must use `https://` afterwards. Kibana restarts to apply the change (the script offers it).
- Set `server.host` to `0.0.0.0` or the host's IP if browsers connect from other machines.

**Several Kibana instances behind a load balancer.** Per the [Kibana HA guidance](https://www.elastic.co/docs/deploy-manage/production-guidance/kibana-load-balance-traffic), every instance of one cluster must share `xpack.security.encryptionKey`, `xpack.encryptedSavedObjects.encryptionKey`, `xpack.reporting.encryptionKey`, the `xpack.security.authc.*` / `xpack.security.session.*` settings and `keyRotation.decryptionOnlyKeys`, and should use the same `xpack.security.cookieName`, `server.publicBaseUrl` and Kibana version. The scripts automate this:

- **Install:** answer **yes** to "Will this Kibana run behind a load balancer...?" and choose a role.
  - `first`: generates the shared keys. It then asks for `server.publicBaseUrl` (required, trailing slash removed), `server.host` (default `0.0.0.0`) and `xpack.security.cookieName`.
  - `additional`: defaults the key step to **`ssh`**, which reads the shared settings from an existing instance (`user@host` and the path of its `kibana.yml`) and writes them locally. You can instead choose `paste` (keys typed hidden, minimum 32 characters, matching Kibana's rule).
- **Reconfigure** (`./kibana/reconfigure/linux.sh`) has the same actions for an existing install. "Configure this instance for a load balancer?" sets `publicBaseUrl`, `server.host` and `cookieName`. "Change or sync the encryption keys?" offers `generate` (only keys not set yet), `ssh`, `paste` and `show` (prints the shared settings so you can copy them to another instance). Replacing existing keys asks first, because objects encrypted with the old keys become unreadable.
- **What `ssh` copies:** flat `key: value` lines for the keys above, `cookieName`, `session.*`, `authc.*` and `keyRotation.*`. Nested YAML (an `xpack:` block) is detected and warned about; copy those by hand. `server.name` is never copied, so it stays unique per host.
- The scripts also print the load balancer health-check URL (`/api/status`) and remind you if only one Elasticsearch host is configured (list all nodes in `elasticsearch.hosts` so Kibana can fail over). They do **not** create or configure the load balancer, keep instances in sync afterwards (repeat a change on every host), or set `server.selfHttp.target` (see the Kibana settings reference; whether your version supports it needs checking, and an unknown setting stops Kibana from starting).

### Logstash

| Action | From a checkout | Straight from GitHub |
| --- | --- | --- |
| Install | `./logstash/install/linux.sh` | `curl -o- https://raw.githubusercontent.com/adhamsabry-es/es-automations/refs/heads/main/logstash/install/linux.sh \| bash` |
| Reconfigure | `./logstash/reconfigure/linux.sh` | `curl -o- https://raw.githubusercontent.com/adhamsabry-es/es-automations/refs/heads/main/logstash/reconfigure/linux.sh \| bash` |
| Uninstall | `./logstash/uninstall/linux.sh` | `curl -o- https://raw.githubusercontent.com/adhamsabry-es/es-automations/refs/heads/main/logstash/uninstall/linux.sh \| bash` |

- **Install** prompts for `node.name`, `pipeline.workers`, `pipeline.batch.size` (`125`), `pipeline.batch.delay` (`50`), `queue.type` (`memory`), `queue.max_bytes`, `config.reload.automatic` (`false`), `api.http.host`/`port` (`127.0.0.1:9600`), `log.level`, and the JVM heap. It also writes a **starter pipeline** (`config/conf.d/main.conf`, input `beats` on `5044` by default, output to Elasticsearch or the console). The pipeline file is mode 600 because it can contain the Elasticsearch password.
- **Reconfigure** edits `logstash.yml` settings and the heap. Edit pipelines directly in `config/conf.d/`.

### Beats

One set of scripts covers **Filebeat, Metricbeat, Heartbeat, Auditbeat and Packetbeat**; each script asks which Beat (default `filebeat`). You can install several Beats side by side.

| Action | From a checkout | Straight from GitHub |
| --- | --- | --- |
| Install | `./beats/install/linux.sh` | `curl -o- https://raw.githubusercontent.com/adhamsabry-es/es-automations/refs/heads/main/beats/install/linux.sh \| bash` |
| Reconfigure | `./beats/reconfigure/linux.sh` | `curl -o- https://raw.githubusercontent.com/adhamsabry-es/es-automations/refs/heads/main/beats/reconfigure/linux.sh \| bash` |
| Uninstall | `./beats/uninstall/linux.sh` | `curl -o- https://raw.githubusercontent.com/adhamsabry-es/es-automations/refs/heads/main/beats/uninstall/linux.sh \| bash` |

- **Install** prompts: version, directory, `name`, `tags`, `logging.level`, the output (`elasticsearch` or `logstash`), hosts, username, CA file or fingerprint, `setup.kibana.host`, and modules to enable (Filebeat/Metricbeat, default `system`). The password is stored in the **Beats keystore** as `ES_PWD` and referenced from the config. It can test the output and run `<beat> setup` (default no).
- Only one output can be active; the installer replaces the default Elasticsearch block with your choice.
- **Auditbeat and Packetbeat need root**, so they are always set up as a systemd service running as root. Heartbeat's ICMP monitors need root or `setcap cap_net_raw+ep`.
- **Reconfigure** edits the settings above, updates the keystore password, enables/disables modules, and manages the service.

### Elastic Agent

Elastic Agent is different: its own `install` command copies the agent to `/opt/Elastic/Agent` (or `--base-path`) and registers a systemd service that **starts at boot**, so there is no separate auto-start or start step. The script uses `sudo` for that command.

| Action | From a checkout | Straight from GitHub |
| --- | --- | --- |
| Install | `./elastic-agent/install/linux.sh` | `curl -o- https://raw.githubusercontent.com/adhamsabry-es/es-automations/refs/heads/main/elastic-agent/install/linux.sh \| bash` |
| Reconfigure | `./elastic-agent/reconfigure/linux.sh` | `curl -o- https://raw.githubusercontent.com/adhamsabry-es/es-automations/refs/heads/main/elastic-agent/reconfigure/linux.sh \| bash` |
| Uninstall | `./elastic-agent/uninstall/linux.sh` | `curl -o- https://raw.githubusercontent.com/adhamsabry-es/es-automations/refs/heads/main/elastic-agent/uninstall/linux.sh \| bash` |

- **Install** modes: `fleet` (Fleet Server URL + enrollment token, optional CA / CA pin / tags / proxy / `--insecure`), `fleet-server` (Elasticsearch URL + service token, policy ID, port, certificates), or `standalone` (no enrollment). Tokens are entered hidden and masked in the command shown before it runs. Fleet modes need input, so they cannot be run with `--yes`. The agent version must not be newer than your Fleet Server / Kibana.
- **Reconfigure** actions: `status`, `reenroll` (new Fleet Server / token / CA via `elastic-agent enroll --force`) and `restart`. Policies and integrations for Fleet-managed agents are changed in Kibana > Fleet, not here.
- **Uninstall** runs `elastic-agent uninstall --force` (removes the service and the agent directory including local data and logs) and can delete the downloaded archive. Remove the agent from Fleet in Kibana afterwards or it shows as offline.


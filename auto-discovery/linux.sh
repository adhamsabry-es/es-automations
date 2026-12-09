#!/usr/bin/env bash
#
# Auto-discovery for Linux: finds running processes that Elastic can observe,
# says what technology they are and which instrumentation methods apply, and
# can (optionally) inject the Elastic APM Java agent into running JVMs.
#
#   ./auto-discovery/linux.sh                      # discover + report (read-only)
#   ./auto-discovery/linux.sh --json               # machine-readable report
#   sudo ./auto-discovery/linux.sh                 # root sees every process' libs/env
#   ./auto-discovery/linux.sh --inject \
#       --apm-server-url https://my-apm:8200 --apm-api-key XXXX
#
# or straight from GitHub:
#   curl -o- https://raw.githubusercontent.com/adhamsabry-es/es-automations/refs/heads/main/auto-discovery/linux.sh | bash
#
# Discovery is strictly read-only. Injection only happens with --inject, only
# for JVMs (the one runtime that supports attaching without a restart), and
# asks per process unless --yes is given.

set -uo pipefail

PROC_ROOT="${PROC_ROOT:-/proc}"   # overridable for testing

JSON=false
INJECT=false
ASSUME_YES=false
APM_URL=""
APM_SECRET=""
APM_API_KEY=""
APM_ENV=""
ATTACH_VERSION="latest"
ONLY_PIDS=""

usage() {
  cat <<'EOF'
Usage: linux.sh [options]

Discovery (default, read-only):
  --json                   Print the report as JSON instead of text
  --pid <pid[,pid...]>     Only look at these PIDs

Injection (Java only, opt-in):
  --inject                 Attach the Elastic APM Java agent to discovered JVMs
  --apm-server-url <url>   APM / managed OTLP-compatible intake URL   (required with --inject)
  --apm-api-key <key>      API key for the intake                     (or --apm-secret-token)
  --apm-secret-token <t>   Secret token for the intake
  --environment <name>     service.environment, e.g. production
  --attach-version <v>     apm-agent-attach-cli version (default: latest on Maven Central)
  --yes                    Do not ask before each attach

  -h, --help               Show this help
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --json) JSON=true ;;
    --pid) ONLY_PIDS=",${2:-},"; shift ;;
    --inject) INJECT=true ;;
    --apm-server-url) APM_URL="${2:-}"; shift ;;
    --apm-api-key) APM_API_KEY="${2:-}"; shift ;;
    --apm-secret-token) APM_SECRET="${2:-}"; shift ;;
    --environment) APM_ENV="${2:-}"; shift ;;
    --attach-version) ATTACH_VERSION="${2:-}"; shift ;;
    --yes|-y) ASSUME_YES=true ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
  shift
done

[[ "$(uname -s)" == "Linux" || "$PROC_ROOT" != "/proc" ]] || { echo "ERROR: this script is for Linux; use windows.ps1 on Windows." >&2; exit 1; }
[[ -d "$PROC_ROOT" ]] || { echo "ERROR: $PROC_ROOT not found." >&2; exit 1; }

if $INJECT; then
  [[ -n "$APM_URL" ]] || { echo "ERROR: --inject requires --apm-server-url." >&2; exit 2; }
  [[ -n "$APM_API_KEY" && -n "$APM_SECRET" ]] && { echo "ERROR: use either --apm-api-key or --apm-secret-token, not both." >&2; exit 2; }
fi

# ------------------------------------------------------------- data model ----
# Parallel arrays, one entry per discovered process (bash 3.2-compatible).
R_PID=(); R_USER=(); R_TECH=(); R_DETAIL=(); R_KIND=(); R_STATE=(); R_INJ=(); R_CMD=()

# ---------------------------------------------------------------- helpers ----

# Human-readable output goes to stdout, or to stderr in --json mode so stdout
# stays valid JSON.
OUT=1; $JSON && OUT=2
section() { printf '\n==== %s ====\n' "$1" >&"$OUT"; }
info()    { printf '  %s\n' "$1" >&"$OUT"; }
warn()    { printf '  ! %s\n' "$1" >&2; }

# Strip NULs, join args with spaces.
read_cmdline() { tr '\0' ' ' <"$PROC_ROOT/$1/cmdline" 2>/dev/null | sed 's/ *$//'; }

pid_user() {
  local uid
  uid="$(awk '/^Uid:/ {print $2}' "$PROC_ROOT/$1/status" 2>/dev/null)"
  [[ -n "$uid" ]] || { echo "?"; return; }
  getent passwd "$uid" 2>/dev/null | cut -d: -f1 | grep . || echo "$uid"
}

json_escape() {
  printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' -e 's/\t/\\t/g' | tr -d '\n\r'
}

truncate_str() {
  local s="$1" n="$2"
  (( ${#s} > n )) && s="${s:0:$((n-1))}..."
  printf '%s' "$s"
}

# ---------------------------------------------------------- classification ----
# Sets: TECH (runtime or product id), DETAIL (framework / product),
#       KIND (app | service | elastic), STATE (none | instrumented | elastic-component)
classify() {
  local pid="$1" exe base comm cmd libs env_hit fds
  TECH=""; DETAIL=""; KIND="app"; STATE="none"

  exe="$(readlink "$PROC_ROOT/$pid/exe" 2>/dev/null || true)"
  exe="${exe% (deleted)}"
  comm="$(cat "$PROC_ROOT/$pid/comm" 2>/dev/null || true)"
  cmd="$(read_cmdline "$pid")"
  base="$(basename "${exe:-$comm}")"
  [[ -n "$cmd" || -n "$exe" ]] || return 1   # kernel thread / not inspectable

  # Shared libraries are the most reliable runtime signal (works for embedded
  # runtimes and renamed binaries). Only readable for our own processes / root.
  libs="$(grep -aoE 'libjvm\.so|libcoreclr\.so|libpython3[0-9.]*\.so|libruby[0-9.]*\.so|libphp[0-9]*\.so|libnode\.so' \
            "$PROC_ROOT/$pid/maps" 2>/dev/null | sort -u | tr '\n' ' ')"

  # --- Elastic's own components --------------------------------------------
  case "$base" in
    elastic-agent|elastic-endpoint) TECH="elastic-agent"; DETAIL="Elastic Agent"; KIND="elastic"; STATE="elastic-component"; return 0 ;;
    filebeat|metricbeat|packetbeat|auditbeat|heartbeat|winlogbeat|journalbeat)
      TECH="beats"; DETAIL="$base"; KIND="elastic"; STATE="elastic-component"; return 0 ;;
    otelcol*|elastic-otel-collector|edot-collector) TECH="edot-collector"; DETAIL="OpenTelemetry Collector"; KIND="elastic"; STATE="elastic-component"; return 0 ;;
    apm-server) TECH="apm-server"; DETAIL="APM Server"; KIND="elastic"; STATE="elastic-component"; return 0 ;;
  esac

  # --- Runtimes -------------------------------------------------------------
  case "$base" in
    java|java[0-9]*|jsvc) TECH="java" ;;
    node|nodejs|bun)      TECH="nodejs" ;;
    python|python[0-9]*|uwsgi|gunicorn|uvicorn|celery) TECH="python" ;;
    dotnet)               TECH="dotnet" ;;
    ruby|ruby[0-9]*|puma|unicorn|passenger|sidekiq) TECH="ruby" ;;
    php|php[0-9]*|php-fpm*) TECH="php" ;;
    apache2|httpd|httpd.worker|apache) TECH="apache"; KIND="service"; DETAIL="Apache HTTP Server" ;;
    nginx)                TECH="nginx"; KIND="service"; DETAIL="NGINX" ;;
    haproxy)              TECH="haproxy"; KIND="service"; DETAIL="HAProxy" ;;
    mysqld|mariadbd|mysqld_safe) TECH="mysql"; KIND="service"; DETAIL="MySQL / MariaDB" ;;
    postgres|postmaster)  TECH="postgresql"; KIND="service"; DETAIL="PostgreSQL" ;;
    redis-server|valkey-server) TECH="redis"; KIND="service"; DETAIL="Redis / Valkey" ;;
    mongod|mongos)        TECH="mongodb"; KIND="service"; DETAIL="MongoDB" ;;
    beam.smp)             TECH="rabbitmq"; KIND="service"; DETAIL="RabbitMQ (Erlang VM)" ;;
    memcached)            TECH="memcached"; KIND="service"; DETAIL="Memcached" ;;
    etcd)                 TECH="etcd"; KIND="service"; DETAIL="etcd" ;;
    sqlservr)             TECH="mssql"; KIND="service"; DETAIL="Microsoft SQL Server" ;;
    dockerd)              TECH="docker"; KIND="service"; DETAIL="Docker Engine" ;;
    containerd)           TECH="containerd"; KIND="service"; DETAIL="containerd" ;;
    kubelet)              TECH="kubernetes"; KIND="service"; DETAIL="Kubernetes kubelet" ;;
    envoy)                TECH="envoy"; KIND="service"; DETAIL="Envoy proxy" ;;
    traefik)              TECH="traefik"; KIND="service"; DETAIL="Traefik" ;;
    prometheus)           TECH="prometheus"; KIND="service"; DETAIL="Prometheus" ;;
    *)
      case " $libs " in
        *libjvm.so*)    TECH="java" ;;
        *libcoreclr.so*) TECH="dotnet" ;;
        *libpython*)    TECH="python" ;;
        *libruby*)      TECH="ruby" ;;
        *libphp*)       TECH="php" ;;
        *libnode.so*)   TECH="nodejs" ;;
      esac
      ;;
  esac

  # Go binaries carry a "Go buildinf:" marker. Only probe unclassified,
  # non-system binaries (cheap enough, and avoids grepping all of /usr/bin).
  if [[ -z "$TECH" && -n "$exe" && -r "$exe" ]]; then
    case "$exe" in /usr/bin/*|/bin/*|/usr/sbin/*|/sbin/*|/lib/*|/usr/lib/*|/usr/libexec/*|/snap/*) ;; *)
      if grep -aqm1 'Go buildinf:' "$exe" 2>/dev/null; then TECH="go"; DETAIL="Go binary"; fi ;;
    esac
  fi

  [[ -n "$TECH" ]] || return 1

  # --- Framework / product refinement ---------------------------------------
  case "$TECH" in
    java)
      case "$cmd" in
        *org.elasticsearch.bootstrap*)        DETAIL="Elasticsearch";    KIND="elastic"; STATE="elastic-component"; TECH="elasticsearch" ;;
        *org.logstash*|*logstash-core*)        DETAIL="Logstash";         KIND="elastic"; STATE="elastic-component"; TECH="logstash" ;;
        *org.apache.catalina*|*catalina.base*) DETAIL="Apache Tomcat" ;;
        *org.eclipse.jetty*|*jetty-start*)     DETAIL="Jetty" ;;
        *jboss-modules*|*wildfly*)             DETAIL="WildFly / JBoss EAP" ;;
        *weblogic*)                            DETAIL="Oracle WebLogic" ;;
        *websphere*|*com.ibm.ws*)              DETAIL="IBM WebSphere" ;;
        *kafka.Kafka*)                         DETAIL="Apache Kafka broker"; KIND="service"; TECH="kafka" ;;
        *QuorumPeerMain*)                      DETAIL="Apache ZooKeeper";    KIND="service"; TECH="zookeeper" ;;
        *CassandraDaemon*)                     DETAIL="Apache Cassandra";    KIND="service"; TECH="cassandra" ;;
        *jenkins.war*|*hudson.*)               DETAIL="Jenkins" ;;
        *solr*start.jar*|*org.apache.solr*)    DETAIL="Apache Solr" ;;
        *io.quarkus*|*quarkus-run*)            DETAIL="Quarkus" ;;
        *spring*|*org.springframework*)        DETAIL="Spring" ;;
        *-jar*)                                DETAIL="Executable JAR" ;;
        *)                                     DETAIL="JVM application" ;;
      esac ;;
    nodejs)
      case "$cmd" in
        *kibana*)             DETAIL="Kibana"; KIND="elastic"; STATE="elastic-component"; TECH="kibana" ;;
        *next*)               DETAIL="Next.js" ;;
        *nest*)               DETAIL="NestJS" ;;
        *express*)            DETAIL="Express" ;;
        *pm2*)                DETAIL="PM2-managed app" ;;
        *)                    DETAIL="Node.js application" ;;
      esac ;;
    python)
      case "$cmd $base" in
        *gunicorn*|*uvicorn*|*hypercorn*) DETAIL="ASGI/WSGI server" ;;
        *uwsgi*)              DETAIL="uWSGI" ;;
        *celery*)             DETAIL="Celery worker" ;;
        *manage.py*|*django*) DETAIL="Django" ;;
        *flask*)              DETAIL="Flask" ;;
        *fastapi*)            DETAIL="FastAPI" ;;
        *)                    DETAIL="Python application" ;;
      esac ;;
    dotnet)  DETAIL=".NET (Core / 5+) application" ;;
    ruby)    case "$cmd" in *rails*|*puma*) DETAIL="Rails / Rack" ;; *sidekiq*) DETAIL="Sidekiq" ;; *) DETAIL="Ruby application" ;; esac ;;
    php)     case "$base" in php-fpm*) DETAIL="PHP-FPM" ;; *) DETAIL="PHP" ;; esac ;;
  esac

  # --- Already instrumented? --------------------------------------------------
  if [[ "$KIND" == "app" ]]; then
    case "$cmd" in
      *elastic-apm*|*elastic-otel*|*opentelemetry-javaagent*|*opentelemetry-instrument*|*@elastic/opentelemetry-node*|*elastic-apm-node*|*splunk-otel*|*dd-java-agent*)
        STATE="instrumented" ;;
    esac
    if [[ "$STATE" == "none" ]]; then
      # Environment-based config (own processes / root only).
      env_hit="$(tr '\0' '\n' <"$PROC_ROOT/$pid/environ" 2>/dev/null \
                 | grep -aE '^(ELASTIC_APM_|OTEL_EXPORTER_|OTEL_SERVICE_NAME|CORECLR_PROFILER=|DOTNET_STARTUP_HOOKS=)' | head -1 || true)"
      [[ -n "$env_hit" ]] && STATE="instrumented"
    fi
    if [[ "$STATE" == "none" && "$TECH" == "java" ]]; then
      # A runtime-attached Elastic agent leaves its jar open in the JVM.
      fds="$(ls -l "$PROC_ROOT/$pid/fd" 2>/dev/null | grep -aiE 'elastic-apm-agent|apm-agent' | head -1 || true)"
      [[ -n "$fds" ]] && STATE="instrumented"
    fi
  fi
  return 0
}

# Is this a technology we can attach to without restarting? (Only the JVM.)
can_inject() { [[ "$1" == "java" && "$2" == "app" ]]; }

# ---------------------------------------------------- instrumentation catalog ----
# Prints "CATEGORY|Method|Restart?|How" lines for a technology.
methods_for() {
  case "$1" in
    java)
      echo "APM|Elastic APM Java agent - runtime attach|no|java -jar apm-agent-attach-cli.jar --include-pid <PID> --config server_url=... (automated by --inject)"
      echo "APM|EDOT Java (OpenTelemetry)|yes|add -javaagent:/path/elastic-otel-javaagent.jar to the JVM args and set OTEL_* env vars"
      echo "APM|Elastic APM Java agent - -javaagent|yes|add -javaagent:/path/elastic-apm-agent.jar and elastic.apm.* properties"
      echo "Logs|Elastic Agent / Filebeat|no|collect application and GC logs" ;;
    nodejs)
      echo "APM|EDOT Node.js (OpenTelemetry)|yes|npm i @elastic/opentelemetry-node, start with --require @elastic/opentelemetry-node (no code change)"
      echo "APM|Elastic APM Node.js agent|yes|npm i elastic-apm-node, start with -r elastic-apm-node/start (or require it first in code)"
      echo "Logs|Elastic Agent / Filebeat|no|collect stdout/stderr or log files" ;;
    python)
      echo "APM|EDOT Python (OpenTelemetry)|yes|pip install elastic-opentelemetry; edot-bootstrap --action=install; run under opentelemetry-instrument (no code change)"
      echo "APM|Elastic APM Python agent|yes|pip install elastic-apm; add framework middleware / ELASTIC_APM_* settings"
      echo "Logs|Elastic Agent / Filebeat|no|collect application logs" ;;
    dotnet)
      echo "APM|EDOT .NET (OpenTelemetry) auto-instrumentation|yes|install the EDOT .NET auto-instrumentation and set the profiler env vars (CORECLR_ENABLE_PROFILING, OTEL_DOTNET_AUTO_HOME, ...) for the service"
      echo "APM|Elastic APM .NET agent|yes|Elastic.Apm.NetCoreAll NuGet package, or the profiler-based zero-code-change auto-instrumentation"
      echo "Logs|Elastic Agent / Filebeat|no|collect application logs" ;;
    go)
      echo "APM|EDOT Go - eBPF auto-instrumentation|yes*|runs as a privileged sidecar/agent targeting the binary (Linux, needs root/CAP_SYS_PTRACE + eBPF); no code change (*app must be started after the instrumentation)"
      echo "APM|Elastic APM Go agent / EDOT Go SDK|yes|code change: add the SDK and rebuild"
      echo "Profiling|Universal Profiling|no|host-wide eBPF profiler, no instrumentation needed" ;;
    ruby)
      echo "APM|Elastic APM Ruby agent|yes|add the elastic-apm gem (Rails/Rack auto-hooks), configure via config/elastic_apm.yml or ELASTIC_APM_*"
      echo "APM|EDOT Ruby (OpenTelemetry)|yes|add the EDOT Ruby gem and initialize at startup"
      echo "Logs|Elastic Agent / Filebeat|no|collect application logs" ;;
    php)
      echo "APM|EDOT PHP (OpenTelemetry)|yes|install the EDOT PHP package (deb/rpm/apk), restart php-fpm/Apache; no code change"
      echo "Logs|Elastic Agent / Filebeat|no|collect application logs" ;;
    apache)    echo "Integration|Elastic Agent: Apache HTTP Server|no|access/error logs + mod_status metrics"; echo "APM|Apache httpd OpenTelemetry module|yes|add the OTel httpd module and configure the exporter" ;;
    nginx)     echo "Integration|Elastic Agent: NGINX|no|access/error logs + stub_status metrics"; echo "APM|NGINX OpenTelemetry module (ngx_otel_module)|yes|load the module and enable tracing" ;;
    haproxy)   echo "Integration|Elastic Agent: HAProxy|no|logs + stats metrics" ;;
    mysql)     echo "Integration|Elastic Agent: MySQL|no|slow/error logs + status metrics" ;;
    postgresql) echo "Integration|Elastic Agent: PostgreSQL|no|logs + statistics metrics" ;;
    redis)     echo "Integration|Elastic Agent: Redis|no|logs + INFO/key metrics" ;;
    mongodb)   echo "Integration|Elastic Agent: MongoDB|no|logs + server status metrics" ;;
    rabbitmq)  echo "Integration|Elastic Agent: RabbitMQ|no|logs + management API metrics" ;;
    memcached) echo "Integration|Elastic Agent: Memcached|no|stats metrics" ;;
    etcd)      echo "Integration|Elastic Agent: etcd|no|metrics endpoint" ;;
    mssql)     echo "Integration|Elastic Agent: Microsoft SQL Server|no|logs + performance counters/metrics" ;;
    docker)    echo "Integration|Elastic Agent: Docker|no|container metrics and logs" ;;
    containerd) echo "Integration|Elastic Agent: Containerd|no|container metrics" ;;
    kubernetes) echo "Integration|Elastic Agent: Kubernetes|no|node/pod metrics, or run Elastic Agent as a DaemonSet" ;;
    envoy)     echo "Integration|Elastic Agent: Envoy Proxy|no|access logs + stats metrics" ;;
    traefik)   echo "Integration|Elastic Agent: Traefik|no|access logs + metrics" ;;
    prometheus) echo "Integration|Elastic Agent: Prometheus|no|scrape/remote-write metrics" ;;
    kafka)     echo "Integration|Elastic Agent: Apache Kafka|no|broker logs + JMX metrics"; echo "APM|EDOT Java / APM Java agent|yes|only if you want broker traces (rarely needed)" ;;
    zookeeper) echo "Integration|Elastic Agent: Apache ZooKeeper|no|logs + mntr metrics" ;;
    cassandra) echo "Integration|Elastic Agent: Cassandra|no|logs + JMX metrics" ;;
    elasticsearch) echo "Monitoring|Elastic Agent: Elasticsearch integration (stack monitoring)|no|ES metrics and logs" ;;
    logstash)  echo "Monitoring|Elastic Agent: Logstash integration (stack monitoring)|no|Logstash metrics and logs" ;;
    kibana)    echo "Monitoring|Elastic Agent: Kibana integration (stack monitoring)|no|Kibana metrics and logs" ;;
    elastic-agent|beats|edot-collector|apm-server)
               echo "None|Already an Elastic component|-|nothing to instrument; manage via Fleet / its own config" ;;
  esac
}

# ------------------------------------------------------------- discovery ----
discover() {
  local d pid
  for d in "$PROC_ROOT"/[0-9]*; do
    pid="${d##*/}"
    [[ "$pid" == "$$" ]] && continue
    [[ -z "$ONLY_PIDS" || "$ONLY_PIDS" == *",$pid,"* ]] || continue
    classify "$pid" || continue
    R_PID+=("$pid")
    R_USER+=("$(pid_user "$pid")")
    R_TECH+=("$TECH")
    R_DETAIL+=("$DETAIL")
    R_KIND+=("$KIND")
    R_STATE+=("$STATE")
    if can_inject "$TECH" "$KIND" && [[ "$STATE" == "none" ]]; then R_INJ+=("yes"); else R_INJ+=("no"); fi
    R_CMD+=("$(read_cmdline "$pid")")
  done
}

# ---------------------------------------------------------------- reports ----
state_label() {
  case "$1" in
    none) echo "not instrumented" ;;
    instrumented) echo "already instrumented" ;;
    elastic-component) echo "elastic component" ;;
  esac
}

report_text() {
  local i n=${#R_PID[@]} t seen=" "
  section "Host"
  info "Hostname : $(hostname 2>/dev/null)"
  info "OS       : $(. /etc/os-release 2>/dev/null && echo "${PRETTY_NAME:-Linux}" || uname -sr)  ($(uname -m))"
  info "Run as   : $(id -un) (uid $(id -u))$([[ $(id -u) -ne 0 ]] && echo " - non-root: library/env checks are limited to your own processes")"

  section "Discovered processes ($n)"
  if (( n == 0 )); then info "Nothing instrumentable found."; return; fi
  printf '  %-8s %-12s %-14s %-26s %-20s %s\n' PID USER TECH DETAIL STATE INJECTABLE
  for ((i=0; i<n; i++)); do
    printf '  %-8s %-12s %-14s %-26s %-20s %s\n' \
      "${R_PID[i]}" "$(truncate_str "${R_USER[i]}" 12)" "${R_TECH[i]}" "$(truncate_str "${R_DETAIL[i]}" 26)" \
      "$(state_label "${R_STATE[i]}")" "${R_INJ[i]}"
  done

  section "Instrumentation methods per technology"
  for ((i=0; i<n; i++)); do
    t="${R_TECH[i]}"
    [[ "$seen" == *" $t "* ]] && continue
    seen+="$t "
    local pids="" j
    for ((j=0; j<n; j++)); do [[ "${R_TECH[j]}" == "$t" ]] && pids+="${pids:+, }${R_PID[j]}"; done
    printf '\n  %s  (PIDs: %s)\n' "$t" "$pids"
    methods_for "$t" | while IFS='|' read -r cat name restart how; do
      printf '    [%s] %s\n        restart: %s | %s\n' "$cat" "$name" "$restart" "$how"
    done
  done
  printf '\n  Universal Profiling (eBPF, zero instrumentation) also applies to every native/JVM/Python/Node process on this host.\n'
  printf '  Docs: https://www.elastic.co/docs/reference/opentelemetry  |  https://www.elastic.co/docs/reference/apm-agents\n'
}

report_json() {
  local i n=${#R_PID[@]} first=true line
  printf '{"host":"%s","processes":[' "$(json_escape "$(hostname 2>/dev/null)")"
  for ((i=0; i<n; i++)); do
    $first || printf ','
    first=false
    printf '\n {"pid":%s,"user":"%s","technology":"%s","detail":"%s","kind":"%s","state":"%s","injectable":%s,"command":"%s","methods":[' \
      "${R_PID[i]}" "$(json_escape "${R_USER[i]}")" "${R_TECH[i]}" "$(json_escape "${R_DETAIL[i]}")" \
      "${R_KIND[i]}" "${R_STATE[i]}" "$([[ "${R_INJ[i]}" == yes ]] && echo true || echo false)" "$(json_escape "${R_CMD[i]}")"
    local mfirst=true
    while IFS='|' read -r cat name restart how; do
      $mfirst || printf ','
      mfirst=false
      printf '{"category":"%s","method":"%s","restart":"%s","how":"%s"}' \
        "$(json_escape "$cat")" "$(json_escape "$name")" "$(json_escape "$restart")" "$(json_escape "$how")"
    done < <(methods_for "${R_TECH[i]}")
    printf ']}'
  done
  printf '\n]}\n'
}

# ------------------------------------------------------------- injection ----
# Only the JVM can be instrumented in place; every other runtime needs a
# restart with new flags/env, which we deliberately never do unattended.

confirm() {
  $ASSUME_YES && return 0
  local reply=""
  read -r -p "  $1 [y/N]: " reply </dev/tty >&2 || true
  [[ "$reply" =~ ^[Yy] ]]
}

fetch() { # fetch URL DEST
  if command -v curl >/dev/null; then curl -fsSL "$1" -o "$2"; else wget -q "$1" -O "$2"; fi
}

STATE_DIR=""
ATTACH_JAR=""

prepare_attacher() {
  command -v curl >/dev/null || command -v wget >/dev/null || { warn "curl or wget is required to download the attacher."; return 1; }
  if [[ "$(id -u)" -eq 0 ]]; then STATE_DIR="/var/tmp/elastic-auto-discovery"; else STATE_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/elastic-auto-discovery"; fi
  mkdir -p "$STATE_DIR" && chmod 755 "$STATE_DIR" || return 1

  local ver="$ATTACH_VERSION" base="https://repo1.maven.org/maven2/co/elastic/apm/apm-agent-attach-cli"
  if [[ "$ver" == "latest" ]]; then
    local meta="$STATE_DIR/maven-metadata.xml"
    fetch "$base/maven-metadata.xml" "$meta" || { warn "Could not reach Maven Central."; return 1; }
    ver="$(sed -n 's:.*<release>\(.*\)</release>.*:\1:p' "$meta" | head -1)"
    [[ -n "$ver" ]] || { warn "Could not determine the latest attacher version."; return 1; }
  fi
  ATTACH_JAR="$STATE_DIR/apm-agent-attach-cli-$ver.jar"
  if [[ ! -s "$ATTACH_JAR" ]]; then
    info "Downloading apm-agent-attach-cli $ver from Maven Central..."
    fetch "$base/$ver/apm-agent-attach-cli-$ver.jar" "$ATTACH_JAR" || { rm -f "$ATTACH_JAR"; warn "Download failed."; return 1; }
    # Verify against the checksum Maven Central publishes.
    local want got
    want="$(curl -fsSL "$base/$ver/apm-agent-attach-cli-$ver.jar.sha1" 2>/dev/null | awk '{print $1}')"
    got="$(sha1sum "$ATTACH_JAR" 2>/dev/null | awk '{print $1}')"
    if [[ -n "$want" && "$want" != "$got" ]]; then rm -f "$ATTACH_JAR"; warn "Checksum mismatch for the attacher; aborting."; return 1; fi
  fi
  chmod 644 "$ATTACH_JAR"
}

inject_java() { # inject_java <index>
  local i="$1" pid="${R_PID[$1]}" user="${R_USER[$1]}" java conf=""
  java="$(readlink "$PROC_ROOT/$pid/exe" 2>/dev/null || true)"; java="${java% (deleted)}"
  [[ -x "$java" ]] || { warn "PID $pid: cannot locate the JVM binary (run as root?)."; return 1; }

  if [[ "$(id -u)" -ne 0 && "$user" != "$(id -un)" ]]; then
    warn "PID $pid runs as '$user'; re-run with sudo (or as that user) to attach."; return 1
  fi

  local args=(--include-pid "$pid" --config "server_url=$APM_URL")
  [[ -n "$APM_ENV" ]] && args+=(--config "environment=$APM_ENV")
  if [[ -n "$APM_API_KEY$APM_SECRET" ]]; then
    # Keep credentials out of `ps`: hand them over via a private config file.
    conf="$STATE_DIR/elastic-apm-$pid.properties"
    ( umask 077
      { [[ -n "$APM_API_KEY" ]] && echo "api_key=$APM_API_KEY"; [[ -n "$APM_SECRET" ]] && echo "secret_token=$APM_SECRET"; } >"$conf" )
    [[ "$(id -u)" -eq 0 ]] && chown "$user" "$conf" 2>/dev/null
    args+=(--config "config_file=$conf")
  fi

  info "Attaching to PID $pid ($user) using $java"
  # The attacher forks as the target's user itself when run as root.
  if "$java" -jar "$ATTACH_JAR" "${args[@]}" >&2; then
    info "PID $pid: attach command completed (not persistent across JVM restarts). The agent may still refuse to start, e.g. on JVM tools; check the JVM output."
  else
    warn "PID $pid: attach failed (JRE without jdk.attach, non-HotSpot/OpenJ9 mismatch, or a container JVM?)."
    return 1
  fi
}

run_injection() {
  local i n=${#R_PID[@]} todo=0 ok=0 fail=0
  section "Injection (Elastic APM Java agent -> $APM_URL)"
  for ((i=0; i<n; i++)); do [[ "${R_INJ[i]}" == yes ]] && todo=$((todo+1)); done
  if (( todo == 0 )); then info "No injectable (uninstrumented) JVMs found."; return; fi
  prepare_attacher || return 1
  for ((i=0; i<n; i++)); do
    [[ "${R_INJ[i]}" == yes ]] || continue
    confirm "Attach to PID ${R_PID[i]} [${R_DETAIL[i]}] ${R_CMD[i]:0:70}?" || { info "Skipped PID ${R_PID[i]}."; continue; }
    if inject_java "$i"; then ok=$((ok+1)); else fail=$((fail+1)); fi
  done
  info "Done: $ok attached, $fail failed. Check Kibana > Observability > APM > Services."
}

# ------------------------------------------------------------------- main ----
discover
if $JSON; then report_json; else report_text; fi
$INJECT && run_injection
exit 0

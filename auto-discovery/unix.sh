#!/usr/bin/env bash
#
# Auto-discovery for Linux and macOS (implementation behind linux.sh and
# macos.sh; run either of those): finds running processes that Elastic can observe,
# says what technology they are and which instrumentation methods apply, and
# can (optionally) inject the Elastic APM Java agent into running JVMs.
#
#   ./auto-discovery/linux.sh   (or macos.sh)      # discover + report (read-only)
#   ./auto-discovery/linux.sh --json               # machine-readable report
#   sudo ./auto-discovery/linux.sh                 # root sees every process' libs/env
#   ./auto-discovery/linux.sh --target docker,kubernetes   # pick where to discover
#   ./auto-discovery/linux.sh --inject \
#       --apm-server-url https://my-apm:8200 --apm-api-key XXXX
#
# or straight from GitHub:
#   curl -o- https://raw.githubusercontent.com/adhamsabry-es/es-automations/refs/heads/main/auto-discovery/linux.sh | bash
#
# Besides the host, it detects a usable Docker client and a Kubernetes /
# OpenShift cluster (kubectl / oc) and lets you choose which to discover.
#
# Discovery is strictly read-only. Injection only happens with --inject and
# asks per target unless --yes is given:
#   host / docker  -> Elastic APM Java agent attach (JVMs only, no restart)
#   kubernetes /
#   openshift      -> annotates the workload for the OpenTelemetry Operator
#                     (rolling restart); only if an Instrumentation exists.

set -uo pipefail

PROC_ROOT="${PROC_ROOT:-/proc}"   # overridable for testing

# macOS has no /proc: process data comes from ps instead (no library/fd
# inspection there, so runtime detection relies on the executable and args).
IS_DARWIN=false
[[ "$(uname -s)" == "Darwin" && "$PROC_ROOT" == "/proc" ]] && IS_DARWIN=true

JSON=false
INJECT=false
ASSUME_YES=false
APM_URL=""
APM_SECRET=""
APM_API_KEY=""
APM_ENV=""
ATTACH_VERSION="latest"
ONLY_PIDS=""
DEEP=""             # true | false | empty = ask (containers only)
SHOW_INSTR=""       # true | false | empty = ask when some are found (default: show)
TARGETS=""          # host,docker,kubernetes,openshift,all (empty = ask / host)
KCONTEXT=""
NAMESPACE=""

usage() {
  cat <<'EOF'
Usage: linux.sh|macos.sh [options]

Discovery (default, read-only):
  --target <list>          Where to discover: host, docker, kubernetes, openshift, all
                           (comma separated). Default: ask when more than one is
                           available and a terminal is attached, otherwise host.
  --context <name>         kubectl/oc context to use
  --namespace <ns[,ns]>    Only these namespaces (default: ask, or all non-system namespaces)
  --deep                   Containers: also exec into them (read-only) to see the real processes
  --no-deep                Containers: never exec; use image/spec-based detection only
  --show-instrumented      Include processes that are already instrumented (default when not asked)
  --hide-instrumented      Leave out already-instrumented processes
  --json                   Print the report as JSON instead of text
  --pid <pid[,pid...]>     Only look at these host PIDs

Injection (opt-in):
  --inject                 host/docker: attach the Elastic APM Java agent to JVMs
                           kubernetes/openshift: annotate workloads for the OTel Operator
  --apm-server-url <url>   APM intake URL (required for host/docker injection)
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
    --deep) DEEP=true ;;
    --no-deep) DEEP=false ;;
    --show-instrumented) SHOW_INSTR=true ;;
    --hide-instrumented) SHOW_INSTR=false ;;
    --target) TARGETS="${2:-}"; shift ;;
    --context) KCONTEXT="${2:-}"; shift ;;
    --namespace|-n) NAMESPACE="${2:-}"; shift ;;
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

$IS_DARWIN || [[ "$(uname -s)" == "Linux" || "$PROC_ROOT" != "/proc" ]] || { echo "ERROR: this script is for Linux and macOS; use windows.ps1 on Windows." >&2; exit 1; }
$IS_DARWIN || [[ -d "$PROC_ROOT" ]] || { echo "ERROR: $PROC_ROOT not found." >&2; exit 1; }

if $INJECT && [[ -n "$APM_API_KEY" && -n "$APM_SECRET" ]]; then
  echo "ERROR: use either --apm-api-key or --apm-secret-token, not both." >&2; exit 2
fi

# ------------------------------------------------------------- data model ----
# Parallel arrays, one entry per discovered process (bash 3.2-compatible).
R_SCOPE=(); R_REF=(); R_META=(); R_PID=(); R_USER=(); R_TECH=(); R_DETAIL=(); R_KIND=(); R_STATE=(); R_INJ=(); R_CMD=()

# ---------------------------------------------------------------- helpers ----

# Human-readable output goes to stdout, or to stderr in --json mode so stdout
# stays valid JSON.
OUT=1; $JSON && OUT=2
section() { printf '\n==== %s ====\n' "$1" >&"$OUT"; }
info()    { printf '  %s\n' "$1" >&"$OUT"; }
warn()    { printf '  ! %s\n' "$1" >&2; }
have_tty() { ! $ASSUME_YES && { : </dev/tty; } 2>/dev/null; }

# Strip NULs, join args with spaces.
read_cmdline() {
  if $IS_DARWIN; then ps -ww -o command= -p "$1" 2>/dev/null | sed 's/ *$//'
  else { tr '\0' ' ' <"$PROC_ROOT/$1/cmdline"; } 2>/dev/null | sed 's/ *$//'; fi
}

# Path of the process' executable (empty when not inspectable).
pid_exe() {
  local e
  if $IS_DARWIN; then e="$(ps -o comm= -p "$1" 2>/dev/null | sed 's/ *$//')"
  else e="$(readlink "$PROC_ROOT/$1/exe" 2>/dev/null || true)"; fi
  printf '%s' "${e% (deleted)}"
}

pid_user() {
  if $IS_DARWIN; then ps -o user= -p "$1" 2>/dev/null | tr -d ' ' | grep . || echo "?"; return; fi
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
# Framework / product refinement. Uses and updates TECH, DETAIL, KIND, STATE.
refine() {
  local cmd="$1" base="$2"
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

}

# Does a command line already load an Elastic / OTel agent?
instrumented_cmd() {
  case "$1" in
    *elastic-apm*|*elastic-otel*|*opentelemetry-javaagent*|*opentelemetry-instrument*|*@elastic/opentelemetry-node*|*elastic-apm-node*|*splunk-otel*|*dd-java-agent*) return 0 ;;
  esac
  return 1
}

# Classify a container / workload from its image and command (no /proc access).
#   classify_text <image> <command+args> <env var names> <annotation keys>
EV_INSTR=false; EV_TECH=""   # set per container from pod evidence
classify_text() {
  local img cmd="$2" envs="$3" ann="$4" name text
  img="$(printf '%s' "$1" | tr 'A-Z' 'a-z')"
  name="${img##*/}"; name="${name%%[:@]*}"
  text="$img $(printf '%s' "$cmd" | tr 'A-Z' 'a-z')"
  TECH=""; DETAIL=""; KIND="app"; STATE="none"

  case "$name" in
    *traefik*)      TECH="traefik"; DETAIL="Traefik"; KIND="service" ;;
    *coredns*)      TECH="coredns"; DETAIL="CoreDNS"; KIND="service" ;;
    elastic-agent*|elastic-otel-collector*) TECH="elastic-agent"; DETAIL="Elastic Agent / EDOT Collector"; KIND="elastic" ;;
    filebeat|metricbeat|packetbeat|auditbeat|heartbeat) TECH="beats"; DETAIL="$name"; KIND="elastic" ;;
    elasticsearch*) TECH="elasticsearch"; DETAIL="Elasticsearch"; KIND="elastic" ;;
    kibana*)        TECH="kibana"; DETAIL="Kibana"; KIND="elastic" ;;
    logstash*)      TECH="logstash"; DETAIL="Logstash"; KIND="elastic" ;;
    apm-server*)    TECH="apm-server"; DETAIL="APM Server"; KIND="elastic" ;;
    nginx*)         TECH="nginx"; DETAIL="NGINX"; KIND="service" ;;
    httpd*|apache*) TECH="apache"; DETAIL="Apache HTTP Server"; KIND="service" ;;
    haproxy*)       TECH="haproxy"; DETAIL="HAProxy"; KIND="service" ;;
    mysql*|mariadb*) TECH="mysql"; DETAIL="MySQL / MariaDB"; KIND="service" ;;
    postgres*|postgis*) TECH="postgresql"; DETAIL="PostgreSQL"; KIND="service" ;;
    redis*|valkey*) TECH="redis"; DETAIL="Redis / Valkey"; KIND="service" ;;
    mongo*)         TECH="mongodb"; DETAIL="MongoDB"; KIND="service" ;;
    rabbitmq*)      TECH="rabbitmq"; DETAIL="RabbitMQ"; KIND="service" ;;
    memcached*)     TECH="memcached"; DETAIL="Memcached"; KIND="service" ;;
    etcd*)          TECH="etcd"; DETAIL="etcd"; KIND="service" ;;
    *kafka*)        TECH="kafka"; DETAIL="Apache Kafka"; KIND="service" ;;
    zookeeper*)     TECH="zookeeper"; DETAIL="Apache ZooKeeper"; KIND="service" ;;
    cassandra*)     TECH="cassandra"; DETAIL="Apache Cassandra"; KIND="service" ;;
    envoy*)         TECH="envoy"; DETAIL="Envoy proxy"; KIND="service" ;;
    prometheus*)    TECH="prometheus"; DETAIL="Prometheus"; KIND="service" ;;
  esac
  if [[ "$KIND" != "app" ]]; then
    [[ "$KIND" == "elastic" ]] && STATE="elastic-component"
    return 0
  fi

  # Match on the image's basename and whole command words, not the registry path.
  text=" $name $(printf '%s' "$cmd" | tr 'A-Z' 'a-z') "
  case "$text" in
    *dotnet*|*aspnet*)                                                TECH="dotnet" ;;
    *openjdk*|*temurin*|*corretto*|*tomcat*|*jetty*|*wildfly*|*quarkus*|*\ java\ *|*/java\ *|*\ -jar\ *|*\ jdk*|*\ jre*) TECH="java" ;;
    *\ node\ *|*/node\ *|*\ npm\ *|*\ yarn\ *|*pm2*)                TECH="nodejs" ;;
    *python*|*gunicorn*|*uvicorn*|*django*|*celery*)                  TECH="python" ;;
    *\ ruby*|*/ruby*|*\ rails\ *|*\ puma*|*sidekiq*)                  TECH="ruby" ;;
    *php*|*wordpress*|*drupal*)                                       TECH="php" ;;
    *drawio*|*diagrams.net*)                                          TECH="java" ;;   # draw.io ships on Tomcat
    *code-server*)                                                    TECH="nodejs" ;;
  esac
  # Evidence from running pods (injected init containers / env) beats guessing.
  [[ -n "$TECH" ]] || TECH="$EV_TECH"
  if [[ -z "$TECH" ]]; then
    # Runtime not identified: still list it so nothing silently disappears.
    TECH="unknown"; DETAIL="$name"
    $EV_INSTR && STATE="instrumented"
    return 0
  fi
  refine "$cmd" "$name"

  if $EV_INSTR || instrumented_cmd "$cmd" || [[ " $envs " == *" ELASTIC_APM_"* || " $envs " == *" OTEL_"* || "$envs" == *"CORECLR_PROFILER"* ]] \
     || [[ "$ann" == *"instrumentation.opentelemetry.io/inject-"* || "$ann" == *"co.elastic.apm/attach"* ]]; then
    [[ "$KIND" == "app" ]] && STATE="instrumented"
  fi
  return 0
}

# Sets: TECH (runtime or product id), DETAIL (framework / product),
#       KIND (app | service | elastic), STATE (none | instrumented | elastic-component)
classify() {
  local pid="$1" exe comm cmd libs=""
  exe="$(pid_exe "$pid")"
  if $IS_DARWIN; then comm="$(basename "$exe")"; else comm="$(cat "$PROC_ROOT/$pid/comm" 2>/dev/null || true)"; fi
  cmd="$(read_cmdline "$pid")"
  [[ -n "$cmd" || -n "$exe" ]] || return 1   # kernel thread / not inspectable
  # Shared libraries are the most reliable runtime signal (works for embedded
  # runtimes and renamed binaries). Only readable for our own processes / root.
  $IS_DARWIN || libs="$(grep -aoE 'libjvm\.so|libcoreclr\.so|libpython3[0-9.]*\.so|libruby[0-9.]*\.so|libphp[0-9]*\.so|libnode\.so' \
            "$PROC_ROOT/$pid/maps" 2>/dev/null | sort -u | tr '\n' ' ')"
  classify_data "$exe" "$comm" "$cmd" "$libs" "" "" "$pid"
}

# Core classifier. Inputs come from /proc (local, <pid> given) or from the
# in-container probe (remote, <pid> empty: env_hit/fd_hit already supplied).
classify_data() { # exe comm cmd libs env_hit fd_hit [pid]
  local exe="$1" comm="$2" cmd="$3" libs="$4" env_hit="$5" fds="$6" pid="${7:-}" base
  TECH=""; DETAIL=""; KIND="app"; STATE="none"
  base="$(basename "${exe:-$comm}")"
  [[ -n "$cmd" || -n "$exe" ]] || return 1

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
  if [[ -z "$TECH" && -n "$pid" && -n "$exe" && -r "$exe" ]]; then
    case "$exe" in /usr/bin/*|/bin/*|/usr/sbin/*|/sbin/*|/lib/*|/usr/lib/*|/usr/libexec/*|/snap/*|/System/*|/Library/Apple/*|/Applications/*.app/*) ;; *)
      # The marker sits near the start of the binary; don't read multi-GB files.
      if head -c 16777216 "$exe" 2>/dev/null | grep -aqm1 'Go buildinf:'; then TECH="go"; DETAIL="Go binary"; fi ;;
    esac
  fi

  [[ -n "$TECH" ]] || return 1

  refine "$cmd" "$base"

  # --- Already instrumented? --------------------------------------------------
  if [[ "$KIND" == "app" ]]; then
    instrumented_cmd "$cmd" && STATE="instrumented"
    if [[ "$STATE" == "none" && -z "$env_hit" && -n "$pid" ]]; then
      # Environment-based config (own processes / root only).
      if $IS_DARWIN; then   # `ps -E` appends the environment
        env_hit="$(ps -ww -E -o command= -p "$pid" 2>/dev/null \
                   | grep -aoE ' (ELASTIC_APM_[A-Z_]*|OTEL_EXPORTER_[A-Z_]*|OTEL_SERVICE_NAME|CORECLR_PROFILER|DOTNET_STARTUP_HOOKS)=' | head -1 || true)"
      else
        env_hit="$({ tr '\0' '\n' <"$PROC_ROOT/$pid/environ"; } 2>/dev/null \
                   | grep -aE '^(ELASTIC_APM_|OTEL_EXPORTER_|OTEL_SERVICE_NAME|CORECLR_PROFILER=|DOTNET_STARTUP_HOOKS=)' | head -1 || true)"
      fi
    fi
    [[ -n "$env_hit" ]] && STATE="instrumented"
    if [[ "$STATE" == "none" && -z "$fds" && -n "$pid" && "$TECH" == "java" ]] && ! $IS_DARWIN; then
      # A runtime-attached Elastic agent leaves its jar open in the JVM.
      fds="$(ls -l "$PROC_ROOT/$pid/fd" 2>/dev/null | grep -aiE 'elastic-apm-agent|apm-agent' | head -1 || true)"
    fi
    [[ -n "$fds" ]] && STATE="instrumented"
  fi
  return 0
}

# ---------------------------------------------------- instrumentation catalog ----
# Prints "CATEGORY|Method|Restart?|How" lines for a technology.
methods_all() {
  case "$1" in
    unknown)
      echo "Logs|Elastic Agent / Filebeat|no|collect logs and metrics without knowing the runtime"
      echo "Detection|Runtime not identified|-|re-run with --deep to inspect the running processes, or check the image/Dockerfile" ;;
    coredns)   echo "Integration|Elastic Agent: CoreDNS|no|logs + metrics" ;;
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

# ---------------------------------------------------------------- targets ----
# Which places can we discover in? Always the host; plus Docker, Kubernetes and
# OpenShift when a working client is found.
AVAIL=()           # e.g. host docker kubernetes
AVAIL_NOTE=()      # human-readable note per entry
K=""               # kubectl or oc
KCTX=()            # --context args
K_FLAVOR=""        # kubernetes | openshift
DOCKER_COUNT=0

in_list() { [[ ",$1," == *",$2,"* ]]; }

detect_targets() {
  AVAIL=(host); AVAIL_NOTE=("this machine's processes")

  if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
    DOCKER_COUNT="$(docker ps -q 2>/dev/null | wc -l | tr -d ' ')"
    AVAIL+=(docker); AVAIL_NOTE+=("$DOCKER_COUNT running container(s)")
  fi

  local cli=""
  command -v kubectl >/dev/null 2>&1 && cli="kubectl"
  [[ -z "$cli" ]] && command -v oc >/dev/null 2>&1 && cli="oc"
  if [[ -n "$cli" ]]; then
    K="$cli"; KCTX=(); [[ -n "$KCONTEXT" ]] && KCTX=(--context "$KCONTEXT")
    if "$K" ${KCTX[@]+"${KCTX[@]}"} get --raw=/version --request-timeout=6s >/dev/null 2>&1; then
      K_FLAVOR="kubernetes"
      if "$K" ${KCTX[@]+"${KCTX[@]}"} get --raw=/apis/route.openshift.io --request-timeout=6s >/dev/null 2>&1; then
        K_FLAVOR="openshift"
        command -v oc >/dev/null 2>&1 && K="oc"
      fi
      AVAIL+=("$K_FLAVOR"); AVAIL_NOTE+=("cluster reachable via $K, context: $("$K" ${KCTX[@]+"${KCTX[@]}"} config current-context 2>/dev/null || echo default)")
    else
      K=""
    fi
  fi
}

# Fills SELECTED (comma list) from --target, a prompt, or the default (host).
choose_targets() {
  local i req="$TARGETS" avail_list="" reply
  for t in "${AVAIL[@]}"; do avail_list+="${avail_list:+,}$t"; done

  if [[ -n "$req" ]]; then
    [[ "$req" == "all" ]] && req="$avail_list"
    SELECTED=""
    for t in ${req//,/ }; do
      case "$t" in
        k8s|kube) t="kubernetes" ;;
        ocp) t="openshift" ;;
      esac
      if in_list "$avail_list" "$t"; then SELECTED+="${SELECTED:+,}$t"
      else warn "Target '$t' is not available here (available: $avail_list); skipping."; fi
    done
    [[ -n "$SELECTED" ]] || { echo "ERROR: none of the requested targets are available." >&2; exit 1; }
    return
  fi

  if (( ${#AVAIL[@]} > 1 )) && ! $ASSUME_YES && { : </dev/tty; } 2>/dev/null; then
    {
      printf '\nDiscovery can run on:\n'
      for ((i=0; i<${#AVAIL[@]}; i++)); do printf '  %d) %-11s %s\n' $((i+1)) "${AVAIL[i]}" "${AVAIL_NOTE[i]}"; done
      printf '  %d) %-11s everything above\n' $((${#AVAIL[@]}+1)) all
    } >&2
    read -r -p "Where should discovery run? Enter numbers, comma separated [1]: " reply </dev/tty >&2 || true
    reply="${reply:-1}"
    SELECTED=""
    for n in ${reply//,/ }; do
      if [[ "$n" == "$((${#AVAIL[@]}+1))" ]]; then SELECTED="$avail_list"; break; fi
      if [[ "$n" =~ ^[0-9]+$ ]] && (( n >= 1 && n <= ${#AVAIL[@]} )); then SELECTED+="${SELECTED:+,}${AVAIL[n-1]}"; fi
    done
    [[ -n "$SELECTED" ]] || SELECTED="host"
    return
  fi

  SELECTED="host"
  if (( ${#AVAIL[@]} > 1 )); then
    info "Also available: ${avail_list#host,} - re-run with --target to include them."
  fi
}

# Methods for a technology in a scope. eBPF-based options are Linux-only, so
# they are not offered for a macOS host.
methods_for() { # tech [scope]
  if $IS_DARWIN && [[ "${2:-host}" == "host" ]]; then methods_all "$1" | grep -v 'eBPF\|Universal Profiling'
  else methods_all "$1"; fi
}

# ------------------------------------------------------------- discovery ----
# add_record scope ref meta pid user  (TECH/DETAIL/KIND/STATE already set) cmd
add_record() {
  local scope="$1" ref="$2" meta="$3" pid="$4" user="$5" cmd="$6" inj="no"
  case "$scope" in
    host|docker) [[ "$TECH" == "java" && "$KIND" == "app" && "$STATE" == "none" ]] && inj="yes" ;;
    kubernetes|openshift)
      if [[ "$KIND" == "app" && "$STATE" == "none" ]]; then
        case "$TECH" in java|nodejs|python|dotnet) [[ -n "$(instrumentation_for "$(printf '%s' "$meta" | cut -d'|' -f2)")" ]] && inj="yes" ;; esac
      fi ;;
  esac
  R_SCOPE+=("$scope"); R_REF+=("$ref"); R_META+=("$meta"); R_PID+=("$pid"); R_USER+=("$user")
  R_TECH+=("$TECH"); R_DETAIL+=("$DETAIL"); R_KIND+=("$KIND"); R_STATE+=("$STATE"); R_INJ+=("$inj"); R_CMD+=("$cmd")
}

discover_host() {
  local pid pids
  if $IS_DARWIN; then pids="$(ps -axo pid= | tr -d ' ')"; else pids="$(ls "$PROC_ROOT" | grep -E '^[0-9]+$')"; fi
  for pid in $pids; do
    [[ "$pid" == "$$" ]] && continue
    [[ -z "$ONLY_PIDS" || "$ONLY_PIDS" == *",$pid,"* ]] || continue
    classify "$pid" || continue
    add_record host "$pid" "" "$pid" "$(pid_user "$pid")" "$(read_cmdline "$pid")"
  done
}

discover_docker() {
  local ids id name image cmd envs user k8s_skipped=0
  ids="$(docker ps -q --no-trunc 2>/dev/null)"
  [[ -n "$ids" ]] || return 0
  # \x1f is a safe field separator (never appears in names/images/args).
  # shellcheck disable=SC2086
  docker inspect --format '{{.Id}}{{"\x1f"}}{{.Name}}{{"\x1f"}}{{.Config.Image}}{{"\x1f"}}{{join .Config.Entrypoint " "}} {{join .Config.Cmd " "}}{{"\x1f"}}{{range .Config.Env}}{{index (split . "=") 0}} {{end}}{{"\x1f"}}{{.Config.User}}{{"\x1e"}}' $ids \
    >"$TMPDIR_AD/docker.tsv" 2>/dev/null
  # Records end with \x1e (commands may contain newlines); fields are \x1f-separated.
  while IFS=$'\037' read -r -d $'\036' id name image cmd envs user; do
    id="${id#$'\n'}"; cmd="${cmd//$'\n'/ }"
    name="${name#/}"
    case "$name" in k8s_*) k8s_skipped=$((k8s_skipped+1)); continue ;; esac   # Kubernetes-managed: covered by the cluster scope
    EV_INSTR=false; EV_TECH=""
    classify_text "$image" "$cmd" "$envs" "" || continue
    if $DEEP && [[ "$KIND" == "app" || "$TECH" == "unknown" ]]; then
      emit_probe_script | docker exec -i "$id" sh -s >"$TMPDIR_AD/probe.out" 2>/dev/null
      if deep_apply <"$TMPDIR_AD/probe.out"; then DEEP_OK=$((DEEP_OK+1)); else DEEP_FAIL=$((DEEP_FAIL+1)); fi
    fi
    add_record docker "$name" "$id" "-" "${user:-root}" "$image $cmd"
  done < "$TMPDIR_AD/docker.tsv"
  (( k8s_skipped > 0 )) && info "($k8s_skipped Kubernetes-managed container(s) skipped here; choose the kubernetes scope to see them.)"
}

# Instrumentation CRs (OpenTelemetry Operator), "namespace=name" lines.
INSTR_CRS=""
load_instrumentation_crs() {
  local tpl='{{range .items}}{{.metadata.namespace}}={{.metadata.name}}{{"\n"}}{{end}}' ns
  INSTR_CRS=""
  # Cluster-wide first (so a resource in another namespace can be referenced).
  INSTR_CRS="$("$K" ${KCTX[@]+"${KCTX[@]}"} get instrumentations.opentelemetry.io -A --request-timeout=8s -o go-template="$tpl" 2>/dev/null || true)"
  if [[ -z "$INSTR_CRS" ]] && (( ${#K_NS[@]} > 0 )); then
    for ns in "${K_NS[@]}"; do
      INSTR_CRS+="$("$K" ${KCTX[@]+"${KCTX[@]}"} -n "$ns" get instrumentations.opentelemetry.io --request-timeout=8s -o go-template="$tpl" 2>/dev/null || true)"$'\n'
    done
  fi
}
# instrumentation_for <namespace> -> name of the first Instrumentation there (empty if none)
# Falls back to a resource from another namespace (the operator accepts "ns/name").
instrumentation_for() {
  local own
  own="$(printf '%s\n' "$INSTR_CRS" | sed -n "s/^$1=//p" | head -1)"
  if [[ -n "$own" ]]; then printf '%s' "$own"
  else printf '%s\n' "$INSTR_CRS" | grep . | head -1 | sed 's:=:/:'; fi
}

# --- deep inspection: read-only probe run *inside* a container ------------
# Prints one line per process: pid, exe, cmdline, runtime libs, env hit, fd hit
# (\037-separated). Needs only sh/tr/readlink/grep in the container.
emit_probe_script() {
  cat <<'PROBE'
for p in /proc/[0-9]*; do
  pid=${p#/proc/}
  cmd=$(tr '\0' ' ' < $p/cmdline 2>/dev/null)
  [ -n "$cmd" ] || continue
  exe=$(readlink $p/exe 2>/dev/null)
  libs=$(grep -aoE 'libjvm\.so|libcoreclr\.so|libpython3[0-9.]*\.so|libruby[0-9.]*\.so|libphp[0-9]*\.so|libnode\.so' $p/maps 2>/dev/null | sort -u | tr '\n' ' ')
  envhit=$(tr '\0' '\n' < $p/environ 2>/dev/null | grep -aE '^(ELASTIC_APM_|OTEL_EXPORTER_|OTEL_SERVICE_NAME|CORECLR_PROFILER=|DOTNET_STARTUP_HOOKS=|JAVA_TOOL_OPTIONS=.*javaagent|NODE_OPTIONS=.*(opentelemetry|elastic-apm))' | head -1 | cut -c1-40)
  fdhit=$(ls -l $p/fd 2>/dev/null | grep -aiE 'elastic-apm-agent|apm-agent|opentelemetry-javaagent' | head -1)
  printf '%s\037%s\037%s\037%s\037%s\037%s\n' "$pid" "$exe" "$cmd" "$libs" "$envhit" "$fdhit"
done
PROBE
}

DEEP_OK=0; DEEP_FAIL=0
# Reads probe output on stdin. On success sets TECH/DETAIL/KIND/STATE (keeping an
# already-known "instrumented") and returns 0; returns 1 when nothing useful.
deep_apply() {
  local prev_state="$STATE" prev_tech="$TECH" prev_detail="$DETAIL" prev_kind="$KIND"
  local pid exe cmd libs envhit fdhit found=false t d k st first=""
  while IFS=$'\037' read -r pid exe cmd libs envhit fdhit; do
    [[ -n "$pid" && "$pid" != "$$" ]] || continue
    [[ -n "$first" ]] || first="$(basename "${exe:-${cmd%% *}}")"
    classify_data "$exe" "" "$cmd" "$libs" "$envhit" "$fdhit" "" || continue
    if ! $found; then t="$TECH"; d="$DETAIL"; k="$KIND"; st="$STATE"; found=true
    elif [[ "$STATE" == "instrumented" ]]; then st="instrumented"; fi
  done
  if ! $found; then
    TECH="$prev_tech"; DETAIL="$prev_detail"; KIND="$prev_kind"; STATE="$prev_state"
    # Inspected, but the main process is not a runtime we know: say what it is.
    [[ "$TECH" == "unknown" && -n "$first" ]] && DETAIL="$DETAIL (process: $first)"
    return 1
  fi
  TECH="$t"; DETAIL="$d"; KIND="$k"; STATE="$st"
  [[ "$prev_state" == "instrumented" && "$KIND" == "app" ]] && STATE="instrumented"
  return 0
}

ask_deep() {
  [[ -z "$DEEP" ]] || return 0
  DEEP=false
  if have_tty; then
    local reply=""
    read -r -p "Inspect running containers for accurate runtime detection? (read-only 'exec'; needs exec permission) [y/N]: " reply </dev/tty >&2 || true
    [[ "$reply" =~ ^[Yy] ]] && DEEP=true
  fi
  return 0
}

# --- kubernetes pod evidence (no exec): injected init containers, env, annotations
pod_evidence() { # ns workload container -> sets EV_* and EV_POD; returns 1 if no running pod
  local line envs inits anns jopts re='opentelemetry-auto-instrumentation-([a-z-]+)'
  EV_INSTR=false; EV_TECH=""; EV_POD=""
  [[ -s "$TMPDIR_AD/pods.tsv" ]] || return 1
  line="$(awk -F'\037' -v k="$1|$2|$3" '$1==k {print; exit}' "$TMPDIR_AD/pods.tsv")"
  [[ -n "$line" ]] || return 1
  IFS=$'\037' read -r _ EV_POD envs inits anns jopts <<<"$line"
  if [[ " $inits" =~ $re ]]; then
    EV_INSTR=true
    case "${BASH_REMATCH[1]}" in java) EV_TECH=java ;; nodejs) EV_TECH=nodejs ;; python) EV_TECH=python ;; dotnet) EV_TECH=dotnet ;; go) EV_TECH=go ;; apache-httpd) EV_TECH=apache ;; nginx) EV_TECH=nginx ;; esac
  fi
  [[ " $inits" == *" elastic-apm"* ]] && EV_INSTR=true
  case " $envs" in *" ELASTIC_APM_"*|*" OTEL_EXPORTER_"*|*" OTEL_SERVICE_NAME"*|*" CORECLR_PROFILER"*) EV_INSTR=true ;; esac
  case "$jopts" in *-javaagent*) EV_INSTR=true; [[ -n "$EV_TECH" ]] || EV_TECH=java ;; esac
  case "$anns" in *instrumentation.opentelemetry.io/inject-*|*co.elastic.apm/attach*) EV_INSTR=true ;; esac
  return 0
}

load_pod_evidence() { # runs one `get pods` per scope into pods.tsv (normalised to ns|workload|container keys)
  local sep='{{"\x1f"}}' tpl raw="$TMPDIR_AD/pods.raw" ns
  tpl='{{range .items}}{{if eq .status.phase "Running"}}{{$ns:=.metadata.namespace}}{{$pn:=.metadata.name}}{{$ok:=""}}{{$on:=""}}{{range .metadata.ownerReferences}}{{$ok = .kind}}{{$on = .name}}{{end}}{{$ann:=.metadata.annotations}}{{$ini:=.spec.initContainers}}{{range .spec.containers}}{{$ns}}SEP{{$pn}}SEP{{$ok}}SEP{{$on}}SEP{{.name}}SEP{{range .env}}{{.name}} {{end}}SEP{{range $ini}}{{.name}} {{end}}SEP{{range $k,$v := $ann}}{{$k}} {{end}}SEP{{range .env}}{{if eq .name "JAVA_TOOL_OPTIONS"}}{{.value}}{{end}}{{end}}{{"\x1e"}}{{end}}{{end}}{{end}}'
  tpl="${tpl//SEP/$sep}"
  : > "$raw"
  if (( ${#K_NS[@]} == 0 )); then
    "$K" ${KCTX[@]+"${KCTX[@]}"} get pods -A --request-timeout=30s -o go-template="$tpl" 2>/dev/null >> "$raw" || true
  else
    for ns in "${K_NS[@]}"; do
      "$K" ${KCTX[@]+"${KCTX[@]}"} -n "$ns" get pods --request-timeout=30s -o go-template="$tpl" 2>/dev/null >> "$raw" || true
    done
  fi
  # key = namespace|workload|container ; ReplicaSet/ReplicationController names carry a hash suffix.
  tr '\n\036' ' \n' < "$raw" > "$raw.nl" && mv "$raw.nl" "$raw"   # drop embedded newlines, one record per line
  awk 'BEGIN{FS=OFS="\037"} NF>=5 {wl=$4; if($3=="ReplicaSet") sub(/-[^-]+$/,"",wl); else if($3=="ReplicationController") sub(/-[0-9]+$/,"",wl); print $1"|"wl"|"$5, $2, $6, $7, $8, $9}' "$raw" > "$TMPDIR_AD/pods.tsv"
}

# Namespaces to scan. Empty K_NS means "all namespaces" (one cluster-wide call).
K_NS=()
K_CUR_NS=""

k8s_list_namespaces() { # accessible namespaces/projects, one per line (empty if not permitted)
  local out=""
  if [[ "$K_FLAVOR" == "openshift" ]]; then   # regular users can usually list their projects
    out="$("$K" ${KCTX[@]+"${KCTX[@]}"} get projects -o name --request-timeout=8s 2>/dev/null || true)"
  fi
  [[ -n "$out" ]] || out="$("$K" ${KCTX[@]+"${KCTX[@]}"} get namespaces -o name --request-timeout=8s 2>/dev/null || true)"
  printf '%s\n' "$out" | sed 's:^[^/]*/::' | grep . | sort
}

choose_namespaces() {
  local can_all=false listing="" shown="" reply tok n i
  if [[ -n "$NAMESPACE" ]]; then K_NS=(${NAMESPACE//,/ }); return; fi

  [[ "$("$K" ${KCTX[@]+"${KCTX[@]}"} auth can-i list deployments --all-namespaces --request-timeout=8s 2>/dev/null)" == yes* ]] && can_all=true
  K_CUR_NS="$("$K" ${KCTX[@]+"${KCTX[@]}"} config view --minify -o jsonpath='{..namespace}' 2>/dev/null || true)"
  K_CUR_NS="${K_CUR_NS:-default}"
  listing="$(k8s_list_namespaces)"
  shown="$(printf '%s\n' "$listing" | grep -vE '^(kube-.*|openshift|openshift-.*)$' || true)"

  if ! have_tty; then
    if $can_all; then K_NS=()
    else K_NS=("$K_CUR_NS"); info "No cluster-wide access; scanning namespace '$K_CUR_NS' only (use --namespace to change)."; fi
    return
  fi

  local default_label="all"; $can_all || default_label="$K_CUR_NS"
  {
    printf '\nKubernetes/OpenShift namespaces (%s):\n' "$K_FLAVOR"
    if [[ -n "$listing" ]]; then
      i=0; while IFS= read -r n; do i=$((i+1)); printf '  %3d) %s\n' "$i" "$n"; done <<<"$shown"
      printf '  (system namespaces are hidden from this list; type their names to include them)\n'
      $can_all && printf '    a) all namespaces (cluster-wide, system namespaces skipped)\n' \
               || printf '    a) all namespaces you can access (cluster-wide listing is not permitted)\n'
    else
      printf '  Your account cannot list namespaces here. Current context namespace: %s\n' "$K_CUR_NS"
      $can_all || printf '  (cluster-wide listing is not permitted, so type the namespace(s) you have access to)\n'
    fi
  } >&2
  read -r -p "Which namespaces? Numbers/names, comma separated [$default_label]: " reply </dev/tty >&2 || true
  reply="${reply:-$default_label}"

  K_NS=()
  local want_all=false
  for tok in ${reply//,/ }; do
    if [[ "$tok" == "a" || "$tok" == "all" ]]; then want_all=true; continue; fi
    if [[ "$tok" =~ ^[0-9]+$ && -n "$shown" ]]; then
      n="$(printf '%s\n' "$shown" | sed -n "${tok}p")"
      [[ -n "$n" ]] && K_NS+=("$n") || warn "No namespace number $tok; ignored."
    else
      K_NS+=("$tok")
    fi
  done
  if $want_all; then
    if $can_all; then K_NS=()
    elif [[ -n "$shown" ]]; then K_NS=(); while IFS= read -r n; do K_NS+=("$n"); done <<<"$shown"
    else K_NS=("$K_CUR_NS"); fi
  fi
  (( ${#K_NS[@]} > 0 )) || $can_all || K_NS=("$K_CUR_NS")
}

discover_k8s() {
  local scope="$K_FLAVOR" kinds="deployments,statefulsets,daemonsets" sep='{{"\x1f"}}' tpl ns
  [[ "$scope" == "openshift" ]] && kinds+=",deploymentconfigs"
  load_instrumentation_crs
  load_pod_evidence
  tpl='{{range .items}}{{$k:=.kind}}{{$ns:=.metadata.namespace}}{{$n:=.metadata.name}}{{$a:=.spec.template.metadata.annotations}}{{range .spec.template.spec.containers}}{{$k}}SEP{{$ns}}SEP{{$n}}SEP{{.name}}SEP{{.image}}SEP{{range .command}}{{.}} {{end}}{{range .args}}{{.}} {{end}}SEP{{range .env}}{{.name}} {{end}}SEP{{range $key,$v := $a}}{{$key}} {{end}}{{"\x1e"}}{{end}}{{end}}'
  tpl="${tpl//SEP/$sep}"
  : > "$TMPDIR_AD/k8s.tsv"
  if (( ${#K_NS[@]} == 0 )); then
    "$K" ${KCTX[@]+"${KCTX[@]}"} get "$kinds" -A --request-timeout=30s -o go-template="$tpl" 2>/dev/null >> "$TMPDIR_AD/k8s.tsv" \
      || warn "Cluster-wide listing failed or is only partly permitted (RBAC); pick namespaces with --namespace."
  else
    for ns in "${K_NS[@]}"; do
      "$K" ${KCTX[@]+"${KCTX[@]}"} -n "$ns" get "$kinds" --request-timeout=30s -o go-template="$tpl" 2>/dev/null >> "$TMPDIR_AD/k8s.tsv" \
        || warn "Namespace '$ns': not found or not permitted (or only partly); skipped what could not be read."
    done
  fi
  local kind wns name cname image cmd envs ann
  while IFS=$'\037' read -r -d $'\036' kind wns name cname image cmd envs ann; do
    kind="${kind#$'\n'}"; cmd="${cmd//$'\n'/ }"
    [[ -n "$kind" ]] || continue
    if (( ${#K_NS[@]} == 0 )); then case "$wns" in kube-*|openshift|openshift-*) continue ;; esac; fi
    pod_evidence "$wns" "$name" "$cname" || { EV_INSTR=false; EV_TECH=""; EV_POD=""; }
    classify_text "$image" "$cmd" "$envs" "$ann" || continue
    if $DEEP && [[ -n "$EV_POD" ]] && [[ "$KIND" == "app" || "$TECH" == "unknown" ]]; then
      emit_probe_script | "$K" ${KCTX[@]+"${KCTX[@]}"} -n "$wns" exec -i "$EV_POD" -c "$cname" --pod-running-timeout=10s -- sh -s >"$TMPDIR_AD/probe.out" 2>/dev/null
      if deep_apply <"$TMPDIR_AD/probe.out"; then
        DEEP_OK=$((DEEP_OK+1))
      else DEEP_FAIL=$((DEEP_FAIL+1)); fi
    fi
    add_record "$scope" "$wns/$name/$cname" "$kind|$wns|$name|$cname" "-" "-" "$image $cmd"
  done < "$TMPDIR_AD/k8s.tsv"
}

# Ask up-front (with the other questions) whether already-instrumented
# processes should appear. --show-instrumented / --hide-instrumented skip it;
# without a terminal they are shown.
ask_instrumented() {
  [[ -z "$SHOW_INSTR" ]] || return 0
  if have_tty; then
    local reply=""
    read -r -p "Include processes that are already instrumented in the report? [Y/n]: " reply </dev/tty >&2 || true
    [[ "$reply" =~ ^[Nn] ]] && SHOW_INSTR=false || SHOW_INSTR=true
  else
    SHOW_INSTR=true
  fi
}

HIDDEN_INSTR=0
filter_instrumented() {
  [[ "$SHOW_INSTR" == "false" ]] || return 0
  local i n=${#R_PID[@]} count=0
  local N_SCOPE=() N_REF=() N_META=() N_PID=() N_USER=() N_TECH=() N_DETAIL=() N_KIND=() N_STATE=() N_INJ=() N_CMD=()
  for ((i=0; i<n; i++)); do
    if [[ "${R_STATE[i]}" == "instrumented" ]]; then count=$((count+1)); continue; fi
    N_SCOPE+=("${R_SCOPE[i]}"); N_REF+=("${R_REF[i]}"); N_META+=("${R_META[i]}"); N_PID+=("${R_PID[i]}"); N_USER+=("${R_USER[i]}")
    N_TECH+=("${R_TECH[i]}"); N_DETAIL+=("${R_DETAIL[i]}"); N_KIND+=("${R_KIND[i]}"); N_STATE+=("${R_STATE[i]}")
    N_INJ+=("${R_INJ[i]}"); N_CMD+=("${R_CMD[i]}")
  done
  HIDDEN_INSTR=$count
  # ${arr[@]+...} keeps empty arrays safe under `set -u` on bash 3.2/4.3.
  R_SCOPE=(${N_SCOPE[@]+"${N_SCOPE[@]}"}); R_REF=(${N_REF[@]+"${N_REF[@]}"}); R_META=(${N_META[@]+"${N_META[@]}"})
  R_PID=(${N_PID[@]+"${N_PID[@]}"}); R_USER=(${N_USER[@]+"${N_USER[@]}"}); R_TECH=(${N_TECH[@]+"${N_TECH[@]}"})
  R_DETAIL=(${N_DETAIL[@]+"${N_DETAIL[@]}"}); R_KIND=(${N_KIND[@]+"${N_KIND[@]}"}); R_STATE=(${N_STATE[@]+"${N_STATE[@]}"})
  R_INJ=(${N_INJ[@]+"${N_INJ[@]}"}); R_CMD=(${N_CMD[@]+"${N_CMD[@]}"})
}

# ---------------------------------------------------------------- reports ----
state_label() {
  case "$1" in
    none) echo "not instrumented" ;;
    instrumented) echo "already instrumented" ;;
    elastic-component) echo "elastic component" ;;
  esac
}

# Extra, scope-specific methods (containers / clusters).
scope_methods() { # scope tech
  case "$1:$2" in
    docker:java)
      echo "APM|Elastic APM Java agent - attach CLI via docker exec|no|docker cp the attacher into the container and run it (automated by --inject; needs java in the image)" ;;
    docker:*)
      echo "Integration|Elastic Agent: Docker (logs + metrics)|no|collect this container's logs and metrics from the host" ;;
    kubernetes:*|openshift:*)
      case "$2" in
        java|nodejs|python|dotnet|go)
          echo "APM|OpenTelemetry Operator / EDOT auto-instrumentation|yes (rollout)|annotate the pod template: instrumentation.opentelemetry.io/inject-$2=true; needs the operator + an Instrumentation resource (automated by --inject; one from another namespace is referenced as ns/name)" ;;
      esac
      echo "Integration|Elastic Agent on Kubernetes (DaemonSet)|no|pod logs + metrics, with kubernetes metadata enrichment" ;;
  esac
}

report_text() {
  local i n=${#R_PID[@]} key seen=" " j
  section "Host"
  info "Hostname : $(hostname 2>/dev/null)"
  if $IS_DARWIN; then info "OS       : macOS $(sw_vers -productVersion 2>/dev/null)  ($(uname -m))"
  else info "OS       : $(. /etc/os-release 2>/dev/null && echo "${PRETTY_NAME:-Linux}" || uname -sr)  ($(uname -m))"; fi
  info "Run as   : $(id -un) (uid $(id -u))$([[ $(id -u) -ne 0 ]] && echo " - non-root: library/env checks are limited to your own processes")"
  $K8S_SELECTED && info "Namespaces: $( (( ${#K_NS[@]} == 0 )) && echo 'all (non-system)' || echo "${K_NS[*]}" )"
  info "Scopes   : ${SELECTED}  (available: $(IFS=,; echo "${AVAIL[*]}"))"

  section "Discovered ($n)"
  (( HIDDEN_INSTR > 0 )) && info "($HIDDEN_INSTR already-instrumented hidden; use --show-instrumented to include them)"
  if (( n == 0 )); then info "Nothing instrumentable found."; return; fi
  printf '  %-11s %-34s %-10s %-14s %-24s %-20s %s\n' SCOPE "PID / NAME" USER TECH DETAIL STATE INJECTABLE
  for ((i=0; i<n; i++)); do
    printf '  %-11s %-34s %-10s %-14s %-24s %-20s %s\n' \
      "${R_SCOPE[i]}" "$(truncate_str "${R_REF[i]}" 34)" "$(truncate_str "${R_USER[i]}" 10)" "${R_TECH[i]}" \
      "$(truncate_str "${R_DETAIL[i]}" 24)" "$(state_label "${R_STATE[i]}")" "${R_INJ[i]}"
  done

  section "Instrumentation methods per technology"
  for ((i=0; i<n; i++)); do
    key="${R_SCOPE[i]}:${R_TECH[i]}"
    [[ "$seen" == *" $key "* ]] && continue
    seen+="$key "
    local refs=""
    for ((j=0; j<n; j++)); do [[ "${R_SCOPE[j]}:${R_TECH[j]}" == "$key" ]] && refs+="${refs:+, }${R_REF[j]}"; done
    printf '\n  %s / %s  (%s)\n' "${R_SCOPE[i]}" "${R_TECH[i]}" "$(truncate_str "$refs" 90)"
    { scope_methods "${R_SCOPE[i]}" "${R_TECH[i]}"
      case "${R_SCOPE[i]}" in
        host) methods_for "${R_TECH[i]}" host ;;
        *)    methods_for "${R_TECH[i]}" | grep -v '^APM|Elastic APM Java agent - runtime attach' ;;
      esac
    } | while IFS='|' read -r cat name restart how; do
      printf '    [%s] %s\n        restart: %s | %s\n' "$cat" "$name" "$restart" "$how"
    done
  done
  $IS_DARWIN || printf '\n  Universal Profiling (eBPF, zero instrumentation) also applies to every native/JVM/Python/Node process on Linux hosts.\n'
  printf '  Docs: https://www.elastic.co/docs/reference/opentelemetry  |  https://www.elastic.co/docs/reference/apm-agents\n'
}

report_json() {
  local i n=${#R_PID[@]} first=true
  printf '{"host":"%s","scopes":"%s","processes":[' "$(json_escape "$(hostname 2>/dev/null)")" "$SELECTED"
  for ((i=0; i<n; i++)); do
    $first || printf ','
    first=false
    printf '\n {"scope":"%s","ref":"%s","pid":%s,"user":"%s","technology":"%s","detail":"%s","kind":"%s","state":"%s","injectable":%s,"command":"%s","methods":[' \
      "${R_SCOPE[i]}" "$(json_escape "${R_REF[i]}")" "$([[ "${R_PID[i]}" == "-" ]] && echo null || echo "${R_PID[i]}")" \
      "$(json_escape "${R_USER[i]}")" "${R_TECH[i]}" "$(json_escape "${R_DETAIL[i]}")" \
      "${R_KIND[i]}" "${R_STATE[i]}" "$([[ "${R_INJ[i]}" == yes ]] && echo true || echo false)" "$(json_escape "${R_CMD[i]}")"
    local mfirst=true
    while IFS='|' read -r cat name restart how; do
      $mfirst || printf ','
      mfirst=false
      printf '{"category":"%s","method":"%s","restart":"%s","how":"%s"}' \
        "$(json_escape "$cat")" "$(json_escape "$name")" "$(json_escape "$restart")" "$(json_escape "$how")"
    done < <(scope_methods "${R_SCOPE[i]}" "${R_TECH[i]}"; methods_for "${R_TECH[i]}" "${R_SCOPE[i]}")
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
    got="$( (sha1sum "$ATTACH_JAR" 2>/dev/null || shasum -a 1 "$ATTACH_JAR" 2>/dev/null) | awk '{print $1}')"
    if [[ -n "$want" && -n "$got" && "$want" != "$got" ]]; then rm -f "$ATTACH_JAR"; warn "Checksum mismatch for the attacher; aborting."; return 1; fi
  fi
  chmod 644 "$ATTACH_JAR"
}

inject_java() { # inject_java <index>
  local i="$1" pid="${R_PID[$1]}" user="${R_USER[$1]}" java conf=""
  java="$(pid_exe "$pid")"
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

# --- docker: copy the attacher into the container and run it there ----------
inject_docker() { # inject_docker <index>
  local i="$1" name="${R_REF[$1]}" cid="${R_META[$1]}" uid
  docker exec "$cid" sh -c 'command -v java' >/dev/null 2>&1 \
    || { warn "$name: no 'java' on the container PATH; cannot run the attacher inside it."; return 1; }
  docker cp "$ATTACH_JAR" "$cid:/tmp/apm-agent-attach-cli.jar" >/dev/null || { warn "$name: docker cp failed."; return 1; }

  local args=(--include-all --config "server_url=$APM_URL")
  [[ -n "$APM_ENV" ]] && args+=(--config "environment=$APM_ENV")
  if [[ -n "$APM_API_KEY$APM_SECRET" ]]; then
    local conf="$STATE_DIR/elastic-apm-$name.properties"
    ( umask 077
      { [[ -n "$APM_API_KEY" ]] && echo "api_key=$APM_API_KEY"; [[ -n "$APM_SECRET" ]] && echo "secret_token=$APM_SECRET"; } >"$conf" )
    docker cp "$conf" "$cid:/tmp/elastic-apm.properties" >/dev/null && rm -f "$conf"
    # Make the file readable only by the user the app runs as (PID 1's owner).
    uid="$(docker exec "$cid" sh -c 'stat -c %u /proc/1' 2>/dev/null || echo 0)"
    docker exec -u 0 "$cid" sh -c "chown $uid /tmp/elastic-apm.properties && chmod 600 /tmp/elastic-apm.properties" >/dev/null 2>&1 \
      || docker exec -u 0 "$cid" chmod 644 /tmp/elastic-apm.properties >/dev/null 2>&1
    args+=(--config "config_file=/tmp/elastic-apm.properties")
  fi
  info "Attaching inside container $name"
  if docker exec "$cid" java -jar /tmp/apm-agent-attach-cli.jar "${args[@]}" >&2; then
    info "$name: attach command completed (lost when the container restarts)."
  else
    warn "$name: attach failed (JRE without jdk.attach, or a non-root user without access to the JVM?)."; return 1
  fi
}

# --- kubernetes / openshift: annotate the workload for the OTel Operator ----
inject_k8s() { # inject_k8s <index>
  local i="$1" kind ns name cname instr key res
  IFS='|' read -r kind ns name cname <<<"${R_META[$1]}"
  instr="$(instrumentation_for "$ns")"
  [[ -n "$instr" ]] || { warn "$ns/$name: no Instrumentation resource in the namespace."; return 1; }
  case "${R_TECH[$1]}" in
    java) key="inject-java" ;; nodejs) key="inject-nodejs" ;; python) key="inject-python" ;; dotnet) key="inject-dotnet" ;;
    *) warn "$ns/$name: ${R_TECH[$1]} is not auto-injectable."; return 1 ;;
  esac
  res="$(printf '%s' "$kind" | tr 'A-Z' 'a-z')"
  info "Annotating $res/$name in $ns (Instrumentation: $instr) - this triggers a rolling restart"
  "$K" ${KCTX[@]+"${KCTX[@]}"} -n "$ns" patch "$res" "$name" --type merge -p \
    "{\"spec\":{\"template\":{\"metadata\":{\"annotations\":{\"instrumentation.opentelemetry.io/$key\":\"$instr\",\"instrumentation.opentelemetry.io/container-names\":\"$cname\"}}}}}" >&2 \
    || { warn "$ns/$name: patch failed (RBAC?)."; return 1; }
  info "$ns/$name: annotated. Undo with: $K -n $ns annotate $res $name-  (patch removal: set the annotations to null)"
}

run_injection() {
  local i n=${#R_PID[@]} todo=0 ok=0 fail=0 need_jar=false
  section "Injection"
  for ((i=0; i<n; i++)); do
    [[ "${R_INJ[i]}" == yes ]] || continue
    todo=$((todo+1))
    case "${R_SCOPE[i]}" in host|docker) need_jar=true ;; esac
  done
  if (( todo == 0 )); then info "Nothing injectable (JVMs on host/docker; Java/Node/Python/.NET workloads in a namespace with an Instrumentation resource)."; return; fi
  if $need_jar; then
    [[ -n "$APM_URL" ]] || { warn "Host/docker injection needs --apm-server-url; skipping those."; need_jar=skip; }
    [[ "$need_jar" == true ]] && { prepare_attacher || need_jar=skip; }
  fi
  for ((i=0; i<n; i++)); do
    [[ "${R_INJ[i]}" == yes ]] || continue
    case "${R_SCOPE[i]}" in host|docker) [[ "$need_jar" == true ]] || continue ;; esac
    confirm "Inject into ${R_SCOPE[i]} ${R_REF[i]} [${R_DETAIL[i]}]?" || { info "Skipped ${R_REF[i]}."; continue; }
    case "${R_SCOPE[i]}" in
      host)   inject_java "$i" ;;
      docker) inject_docker "$i" ;;
      *)      inject_k8s "$i" ;;
    esac && ok=$((ok+1)) || fail=$((fail+1))
  done
  info "Done: $ok succeeded, $fail failed. Check Kibana > Observability > APM > Services."
}

# ------------------------------------------------------------------- main ----
TMPDIR_AD="$(mktemp -d)"; trap 'rm -rf "$TMPDIR_AD"' EXIT
SELECTED=""
detect_targets
choose_targets
K8S_SELECTED=false
{ in_list "$SELECTED" kubernetes || in_list "$SELECTED" openshift; } && K8S_SELECTED=true
$K8S_SELECTED && choose_namespaces
{ in_list "$SELECTED" docker || $K8S_SELECTED; } && ask_deep
ask_instrumented
in_list "$SELECTED" host && discover_host
in_list "$SELECTED" docker && discover_docker
$K8S_SELECTED && discover_k8s
(( DEEP_OK + DEEP_FAIL > 0 )) && info "Deep inspection: $DEEP_OK container(s) inspected, $DEEP_FAIL could not be (no shell, no exec permission, or not running); those use image/spec-based detection."
filter_instrumented
if $JSON; then report_json; else report_text; fi
$INJECT && run_injection
exit 0

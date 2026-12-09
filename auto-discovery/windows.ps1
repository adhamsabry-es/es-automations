<#
.SYNOPSIS
  Auto-discovery for Windows: finds running processes that Elastic can observe,
  says what technology they are and which instrumentation methods apply, and can
  (optionally) attach the Elastic APM Java agent to running JVMs.

.EXAMPLE
  .\auto-discovery\windows.ps1                 # discover + report (read-only)
.EXAMPLE
  .\auto-discovery\windows.ps1 -Json           # machine-readable report
.EXAMPLE
  .\auto-discovery\windows.ps1 -Target kubernetes -Deep    # exec into containers (read-only) for exact runtimes
.EXAMPLE
  .\auto-discovery\windows.ps1 -HideInstrumented           # skip already-instrumented processes
.EXAMPLE
  .\auto-discovery\windows.ps1 -Target docker,kubernetes   # choose where to discover
.EXAMPLE
  .\auto-discovery\windows.ps1 -Inject -ApmServerUrl https://my-apm:8200 -ApmApiKey XXXX

  Run from an elevated PowerShell to see modules/owners of every process.
  Compatible with Windows PowerShell 5.1 and PowerShell 7+.

  Besides the host, it detects a usable Docker client and a Kubernetes / OpenShift
  cluster (kubectl / oc) and lets you choose which to discover. With more than one
  available and an interactive console, it asks; otherwise it defaults to the host.

  Discovery is strictly read-only. Injection only happens with -Inject and asks per
  target unless -Yes is given:
    host / docker          -> Elastic APM Java agent attach (JVMs only, no restart)
    kubernetes / openshift -> annotates the workload for the OpenTelemetry Operator
                              (rolling restart); only if an Instrumentation exists.
#>
[CmdletBinding()]
param(
  [switch]$Json,
  [switch]$Deep,               # containers: also exec into them (read-only) to see the real processes
  [switch]$NoDeep,             # containers: never exec; use image/spec-based detection only
  [switch]$ShowInstrumented,   # include already-instrumented processes (default when not asked)
  [switch]$HideInstrumented,   # leave them out
  [ValidateSet('host', 'docker', 'kubernetes', 'openshift', 'all')][string[]]$Target,
  [string]$Context,
  [string[]]$Namespace,        # comma separated; default: ask (kubernetes/openshift)
  [int[]]$ProcessId,
  [switch]$Inject,
  [string]$ApmServerUrl,
  [string]$ApmApiKey,
  [string]$ApmSecretToken,
  [string]$Environment,
  [string]$AttachVersion = 'latest',
  [switch]$Yes
)

$ErrorActionPreference = 'Continue'
if ($PSVersionTable.PSVersion.Major -le 5) { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 }

if ($Inject -and $ApmApiKey -and $ApmSecretToken) { Write-Error 'Use either -ApmApiKey or -ApmSecretToken, not both.'; exit 2 }

# In -Json mode human text goes to the host/stderr stream so stdout stays valid JSON.
function Say([string]$Text) { if ($Json) { [Console]::Error.WriteLine($Text) } else { Write-Host $Text } }
function Warn([string]$Text) { [Console]::Error.WriteLine("  ! $Text") }
function Section([string]$Title) { Say ''; Say "==== $Title ====" }

# ------------------------------------------------- instrumentation catalog ----
# "Category|Method|Restart?|How" per technology.
$Catalog = @{
  'java' = @(
    'APM|Elastic APM Java agent - runtime attach|no|java -jar apm-agent-attach-cli.jar --include-pid <PID> --config server_url=... (automated by -Inject)',
    'APM|EDOT Java (OpenTelemetry)|yes|add -javaagent:C:\path\elastic-otel-javaagent.jar to the JVM args / service config and set OTEL_* env vars',
    'APM|Elastic APM Java agent - -javaagent|yes|add -javaagent:C:\path\elastic-apm-agent.jar and elastic.apm.* properties',
    'Logs|Elastic Agent|no|collect application and GC logs')
  'nodejs' = @(
    'APM|EDOT Node.js (OpenTelemetry)|yes|npm i @elastic/opentelemetry-node, start with --require @elastic/opentelemetry-node (no code change)',
    'APM|Elastic APM Node.js agent|yes|npm i elastic-apm-node, start with -r elastic-apm-node/start',
    'Logs|Elastic Agent|no|collect application logs')
  'python' = @(
    'APM|EDOT Python (OpenTelemetry)|yes|pip install elastic-opentelemetry; edot-bootstrap --action=install; run under opentelemetry-instrument (no code change)',
    'APM|Elastic APM Python agent|yes|pip install elastic-apm; add framework middleware / ELASTIC_APM_* settings',
    'Logs|Elastic Agent|no|collect application logs')
  'dotnet' = @(
    'APM|EDOT .NET (OpenTelemetry) auto-instrumentation|yes|install the EDOT .NET auto-instrumentation and register it for the process (profiler env vars); no code change',
    'APM|Elastic APM .NET agent|yes|Elastic.Apm.NetCoreAll NuGet package, or the profiler-based zero-code-change auto-instrumentation',
    'Logs|Elastic Agent|no|collect application logs / Windows Event Log')
  'dotnet-framework' = @(
    'APM|EDOT .NET (OpenTelemetry) auto-instrumentation|yes|install the EDOT .NET auto-instrumentation; for Windows services / IIS register it via its PowerShell module (e.g. Register-OpenTelemetryForWindowsService / ForIIS), then restart',
    'APM|Elastic APM .NET agent (.NET Framework)|yes|Elastic.Apm.AspNetFullFramework (IIS HTTP module) or Elastic.Apm NuGet, or the profiler-based auto-instrumentation',
    'Logs|Elastic Agent|no|collect application logs / Windows Event Log')
  'iis' = @(
    'Integration|Elastic Agent: IIS|no|access/error logs + IIS performance counters',
    'APM|.NET agent for the hosted application (see dotnet / dotnet-framework)|yes|register the agent for the app pool, then recycle it',
    'APM|Elastic APM Node.js / PHP / Java agents|yes|if the app pool hosts those runtimes via iisnode/FastCGI/HttpPlatform')
  'go' = @(
    'APM|Elastic APM Go agent / EDOT Go SDK|yes|code change: add the SDK and rebuild (eBPF auto-instrumentation is Linux-only)')
  'ruby' = @(
    'APM|Elastic APM Ruby agent|yes|add the elastic-apm gem (Rails/Rack auto-hooks), configure via config/elastic_apm.yml or ELASTIC_APM_*',
    'Logs|Elastic Agent|no|collect application logs')
  'php' = @(
    'APM|EDOT PHP / Elastic APM PHP agent|yes|install the PHP extension package and restart PHP-FPM/FastCGI; no code change',
    'Logs|Elastic Agent|no|collect application logs')
  'unknown' = @(
    'Logs|Elastic Agent|no|collect logs and metrics without knowing the runtime',
    'Detection|Runtime not identified|-|re-run with -Deep to inspect the running processes, or check the image/Dockerfile')
  'coredns'    = @('Integration|Elastic Agent: CoreDNS|no|logs + metrics')
  'traefik'    = @('Integration|Elastic Agent: Traefik|no|access logs + metrics')
  'nginx'      = @('Integration|Elastic Agent: NGINX|no|access/error logs + stub_status metrics')
  'apache'     = @('Integration|Elastic Agent: Apache HTTP Server|no|access/error logs + mod_status metrics')
  'mysql'      = @('Integration|Elastic Agent: MySQL|no|slow/error logs + status metrics')
  'postgresql' = @('Integration|Elastic Agent: PostgreSQL|no|logs + statistics metrics')
  'redis'      = @('Integration|Elastic Agent: Redis|no|logs + INFO/key metrics')
  'mongodb'    = @('Integration|Elastic Agent: MongoDB|no|logs + server status metrics')
  'mssql'      = @('Integration|Elastic Agent: Microsoft SQL Server|no|logs + performance counters/metrics')
  'rabbitmq'   = @('Integration|Elastic Agent: RabbitMQ|no|logs + management API metrics')
  'docker'     = @('Integration|Elastic Agent: Docker|no|container metrics and logs')
  'kafka'      = @('Integration|Elastic Agent: Apache Kafka|no|broker logs + JMX metrics')
  'elasticsearch' = @('Monitoring|Elastic Agent: Elasticsearch integration (stack monitoring)|no|ES metrics and logs')
  'logstash'   = @('Monitoring|Elastic Agent: Logstash integration (stack monitoring)|no|Logstash metrics and logs')
  'kibana'     = @('Monitoring|Elastic Agent: Kibana integration (stack monitoring)|no|Kibana metrics and logs')
  'elastic-agent' = @('None|Already an Elastic component|-|nothing to instrument; manage via Fleet / its own config')
  'beats'         = @('None|Already an Elastic component|-|nothing to instrument; manage via Fleet / its own config')
  'edot-collector' = @('None|Already an Elastic component|-|nothing to instrument; manage via its own config')
  'apm-server'    = @('None|Already an Elastic component|-|nothing to instrument; manage via Fleet / its own config')
}

function Get-Methods([string]$Tech) {
  foreach ($line in @($Catalog[$Tech])) {
    if (-not $line) { continue }
    $p = $line.Split('|', 4)
    [pscustomobject]@{ category = $p[0]; method = $p[1]; restart = $p[2]; how = $p[3] }
  }
}

# Extra, scope-specific methods (containers / clusters).
function Get-ScopeMethods([string]$Scope, [string]$Tech) {
  $lines = @()
  switch ($Scope) {
    'docker' {
      if ($Tech -eq 'java') { $lines += 'APM|Elastic APM Java agent - attach CLI via docker exec|no|docker cp the attacher into the container and run it (automated by -Inject; needs java in the image)' }
      else { $lines += "Integration|Elastic Agent: Docker (logs + metrics)|no|collect this container's logs and metrics from the host" }
    }
    { $_ -in 'kubernetes', 'openshift' } {
      if ($Tech -in 'java', 'nodejs', 'python', 'dotnet', 'go') {
        $lines += "APM|OpenTelemetry Operator / EDOT auto-instrumentation|yes (rollout)|annotate the pod template: instrumentation.opentelemetry.io/inject-$Tech=true; needs the operator + an Instrumentation resource (automated by -Inject when one exists in the namespace)"
      }
      $lines += 'Integration|Elastic Agent on Kubernetes (DaemonSet)|no|pod logs + metrics, with kubernetes metadata enrichment'
    }
  }
  foreach ($line in $lines) { $p = $line.Split('|', 4); [pscustomobject]@{ category = $p[0]; method = $p[1]; restart = $p[2]; how = $p[3] } }
}

# --------------------------------------------------------- classification ----
$SimpleByName = @{
  'nginx' = @('nginx', 'NGINX', 'service');            'httpd' = @('apache', 'Apache HTTP Server', 'service')
  'apache' = @('apache', 'Apache HTTP Server', 'service'); 'mysqld' = @('mysql', 'MySQL / MariaDB', 'service')
  'mariadbd' = @('mysql', 'MySQL / MariaDB', 'service'); 'postgres' = @('postgresql', 'PostgreSQL', 'service')
  'redis-server' = @('redis', 'Redis', 'service');     'mongod' = @('mongodb', 'MongoDB', 'service')
  'sqlservr' = @('mssql', 'Microsoft SQL Server', 'service'); 'erl' = @('rabbitmq', 'RabbitMQ (Erlang VM)', 'service')
  'dockerd' = @('docker', 'Docker Engine', 'service'); 'w3wp' = @('iis', 'IIS worker process', 'service')
  'elastic-agent' = @('elastic-agent', 'Elastic Agent', 'elastic'); 'elastic-endpoint' = @('elastic-agent', 'Elastic Defend', 'elastic')
  'filebeat' = @('beats', 'filebeat', 'elastic');      'metricbeat' = @('beats', 'metricbeat', 'elastic')
  'winlogbeat' = @('beats', 'winlogbeat', 'elastic'); 'packetbeat' = @('beats', 'packetbeat', 'elastic')
  'auditbeat' = @('beats', 'auditbeat', 'elastic');    'heartbeat' = @('beats', 'heartbeat', 'elastic')
  'apm-server' = @('apm-server', 'APM Server', 'elastic')
  'otelcol' = @('edot-collector', 'OpenTelemetry Collector', 'elastic'); 'elastic-otel-collector' = @('edot-collector', 'EDOT Collector', 'elastic')
}
$InstrumentedPattern = 'elastic-apm|elastic-otel|opentelemetry-javaagent|opentelemetry-instrument|@elastic/opentelemetry-node|splunk-otel|dd-java-agent'
$InstrumentedModules = 'elastic_apm_profiler|OpenTelemetry\.AutoInstrumentation\.Native|Elastic\.Apm|Elastic\.OpenTelemetry'

function Get-ModuleNames($Pid_) {
  try { (Get-Process -Id $Pid_ -ErrorAction Stop).Modules | ForEach-Object { $_.ModuleName } } catch { @() }
}

function Test-GoBinary([string]$Path) {
  # The Go linker embeds a "Go buildinf:" marker; it sits in the first few MB.
  try {
    $fs = [System.IO.File]::OpenRead($Path)
    try {
      $len = [Math]::Min($fs.Length, 16MB); $buf = New-Object byte[] $len
      [void]$fs.Read($buf, 0, $len)
      return [Text.Encoding]::GetEncoding(28591).GetString($buf).Contains('Go buildinf:')
    } finally { $fs.Dispose() }
  } catch { return $false }
}

function Get-Classification($Proc, $ServiceName) {
  $name = [IO.Path]::GetFileNameWithoutExtension([string]$Proc.Name).ToLower()
  $cmd = [string]$Proc.CommandLine
  $exe = [string]$Proc.ExecutablePath
  if (-not $cmd -and -not $exe) { return $null }   # protected / system process
  $isSystemBinary = $exe -match '^[A-Za-z]:\\Windows\\'   # includes System32 services

  $tech = $null; $detail = $null; $kind = 'app'; $state = 'none'
  $mods = @()
  if ($SimpleByName.ContainsKey($name)) {
    $tech, $detail, $kind = $SimpleByName[$name]
    if ($kind -eq 'elastic') { $state = 'elastic-component' }
  } else {
    switch -Regex ($name) {
      '^(java|javaw)$'      { $tech = 'java'; break }
      '^(node|bun)$'        { $tech = 'nodejs'; break }
      '^(python|pythonw|py|uwsgi|gunicorn)\d*$' { $tech = 'python'; break }
      '^dotnet$'            { $tech = 'dotnet'; break }
      '^(ruby|rubyw)$'      { $tech = 'ruby'; break }
      '^(php|php-cgi|php-win)$' { $tech = 'php'; break }
    }
    if (-not $tech -and -not $isSystemBinary) {
      # Loaded modules reveal embedded / renamed runtimes (self-contained .NET, wrappers like procrun).
      $mods = @(Get-ModuleNames $Proc.ProcessId)
      if ($mods -contains 'jvm.dll') { $tech = 'java' }
      elseif ($mods -contains 'coreclr.dll') { $tech = 'dotnet' }
      elseif ($mods -contains 'clr.dll') { $tech = 'dotnet-framework' }
      elseif ($exe -and (Test-GoBinary $exe)) { $tech = 'go'; $detail = 'Go binary' }
    }
  }
  if (-not $tech) { return $null }

  if (-not $detail) {
    switch ($tech) {
      'java' {
        $detail = switch -Regex ($cmd) {
          'org\.elasticsearch\.bootstrap' { $tech = 'elasticsearch'; $kind = 'elastic'; $state = 'elastic-component'; 'Elasticsearch'; break }
          'org\.logstash|logstash-core'   { $tech = 'logstash'; $kind = 'elastic'; $state = 'elastic-component'; 'Logstash'; break }
          'catalina'          { 'Apache Tomcat'; break }
          'jetty'             { 'Jetty'; break }
          'jboss-modules|wildfly' { 'WildFly / JBoss EAP'; break }
          'weblogic'          { 'Oracle WebLogic'; break }
          'kafka\.Kafka'      { $tech = 'kafka'; $kind = 'service'; 'Apache Kafka broker'; break }
          'jenkins'           { 'Jenkins'; break }
          'spring'            { 'Spring'; break }
          '-jar'              { 'Executable JAR'; break }
          default             { 'JVM application' }
        }
      }
      'nodejs' {
        $detail = if ($cmd -match 'kibana') { $tech = 'kibana'; $kind = 'elastic'; $state = 'elastic-component'; 'Kibana' }
                  elseif ($cmd -match 'iisnode') { 'iisnode (IIS-hosted)' } else { 'Node.js application' }
      }
      'python'  { $detail = if ($cmd -match 'django|manage\.py') { 'Django' } elseif ($cmd -match 'flask') { 'Flask' } elseif ($cmd -match 'fastapi|uvicorn') { 'FastAPI / ASGI' } else { 'Python application' } }
      'dotnet'  { $detail = '.NET (Core / 5+) application' }
      'dotnet-framework' { $detail = '.NET Framework application' }
      'ruby'    { $detail = 'Ruby application' }
      'php'     { $detail = 'PHP' }
    }
  }
  if ($tech -eq 'iis') {
    # Application pool name is passed to w3wp.exe as -ap "<pool>"; the hosted runtime decides the APM agent.
    if ($cmd -match '-ap\s+"?([^"\s]+)') { $detail = "IIS app pool: $($Matches[1])" }
    $mods = @(Get-ModuleNames $Proc.ProcessId)
    if ($mods -contains 'coreclr.dll') { $detail += ' (.NET Core/5+)' } elseif ($mods -contains 'clr.dll') { $detail += ' (.NET Framework)' }
  }
  if ($ServiceName) { $detail = "$detail [service: $ServiceName]" }

  if ($kind -eq 'app' -or $tech -eq 'iis') {
    if ($cmd -match $InstrumentedPattern) { $state = 'instrumented' }
    else {
      if (-not $mods) { $mods = @(Get-ModuleNames $Proc.ProcessId) }
      if ($mods | Where-Object { $_ -match $InstrumentedModules }) { $state = 'instrumented' }
    }
  }
  [pscustomobject]@{ tech = $tech; detail = $detail; kind = $kind; state = $state }
}

function Get-Owner($Proc) {
  try {
    $o = Invoke-CimMethod -InputObject $Proc -MethodName GetOwner -ErrorAction Stop
    if ($o.User) { return "$($o.Domain)\$($o.User)" }
  } catch { }
  '?'
}

# -------------------------------------------------------------- discovery ----
function Find-Processes {
  $services = @{}
  Get-CimInstance Win32_Service -ErrorAction SilentlyContinue | Where-Object { $_.ProcessId -gt 0 } |
    ForEach-Object { if (-not $services.ContainsKey([int]$_.ProcessId)) { $services[[int]$_.ProcessId] = $_.Name } }

  foreach ($p in (Get-CimInstance Win32_Process)) {
    if ($p.ProcessId -eq $PID -or $p.ProcessId -eq 0 -or $p.ProcessId -eq 4) { continue }
    if ($ProcessId -and ($ProcessId -notcontains [int]$p.ProcessId)) { continue }
    $c = Get-Classification $p $services[[int]$p.ProcessId]
    if (-not $c) { continue }
    $owner = Get-Owner $p
    [pscustomobject]@{
      scope = 'host'; ref = "$($p.ProcessId)"; meta = ''
      pid = [int]$p.ProcessId; user = $owner; technology = $c.tech; detail = $c.detail; kind = $c.kind
      state = $c.state; injectable = ($c.tech -eq 'java' -and $c.kind -eq 'app' -and $c.state -eq 'none')
      command = [string]$p.CommandLine; exe = [string]$p.ExecutablePath
      methods = @(Get-ScopeMethods 'host' $c.tech) + @(Get-Methods $c.tech)
    }
  }
}

# ---------------------------------------------------------------- targets ----
function Test-Cli([string]$Exe, [string[]]$CliArgs) {
  try { & $Exe @CliArgs *> $null; return ($LASTEXITCODE -eq 0) } catch { return $false }
}

$script:K = $null; $script:KFlavor = $null; $script:KArgs = @()
function Find-Targets {
  $avail = @([pscustomobject]@{ name = 'host'; note = "this machine's processes" })
  if ((Get-Command docker -ErrorAction SilentlyContinue) -and (Test-Cli docker @('info'))) {
    $count = @(docker ps -q 2>$null).Count
    $avail += [pscustomobject]@{ name = 'docker'; note = "$count running container(s)" }
  }
  $cli = if (Get-Command kubectl -ErrorAction SilentlyContinue) { 'kubectl' } elseif (Get-Command oc -ErrorAction SilentlyContinue) { 'oc' } else { $null }
  if ($cli) {
    $script:KArgs = if ($Context) { @('--context', $Context) } else { @() }
    if (Test-Cli $cli (@($script:KArgs) + @('get', '--raw=/version', '--request-timeout=6s'))) {
      $script:K = $cli; $script:KFlavor = 'kubernetes'
      if (Test-Cli $cli (@($script:KArgs) + @('get', '--raw=/apis/route.openshift.io', '--request-timeout=6s'))) {
        $script:KFlavor = 'openshift'
        if (Get-Command oc -ErrorAction SilentlyContinue) { $script:K = 'oc' }
      }
      $ctx = (& $script:K @($script:KArgs) config current-context 2>$null)
      $avail += [pscustomobject]@{ name = $script:KFlavor; note = "cluster reachable via $($script:K), context: $ctx" }
    }
  }
  $avail
}

function Select-Targets($Avail) {
  $names = @($Avail | ForEach-Object { $_.name })
  if ($Target) {
    $req = if ($Target -contains 'all') { $names } else { $Target }
    $sel = @($req | Where-Object { $names -contains $_ })
    foreach ($r in $req) { if ($names -notcontains $r) { Warn "Target '$r' is not available here (available: $($names -join ',')); skipping." } }
    if (-not $sel) { Write-Error 'None of the requested targets are available.'; exit 1 }
    return $sel
  }
  if ($names.Count -gt 1 -and -not $Yes -and [Environment]::UserInteractive -and -not [Console]::IsInputRedirected) {
    [Console]::Error.WriteLine('')
    [Console]::Error.WriteLine('Discovery can run on:')
    for ($i = 0; $i -lt $Avail.Count; $i++) { [Console]::Error.WriteLine(('  {0}) {1,-11} {2}' -f ($i + 1), $Avail[$i].name, $Avail[$i].note)) }
    [Console]::Error.WriteLine(('  {0}) {1,-11} everything above' -f ($names.Count + 1), 'all'))
    $reply = Read-Host 'Where should discovery run? Enter numbers, comma separated [1]'
    if (-not $reply) { $reply = '1' }
    $sel = @()
    foreach ($n in ($reply -split '[,\s]+' | Where-Object { $_ })) {
      if ($n -eq "$($names.Count + 1)") { return $names }
      if ($n -match '^\d+$' -and [int]$n -ge 1 -and [int]$n -le $names.Count) { $sel += $names[[int]$n - 1] }
    }
    if ($sel) { return $sel } else { return @('host') }
  }
  if ($names.Count -gt 1) { Say "  Also available: $(($names | Select-Object -Skip 1) -join ', ') - re-run with -Target to include them." }
  @('host')
}

# ---------------------------------------------- containers / clusters ----
$script:EvInstr = $false; $script:EvTech = $null   # set per container from pod evidence
function Get-TextClassification([string]$Image, [string]$Cmd, [string[]]$EnvNames, [string]$Annotations) {
  $img = $Image.ToLower()
  $name = ($img -split '/')[-1]; $name = ($name -split '[:@]')[0]
  $tech = $null; $detail = $null; $kind = 'app'; $state = 'none'
  switch -Regex ($name) {
    'traefik'   { $tech = 'traefik'; $detail = 'Traefik'; $kind = 'service'; break }
    'coredns'   { $tech = 'coredns'; $detail = 'CoreDNS'; $kind = 'service'; break }
    '^elastic-agent|^elastic-otel-collector' { $tech = 'elastic-agent'; $detail = 'Elastic Agent / EDOT Collector'; $kind = 'elastic'; break }
    '^(filebeat|metricbeat|packetbeat|auditbeat|heartbeat)$' { $tech = 'beats'; $detail = $name; $kind = 'elastic'; break }
    '^elasticsearch' { $tech = 'elasticsearch'; $detail = 'Elasticsearch'; $kind = 'elastic'; break }
    '^kibana'   { $tech = 'kibana'; $detail = 'Kibana'; $kind = 'elastic'; break }
    '^logstash' { $tech = 'logstash'; $detail = 'Logstash'; $kind = 'elastic'; break }
    '^apm-server' { $tech = 'apm-server'; $detail = 'APM Server'; $kind = 'elastic'; break }
    '^nginx'    { $tech = 'nginx'; $detail = 'NGINX'; $kind = 'service'; break }
    '^(httpd|apache)' { $tech = 'apache'; $detail = 'Apache HTTP Server'; $kind = 'service'; break }
    '^(mysql|mariadb)' { $tech = 'mysql'; $detail = 'MySQL / MariaDB'; $kind = 'service'; break }
    '^postgres' { $tech = 'postgresql'; $detail = 'PostgreSQL'; $kind = 'service'; break }
    '^(redis|valkey)' { $tech = 'redis'; $detail = 'Redis / Valkey'; $kind = 'service'; break }
    '^mongo'    { $tech = 'mongodb'; $detail = 'MongoDB'; $kind = 'service'; break }
    '^rabbitmq' { $tech = 'rabbitmq'; $detail = 'RabbitMQ'; $kind = 'service'; break }
    'kafka'     { $tech = 'kafka'; $detail = 'Apache Kafka'; $kind = 'service'; break }
    '^mcr\.microsoft\.com/mssql|^mssql' { $tech = 'mssql'; $detail = 'Microsoft SQL Server'; $kind = 'service'; break }
  }
  if ($kind -ne 'app') {
    if ($kind -eq 'elastic') { $state = 'elastic-component' }
    return [pscustomobject]@{ tech = $tech; detail = $detail; kind = $kind; state = $state }
  }
  # Match on the image basename and whole command words, not the registry path.
  $text = " $name $($Cmd.ToLower()) "
  $tech = switch -Regex ($text) {
    'dotnet|aspnet' { 'dotnet'; break }
    'openjdk|temurin|corretto|tomcat|jetty|wildfly|quarkus| java |/java | -jar | jdk| jre' { 'java'; break }
    ' node |/node | npm | yarn |pm2' { 'nodejs'; break }
    'python|gunicorn|uvicorn|django|celery' { 'python'; break }
    ' ruby|/ruby| rails | puma|sidekiq' { 'ruby'; break }
    'php|wordpress|drupal' { 'php'; break }
    'drawio|diagrams\.net' { 'java'; break }   # draw.io ships on Tomcat
    'code-server' { 'nodejs'; break }
  }
  # Evidence from running pods (injected init containers / env) beats guessing.
  if (-not $tech) { $tech = $script:EvTech }
  if (-not $tech) {
    # Runtime not identified: still list it so nothing silently disappears.
    return [pscustomobject]@{ tech = 'unknown'; detail = $name; kind = 'app'; state = $(if ($script:EvInstr) { 'instrumented' } else { 'none' }) }
  }
  $detail = switch ($tech) {
    'java' { if ($Cmd -match 'catalina|tomcat' -or $name -match 'tomcat') { 'Apache Tomcat' } elseif ($Cmd -match 'spring') { 'Spring' } elseif ($Cmd -match '-jar') { 'Executable JAR' } else { 'JVM application' } }
    'nodejs' { 'Node.js application' } 'python' { 'Python application' } 'dotnet' { '.NET (Core / 5+) application' }
    'ruby' { 'Ruby application' } 'php' { 'PHP' }
  }
  if ($script:EvInstr -or ($Cmd -match $InstrumentedPattern) -or ($EnvNames | Where-Object { $_ -match '^(ELASTIC_APM_|OTEL_|CORECLR_PROFILER)' }) -or
      ($Annotations -match 'instrumentation\.opentelemetry\.io/inject-|co\.elastic\.apm/attach')) { $state = 'instrumented' }
  [pscustomobject]@{ tech = $tech; detail = $detail; kind = $kind; state = $state }
}

$script:InstrCRs = @{}   # namespace -> first Instrumentation name
function Load-InstrumentationCRs {
  $script:InstrCRs = @{}
  # Cluster-wide first (so a resource in another namespace can be referenced).
  $scopes = @(, @('-A'))
  $got = $false
  for ($pass = 0; $pass -lt 2 -and -not $got; $pass++) {
    if ($pass -eq 1) { if ($script:KNs.Count -eq 0) { break }; $scopes = @($script:KNs | ForEach-Object { , @('-n', $_) }) }
    foreach ($sc in $scopes) {
      $raw = & $script:K @($script:KArgs) get instrumentations.opentelemetry.io @sc --request-timeout=8s -o json 2>$null
      if ($LASTEXITCODE -ne 0 -or -not $raw) { continue }
      foreach ($i in (($raw -join "`n") | ConvertFrom-Json).items) {
        $got = $true
        if (-not $script:InstrCRs.ContainsKey($i.metadata.namespace)) { $script:InstrCRs[$i.metadata.namespace] = $i.metadata.name }
      }
    }
  }
}
# Falls back to a resource from another namespace (the operator accepts "ns/name").
function Get-InstrumentationFor([string]$Ns) {
  if ($script:InstrCRs.ContainsKey($Ns)) { return $script:InstrCRs[$Ns] }
  $first = $script:InstrCRs.GetEnumerator() | Select-Object -First 1
  if ($first) { return "$($first.Key)/$($first.Value)" }
  $null
}

# --- kubernetes pod evidence (no exec): injected init containers, env, annotations
$script:PodEv = @{}   # "ns|workload|container" -> @{ pod; instr; tech }
function Load-PodEvidence {
  $script:PodEv = @{}
  $scopes = if ($script:KNs.Count -eq 0) { @(, @('-A')) } else { @($script:KNs | ForEach-Object { , @('-n', $_) }) }
  foreach ($sc in $scopes) {
    $raw = & $script:K @($script:KArgs) get pods @sc --request-timeout=30s -o json 2>$null
    if ($LASTEXITCODE -ne 0 -or -not $raw) { continue }
    foreach ($pod in (($raw -join "`n") | ConvertFrom-Json).items) {
      if ($pod.status.phase -ne 'Running') { continue }
      $owner = @($pod.metadata.ownerReferences) | Select-Object -Last 1
      $wl = [string]$owner.name
      if ($owner.kind -eq 'ReplicaSet') { $wl = $wl -replace '-[^-]+$', '' } elseif ($owner.kind -eq 'ReplicationController') { $wl = $wl -replace '-\d+$', '' }
      $inits = @($pod.spec.initContainers | ForEach-Object { $_.name })
      $anns = if ($pod.metadata.annotations) { @($pod.metadata.annotations.PSObject.Properties.Name) } else { @() }
      foreach ($c in $pod.spec.containers) {
        $key = "$($pod.metadata.namespace)|$wl|$($c.name)"
        if ($script:PodEv.ContainsKey($key)) { continue }
        $envNames = @($c.env | ForEach-Object { $_.name })
        $jopts = [string](@($c.env | Where-Object { $_.name -eq 'JAVA_TOOL_OPTIONS' }) | Select-Object -First 1).value
        $instr = $false; $tech = $null
        foreach ($i in $inits) {
          if ($i -match '^opentelemetry-auto-instrumentation-([a-z-]+)') {
            $instr = $true
            $tech = switch ($Matches[1]) { 'java' { 'java' } 'nodejs' { 'nodejs' } 'python' { 'python' } 'dotnet' { 'dotnet' } 'go' { 'go' } 'apache-httpd' { 'apache' } 'nginx' { 'nginx' } default { $null } }
          }
          if ($i -like 'elastic-apm*') { $instr = $true }
        }
        if ($envNames | Where-Object { $_ -match '^(ELASTIC_APM_|OTEL_EXPORTER_|OTEL_SERVICE_NAME|CORECLR_PROFILER)' }) { $instr = $true }
        if ($jopts -match '-javaagent') { $instr = $true; if (-not $tech) { $tech = 'java' } }
        if ($anns | Where-Object { $_ -match 'instrumentation\.opentelemetry\.io/inject-|co\.elastic\.apm/attach' }) { $instr = $true }
        $script:PodEv[$key] = @{ pod = $pod.metadata.name; instr = $instr; tech = $tech }
      }
    }
  }
}

# --- deep inspection: read-only probe run *inside* a container ----------------
# One line per process: pid, exe, cmdline, runtime libs, env hit, fd hit (0x1f-separated).
$script:ProbeScript = (@'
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
'@) -replace "`r", ''

$script:DeepOk = 0; $script:DeepFail = 0
# Applies probe output to a classification; returns the (possibly updated) classification.
function Merge-ProbeResult($Cls, [string[]]$Lines) {
  $found = $null; $first = ''
  foreach ($l in $Lines) {
    $f = $l -split [char]0x1f
    if ($f.Count -lt 6) { continue }
    $exe = $f[1]; $cmd = $f[2]; $libs = $f[3]; $envHit = $f[4]; $fdHit = $f[5]
    $base = ($exe -split '/')[-1]; if (-not $base) { $base = ($cmd -split ' ')[0] }
    if (-not $first) { $first = $base }
    $tech = if ($libs -match 'libjvm') { 'java' } elseif ($libs -match 'libcoreclr') { 'dotnet' } elseif ($libs -match 'libpython') { 'python' }
            elseif ($libs -match 'libruby') { 'ruby' } elseif ($libs -match 'libphp') { 'php' } elseif ($libs -match 'libnode') { 'nodejs' } else { $null }
    $saveI = $script:EvInstr; $saveT = $script:EvTech; $script:EvInstr = $false; $script:EvTech = $tech
    $c = Get-TextClassification $base $cmd @() ''
    $script:EvInstr = $saveI; $script:EvTech = $saveT
    if (-not $c -or $c.tech -eq 'unknown') { continue }
    $inst = ($c.state -eq 'instrumented') -or [bool]$envHit -or [bool]$fdHit
    if (-not $found) { $found = [pscustomobject]@{ tech = $c.tech; detail = $c.detail; kind = $c.kind; state = $c.state }; if ($inst -and $c.kind -eq 'app') { $found.state = 'instrumented' } }
    elseif ($inst -and $found.kind -eq 'app') { $found.state = 'instrumented' }
  }
  if (-not $found) {
    if ($Cls.tech -eq 'unknown' -and $first) { $Cls.detail = "$($Cls.detail) (process: $first)" }
    return $null
  }
  if ($Cls.state -eq 'instrumented' -and $found.kind -eq 'app') { $found.state = 'instrumented' }
  $found
}

function Get-DeepClassification($Cls, [scriptblock]$Runner) {
  if (-not $Deep -or -not ($Cls.kind -eq 'app' -or $Cls.tech -eq 'unknown')) { return $Cls }
  $lines = @(& $Runner 2>$null)
  $m = if ($lines.Count -gt 0) { Merge-ProbeResult $Cls $lines } else { $null }
  if ($m) { $script:DeepOk++; return $m }
  if ($lines.Count -eq 0) { $script:DeepFail++ } else { $script:DeepOk++ }
  $Cls
}

function New-ContainerRecord($Scope, $Ref, $Meta, $User, $Cls, $Cmd) {
  $inj = $false
  if ($Cls.kind -eq 'app' -and $Cls.state -eq 'none') {
    switch ($Scope) {
      'docker' { $inj = ($Cls.tech -eq 'java') }
      default  { $inj = ($Cls.tech -in 'java', 'nodejs', 'python', 'dotnet') -and [bool](Get-InstrumentationFor (($Meta -split '\|')[1])) }
    }
  }
  [pscustomobject]@{
    scope = $Scope; ref = $Ref; meta = $Meta; pid = $null; user = $User; technology = $Cls.tech; detail = $Cls.detail
    kind = $Cls.kind; state = $Cls.state; injectable = $inj; command = $Cmd; exe = ''
    methods = @(Get-ScopeMethods $Scope $Cls.tech) + @(Get-Methods $Cls.tech | Where-Object { -not ($Scope -ne 'host' -and $_.method -like '*runtime attach*') })
  }
}

function Find-DockerContainers {
  $ids = @(docker ps -q --no-trunc 2>$null)
  if (-not $ids) { return }
  $raw = docker inspect @ids 2>$null
  $k8sSkipped = 0
  foreach ($c in (($raw -join "`n") | ConvertFrom-Json)) {
    $name = $c.Name.TrimStart('/')
    if ($name -like 'k8s_*') { $k8sSkipped++; continue }   # Kubernetes-managed: covered by the cluster scope
    $cmd = (@($c.Config.Entrypoint) + @($c.Config.Cmd) | Where-Object { $_ }) -join ' '
    $envNames = @($c.Config.Env | ForEach-Object { ($_ -split '=', 2)[0] })
    $script:EvInstr = $false; $script:EvTech = $null
    $cls = Get-TextClassification $c.Config.Image $cmd $envNames ''
    if (-not $cls) { continue }
    $cid = $c.Id
    $cls = Get-DeepClassification $cls { $script:ProbeScript | docker exec -i $cid sh -s }
    $user = if ($c.Config.User) { $c.Config.User } else { 'root' }
    New-ContainerRecord 'docker' $name $c.Id $user $cls "$($c.Config.Image) $cmd"
  }
  if ($k8sSkipped -gt 0) { Say "  ($k8sSkipped Kubernetes-managed container(s) skipped here; choose the kubernetes scope to see them.)" }
}

# Namespaces to scan. Empty = all namespaces (one cluster-wide call).
$script:KNs = @()

function Get-K8sNamespaces {   # accessible namespaces/projects (empty when not permitted)
  $names = @()
  if ($script:KFlavor -eq 'openshift') { $names = @(& $script:K @($script:KArgs) get projects -o name --request-timeout=8s 2>$null) }   # users can usually list their projects
  if (-not $names) { $names = @(& $script:K @($script:KArgs) get namespaces -o name --request-timeout=8s 2>$null) }
  @($names | Where-Object { $_ } | ForEach-Object { $_ -replace '^[^/]*/', '' } | Sort-Object)
}

function Select-Namespaces {
  if ($Namespace) { $script:KNs = @($Namespace | ForEach-Object { $_ -split ',' } | Where-Object { $_ }); return }
  $canAll = ((& $script:K @($script:KArgs) auth can-i list deployments --all-namespaces --request-timeout=8s 2>$null) -join '') -match '^yes'
  $cur = (& $script:K @($script:KArgs) config view --minify -o 'jsonpath={..namespace}' 2>$null)
  if (-not $cur) { $cur = 'default' }
  $listing = @(Get-K8sNamespaces)
  $shown = @($listing | Where-Object { $_ -notmatch '^(kube-.*|openshift|openshift-.*)$' })

  if ($Yes -or -not [Environment]::UserInteractive -or [Console]::IsInputRedirected) {
    if ($canAll) { $script:KNs = @() }
    else { $script:KNs = @($cur); Say "  No cluster-wide access; scanning namespace '$cur' only (use -Namespace to change)." }
    return
  }
  $default = if ($canAll) { 'all' } else { $cur }
  [Console]::Error.WriteLine('')
  [Console]::Error.WriteLine("Kubernetes/OpenShift namespaces ($($script:KFlavor)):")
  if ($listing.Count -gt 0) {
    for ($i = 0; $i -lt $shown.Count; $i++) { [Console]::Error.WriteLine(('  {0,3}) {1}' -f ($i + 1), $shown[$i])) }
    [Console]::Error.WriteLine('  (system namespaces are hidden from this list; type their names to include them)')
    if ($canAll) { [Console]::Error.WriteLine('    a) all namespaces (cluster-wide, system namespaces skipped)') }
    else { [Console]::Error.WriteLine('    a) all namespaces you can access (cluster-wide listing is not permitted)') }
  } else {
    [Console]::Error.WriteLine("  Your account cannot list namespaces here. Current context namespace: $cur")
    if (-not $canAll) { [Console]::Error.WriteLine('  (cluster-wide listing is not permitted, so type the namespace(s) you have access to)') }
  }
  $reply = Read-Host "Which namespaces? Numbers/names, comma separated [$default]"
  if (-not $reply) { $reply = $default }
  $sel = @(); $wantAll = $false
  foreach ($tok in ($reply -split '[,\s]+' | Where-Object { $_ })) {
    if ($tok -in 'a', 'all') { $wantAll = $true; continue }
    if ($tok -match '^\d+$' -and $shown.Count -gt 0) {
      if ([int]$tok -ge 1 -and [int]$tok -le $shown.Count) { $sel += $shown[[int]$tok - 1] } else { Warn "No namespace number $tok; ignored." }
    } else { $sel += $tok }
  }
  if ($wantAll) { $sel = if ($canAll) { @() } elseif ($shown.Count -gt 0) { $shown } else { @($cur) } }
  elseif ($sel.Count -eq 0 -and -not $canAll) { $sel = @($cur) }
  $script:KNs = @($sel)
}

function Find-K8sWorkloads {
  $kinds = 'deployments,statefulsets,daemonsets'
  if ($script:KFlavor -eq 'openshift') { $kinds += ',deploymentconfigs' }
  Load-InstrumentationCRs
  Load-PodEvidence
  $scopes = if ($script:KNs.Count -eq 0) { @(, @('-A')) } else { @($script:KNs | ForEach-Object { , @('-n', $_) }) }
  foreach ($sc in $scopes) {
    $raw = & $script:K @($script:KArgs) get $kinds @sc --request-timeout=30s -o json 2>$null
    if (-not $raw) {
      if ($script:KNs.Count -eq 0) { Warn 'Cluster-wide listing failed or is not permitted (RBAC); pick namespaces with -Namespace.' }
      else { Warn "Namespace '$($sc[1])': not found or not permitted; skipped." }
      continue
    }
    foreach ($w in (($raw -join "`n") | ConvertFrom-Json).items) {
      $ns = $w.metadata.namespace
      if ($script:KNs.Count -eq 0 -and ($ns -like 'kube-*' -or $ns -eq 'openshift' -or $ns -like 'openshift-*')) { continue }
      $ann = if ($w.spec.template.metadata.annotations) { ($w.spec.template.metadata.annotations.PSObject.Properties.Name) -join ' ' } else { '' }
      foreach ($c in $w.spec.template.spec.containers) {
        $cmd = (@($c.command) + @($c.args) | Where-Object { $_ }) -join ' '
        $ev = $script:PodEv["$ns|$($w.metadata.name)|$($c.name)"]
        $script:EvInstr = [bool]($ev -and $ev.instr); $script:EvTech = if ($ev) { $ev.tech } else { $null }
        $cls = Get-TextClassification $c.image $cmd @($c.env | ForEach-Object { $_.name }) $ann
        if (-not $cls) { continue }
        if ($ev) {
          $pod = $ev.pod; $cn = $c.name; $nsx = $ns
          $cls = Get-DeepClassification $cls { $script:ProbeScript | & $script:K @($script:KArgs) -n $nsx exec -i $pod -c $cn --pod-running-timeout=10s -- sh -s }
        }
        New-ContainerRecord $script:KFlavor "$ns/$($w.metadata.name)/$($c.name)" "$($w.kind)|$ns|$($w.metadata.name)|$($c.name)" '-' $cls "$($c.image) $cmd"
      }
    }
  }
}

# ---------------------------------------------------------------- reports ----
function Show-StateLabel([string]$s) { switch ($s) { 'none' { 'not instrumented' } 'instrumented' { 'already instrumented' } default { 'elastic component' } } }

function Show-Report($Found, $Avail, $Selected) {
  $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
  Section 'Host'
  Say "  Hostname : $env:COMPUTERNAME"
  Say "  OS       : $((Get-CimInstance Win32_OperatingSystem).Caption)"
  Say "  Run as   : $([Security.Principal.WindowsIdentity]::GetCurrent().Name)$(if (-not $isAdmin) { ' - not elevated: module/owner checks may be incomplete' })"
  if (($Selected -contains 'kubernetes') -or ($Selected -contains 'openshift')) { Say "  Namespaces: $(if ($script:KNs.Count -eq 0) { 'all (non-system)' } else { $script:KNs -join ' ' })" }
  Say "  Scopes   : $($Selected -join ',')  (available: $((@($Avail | ForEach-Object { $_.name })) -join ','))"

  Section "Discovered ($(@($Found).Count))"
  if ($script:HiddenInstrumented -gt 0) { Say "  ($($script:HiddenInstrumented) already-instrumented hidden; use -ShowInstrumented to include them)" }
  if (-not $Found) { Say '  Nothing instrumentable found.'; return }
  $fmt = '  {0,-11} {1,-34} {2,-14} {3,-17} {4,-26} {5,-20} {6}'
  Say ($fmt -f 'SCOPE', 'PID / NAME', 'USER', 'TECH', 'DETAIL', 'STATE', 'INJECTABLE')
  function Cut([string]$t, [int]$n) { if ($t.Length -gt $n) { $t.Substring(0, $n - 3) + '...' } else { $t } }
  foreach ($f in $Found) {
    Say ($fmt -f $f.scope, (Cut $f.ref 34), (Cut $f.user 14), $f.technology, (Cut $f.detail 26), (Show-StateLabel $f.state), $(if ($f.injectable) { 'yes' } else { 'no' }))
  }

  Section 'Instrumentation methods per technology'
  foreach ($grp in ($Found | Group-Object { "$($_.scope) / $($_.technology)" })) {
    Say ''
    Say "  $($grp.Name)  ($(Cut (($grp.Group | ForEach-Object { $_.ref }) -join ', ') 90))"
    foreach ($m in $grp.Group[0].methods) {
      Say "    [$($m.category)] $($m.method)"
      Say "        restart: $($m.restart) | $($m.how)"
    }
  }
  Say ''
  Say '  Docs: https://www.elastic.co/docs/reference/opentelemetry  |  https://www.elastic.co/docs/reference/apm-agents'
}

# -------------------------------------------------------------- injection ----
# Only the JVM can be instrumented in place; every other runtime needs a restart
# with new flags/env, which we deliberately never do unattended.

function Confirm-Action([string]$Question) {
  if ($Yes) { return $true }
  (Read-Host "  $Question [y/N]") -match '^[Yy]'
}

$script:AttachJar = $null
$script:StateDir = $null

function Initialize-Attacher {
  $base = if ($env:ProgramData -and ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { $env:ProgramData } else { $env:LOCALAPPDATA }
  $script:StateDir = Join-Path $base 'elastic-auto-discovery'
  New-Item -ItemType Directory -Force -Path $script:StateDir | Out-Null
  $mvn = 'https://repo1.maven.org/maven2/co/elastic/apm/apm-agent-attach-cli'
  $ver = $AttachVersion
  try {
    if ($ver -eq 'latest') {
      $meta = [xml](Invoke-WebRequest -UseBasicParsing "$mvn/maven-metadata.xml").Content
      $ver = $meta.metadata.versioning.release
    }
    $script:AttachJar = Join-Path $script:StateDir "apm-agent-attach-cli-$ver.jar"
    if (-not (Test-Path $script:AttachJar) -or (Get-Item $script:AttachJar).Length -eq 0) {
      Say "  Downloading apm-agent-attach-cli $ver from Maven Central..."
      Invoke-WebRequest -UseBasicParsing "$mvn/$ver/apm-agent-attach-cli-$ver.jar" -OutFile $script:AttachJar
      $want = ((Invoke-WebRequest -UseBasicParsing "$mvn/$ver/apm-agent-attach-cli-$ver.jar.sha1").Content -split '\s+')[0].Trim().ToLower()
      $got = (Get-FileHash -Algorithm SHA1 $script:AttachJar).Hash.ToLower()
      if ($want -and $want -ne $got) { Remove-Item $script:AttachJar -Force; throw 'Checksum mismatch for the attacher.' }
    }
    return $true
  } catch { Warn "Could not obtain the attacher: $($_.Exception.Message)"; return $false }
}

function Invoke-JavaAttach($F) {
  $me = [Security.Principal.WindowsIdentity]::GetCurrent().Name
  if ($F.user -ne '?' -and $F.user -ine $me) {
    Warn "PID $($F.pid) runs as '$($F.user)'; on Windows the attacher must run as that same user (e.g. via 'runas' or 'psexec -s' for SYSTEM)."
    return $false
  }
  if (-not $F.exe -or -not (Test-Path $F.exe)) { Warn "PID $($F.pid): cannot locate the JVM binary."; return $false }
  $java = $F.exe -replace 'javaw\.exe$', 'java.exe'

  $args_ = @('-jar', $script:AttachJar, '--include-pid', "$($F.pid)", '--config', "server_url=$ApmServerUrl")
  if ($Environment) { $args_ += @('--config', "environment=$Environment") }
  if ($ApmApiKey -or $ApmSecretToken) {
    # Keep credentials out of the process list: hand them over via a private config file.
    $conf = Join-Path $script:StateDir "elastic-apm-$($F.pid).properties"
    $lines = @(); if ($ApmApiKey) { $lines += "api_key=$ApmApiKey" }; if ($ApmSecretToken) { $lines += "secret_token=$ApmSecretToken" }
    Set-Content -Path $conf -Value $lines -Encoding ASCII
    & icacls $conf /inheritance:r /grant:r "${me}:(R,W)" | Out-Null
    $args_ += @('--config', "config_file=$conf")
  }
  Say "  Attaching to PID $($F.pid) ($($F.user)) using $java"
  & $java @args_ 2>&1 | ForEach-Object { [Console]::Error.WriteLine($_) }
  if ($LASTEXITCODE -eq 0) {
    Say "  PID $($F.pid): attach command completed (not persistent across JVM restarts). The agent may still refuse to start, e.g. on JVM tools; check the JVM output."
    return $true
  }
  Warn "PID $($F.pid): attach failed (JRE without jdk.attach, or a non-HotSpot JVM?)."
  $false
}

function Invoke-DockerAttach($F) {
  $cid = $F.meta
  docker exec $cid sh -c 'command -v java' *> $null
  if ($LASTEXITCODE -ne 0) { Warn "$($F.ref): no 'java' on the container PATH; cannot run the attacher inside it."; return $false }
  docker cp $script:AttachJar "${cid}:/tmp/apm-agent-attach-cli.jar" | Out-Null
  if ($LASTEXITCODE -ne 0) { Warn "$($F.ref): docker cp failed."; return $false }
  $a = @('--include-all', '--config', "server_url=$ApmServerUrl")
  if ($Environment) { $a += @('--config', "environment=$Environment") }
  if ($ApmApiKey -or $ApmSecretToken) {
    $conf = Join-Path $script:StateDir "elastic-apm-$($F.ref).properties"
    $lines = @(); if ($ApmApiKey) { $lines += "api_key=$ApmApiKey" }; if ($ApmSecretToken) { $lines += "secret_token=$ApmSecretToken" }
    Set-Content -Path $conf -Value $lines -Encoding ASCII
    docker cp $conf "${cid}:/tmp/elastic-apm.properties" | Out-Null
    Remove-Item $conf -Force
    $uid = (docker exec $cid sh -c 'stat -c %u /proc/1' 2>$null); if (-not $uid) { $uid = 0 }
    docker exec -u 0 $cid sh -c "chown $uid /tmp/elastic-apm.properties && chmod 600 /tmp/elastic-apm.properties" *> $null
    if ($LASTEXITCODE -ne 0) { docker exec -u 0 $cid chmod 644 /tmp/elastic-apm.properties *> $null }
    $a += @('--config', 'config_file=/tmp/elastic-apm.properties')
  }
  Say "  Attaching inside container $($F.ref)"
  docker exec $cid java -jar /tmp/apm-agent-attach-cli.jar @a 2>&1 | ForEach-Object { [Console]::Error.WriteLine($_) }
  if ($LASTEXITCODE -eq 0) { Say "  $($F.ref): attach command completed (lost when the container restarts)."; return $true }
  Warn "$($F.ref): attach failed (JRE without jdk.attach, or a non-root user without access to the JVM?)."
  $false
}

function Invoke-K8sAnnotate($F) {
  $kind, $ns, $name, $cname = $F.meta -split '\|'
  $instr = Get-InstrumentationFor $ns
  if (-not $instr) { Warn "$ns/${name}: no Instrumentation resource in the namespace."; return $false }
  $key = switch ($F.technology) { 'java' { 'inject-java' } 'nodejs' { 'inject-nodejs' } 'python' { 'inject-python' } 'dotnet' { 'inject-dotnet' } default { $null } }
  if (-not $key) { Warn "$ns/${name}: $($F.technology) is not auto-injectable."; return $false }
  $patch = @{ spec = @{ template = @{ metadata = @{ annotations = @{
    "instrumentation.opentelemetry.io/$key" = $instr
    'instrumentation.opentelemetry.io/container-names' = $cname } } } } } | ConvertTo-Json -Depth 8 -Compress
  $file = Join-Path $env:TEMP "ad-patch-$([guid]::NewGuid().ToString('N')).json"   # avoids PS 5.1 native-arg quoting issues
  Set-Content -Path $file -Value $patch -Encoding ASCII
  try {
    Say "  Annotating $($kind.ToLower())/$name in $ns (Instrumentation: $instr) - this triggers a rolling restart"
    & $script:K @($script:KArgs) -n $ns patch $kind.ToLower() $name --type merge --patch-file $file 2>&1 | ForEach-Object { [Console]::Error.WriteLine($_) }
    if ($LASTEXITCODE -ne 0) { Warn "$ns/${name}: patch failed (RBAC?)."; return $false }
  } finally { Remove-Item $file -Force -ErrorAction SilentlyContinue }
  Say "  $ns/${name}: annotated. Undo by removing the instrumentation.opentelemetry.io/* annotations from the pod template."
  $true
}

function Invoke-Injection($Found) {
  Section 'Injection'
  $targets = @($Found | Where-Object { $_.injectable })
  if ($targets.Count -eq 0) { Say '  Nothing injectable (JVMs on host/docker; Java/Node/Python/.NET workloads in a namespace with an Instrumentation resource).'; return }
  $needJar = [bool]($targets | Where-Object { $_.scope -in 'host', 'docker' })
  $jarOk = $false
  if ($needJar) {
    if (-not $ApmServerUrl) { Warn 'Host/docker injection needs -ApmServerUrl; skipping those.' }
    else { $jarOk = Initialize-Attacher }
  }
  $ok = 0; $fail = 0
  foreach ($t in $targets) {
    if ($t.scope -in 'host', 'docker' -and -not $jarOk) { continue }
    if (-not (Confirm-Action "Inject into $($t.scope) $($t.ref) [$($t.detail)]?")) { Say "  Skipped $($t.ref)."; continue }
    $r = switch ($t.scope) { 'host' { Invoke-JavaAttach $t } 'docker' { Invoke-DockerAttach $t } default { Invoke-K8sAnnotate $t } }
    if ($r) { $ok++ } else { $fail++ }
  }
  Say "  Done: $ok succeeded, $fail failed. Check Kibana > Observability > APM > Services."
}

# ------------------------------------------------------------------- main ----
$avail = @(Find-Targets)
$selected = @(Select-Targets $avail)
$k8sSelected = ($selected -contains 'kubernetes') -or ($selected -contains 'openshift')
if ($k8sSelected) { Select-Namespaces }

# Containers: offer deep inspection (read-only exec) for accurate runtime detection.
if (-not $Deep -and -not $NoDeep -and ($k8sSelected -or ($selected -contains 'docker')) -and -not $Yes -and [Environment]::UserInteractive -and -not [Console]::IsInputRedirected) {
  $reply = Read-Host "Inspect running containers for accurate runtime detection? (read-only 'exec'; needs exec permission) [y/N]"
  if ($reply -match '^[Yy]') { $Deep = [switch]$true }
}
if ($NoDeep) { $Deep = [switch]$false }

# Ask up-front whether already-instrumented processes should appear (default: yes).
$showInstr = $true
if ($HideInstrumented) { $showInstr = $false }
elseif (-not $ShowInstrumented -and -not $Yes -and [Environment]::UserInteractive -and -not [Console]::IsInputRedirected) {
  $reply = Read-Host 'Include processes that are already instrumented in the report? [Y/n]'
  if ($reply -match '^[Nn]') { $showInstr = $false }
}

$found = @()
if ($selected -contains 'host') { $found += @(Find-Processes | Sort-Object pid) }
if ($selected -contains 'docker') { $found += @(Find-DockerContainers) }
if ($k8sSelected) { $found += @(Find-K8sWorkloads) }

if ($script:DeepOk + $script:DeepFail -gt 0) { Say "  Deep inspection: $($script:DeepOk) container(s) inspected, $($script:DeepFail) could not be (no shell, no exec permission, or not running); those use image/spec-based detection." }
$script:HiddenInstrumented = 0
if (-not $showInstr) {
  $script:HiddenInstrumented = @($found | Where-Object { $_.state -eq 'instrumented' }).Count
  $found = @($found | Where-Object { $_.state -ne 'instrumented' })
}
if ($Json) { [pscustomobject]@{ host = $env:COMPUTERNAME; scopes = ($selected -join ','); processes = $found } | ConvertTo-Json -Depth 6 } else { Show-Report $found $avail $selected }
if ($Inject) { Invoke-Injection $found }
exit 0

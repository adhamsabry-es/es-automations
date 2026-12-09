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
  .\auto-discovery\windows.ps1 -Inject -ApmServerUrl https://my-apm:8200 -ApmApiKey XXXX

  Run from an elevated PowerShell to see modules/owners of every process.
  Compatible with Windows PowerShell 5.1 and PowerShell 7+.

  Discovery is strictly read-only. Injection only happens with -Inject, only for
  JVMs (the one runtime that supports attaching without a restart), and asks per
  process unless -Yes is given.
#>
[CmdletBinding()]
param(
  [switch]$Json,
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

if ($Inject) {
  if (-not $ApmServerUrl) { Write-Error '-Inject requires -ApmServerUrl.'; exit 2 }
  if ($ApmApiKey -and $ApmSecretToken) { Write-Error 'Use either -ApmApiKey or -ApmSecretToken, not both.'; exit 2 }
}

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
      pid = [int]$p.ProcessId; user = $owner; technology = $c.tech; detail = $c.detail; kind = $c.kind
      state = $c.state; injectable = ($c.tech -eq 'java' -and $c.kind -eq 'app' -and $c.state -eq 'none')
      command = [string]$p.CommandLine; exe = [string]$p.ExecutablePath
      methods = @(Get-Methods $c.tech)
    }
  }
}

# ---------------------------------------------------------------- reports ----
function Show-StateLabel([string]$s) { switch ($s) { 'none' { 'not instrumented' } 'instrumented' { 'already instrumented' } default { 'elastic component' } } }

function Show-Report($Found) {
  $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
  Section 'Host'
  Say "  Hostname : $env:COMPUTERNAME"
  Say "  OS       : $((Get-CimInstance Win32_OperatingSystem).Caption)"
  Say "  Run as   : $([Security.Principal.WindowsIdentity]::GetCurrent().Name)$(if (-not $isAdmin) { ' - not elevated: module/owner checks may be incomplete' })"

  Section "Discovered processes ($(@($Found).Count))"
  if (-not $Found) { Say '  Nothing instrumentable found.'; return }
  Say ('  {0,-8} {1,-24} {2,-17} {3,-40} {4,-20} {5}' -f 'PID', 'USER', 'TECH', 'DETAIL', 'STATE', 'INJECTABLE')
  foreach ($f in $Found) {
    $d = if ($f.detail.Length -gt 40) { $f.detail.Substring(0, 39) + '...' } else { $f.detail }
    $u = if ($f.user.Length -gt 24) { $f.user.Substring(0, 23) + '...' } else { $f.user }
    Say ('  {0,-8} {1,-24} {2,-17} {3,-40} {4,-20} {5}' -f $f.pid, $u, $f.technology, $d, (Show-StateLabel $f.state), $(if ($f.injectable) { 'yes' } else { 'no' }))
  }

  Section 'Instrumentation methods per technology'
  foreach ($grp in ($Found | Group-Object technology)) {
    Say ''
    Say "  $($grp.Name)  (PIDs: $(($grp.Group | ForEach-Object { $_.pid }) -join ', '))"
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

function Invoke-Injection($Found) {
  Section "Injection (Elastic APM Java agent -> $ApmServerUrl)"
  $targets = @($Found | Where-Object { $_.injectable })
  if ($targets.Count -eq 0) { Say '  No injectable (uninstrumented) JVMs found.'; return }
  if (-not (Initialize-Attacher)) { return }
  $ok = 0; $fail = 0
  foreach ($t in $targets) {
    $cmd = if ($t.command.Length -gt 70) { $t.command.Substring(0, 70) } else { $t.command }
    if (-not (Confirm-Action "Attach to PID $($t.pid) [$($t.detail)] $cmd?")) { Say "  Skipped PID $($t.pid)."; continue }
    if (Invoke-JavaAttach $t) { $ok++ } else { $fail++ }
  }
  Say "  Done: $ok attached, $fail failed. Check Kibana > Observability > APM > Services."
}

# ------------------------------------------------------------------- main ----
$found = @(Find-Processes | Sort-Object pid)
if ($Json) { [pscustomobject]@{ host = $env:COMPUTERNAME; processes = $found } | ConvertTo-Json -Depth 6 } else { Show-Report $found }
if ($Inject) { Invoke-Injection $found }
exit 0

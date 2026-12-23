#Requires -Version 5.1
<#
.SYNOPSIS
    Load test of one Tomcat instance of a cluster.
.DESCRIPTION
    Sends -Concurrency parallel requests to -RequestPath for -DurationSeconds (the first -WarmupSeconds are not counted) and
    reports throughput, latency percentiles and errors. Refuses clusters in a ChangeControl region (servers\master\regions.psd1)
    unless -AllowProduction is set. GC pause statistics are read only when the test runs on the host itself.
.EXAMPLE
    .\scripts\Test-TomcatLoad.ps1 -Level web-stg -Instance app -RequestPath /order/health -DurationSeconds 300
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string]$Level,
    [string]$Instance,
    [string]$RequestPath,
    [string]$BaseUrl = 'http://localhost',
    [int]$Concurrency = 20,
    [int]$DurationSeconds = 600,
    [int]$WarmupSeconds = 60,
    [string]$Label = 'run',
    # Default: HostRoot in servers\master\settings.psd1.
    [string]$Root,
    [switch]$AllowProduction
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TomcatHost.ps1')
if (-not $Root) { $Root = Get-PlatformPath HostRoot }
if ($WarmupSeconds -ge $DurationSeconds) { throw 'WarmupSeconds must be less than DurationSeconds' }

[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$cfg  = Import-PowerShellDataFile (Join-Path $PSScriptRoot "..\servers\levels\$Level\level.psd1")
if ((Test-ChangeControlled -LevelCfg $cfg) -and -not $AllowProduction) {
    throw "Level '$Level' is in region '$($cfg.Region)', which is under change control. Use -AllowProduction only with approval."
}
$inst = if ($Instance) { $cfg.Instances | Where-Object { $_.Name -eq $Instance } } else { $cfg.Instances | Select-Object -First 1 }
if (-not $inst) { throw "Instance '$Instance' not found in level $Level" }
if (-not $RequestPath) { $RequestPath = if ($inst.HealthPath) { $inst.HealthPath } else { '/' } }
$url  = '{0}:{1}{2}' -f $BaseUrl, $inst.Port, $RequestPath
$base = Join-Path $Root $inst.Name
$svc  = $inst.Service

$worker = {
    param([string]$Url, [DateTime]$EndUtc)
    Add-Type -AssemblyName System.Net.Http
    $client = New-Object System.Net.Http.HttpClient
    $client.Timeout = [TimeSpan]::FromSeconds(30)
    $samples = New-Object System.Collections.ArrayList
    try {
        while ([DateTime]::UtcNow -lt $EndUtc) {
            $t0 = [DateTime]::UtcNow
            $sw = [Diagnostics.Stopwatch]::StartNew()
            $status = 0
            try {
                $resp = $client.GetAsync($Url).GetAwaiter().GetResult()
                $status = [int]$resp.StatusCode
                [void]$resp.Content.ReadAsByteArrayAsync().GetAwaiter().GetResult()
                $resp.Dispose()
            } catch { $status = 0 }
            $sw.Stop()
            [void]$samples.Add([pscustomobject]@{ StartUtc = $t0; Ms = $sw.Elapsed.TotalMilliseconds; Status = $status })
        }
    } finally { $client.Dispose() }
    $samples.ToArray()
}

function Get-Percentile([double[]]$Values, [double]$P) {
    if ($Values.Count -eq 0) { return 0 }
    $sorted = $Values | Sort-Object
    $idx = [math]::Max(0, [math]::Ceiling($P / 100 * $sorted.Count) - 1)
    [math]::Round($sorted[$idx], 1)
}

function Get-GcPauses([string]$LogDir, [DateTime]$FromUtc) {
    $pauses = New-Object System.Collections.ArrayList
    if (-not (Test-Path $LogDir)) { return ,$pauses.ToArray() }
    foreach ($file in Get-ChildItem -Path $LogDir -Filter 'gc.log*' -File) {
        # The JVM keeps the current gc.log open for writing: read it with shared access.
        $reader = New-Object System.IO.StreamReader((New-Object System.IO.FileStream($file.FullName, 'Open', 'Read', 'ReadWrite, Delete')))
        $lines = try { $reader.ReadToEnd() -split "`r?`n" } finally { $reader.Dispose() }
        foreach ($line in $lines) {
            if ($line -notmatch 'Pause') { continue }
            if ($line -match '^\[(?<ts>[^\]]+)\]') {
                $tsText = $Matches['ts'] -replace '([+-]\d{2})(\d{2})$', '$1:$2'
                $ts = [DateTimeOffset]::MinValue
                if (-not [DateTimeOffset]::TryParse($tsText, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$ts)) { continue }
                if ($ts.UtcDateTime -lt $FromUtc) { continue }
            }
            if ($line -match '(\d+\.\d+)ms\s*$') { [void]$pauses.Add([double]$Matches[1]) }
        }
    }
    ,$pauses.ToArray()
}

$startUtc = [DateTime]::UtcNow
$warmEnd  = $startUtc.AddSeconds($WarmupSeconds)
$endUtc   = $startUtc.AddSeconds($DurationSeconds)

$svcPid = 0
if (Test-Path $base) { $svcPid = [int](Get-CimInstance -ClassName Win32_Service -Filter "Name='$svc'").ProcessId }

$pool = [runspacefactory]::CreateRunspacePool(1, $Concurrency)
$pool.Open()
$jobs = New-Object System.Collections.ArrayList
for ($i = 0; $i -lt $Concurrency; $i++) {
    $ps = [powershell]::Create().AddScript($worker).AddArgument($url).AddArgument($endUtc)
    $ps.RunspacePool = $pool
    [void]$jobs.Add([pscustomobject]@{ Ps = $ps; Handle = $ps.BeginInvoke() })
}

Write-Output "Load test: $url, $Concurrency workers, $DurationSeconds s (warmup $WarmupSeconds s)"
$peakMb = 0
while (@($jobs | Where-Object { -not $_.Handle.IsCompleted }).Count -gt 0) {
    if ($svcPid -gt 0) {
        $p = Get-Process -Id $svcPid -ErrorAction SilentlyContinue
        if ($p) { $peakMb = [math]::Max($peakMb, [math]::Round($p.WorkingSet64 / 1MB)) }
    }
    Start-Sleep -Seconds 5
}

$all = New-Object System.Collections.ArrayList
foreach ($j in $jobs) {
    try { foreach ($s in $j.Ps.EndInvoke($j.Handle)) { [void]$all.Add($s) } }
    catch { Write-Warning "Worker failed: $($_.Exception.Message)" }
    $j.Ps.Dispose()
}
$pool.Close()
$pool.Dispose()

$measured = @($all | Where-Object { $_.StartUtc -ge $warmEnd })
$ms       = [double[]]@($measured | ForEach-Object { $_.Ms })
$errors   = @($measured | Where-Object { $_.Status -lt 200 -or $_.Status -ge 400 }).Count
$windowS  = $DurationSeconds - $WarmupSeconds
$gc       = [double[]](Get-GcPauses (Join-Path $base 'logs') $warmEnd)

$summary = [pscustomobject][ordered]@{
    Label          = $Label
    Level          = $Level
    Instance       = $inst.Name
    Url            = $url
    Concurrency    = $Concurrency
    Requests       = $measured.Count
    ReqPerSec      = [math]::Round($measured.Count / $windowS, 1)
    Errors         = $errors
    ErrorPct       = if ($measured.Count) { [math]::Round(100 * $errors / $measured.Count, 2) } else { 0 }
    P50Ms          = (Get-Percentile $ms 50)
    P95Ms          = (Get-Percentile $ms 95)
    P99Ms          = (Get-Percentile $ms 99)
    MaxMs          = if ($ms.Count) { [math]::Round(($ms | Measure-Object -Maximum).Maximum, 1) } else { 0 }
    GcPauseCount   = $gc.Count
    GcPauseP99Ms   = (Get-Percentile $gc 99)
    GcPauseMaxMs   = if ($gc.Count) { [math]::Round(($gc | Measure-Object -Maximum).Maximum, 2) } else { 0 }
    PeakRssMB      = $peakMb
}

$csvDir = Join-Path $PSScriptRoot 'logs\load'
New-Item -ItemType Directory -Force -Path $csvDir | Out-Null
$summary | Export-Csv -Path (Join-Path $csvDir 'summary.csv') -Append -NoTypeInformation
$summary | Format-List

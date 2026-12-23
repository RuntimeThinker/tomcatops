#Requires -Version 5.1
<#
.SYNOPSIS
    Archives the Tomcat logs of this host.
.DESCRIPTION
    Zips logs older than ArchiveAfterDays into logs\archive, verifies each zip, then removes the original. Deletes archives
    older than DeleteArchivesAfterDays and warns when the drive has less than WarnFreeGB free. Runs at idle priority.
    The installer registers it as the scheduled task Tomcat-Archive-Logs (one per host, for every cluster on it).
.EXAMPLE
    .\scripts\Archive-TomcatLogs.ps1 -WhatIf
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    # Default: every cluster whose level.psd1 lists this host (one scheduled task per host covers them all).
    [string]$Level,
    # Default: HostRoot in servers\master\settings.psd1.
    [string]$Root,
    [int]$ArchiveAfterDays = 7,
    [int]$DeleteArchivesAfterDays = 365,
    [int]$WarnFreeGB = 20
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TomcatHost.ps1')
if (-not $Root) { $Root = Get-PlatformPath HostRoot }
(Get-Process -Id $PID).PriorityClass = 'Idle'
Add-Type -AssemblyName System.IO.Compression.FileSystem

$levelFiles = if ($Level) { @(Join-Path $PSScriptRoot "..\servers\levels\$Level\level.psd1") } else { @(Get-ChildItem -Path (Join-Path $PSScriptRoot '..\servers\levels\*\level.psd1') | ForEach-Object FullName) }
$cfg = @{ Instances = @(foreach ($f in $levelFiles) {
    $c = Import-PowerShellDataFile $f
    if ($Level -or @($c.Servers) -contains $env:COMPUTERNAME) { $c.Instances }
}) }
$logDir = Join-Path $PSScriptRoot 'logs\archive'
New-Item -ItemType Directory -Force -Path $logDir | Out-Null
$runLog = Join-Path $logDir ('archive-{0}.log' -f (Get-Date -Format 'yyyy-MM-dd'))

function Write-RunLog([string]$Message) {
    $line = '{0} {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
    Write-Output $line
    Add-Content -Path $runLog -Value $line
}

function Test-ZipEntry([string]$Zip, [System.IO.FileInfo]$Source) {
    $z = [System.IO.Compression.ZipFile]::OpenRead($Zip)
    try {
        $entry = $z.Entries | Where-Object { $_.Name -eq $Source.Name } | Select-Object -First 1
        return ($null -ne $entry -and $entry.Length -eq $Source.Length)
    } finally { $z.Dispose() }
}

$patterns     = 'catalina.*.log', 'localhost.*.log', 'manager.*.log', 'host-manager.*.log', 'access_log.*.txt', 'commons-daemon.*.log'
$cutoff       = (Get-Date).Date.AddDays(-$ArchiveAfterDays)
$deleteBefore = (Get-Date).AddDays(-$DeleteArchivesAfterDays)

$drive  = Get-PSDrive -Name $Root.Substring(0, 1)
$freeGB = [math]::Round($drive.Free / 1GB, 1)
if ($freeGB -lt $WarnFreeGB) { Write-RunLog "WARN drive $($drive.Name): ${freeGB} GB free, below $WarnFreeGB GB" }

foreach ($inst in $cfg.Instances) {
    $logs = Join-Path $Root "$($inst.Name)\logs"
    if (-not (Test-Path $logs)) { Write-RunLog "SKIP $($inst.Name): $logs not found"; continue }
    $arch = Join-Path $logs 'archive'
    New-Item -ItemType Directory -Force -Path $arch | Out-Null

    $old = foreach ($p in $patterns) { Get-ChildItem -Path $logs -Filter $p -File }
    foreach ($f in @($old | Where-Object { $_.LastWriteTime -lt $cutoff })) {
        $zip = Join-Path $arch ($f.Name + '.zip')

        if (-not (Test-Path $zip)) {
            if (-not $PSCmdlet.ShouldProcess($f.FullName, 'archive')) { continue }
            try {
                Compress-Archive -LiteralPath $f.FullName -DestinationPath $zip -CompressionLevel Optimal
                if (-not (Test-ZipEntry $zip $f)) { throw 'zip check failed' }
            } catch {
                Remove-Item -LiteralPath $zip -ErrorAction SilentlyContinue
                Write-RunLog "FAILED $($f.FullName): $($_.Exception.Message)"
                continue
            }
        } elseif (-not (Test-ZipEntry $zip $f)) {
            Write-RunLog "CHECK $zip does not match $($f.Name); original kept"
            continue
        }

        if ($PSCmdlet.ShouldProcess($f.FullName, 'remove original')) {
            try {
                Remove-Item -LiteralPath $f.FullName
                Write-RunLog "ARCHIVED $($f.FullName)"
            } catch {
                Write-RunLog "KEPT $($f.FullName): $($_.Exception.Message)"
            }
        }
    }

    Get-ChildItem -Path $arch -Filter '*.zip' -File -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTime -lt $deleteBefore } | ForEach-Object {
        if ($PSCmdlet.ShouldProcess($_.FullName, 'delete archive')) {
            Remove-Item -LiteralPath $_.FullName
            Write-RunLog "DELETED $($_.FullName)"
        }
    }

    $size = (Get-ChildItem -Path $logs -Recurse -File | Measure-Object -Property Length -Sum).Sum
    Write-RunLog ('INFO {0}: logs {1} MB' -f $inst.Name, [math]::Round($size / 1MB))
    Get-ChildItem -Path $logs -Filter '*.hprof' -File | ForEach-Object {
        Write-RunLog ('WARN heap dump {0} ({1} MB) is not archived' -f $_.FullName, [math]::Round($_.Length / 1MB))
    }
}

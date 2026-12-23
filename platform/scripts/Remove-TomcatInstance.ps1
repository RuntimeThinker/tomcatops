#Requires -Version 5.1
<#
Removes one cluster's Tomcat instances from the local host (decommission). Run through Invoke-Cluster.ps1 -Action Decommission,
or locally. Per instance: drain at the web tier, stop and delete the Windows service, delete its firewall rules, and delete the
instance folder; its logs are kept in <HostRoot>\logs\removed\<instance>-<time> for audit.
When no other cluster lists this host, the host is cleared too: the log archive task, the Tomcat versions and current junction,
the platform mirror, certificates, backups, app releases, staged artifacts and locks. <HostRoot>\logs stays.
The web tier configuration (workers, BalancerMember lines, load balancer pool) is not changed: remove the members there after.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string]$Level,
    # Default: HostRoot in servers\master\settings.psd1.
    [string]$TomcatRoot,
    [int]$DrainTimeoutSec = 300,
    [string]$ChangeRef,
    [switch]$NonInteractive
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TomcatHost.ps1')
if (-not $TomcatRoot) { $TomcatRoot = Get-PlatformPath HostRoot }
$principal = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { throw 'Run this script from an elevated PowerShell (Run as Administrator).' }

$levelFile = Join-Path $PSScriptRoot "..\servers\levels\$Level\level.psd1"
if (-not (Test-Path $levelFile -PathType Leaf)) { throw "Unknown level '$Level': no servers\levels\$Level\level.psd1." }
$levelCfg = Import-PowerShellDataFile -Path $levelFile
$hostName = $env:COMPUTERNAME
if ($levelCfg.Servers -notcontains $hostName) { throw "Host $hostName is not in level '$Level'." }

$logDir = Join-Path $TomcatRoot 'logs'
New-Item -ItemType Directory -Force -Path $logDir | Out-Null
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$logFile = Join-Path $logDir "decommission-$Level-$stamp.log"
function Write-Log {
    param([string]$Message)
    $line = '{0} {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
    Write-Host $line
    Add-Content -Path $logFile -Value $line
}
Set-ChangeRef -LevelCfg $levelCfg -ChangeRef $ChangeRef

$others = @(Get-ChildItem -Path (Join-Path $PSScriptRoot '..\servers\levels\*\level.psd1') | Where-Object { $_.Directory.Name -ne $Level -and @((Import-PowerShellDataFile -Path $_.FullName).Servers) -contains $hostName } | ForEach-Object { $_.Directory.Name })
$lastCluster = -not $others.Count
Write-Log "Decommission of $Level on ${hostName}: instances $(@($levelCfg.Instances | ForEach-Object Name) -join ', ')$(if ($lastCluster) { '; no other cluster uses this host, so the host is cleared too' } else { "; host stays in $($others -join ', ')" })"
if (-not $NonInteractive -and (Read-Host "Remove $Level from $hostName? Type the cluster name to continue") -ne $Level) { Write-Log 'Cancelled by operator.'; exit 1 }

Enter-HostLock -TomcatRoot $TomcatRoot -Operation "decommission $Level"
$result = 'FAILED'
try {
    $running = @($levelCfg.Instances | Where-Object { (Get-Service -Name $_.Service -ErrorAction SilentlyContinue).Status -eq 'Running' })
    if ($running) {
        try { Set-HostWebTierState -LevelCfg $levelCfg -HostName $hostName -Action drain -DrainTimeoutSec $DrainTimeoutSec -TomcatRoot $TomcatRoot }
        catch { Write-Log "WARN: drain failed ($($_.Exception.Message)); removing anyway" }
    }
    $tomcatExe = Join-Path $TomcatRoot 'current\bin\tomcat11.exe'
    foreach ($inst in $levelCfg.Instances) {
        $svc = Get-Service -Name $inst.Service -ErrorAction SilentlyContinue
        if ($svc) {
            if ($svc.Status -ne 'Stopped') { Stop-Service -Name $inst.Service -Force; $svc.WaitForStatus('Stopped', '00:02:00'); Write-Log "Stopped $($inst.Service)" }
            # Procrun's own delete also removes its registry settings; sc.exe is the fallback when the Tomcat folder is gone.
            $deleted = $false
            if (Test-Path $tomcatExe) { & $tomcatExe "//DS//$($inst.Service)" 2>&1 | Out-Null; $deleted = $LASTEXITCODE -eq 0 }
            if (-not $deleted) { sc.exe delete $inst.Service | Out-Null; $deleted = $LASTEXITCODE -eq 0 }
            if (-not $deleted) { throw "Could not delete service $($inst.Service)." }
            Remove-Item -Path "HKLM:\SOFTWARE\Wow6432Node\Apache Software Foundation\Procrun 2.0\$($inst.Service)" -Recurse -Force -ErrorAction SilentlyContinue
            Write-Log "Deleted service $($inst.Service)"
        }
        else { Write-Log "Service $($inst.Service) not present" }
        foreach ($rule in @(Get-NetFirewallRule -Name "Tomcat-*-$($inst.Service)" -ErrorAction SilentlyContinue)) {
            Remove-NetFirewallRule -Name $rule.Name
            Write-Log "Deleted firewall rule $($rule.Name)"
        }
        $base = Join-Path $TomcatRoot $inst.Name
        if (Test-Path $base) {
            if (Test-Path (Join-Path $base 'logs')) {
                $keep = Join-Path $logDir "removed\$($inst.Name)-$stamp"
                New-Item -ItemType Directory -Force -Path (Split-Path -Parent $keep) | Out-Null
                Move-Item -Path (Join-Path $base 'logs') -Destination $keep
                Write-Log "Kept the logs of $($inst.Name) in $keep"
            }
            Remove-Item -Path $base -Recurse -Force
            Write-Log "Deleted $base"
        }
        foreach ($d in "backups\$($inst.Name)") { $p = Join-Path $TomcatRoot $d; if (Test-Path $p) { Remove-Item -Path $p -Recurse -Force; Write-Log "Deleted $p" } }
    }
    if ($lastCluster) {
        if (Get-ScheduledTask -TaskName 'Tomcat-Archive-Logs' -ErrorAction SilentlyContinue) { Unregister-ScheduledTask -TaskName 'Tomcat-Archive-Logs' -Confirm:$false; Write-Log 'Deleted scheduled task Tomcat-Archive-Logs' }
        $current = Join-Path $TomcatRoot 'current'
        if (Test-Path $current) { cmd.exe /c rmdir "$current" | Out-Null; Write-Log "Deleted junction $current" }
        foreach ($d in 'versions', 'java', 'certs', 'backups', 'app-releases', 'artifacts') {
            $p = Join-Path $TomcatRoot $d
            if (Test-Path $p) { Remove-Item -Path $p -Recurse -Force; Write-Log "Deleted $p" }
        }
        Write-Log "Host cleared; $logDir kept for audit. The platform mirror $(Join-Path $TomcatRoot 'platform') is deleted at the end."
    }
    $result = 'SUCCESS'
}
finally {
    Write-ChangeRecord -TomcatRoot $TomcatRoot -Level $Level -Action 'decommission' -Result $result -Detail "instances $(@($levelCfg.Instances | ForEach-Object Name) -join ', ')"
    Exit-HostLock
    $locks = Join-Path $TomcatRoot 'locks'
    if ($result -eq 'SUCCESS' -and $lastCluster) {
        if (Test-Path $locks) { Remove-Item -Path $locks -Recurse -Force }
        # PowerShell has read this script and TomcatHost.ps1 completely, so their folder can go.
        $mirror = Join-Path $TomcatRoot 'platform'
        try { Remove-Item -Path $mirror -Recurse -Force; Write-Log "Deleted $mirror" }
        catch { Write-Log "WARN: could not delete $mirror ($($_.Exception.Message)); delete it by hand" }
    }
}
Write-Log "Decommission of $Level on $hostName complete. Remove its members from the web tier configuration."
exit 0

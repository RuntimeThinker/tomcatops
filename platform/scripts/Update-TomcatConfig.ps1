#Requires -Version 5.1
<#
Applies the configuration from <HostRoot>\platform\servers to the Tomcat instances on the local host:
check the files, drain at the web tier, stop, back up, New-TomcatInstance.ps1, start, health check, re-enable.
If the install or the health check fails, the previous conf, lib, and JVM settings are restored and the instances started again.
-RestartOnly skips the configuration (used by Restart-Tomcat.ps1).
Stopped instances (passive scheduler) stay stopped. Run locally or through Invoke-Cluster.ps1.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string]$Level,

    # Default: HostRoot in servers\master\settings.psd1.
    [string]$TomcatRoot,
    [int]$HealthTimeoutSec = 120,
    [int]$DrainTimeoutSec = 300,
    [string]$ChangeRef,
    [switch]$RestartOnly,
    [switch]$NonInteractive
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TomcatHost.ps1')
if (-not $TomcatRoot) { $TomcatRoot = Get-PlatformPath HostRoot }
$Reconfigure = -not $RestartOnly

if (-not (Test-Path (Join-Path $PSScriptRoot "..\servers\levels\$Level\level.psd1") -PathType Leaf)) { throw "Unknown level '$Level': no servers\levels\$Level\level.psd1." }
$levelCfg = Import-PowerShellDataFile -Path (Join-Path $PSScriptRoot "..\servers\levels\$Level\level.psd1")
$hostName = $env:COMPUTERNAME
if ($levelCfg.Servers -notcontains $hostName) { throw "Host $hostName is not in level '$Level'." }

$logDir = Join-Path $TomcatRoot 'logs'
New-Item -ItemType Directory -Force -Path $logDir | Out-Null
$logFile = Join-Path $logDir ('{0}-{1}.log' -f $(if ($Reconfigure) { 'config' } else { 'restart' }), (Get-Date -Format 'yyyyMMdd-HHmmss'))

function Write-Log {
    param([string]$Message)
    $line = '{0} {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
    Write-Host $line
    Add-Content -Path $logFile -Value $line
}

Set-ChangeRef -LevelCfg $levelCfg -ChangeRef $ChangeRef

$action = if ($Reconfigure) { 'config update' } else { 'restart' }
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'

function Test-Running {
    param($Instances)
    $ok = $true
    foreach ($inst in $Instances) {
        if (-not (Test-InstanceHealthy -Instance $inst -TimeoutSec $HealthTimeoutSec)) { $ok = $false }
    }
    return $ok
}

function Restore-Backup {
    $restored = $false
    foreach ($inst in $levelCfg.Instances) {
        $dir = Join-Path $TomcatRoot "backups\$($inst.Name)\$stamp"
        if (Test-Path $dir) {
            Restore-InstanceConfig -Base (Join-Path $TomcatRoot $inst.Name) -BackupDir $dir -Service $inst.Service
            Write-Log "Restored conf, lib, and JVM settings of $($inst.Name) from $dir"
            $restored = $true
        }
    }
    return $restored
}

Enter-HostLock -TomcatRoot $TomcatRoot -Operation "$action $Level"
$drained = $false
$touched = $false
$result = $null
try {
    $running = @($levelCfg.Instances | Where-Object { (Get-Service -Name $_.Service -ErrorAction SilentlyContinue).Status -eq 'Running' })
    # A stopped instance whose service is Automatic should run (for example after a failed start); the standby is Manual and stays stopped.
    $toStart = @($running) + @($levelCfg.Instances | Where-Object {
        $s = Get-Service -Name $_.Service -ErrorAction SilentlyContinue
        $Reconfigure -and $s -and $s.Status -ne 'Running' -and $s.StartType -eq 'Automatic'
    })
    if (-not $running -and -not $Reconfigure) { Write-Log "No running instances on $hostName; nothing to restart."; $result = 'NO-OP'; exit 0 }
    Write-Log "$action on ${hostName}: running = $(if ($running) { ($running | ForEach-Object Service) -join ', ' } else { 'none' })$(if ($toStart.Count -gt $running.Count) { "; will also start $((@($toStart | Where-Object { $running -notcontains $_ }) | ForEach-Object Service) -join ', ') (Automatic, was stopped)" })"
    if ($Reconfigure) { & (Join-Path $PSScriptRoot 'New-TomcatInstance.ps1') -Level $Level -TomcatRoot $TomcatRoot -HostLockHeld -ValidateOnly }

    if (-not $NonInteractive) {
        $answer = Read-Host "$action $Level on ${hostName}? Type yes to continue"
        if ($answer -ne 'yes') { Write-Log 'Cancelled by operator.'; $result = 'CANCELLED'; exit 1 }
    }

    if ($running) {
        $drained = $true
        Set-HostWebTierState -LevelCfg $levelCfg -TomcatRoot $TomcatRoot -HostName $hostName -Action drain -DrainTimeoutSec $DrainTimeoutSec
    }

    $touched = $true
    if ($Reconfigure) {
        foreach ($inst in $running) { Stop-Service -Name $inst.Service -Force; Write-Log "Stopped $($inst.Service)" }
        try {
            & (Join-Path $PSScriptRoot 'New-TomcatInstance.ps1') -Level $Level -TomcatRoot $TomcatRoot -BackupStamp $stamp -HostLockHeld
            Write-Log 'Configuration applied.'
        }
        catch {
            Write-Log "Install failed: $($_.Exception.Message)"
            if (Restore-Backup) { Write-Log 'Previous configuration restored.' }
            foreach ($inst in $toStart) { try { Start-TomcatService -Service $inst.Service; Write-Log "Started $($inst.Service)" } catch { Write-Log "Start of $($inst.Service) failed: $($_.Exception.Message)" } }
            if ($toStart -and (Test-Running -Instances $toStart)) {
                Set-HostWebTierState -LevelCfg $levelCfg -TomcatRoot $TomcatRoot -HostName $hostName -Action enable
                $drained = $false
                $result = 'FAILED - install error, previous configuration restored'
            }
            elseif ($toStart) { $result = 'FAILED - install error, host remains DRAINED' }
            else { $result = 'FAILED - install error, previous configuration restored' }
            Write-Log $result
            exit 1
        }
        foreach ($inst in $toStart) { try { Start-TomcatService -Service $inst.Service; Write-Log "Started $($inst.Service)" } catch { Write-Log "Start of $($inst.Service) failed: $($_.Exception.Message)" } }
    }
    else {
        foreach ($inst in $running) { try { Start-TomcatService -Service $inst.Service -Restart; Write-Log "Restarted $($inst.Service)" } catch { Write-Log "Restart of $($inst.Service) failed: $($_.Exception.Message)" } }
    }

    if ($toStart -and -not (Test-Running -Instances $toStart)) {
        if ($Reconfigure -and (Restore-Backup)) {
            Write-Log 'Unhealthy with the new configuration; restarting with the previous one.'
            foreach ($inst in $toStart) { try { Start-TomcatService -Service $inst.Service -Restart } catch { Write-Log "Restart of $($inst.Service) failed: $($_.Exception.Message)" } }
            if (Test-Running -Instances $toStart) {
                Set-HostWebTierState -LevelCfg $levelCfg -TomcatRoot $TomcatRoot -HostName $hostName -Action enable
                $drained = $false
                $result = 'FAILED - unhealthy, previous configuration restored'
                Write-Log $result
                exit 1
            }
        }
        $noWebTier = -not $levelCfg.Frontend -or $levelCfg.Frontend -eq 'None'
        $result = if ($running -and -not $noWebTier) { 'FAILED - unhealthy, host remains DRAINED' } elseif ($running) { 'FAILED - Tomcat is down on this host (no web tier, so nothing to re-enable)' } else { 'FAILED - did not start or not healthy (it was not running before, so nothing was drained)' }
        Write-Log "$result. Fix the instance$(if ($running -and -not $noWebTier) { ', then re-enable it at the web tier' })."
        $drained = $false
        exit 1
    }

    if ($toStart) { Set-HostWebTierState -LevelCfg $levelCfg -TomcatRoot $TomcatRoot -HostName $hostName -Action enable }
    $drained = $false
    $result = 'SUCCESS'
    Write-Log "$action complete on $hostName."
    exit 0
}
catch {
    Write-Log "ERROR: $($_.Exception.Message)"
    if ($drained -and -not $touched) {
        try { Set-HostWebTierState -LevelCfg $levelCfg -TomcatRoot $TomcatRoot -HostName $hostName -Action enable; Write-Log 'Drain reverted.'; $result = 'FAILED - nothing changed, drain reverted' }
        catch { Write-Log "ERROR re-enabling web tier: $($_.Exception.Message). Host remains DRAINED."; $result = 'FAILED - host remains DRAINED' }
    }
    elseif ($drained) { Write-Log 'Host remains DRAINED. Check the services, then re-enable it at the web tier.'; $result = 'FAILED - host remains DRAINED' }
    else { $result = "FAILED - $($_.Exception.Message)" }
    exit 1
}
finally {
    if ($result) { Write-ChangeRecord -TomcatRoot $TomcatRoot -Level $Level -Action $action -Result $result -Detail "backup $stamp" }
    Exit-HostLock
}

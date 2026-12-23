#Requires -Version 5.1
<#
Patches Tomcat on the local host only. Run on one server at a time, locally or through Invoke-Cluster.ps1.
Stages the new version, drains the host at its web tier, switches <HostRoot>\current, restarts the instances,
checks health, and reverts automatically if the check fails.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string]$Level,

    [Parameter(Mandatory)]
    [string]$Version,

    [string]$ArtifactPath,
    [string]$ExpectedSha256,
    # Default: HostRoot in servers\master\settings.psd1.
    [string]$TomcatRoot,
    [int]$HealthTimeoutSec = 120,
    [int]$DrainTimeoutSec = 300,
    [string]$ChangeRef,
    [switch]$Rollback,
    [switch]$NonInteractive,
    [switch]$PreCheckOnly
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TomcatHost.ps1')
if (-not $TomcatRoot) { $TomcatRoot = Get-PlatformPath HostRoot }

if (-not (Test-Path (Join-Path $PSScriptRoot "..\servers\levels\$Level\level.psd1") -PathType Leaf)) { throw "Unknown level '$Level': no servers\levels\$Level\level.psd1." }
$levelCfg = Import-PowerShellDataFile -Path (Join-Path $PSScriptRoot "..\servers\levels\$Level\level.psd1")
$hostName = $env:COMPUTERNAME
if ($levelCfg.Servers -notcontains $hostName) { throw "Host $hostName is not in level '$Level'." }
$levelInstances = $levelCfg.Instances

$logDir = Join-Path $TomcatRoot 'logs'
New-Item -ItemType Directory -Force -Path $logDir | Out-Null
$logFile = Join-Path $logDir ('patch-{0}-{1}.log' -f $Version, (Get-Date -Format 'yyyyMMdd-HHmmss'))

function Write-Log {
    param([string]$Message)
    $line = '{0} {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
    Write-Host $line
    Add-Content -Path $logFile -Value $line
}

Set-ChangeRef -LevelCfg $levelCfg -ChangeRef $ChangeRef -CheckOnly:$PreCheckOnly

function Get-CurrentTarget {
    $link = Join-Path $TomcatRoot 'current'
    if (-not (Test-Path $link)) { return $null }
    return @((Get-Item $link).Target)[0]
}

function Set-CurrentTarget {
    param([string]$TargetDir)
    $link = Join-Path $TomcatRoot 'current'
    $tmp  = Join-Path $TomcatRoot 'current.new'
    if (Test-Path $tmp) { [System.IO.Directory]::Delete($tmp, $false) }
    New-Item -ItemType Junction -Path $tmp -Target $TargetDir | Out-Null
    if (@((Get-Item $tmp).Target)[0] -ne $TargetDir) { throw "current.new does not point to $TargetDir" }
    if (Test-Path $link) { [System.IO.Directory]::Delete($link, $false) }
    Rename-Item -Path $tmp -NewName 'current'
    if (@((Get-Item $link).Target)[0] -ne $TargetDir) { throw "current does not point to $TargetDir" }
}

function Copy-ServiceExecutables {
    param([string]$From, [string]$To)
    foreach ($inst in $levelInstances) {
        $src = Join-Path $From "bin\$($inst.Service).exe"
        $dst = Join-Path $To "bin\$($inst.Service).exe"
        if ((Test-Path $src) -and -not (Test-Path $dst)) {
            Copy-Item -Path $src -Destination $dst
            Write-Log "Copied service executable for $($inst.Service)"
            $changes.Add("Copied $($inst.Service).exe to $To")
        }
    }
}

function Set-WebTierState {
    param([ValidateSet('drain', 'enable')][string]$Action)
    Set-HostWebTierState -LevelCfg $levelCfg -TomcatRoot $TomcatRoot -HostName $hostName -Action $Action -DrainTimeoutSec $DrainTimeoutSec
}

function Restore-WebTier {
    try { Set-WebTierState -Action enable; return $true }
    catch { Write-Log "ERROR re-enabling web tier: $($_.Exception.Message)"; return $false }
}

$startedAt  = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
$wasRunning = @{}
$changes    = [System.Collections.Generic.List[string]]::new()
$preCheck   = [System.Collections.Generic.List[string]]::new()

function Stop-Instances {
    foreach ($inst in $levelInstances) {
        if (-not $wasRunning.ContainsKey($inst.Service)) { $wasRunning[$inst.Service] = (Get-Service -Name $inst.Service).Status -eq 'Running' }
        Stop-Service -Name $inst.Service -Force
        Write-Log "Stopped $($inst.Service)"
        $changes.Add("Stopped $($inst.Service)")
    }
}

function Start-Instances {
    foreach ($inst in $levelInstances) {
        if (-not $wasRunning[$inst.Service]) { Write-Log "Left $($inst.Service) stopped (not running before patch)"; continue }
        try { Start-TomcatService -Service $inst.Service } catch { Write-Log "Start of $($inst.Service) failed: $($_.Exception.Message)"; continue }
        Write-Log "Started $($inst.Service)"
        $changes.Add("Started $($inst.Service)")
    }
}

function Test-InstanceHealthyLocal {
    param($Instance)
    Test-InstanceHealthy -Instance $Instance -TimeoutSec $HealthTimeoutSec
}

function Test-AllHealthy {
    $ok = $true
    foreach ($inst in $levelInstances) {
        if (-not $wasRunning[$inst.Service]) { continue }
        if (-not (Test-InstanceHealthyLocal -Instance $inst)) { $ok = $false }
    }
    return $ok
}

function Get-HttpStatus {
    param($Instance)
    try { (Invoke-WebRequest -Uri ('http://localhost:{0}{1}' -f $Instance.Port, $Instance.HealthPath) -UseBasicParsing -TimeoutSec 10).StatusCode }
    catch { 'FAIL' }
}

function Test-PreCheck {
    param([string]$ArtifactPath, [string]$ExpectedSha256)
    $failures = [System.Collections.Generic.List[string]]::new()

    $root   = [System.IO.Path]::GetPathRoot($TomcatRoot)
    $freeGb = [math]::Round((New-Object System.IO.DriveInfo $root).AvailableFreeSpace / 1GB, 1)
    if ($freeGb -lt 2) { $failures.Add("only $freeGb GB free on $root") } else { $preCheck.Add("Disk: $freeGb GB free on $root") }

    if (Test-Path $target) { $preCheck.Add("Target folder present: $target") }
    elseif ($Rollback) { $failures.Add("rollback target not found: $target") }
    elseif (-not $ArtifactPath -or -not $ExpectedSha256) { $failures.Add('target not staged and ArtifactPath/ExpectedSha256 not given') }
    elseif (-not (Test-Path $ArtifactPath)) { $failures.Add("artifact not found: $ArtifactPath") }
    else {
        $hash = (Get-FileHash -Algorithm SHA256 -Path $ArtifactPath).Hash
        if ($hash -eq $ExpectedSha256) { $preCheck.Add('Artifact SHA256 matches') } else { $failures.Add("SHA256 mismatch (got $hash)") }
    }

    if (-not $Rollback) {
        foreach ($inst in $levelInstances) {
            $svc = Get-Service -Name $inst.Service -ErrorAction SilentlyContinue
            if (-not $svc) { $failures.Add("service $($inst.Service) not found"); continue }
            if ($svc.Status -ne 'Running') {
                if ($levelCfg.Ha -eq 'active-passive' -or (Test-StandbyHost -LevelCfg $levelCfg -HostName $hostName)) { $preCheck.Add("$($inst.Service) stopped (passive or standby host)"); continue }
                $failures.Add("$($inst.Service) is $($svc.Status)"); continue
            }
            $code = Get-HttpStatus -Instance $inst
            if ($code -eq 200) { $preCheck.Add("$($inst.Service) running, health 200") } else { $failures.Add("$($inst.Service) health is $code") }
        }
    }

    $preCheck | ForEach-Object { Write-Log "Pre-check: $_" }
    if ($failures.Count -gt 0) { throw ('Pre-check failed: ' + ($failures -join '; ')) }
}

function Write-Report {
    param([string]$Outcome)
    $reportDir = Join-Path $logDir 'reports'
    New-Item -ItemType Directory -Force -Path $reportDir | Out-Null
    $reportFile = Join-Path $reportDir ('patch-{0}-{1}-{2}.txt' -f $hostName, $Version, (Get-Date -Format 'yyyyMMdd-HHmmss'))
    $lines = @(
        'Patch report'
        "Outcome:   $Outcome"
        "Host:      $hostName"
        "Level:     $Level (HA: $($levelCfg.Ha), web tier: $($levelCfg.Frontend))"
        "Operator:  $env:USERDOMAIN\$env:USERNAME"
        "Change:    $(if ($env:TOMCAT_CHANGE_REF) { $env:TOMCAT_CHANGE_REF } else { 'none (staging)' })"
        "Started:   $startedAt"
        "Finished:  $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')"
        "Version:   $previous -> $target"
        "Log file:  $logFile"
        ''
        'Pre-check:'
        ($preCheck | ForEach-Object { "  $_" })
        ''
        'Changes:'
        ($changes | ForEach-Object { "  $_" })
    )
    Set-Content -Path $reportFile -Value $lines
    [pscustomobject]@{
        Finished   = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
        Host       = $hostName
        Level      = $Level
        From       = $previous
        To         = $target
        Mode       = if ($Rollback) { 'Rollback' } else { 'Patch' }
        Outcome    = $Outcome
        ReportFile = $reportFile
        LogFile    = $logFile
    } | Export-Csv -Path (Join-Path $logDir 'patch-history.csv') -Append -NoTypeInformation
    Write-ChangeRecord -TomcatRoot $TomcatRoot -Level $Level -Action $(if ($Rollback) { 'rollback' } else { 'patch' }) -Result $Outcome -Detail "$previous -> $target"
    Write-Log "Report written: $reportFile"
}

$previous = Get-CurrentTarget
$target = Join-Path $TomcatRoot "versions\apache-tomcat-$Version"
$drained = $false
$switched = $false
$outcome = $null

Enter-HostLock -TomcatRoot $TomcatRoot -Operation $(if ($Rollback) { "rollback $Version" } else { "patch $Version" })
try {
    Test-PreCheck -ArtifactPath $ArtifactPath -ExpectedSha256 $ExpectedSha256
    if ($PreCheckOnly) { Write-Log 'Pre-check passed (pre-check only run).'; exit 0 }

    if (-not (Test-Path $target)) {
        Expand-Archive -Path $ArtifactPath -DestinationPath (Join-Path $TomcatRoot 'versions') -Force
        if (-not (Test-Path $target)) { throw "Archive did not contain $target." }
        Write-Log "Staged $target"
        $changes.Add("Staged $target from $ArtifactPath")
    }
    Clear-TomcatHome -CatalinaHome $target

    if ($previous -and $target -eq $previous) {
        Write-Log "Already running $Version. Nothing to do."
        Write-Report 'NO-OP (already on target version)'
        exit 0
    }

    # Services that run the standard Tomcat11.exe need nothing copied; only renamed per-service executables are.
    if ($previous) { Copy-ServiceExecutables -From $previous -To $target }
    Write-Log "Host $hostName : $previous -> $target"

    if ($levelCfg.Ha -eq 'active-passive' -and -not $Rollback -and -not $NonInteractive -and -not (Test-StandbyHost -LevelCfg $levelCfg -HostName $hostName)) {
        $role = Read-Host 'This is the ACTIVE job server: jobs stop until the patch completes (about 1-2 minutes). Type yes to continue'
        if ($role -ne 'yes') { $outcome = 'CANCELLED (operator)'; throw 'Cancelled by operator.' }
    }

    if (-not $Rollback -and -not $NonInteractive) {
        $answer = Read-Host "Patch ${hostName} to ${Version}? Type yes to continue"
        if ($answer -ne 'yes') { $outcome = 'CANCELLED (operator)'; throw 'Cancelled by operator.' }
    }

    # Set first so a partial drain is reverted on failure.
    $drained = $true
    Set-WebTierState -Action drain
    $changes.Add('Drained host at web tier')

    Stop-Instances
    Set-CurrentTarget -TargetDir $target
    $switched = $true
    Write-Log "current -> $target"
    $changes.Add("current: $previous -> $target")

    Start-Instances
    if (-not (Test-AllHealthy)) { throw 'Health check failed after switch.' }

    # Tomcat is patched and healthy here; a re-enable failure must not trigger a rollback.
    if (-not (Restore-WebTier)) {
        Write-Report 'FAILED - patched and healthy, web tier re-enable failed, host remains DRAINED'
        exit 1
    }
    $drained = $false
    $changes.Add('Re-enabled host at web tier')
    Write-Log "Patch to $Version complete on $hostName."
    Write-Report 'SUCCESS'
    exit 0
}
catch {
    Write-Log "ERROR: $($_.Exception.Message)"
    if ($PreCheckOnly) { exit 1 }
    $changes.Add("ERROR: $($_.Exception.Message)")

    if ($switched -and $previous) {
        Write-Log "Rolling back to $previous"
        $changes.Add("Rollback: current -> $previous")
        Stop-Instances
        Set-CurrentTarget -TargetDir $previous
        Start-Instances
        if (Test-AllHealthy) {
            if (Restore-WebTier) { $outcome = 'FAILED - rolled back to previous version' }
            else { $outcome = 'FAILED - rolled back, web tier re-enable failed, host remains DRAINED' }
            $drained = $false
        }
        else {
            Write-Log 'Rollback is unhealthy. Host remains DRAINED. Manual intervention required.'
            $outcome = 'FAILED - rollback unhealthy, host remains DRAINED'
        }
    }
    elseif ($drained) {
        if (Restore-WebTier) { $outcome = 'FAILED - no version change, drain reverted' }
        else { $outcome = 'FAILED - no version change, web tier re-enable failed, host remains DRAINED' }
        $drained = $false
    }
    if (-not $outcome) { $outcome = 'FAILED - stopped before any change' }
    Write-Report $outcome
    exit 1
}
finally {
    Exit-HostLock
}

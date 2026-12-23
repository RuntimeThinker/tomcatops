#Requires -Version 5.1
<#
Switches the Tomcat services on the local host to another JDK (JDK security patch). Run on one server at a time.
Pre-check, drain at the web tier, stop, point every service (Procrun Jvm) and the machine JAVA_HOME at -JavaHome,
start, health check, re-enable. If the check fails, the previous JDK is put back automatically.
-Rollback returns to the JDK used before the last successful switch on this host.
#>
[CmdletBinding()]
param(
    # Default: the cluster of this host (a host in several clusters needs -Level: each switch keeps one previous JDK).
    [string]$Level,

    # Folder of the new JDK, already unpacked on this host (for example D:\java\jdk-25.0.2).
    [string]$JavaHome,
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

if (-not $Level) {
    $mine = @(Get-HostLevels -LevelsDir (Join-Path $PSScriptRoot '..\servers\levels'))
    if ($mine.Count -ne 1) { throw "$env:COMPUTERNAME is in $(if ($mine) { "several clusters ($($mine -join ', ')). Add -Level with one of them, for example -Level $($mine[0])" } else { 'no cluster: no servers\levels\*\level.psd1 lists it in Servers' })." }
    $Level = $mine[0]
    Write-Host "Cluster $Level (the cluster of $env:COMPUTERNAME)" -ForegroundColor Cyan
}

if (-not (Test-Path (Join-Path $PSScriptRoot "..\servers\levels\$Level\level.psd1") -PathType Leaf)) { throw "Unknown level '$Level': no servers\levels\$Level\level.psd1." }
$levelCfg = Import-PowerShellDataFile -Path (Join-Path $PSScriptRoot "..\servers\levels\$Level\level.psd1")
$hostName = $env:COMPUTERNAME
if ($levelCfg.Servers -notcontains $hostName) { throw "Host $hostName is not in level '$Level'." }

$logDir = Join-Path $TomcatRoot 'logs'
New-Item -ItemType Directory -Force -Path $logDir | Out-Null
$logFile = Join-Path $logDir ('java-patch-{0}.log' -f (Get-Date -Format 'yyyyMMdd-HHmmss'))
$stateFile = Join-Path $logDir 'java-previous.txt'

function Write-Log {
    param([string]$Message)
    $line = '{0} {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
    Write-Host $line
    Add-Content -Path $logFile -Value $line
}

Set-ChangeRef -LevelCfg $levelCfg -ChangeRef $ChangeRef -CheckOnly:$PreCheckOnly

function Get-JavaKey { param([string]$Service) "HKLM:\SOFTWARE\Wow6432Node\Apache Software Foundation\Procrun 2.0\$Service\Parameters\Java" }
function Get-JavaVersion {
    param([string]$JdkHome)
    $ErrorActionPreference = 'Continue'
    ((& (Join-Path $JdkHome 'bin\java.exe') -version 2>&1) | ForEach-Object { "$_" } | Select-Object -First 1).Trim()
}
function Set-ServicesJava {
    param([hashtable]$JvmByService, [string]$JavaHomeValue)
    foreach ($svc in $JvmByService.Keys) { Set-ItemProperty -Path (Get-JavaKey $svc) -Name Jvm -Value $JvmByService[$svc] }
    [Environment]::SetEnvironmentVariable('JAVA_HOME', $JavaHomeValue, 'Machine')
}
function Start-Running {
    param($Instances)
    foreach ($inst in $Instances) { try { Start-TomcatService -Service $inst.Service; Write-Log "Started $($inst.Service)" } catch { Write-Log "Start of $($inst.Service) failed: $($_.Exception.Message)" } }
}
function Test-Running {
    param($Instances)
    $ok = $true
    foreach ($inst in $Instances) { if (-not (Test-InstanceHealthy -Instance $inst -TimeoutSec $HealthTimeoutSec)) { $ok = $false } }
    return $ok
}

$result = $null
$detail = ''
$drained = $false
$switched = $false

Enter-HostLock -TomcatRoot $TomcatRoot -Operation $(if ($Rollback) { 'java rollback' } else { 'java patch' })
try {
    # --- Pre-check: nothing changes until all of this passes ---------------------------------------
    if ($Rollback) {
        if (-not (Test-Path $stateFile)) { throw "No previous JDK recorded on this host ($stateFile)." }
        # Line 1: the JDK to return to; line 2 (if present): the machine JAVA_HOME before the last switch.
        $stateLines = @(Get-Content -Path $stateFile)
        $JavaHome = "$($stateLines[0])".Trim()
        $restoreMachineHome = if ($stateLines.Count -gt 1) { "$($stateLines[1])".Trim() }
    }
    if (-not $JavaHome) { throw '-JavaHome is required: the folder of the new JDK on this host, for example D:\java\jdk-25.0.2.' }
    $JavaHome = $JavaHome.TrimEnd('\')
    $newJvm = Join-Path $JavaHome 'bin\server\jvm.dll'
    if (-not (Test-Path $newJvm)) { throw "$newJvm not found. -JavaHome must be the JDK folder that contains bin\server\jvm.dll." }
    $newVersion = Get-JavaVersion -JdkHome $JavaHome
    if ($newVersion -notmatch 'version') { throw "$JavaHome\bin\java.exe does not run: $newVersion" }
    $m = [regex]::Match($newVersion, 'version "(\d+)(\.(\d+))?')
    $newMajor = if ($m.Groups[1].Value -eq '1') { [int]$m.Groups[3].Value } else { [int]$m.Groups[1].Value }
    if ($newMajor -lt 17) { throw "$JavaHome is Java $newMajor ($newVersion); Tomcat 11 needs Java 17 or later." }

    $previousJvm = @{}
    foreach ($inst in $levelCfg.Instances) {
        if (-not (Get-Service -Name $inst.Service -ErrorAction SilentlyContinue)) { throw "Service $($inst.Service) not found." }
        $previousJvm[$inst.Service] = (Get-ItemProperty -Path (Get-JavaKey $inst.Service)).Jvm
    }
    $previousHome = [Environment]::GetEnvironmentVariable('JAVA_HOME', 'Machine')
    $previousMachineHome = $previousHome
    $targetMachineHome = if ($Rollback -and $null -ne $restoreMachineHome) { $restoreMachineHome } else { $JavaHome }
    $firstJvm = @($previousJvm.Values)[0]
    if ($firstJvm -and $firstJvm -ne 'auto') { $previousHome = Split-Path (Split-Path (Split-Path $firstJvm)) }
    $detail = "$previousHome -> $JavaHome ($newVersion)"
    Write-Log "Java on ${hostName}: $detail"

    if (-not @($previousJvm.Values | Where-Object { $_ -ne $newJvm }).Count) {
        Write-Log "All services already use $JavaHome. Nothing to do."
        if (-not $PreCheckOnly) { $result = 'NO-OP (already on this JDK)' }
        exit 0
    }
    $running = @($levelCfg.Instances | Where-Object { (Get-Service -Name $_.Service).Status -eq 'Running' })
    foreach ($inst in $running) {
        $code = try { (Invoke-WebRequest -Uri ('http://localhost:{0}{1}' -f $inst.Port, $inst.HealthPath) -UseBasicParsing -TimeoutSec 10).StatusCode } catch { 'FAIL' }
        if ($code -ne 200) { throw "$($inst.Service) health is $code before the change. Fix it first." }
    }
    Write-Log "Pre-check passed: $newVersion; running: $(if ($running) { ($running | ForEach-Object Service) -join ', ' } else { 'none' })"
    if ($PreCheckOnly) { Write-Log 'Pre-check passed (pre-check only run).'; exit 0 }

    if (-not $NonInteractive) {
        $answer = Read-Host "Switch $hostName to $JavaHome (running services restart)? Type yes to continue"
        if ($answer -ne 'yes') { Write-Log 'Cancelled by operator.'; $result = 'CANCELLED'; exit 1 }
    }

    # --- Switch ---------------------------------------------------------------------------------------
    if ($running) {
        $drained = $true
        Set-HostWebTierState -LevelCfg $levelCfg -TomcatRoot $TomcatRoot -HostName $hostName -Action drain -DrainTimeoutSec $DrainTimeoutSec
    }
    foreach ($inst in $running) { Stop-Service -Name $inst.Service -Force; Write-Log "Stopped $($inst.Service)" }
    $newJvmByService = @{}
    foreach ($svc in $previousJvm.Keys) { $newJvmByService[$svc] = $newJvm }
    $switched = $true
    Set-ServicesJava -JvmByService $newJvmByService -JavaHomeValue $targetMachineHome
    Write-Log "Services now use $JavaHome; machine JAVA_HOME = $targetMachineHome"
    Start-Running -Instances $running

    if ($running -and -not (Test-Running -Instances $running)) { throw 'Health check failed on the new JDK.' }
    if ($running) { Set-HostWebTierState -LevelCfg $levelCfg -TomcatRoot $TomcatRoot -HostName $hostName -Action enable }
    $drained = $false
    # The JDK just left is the rollback target (after a rollback, rolling back again returns to the newer JDK).
    Set-Content -Path $stateFile -Value @($previousHome, $previousMachineHome) -Encoding ASCII
    $result = 'SUCCESS'
    Write-Log "Java $(if ($Rollback) { 'rollback' } else { 'patch' }) complete on $hostName."
    exit 0
}
catch {
    Write-Log "ERROR: $($_.Exception.Message)"
    if ($PreCheckOnly -or -not $switched) {
        if ($drained) {
            try { Set-HostWebTierState -LevelCfg $levelCfg -TomcatRoot $TomcatRoot -HostName $hostName -Action enable; $result = 'FAILED - no change, drain reverted' }
            catch { $result = 'FAILED - no change, host remains DRAINED' }
        }
        elseif (-not $PreCheckOnly) { $result = "FAILED - $($_.Exception.Message)" }
        exit 1
    }
    Write-Log "Putting the previous JDK back: $previousHome"
    foreach ($inst in $running) { Stop-Service -Name $inst.Service -Force -ErrorAction SilentlyContinue }
    Set-ServicesJava -JvmByService $previousJvm -JavaHomeValue $previousMachineHome
    Start-Running -Instances $running
    if (-not $running -or (Test-Running -Instances $running)) {
        try { if ($running) { Set-HostWebTierState -LevelCfg $levelCfg -TomcatRoot $TomcatRoot -HostName $hostName -Action enable }; $result = 'FAILED - previous JDK restored' }
        catch { $result = 'FAILED - previous JDK restored, host remains DRAINED' }
    }
    else { $result = 'FAILED - previous JDK unhealthy, host remains DRAINED' }
    Write-Log $result
    exit 1
}
finally {
    if ($result) { Write-ChangeRecord -TomcatRoot $TomcatRoot -Level $Level -Action $(if ($Rollback) { 'java rollback' } else { 'java patch' }) -Result $result -Detail $detail }
    Exit-HostLock
}

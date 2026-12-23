#Requires -Version 5.1
<#
Deploys one application WAR to its instance on the local host, or rolls it back to the previous release.
Drain (that instance only), stop, keep the current WAR as a release, copy the new WAR, start, confirm the app
started (Tomcat log) and is healthy, re-enable. On failure the previous WAR is put back and started again.
If the instance is stopped (passive scheduler), only the WAR is replaced. Run locally or through Invoke-Cluster.ps1.
#>
[CmdletBinding()]
param(
    # Default: the cluster of this host (when it is in several: the one that runs -App).
    [string]$Level,

    [Parameter(Mandatory)]
    [string]$App,

    # Only needed for a new app on a cluster with several instances (external: critical or standard).
    [string]$Instance,

    [string]$WarPath,
    [string]$ExpectedSha256,
    # Default: HostRoot in servers\master\settings.psd1.
    [string]$TomcatRoot,
    [int]$StartTimeoutSec = 300,
    [int]$HealthTimeoutSec = 120,
    [int]$DrainTimeoutSec = 300,
    [int]$KeepReleases = 5,
    [string]$ChangeRef,
    [switch]$Rollback,
    # Remove the app from this host: undeclare it, delete its WAR and files (the WAR is kept as a release), restart the instance.
    [switch]$Remove,
    # Deploy even when the server already runs exactly this WAR (same content).
    [switch]$Redeploy,
    [switch]$NonInteractive,
    [switch]$PreCheckOnly
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TomcatHost.ps1')
if (-not $TomcatRoot) { $TomcatRoot = Get-PlatformPath HostRoot }

if (-not $Level) {
    $mine = @(Get-HostLevels -LevelsDir (Join-Path $PSScriptRoot '..\servers\levels'))
    if (-not $mine.Count) { throw "$env:COMPUTERNAME is in no cluster: no servers\levels\*\level.psd1 lists it in Servers." }
    $withApp = @($mine | Where-Object {
        $cfg = Import-PowerShellDataFile -Path (Join-Path $PSScriptRoot "..\servers\levels\$_\level.psd1")
        $declared = (Join-Path $PSScriptRoot "..\servers\levels\$_\apps.psd1") | Where-Object { Test-Path $_ } | ForEach-Object { @((Import-PowerShellDataFile -Path $_).Apps) | Where-Object { $_.Name -eq $App } }
        $declared -or @($cfg.Instances | Where-Object { Test-Path (Join-Path $TomcatRoot "$($_.Name)\webapps\$App.war") }).Count
    })
    $Level = if ($mine.Count -eq 1) { $mine[0] } elseif ($withApp.Count -eq 1) { $withApp[0] }
    if (-not $Level) { throw "$env:COMPUTERNAME is in several clusters ($($mine -join ', '))$(if ($withApp) { " and $App is in $($withApp -join ', ')" }). Add -Level with one of them, for example -Level $($mine[0])." }
    Write-Host "Cluster $Level" -ForegroundColor Cyan
}

$levelDir = Join-Path $PSScriptRoot "..\servers\levels\$Level"
if (-not (Test-Path (Join-Path $levelDir 'level.psd1') -PathType Leaf)) { throw "Unknown level '$Level': no servers\levels\$Level\level.psd1." }
$levelCfg = Import-PowerShellDataFile -Path (Join-Path $levelDir 'level.psd1')
$hostName = $env:COMPUTERNAME
if ($levelCfg.Servers -notcontains $hostName) { throw "Host $hostName is not in level '$Level'." }

if ($App -notmatch '^[A-Za-z0-9._-]+$' -or $App -in 'manager', 'ping', 'ROOT') { throw "'$App' is not a valid app name (letters, digits, . _ - ; not manager, ping, or ROOT)." }

# Optional per-app settings: HealthPath, or a fixed instance.
$appsFile = Join-Path $levelDir 'apps.psd1'
$appCfg = if (Test-Path $appsFile) { @((Import-PowerShellDataFile -Path $appsFile).Apps) | Where-Object { $_.Name -eq $App } | Select-Object -First 1 }

# Instance: -Instance, else apps.psd1, else where the app runs now, else the cluster's only instance.
$deployedIn = @($levelCfg.Instances | Where-Object {
    $w = Join-Path $TomcatRoot "$($_.Name)\webapps"
    (Test-Path (Join-Path $w "$App.war")) -or (Test-Path (Join-Path $w $App))
} | ForEach-Object Name)
if ($Remove -and $Rollback) { throw '-Remove and -Rollback cannot be used together.' }
# Nothing to remove here: also drop the app from the declared lists, so a half-removed state cannot remain.
if ($Remove -and -not $deployedIn) {
    if (-not $PreCheckOnly) {
        function Write-Log { param([string]$Message) Write-Host $Message }
        foreach ($i in $levelCfg.Instances) { $b = Join-Path $TomcatRoot $i.Name; if (Test-Path (Join-Path $b 'conf\apps.list')) { Set-AppDeclared -Base $b -App $App -Declared $false } }
    }
    Write-Host "$App is not deployed on $hostName; nothing to remove."
    exit 0
}
$instName = if ($Instance) { $Instance }
            elseif ($appCfg.Instance) { $appCfg.Instance }
            elseif ($deployedIn.Count -eq 1) { $deployedIn[0] }
            elseif (@($levelCfg.Instances).Count -eq 1) { @($levelCfg.Instances)[0].Name }
if (-not $instName) {
    if ($deployedIn.Count -gt 1) { throw "App '$App' is deployed on several instances ($($deployedIn -join ', ')). Add -Instance with one of them, for example -Instance $($deployedIn[0])." }
    throw "App '$App' is new on level $Level, which has several instances ($(@($levelCfg.Instances | ForEach-Object Name) -join ', ')). Add -Instance with one of them, for example -Instance $(@($levelCfg.Instances)[0].Name)." }
$inst = $levelCfg.Instances | Where-Object { $_.Name -eq $instName } | Select-Object -First 1
if (-not $inst) { throw "Instance '$instName' is not in level $Level." }
$other = @($deployedIn | Where-Object { $_ -ne $inst.Name })
if ($other) { throw "App '$App' already runs on instance $($other -join ', '), not $($inst.Name). Remove it there first, or deploy to that instance." }

$base = Join-Path $TomcatRoot $inst.Name
$webapps = Join-Path $base 'webapps'
$liveWar = Join-Path $webapps "$App.war"
$releaseDir = Join-Path $TomcatRoot "app-releases\$App"

$logDir = Join-Path $TomcatRoot 'logs'
New-Item -ItemType Directory -Force -Path $logDir | Out-Null
$logFile = Join-Path $logDir ('deploy-{0}-{1}.log' -f $App, (Get-Date -Format 'yyyyMMdd-HHmmss'))

function Write-Log {
    param([string]$Message)
    $line = '{0} {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
    Write-Host $line
    Add-Content -Path $logFile -Value $line
}

Set-ChangeRef -LevelCfg $levelCfg -ChangeRef $ChangeRef -CheckOnly:$PreCheckOnly

function Get-Releases { @(Get-ChildItem -Path $releaseDir -Filter *.war -ErrorAction SilentlyContinue | Sort-Object Name -Descending) }

function Install-War {
    param([string]$Source)
    $exploded = Join-Path $webapps $App
    if (Test-Path $exploded) { Remove-Item -Path $exploded -Recurse -Force }
    if (Test-Path $liveWar) { Remove-Item -Path $liveWar -Force }
    # Compiled JSPs of the previous WAR: Jasper reuses them when the new JSP files are not newer (always the case after a
    # rollback), so the old pages would keep being served. Engine Catalina, host localhost (servers\master\server.xml.tpl).
    $compiled = Join-Path $base "work\Catalina\localhost\$App"
    if (Test-Path $compiled) { Remove-Item -Path $compiled -Recurse -Force; Write-Log "Removed the compiled JSPs of the previous release ($compiled)" }
    Copy-Item -Path $Source -Destination $liveWar
    $hash = (Get-FileHash -Path $liveWar -Algorithm SHA256).Hash
    if ($hash -ne (Get-FileHash -Path $Source -Algorithm SHA256).Hash) { throw "Copy of $Source to $liveWar did not verify." }
    Write-Log "Placed $(Split-Path -Leaf $Source) as $liveWar (sha256 $hash)"
}

function Test-AppUp {
    param([hashtable]$Offsets)
    if (-not (Wait-AppStarted -Base $base -App $App -Offsets $Offsets -TimeoutSec $StartTimeoutSec -Service $inst.Service)) { return $false }
    $check = [pscustomobject]@{ Service = $inst.Service; Port = $inst.Port; HealthPath = $(if ($appCfg.HealthPath) { $appCfg.HealthPath } else { $inst.HealthPath }) }
    return (Test-InstanceHealthy -Instance $check -TimeoutSec $HealthTimeoutSec)
}

$action = if ($Remove) { "remove $App" } elseif ($Rollback) { "rollback $App" } else { "deploy $App" }
$result = $null
$detail = ''
$drained = $false

Enter-HostLock -TomcatRoot $TomcatRoot -Operation "$action ($Level)"
try {
    if ($Remove) {
        $svc = Get-Service -Name $inst.Service -ErrorAction SilentlyContinue
        if (-not $svc) { throw "Service $($inst.Service) not found." }
        $isStandby = Test-StandbyHost -LevelCfg $levelCfg -HostName $hostName
        $running = $svc.Status -eq 'Running'
        $detail = "$App on $($inst.Service)"
        Write-Log "$action on ${hostName}: $detail, instance running=$running"
        if ($PreCheckOnly) { Write-Log 'Pre-check passed (pre-check only run).'; exit 0 }
        if (-not $NonInteractive -and (Read-Host "Remove $App from $hostName ($($inst.Service) will restart)? Type yes to continue") -ne 'yes') { Write-Log 'Cancelled by operator.'; $result = 'CANCELLED'; exit 1 }
        # The removed WAR stays in app-releases, so the app can be deployed again from there.
        $kept = $null
        if (Test-Path $liveWar) {
            New-Item -ItemType Directory -Force -Path $releaseDir | Out-Null
            $liveHash = (Get-FileHash -Path $liveWar -Algorithm SHA256).Hash
            $kept = Get-Releases | Where-Object { (Get-FileHash -Path $_.FullName -Algorithm SHA256).Hash -eq $liveHash } | Select-Object -First 1
            if (-not $kept) { $kept = Copy-Item -Path $liveWar -Destination (Join-Path $releaseDir ('{0}_{1}-before-remove.war' -f (Get-Date -Format 'yyyyMMdd-HHmmss'), $App)) -PassThru }
            Write-Log "The removed WAR is kept as release $($kept.FullName)"
        }
        if ($running -and -not $isStandby) {
            $drained = $true
            Set-HostWebTierState -LevelCfg $levelCfg -TomcatRoot $TomcatRoot -HostName $hostName -Action drain -DrainTimeoutSec $DrainTimeoutSec -InstanceNames $inst.Name
            Stop-Service -Name $inst.Service -Force
            Write-Log "Stopped $($inst.Service)"
        }
        Set-AppDeclared -Base $base -App $App -Declared $false -ListOnly:$isStandby
        foreach ($p in $liveWar, (Join-Path $webapps $App), (Join-Path $base "work\Catalina\localhost\$App")) { if (Test-Path $p) { Remove-Item -Path $p -Recurse -Force; Write-Log "Removed $p" } }
        if (-not $running -or $isStandby) { $result = "SUCCESS (removed; instance $(if ($isStandby) { 'is a standby' } else { 'was stopped' }), not restarted)"; Write-Log $result; exit 0 }
        try { Start-TomcatService -Service $inst.Service; Write-Log "Started $($inst.Service)" } catch { Write-Log "Start of $($inst.Service) failed: $($_.Exception.Message)" }
        if (Test-InstanceHealthy -Instance $inst -TimeoutSec $HealthTimeoutSec) {
            Set-HostWebTierState -LevelCfg $levelCfg -TomcatRoot $TomcatRoot -HostName $hostName -Action enable -InstanceNames $inst.Name
            $drained = $false
            $result = 'SUCCESS'
            Write-Log "$action complete on $hostName."
            exit 0
        }
        # The instance does not come back without the app: put the app back as it was.
        if ($kept) {
            Write-Log "Instance unhealthy after the removal; putting $App back"
            Stop-Service -Name $inst.Service -Force -ErrorAction SilentlyContinue
            Set-AppDeclared -Base $base -App $App -Declared $true
            Install-War -Source $kept.FullName
            try { Start-TomcatService -Service $inst.Service } catch { Write-Log "Start of $($inst.Service) failed: $($_.Exception.Message)" }
            if (Test-InstanceHealthy -Instance $inst -TimeoutSec $HealthTimeoutSec) {
                Set-HostWebTierState -LevelCfg $levelCfg -TomcatRoot $TomcatRoot -HostName $hostName -Action enable -InstanceNames $inst.Name
                $drained = $false
                $result = 'FAILED - instance unhealthy without the app; app put back'
                Write-Log $result
                exit 1
            }
        }
        $result = 'FAILED - instance not healthy after the removal'
        Write-Log $result
        exit 1
    }

    # --- Choose the WAR and check it before anything changes -----------------------------------------
    $releases = Get-Releases
    if ($Rollback) {
        # Roll back to the release just older than the one that is live now.
        $liveHash = if (Test-Path $liveWar) { (Get-FileHash -Path $liveWar -Algorithm SHA256).Hash } else { $null }
        $liveIndex = -1
        for ($n = 0; $n -lt $releases.Count; $n++) { if ((Get-FileHash -Path $releases[$n].FullName -Algorithm SHA256).Hash -eq $liveHash) { $liveIndex = $n; break } }
        if ($liveIndex + 1 -ge $releases.Count) { throw "No release of $App older than the live one in $releaseDir." }
        $source = $releases[$liveIndex + 1].FullName
    }
    else {
        if (-not $WarPath) { throw '-WarPath is required to deploy.' }
        if (-not (Test-Path $WarPath)) { throw "WAR not found: $WarPath" }
        $source = $WarPath
        $hash = (Get-FileHash -Path $WarPath -Algorithm SHA256).Hash
        if ($ExpectedSha256 -and $hash -ne $ExpectedSha256) { throw "SHA256 mismatch for $WarPath (got $hash)." }
    }
    $svc = Get-Service -Name $inst.Service -ErrorAction SilentlyContinue
    if (-not $svc) { throw "Service $($inst.Service) not found." }
    $isStandby = Test-StandbyHost -LevelCfg $levelCfg -HostName $hostName
    $freeGb = [math]::Round((New-Object System.IO.DriveInfo ([System.IO.Path]::GetPathRoot($TomcatRoot))).AvailableFreeSpace / 1GB, 1)
    if ($freeGb -lt 2) { throw "Only $freeGb GB free on $TomcatRoot." }
    $running = $svc.Status -eq 'Running'
    # Declared apps get their settings from the platform only; an app's own META-INF/context.xml is not read.
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    if (-not (Test-WarFile -Path $source)) { throw "$source is not a valid WAR (not a readable zip archive)." }
    $zip = [System.IO.Compression.ZipFile]::OpenRead($source)
    try { if ($zip.GetEntry('META-INF/context.xml')) { Write-Log "WARN: $(Split-Path -Leaf $source) has its own META-INF/context.xml, which Tomcat ignores for declared apps. Ask the app team to move those settings to the platform (resources, context.xml)." } }
    finally { $zip.Dispose() }
    $detail = "$(Split-Path -Leaf $source) sha256 $((Get-FileHash -Path $source -Algorithm SHA256).Hash) on $($inst.Service)"
    Write-Log "$action on ${hostName}: $detail, instance running=$running"
    if (-not $Redeploy -and (Test-Path $liveWar) -and (Get-FileHash -Path $liveWar -Algorithm SHA256).Hash -eq (Get-FileHash -Path $source -Algorithm SHA256).Hash) {
        Write-Log "$hostName already runs this WAR; nothing to do. Add -Redeploy to deploy it again anyway."
        if (-not $PreCheckOnly) { $result = 'NO-OP (already deployed)' }
        exit 0
    }
    if ($PreCheckOnly) { Write-Log 'Pre-check passed (pre-check only run).'; exit 0 }

    if (-not $NonInteractive) {
        $impact = if ($isStandby) { 'standby server: WAR replaced only, app not started' } else { "$($inst.Service) will restart" }
        $answer = Read-Host "$action on $hostName ($impact)? Type yes to continue"
        if ($answer -ne 'yes') { Write-Log 'Cancelled by operator.'; $result = 'CANCELLED'; exit 1 }
    }

    # --- Keep the current WAR so it can be put back -----------------------------------------------------
    New-Item -ItemType Directory -Force -Path $releaseDir | Out-Null
    $previous = $null
    if (Test-Path $liveWar) {
        $liveHash = (Get-FileHash -Path $liveWar -Algorithm SHA256).Hash
        $previous = $releases | Where-Object { (Get-FileHash -Path $_.FullName -Algorithm SHA256).Hash -eq $liveHash } | Select-Object -First 1
        if (-not $previous) {
            $previous = Copy-Item -Path $liveWar -Destination (Join-Path $releaseDir ('{0}_{1}-before-deploy.war' -f (Get-Date -Format 'yyyyMMdd-HHmmss'), $App)) -PassThru
            Write-Log "Kept the current WAR as release $($previous.Name)"
        }
    }
    # A redeploy of the live WAR reuses its release copy, so the release history holds no duplicates.
    $sameAsLive = $previous -and (Get-FileHash -Path $source -Algorithm SHA256).Hash -eq (Get-FileHash -Path $previous.FullName -Algorithm SHA256).Hash
    if ($Rollback) { }
    elseif ($sameAsLive) { $source = $previous.FullName; Write-Log "Redeploying the live WAR (release $($previous.Name))" }
    else {
        Start-Sleep -Seconds 1
        $newRelease = Copy-Item -Path $source -Destination (Join-Path $releaseDir ('{0}_{1}' -f (Get-Date -Format 'yyyyMMdd-HHmmss'), (Split-Path -Leaf $source))) -PassThru
        Write-Log "Stored release $($newRelease.Name)"
        $source = $newRelease.FullName
    }

    # --- Replace the WAR ----------------------------------------------------------------------------------
    # A standby server declares no apps, so the WAR is only recorded and Tomcat need not restart.
    if ($isStandby) {
        Set-AppDeclared -Base $base -App $App -Declared $true -ListOnly
        Install-War -Source $source
        $result = 'SUCCESS (standby: WAR replaced, app not started)'
        Write-Log $result
        exit 0
    }
    if ($running) {
        $drained = $true
        Set-HostWebTierState -LevelCfg $levelCfg -TomcatRoot $TomcatRoot -HostName $hostName -Action drain -DrainTimeoutSec $DrainTimeoutSec -InstanceNames $inst.Name
        Stop-Service -Name $inst.Service -Force
        Write-Log "Stopped $($inst.Service)"
    }
    Set-AppDeclared -Base $base -App $App -Declared $true
    Install-War -Source $source
    if (-not $running) { $result = 'SUCCESS (instance stopped, WAR replaced only)'; Write-Log $result; exit 0 }

    $offsets = Get-CatalinaLogOffsets -Base $base
    try { Start-TomcatService -Service $inst.Service; Write-Log "Started $($inst.Service)" } catch { Write-Log "Start of $($inst.Service) failed: $($_.Exception.Message)" }
    if (Test-AppUp -Offsets $offsets) {
        Set-HostWebTierState -LevelCfg $levelCfg -TomcatRoot $TomcatRoot -HostName $hostName -Action enable -InstanceNames $inst.Name
        $drained = $false
        $result = 'SUCCESS'
        Write-Log "$action complete on $hostName."
        exit 0
    }

    # --- Failed: put the previous WAR back ----------------------------------------------------------------
    # A new app that fails is taken out again, so the instance returns to its previous state.
    if (-not $previous) {
        Write-Log "Removing the new app $App"
        Stop-Service -Name $inst.Service -Force
        Set-AppDeclared -Base $base -App $App -Declared $false
        Remove-Item -Path $liveWar -Force -ErrorAction SilentlyContinue
        Remove-Item -Path (Join-Path $webapps $App) -Recurse -Force -ErrorAction SilentlyContinue
        try { Start-TomcatService -Service $inst.Service } catch { Write-Log "Start of $($inst.Service) failed: $($_.Exception.Message)" }
        if (Test-InstanceHealthy -Instance $inst -TimeoutSec $HealthTimeoutSec) {
            Set-HostWebTierState -LevelCfg $levelCfg -TomcatRoot $TomcatRoot -HostName $hostName -Action enable -InstanceNames $inst.Name
            $drained = $false
            $result = 'FAILED - new app removed, instance restored'
            Write-Log $result
            exit 1
        }
    }
    # A redeploy has no different WAR to go back to; restoring the same file would only repeat the wait.
    if ($previous -and -not $sameAsLive) {
        Write-Log "Putting back $($previous.Name)"
        Stop-Service -Name $inst.Service -Force
        Install-War -Source $previous.FullName
        $offsets = Get-CatalinaLogOffsets -Base $base
        try { Start-TomcatService -Service $inst.Service } catch { Write-Log "Start of $($inst.Service) failed: $($_.Exception.Message)" }
        if (Test-AppUp -Offsets $offsets) {
            Set-HostWebTierState -LevelCfg $levelCfg -TomcatRoot $TomcatRoot -HostName $hostName -Action enable -InstanceNames $inst.Name
            $drained = $false
            $result = 'FAILED - previous WAR restored'
            Write-Log $result
            exit 1
        }
    }
    $result = 'FAILED - app not healthy, instance remains DRAINED'
    Write-Log $result
    $drained = $false
    exit 1
}
catch {
    Write-Log "ERROR: $($_.Exception.Message)"
    if ($PreCheckOnly) { exit 1 }
    if ($drained) { Write-Log 'Instance remains DRAINED. Check it, then re-enable it at the web tier.'; $result = 'FAILED - instance remains DRAINED' }
    elseif (-not $result) { $result = "FAILED - $($_.Exception.Message)" }
    exit 1
}
finally {
    if ($result) {
        Write-ChangeRecord -TomcatRoot $TomcatRoot -Level $Level -Action $action -Result $result -Detail $detail
        Get-Releases | Select-Object -Skip $KeepReleases | Remove-Item -Force
        # The staged copy is no longer needed once the WAR is live and stored as a release; a failed run keeps it for a retry.
        $staged = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($TomcatRoot, 'artifacts')).TrimEnd('\') + '\'
        if (-not $Rollback -and $WarPath -and $result -match '^(SUCCESS|NO-OP)' -and [System.IO.Path]::GetFullPath($WarPath).StartsWith($staged, [System.StringComparison]::OrdinalIgnoreCase)) {
            Remove-Item -Path $WarPath -Force -ErrorAction SilentlyContinue
            Write-Log "Removed the staged copy $WarPath"
        }
    }
    Exit-HostLock
}

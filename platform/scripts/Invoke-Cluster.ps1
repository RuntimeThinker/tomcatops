#Requires -Version 5.1
<#
Deployment manager. Runs one action across every host of one or more levels.
The manager's copy of this folder is the master; each host keeps a mirror at -HostPlatformPath and can run
the same scripts locally if the manager is unavailable. Changes go to one host at a time and the run stops
at the first failure.

  Status     Read-only: reachability, config drift against the master, Tomcat version, service health, locks.
             Exit 1 on any problem, so a scheduled task or Jenkins job can alert on it.
  Sync       Mirror the master copy to each host.
  Install    Install Tomcat on every host of the cluster that does not have it yet (also finishes a host stopped after the
             first installer run): verify trusted SHA-256 values, sync, copy the Tomcat zip (-ArtifactPath) and JDK zip (-JdkZip)
             from this manager, register the services, set the passwords (copied from an installed host of the cluster,
             otherwise asked once, hidden) and the service logon, build, then start with health check (Configure). Installed
             hosts are left alone.
  Configure  Per host: sync, then Update-TomcatConfig.ps1 (check files, drain, stop, install, start, health check;
             restores the previous configuration automatically if the install or health check fails).
  Restart    Per host: sync, Restart-Tomcat.ps1.
  Patch      Sync and stage the artifact on every host, pre-check every host, then Patch-Tomcat.ps1 host by host.
  Rollback   Pre-check every host, then Patch-Tomcat.ps1 -Rollback host by host.
  Deploy     Deploy one app WAR (-App, -ArtifactPath): copy and pre-check on every host, then Deploy-App.ps1 host by host.
             With -OnlyHosts it is a canary: Status shows it as a note until the rest of the cluster gets the same WAR
             (run Deploy again without -OnlyHosts; hosts that already have it are skipped), or until -CanaryMaxDays.
  AppRollback  Put the previous release of -App back, host by host.
  Undeploy   Remove -App from its cluster, host by host: drain, stop, undeclare it, delete its files (the WAR is kept in
             app-releases), start, health check. Remove the app from apps.psd1 too if it is listed there.
  SecurityReport  Read-only: runs Test-TomcatSecurity.ps1 on every host, writes one HTML and CSV report to -LogRoot,
             and e-mails it (notify.psd1). Exit 1 when any control fails.
  SetSecret  Set one password (-Name TC_...) in the Tomcat services of every host of the cluster, typed once at a hidden
             prompt. Same storage as Set-TomcatSecret.ps1; values are not printed to logs. JMX credential file handling
             and the TLS password visibility risk are described in SECURITY.md. Restart or Configure to use it.
  Decommission  Remove the cluster's instances from its hosts (Remove-TomcatInstance.ps1: drain, delete services, firewall
             rules and instance folders; logs kept). A host in no other cluster is cleared. Without -OnlyHosts the cluster
             folder is then moved out of the master (to -MasterBackupRoot\removed). With -OnlyHosts, remove those hosts
             from Servers in level.psd1 afterwards. Always asks for the cluster name, even outside change control.

The configuration is checked first (Test-PlatformConfig.ps1); a run with configuration problems does not start.
Sync, Install, Configure, Restart, Patch, Rollback, Deploy, AppRollback and Undeploy skip a host that is unreachable or has no Tomcat
installed yet (Install only skips unreachable hosts; listed before the confirmation) and continue on the other hosts; the run then ends with PROBLEMS, exit 1,
and the command that finishes the skipped hosts. A cluster with no available host is BLOCKED. Decommission and
SetSecret need every host.
-Level all runs every level of the regions this manager owns (servers\master\managers.psd1).
One change run at a time per manager. Each change run first saves a copy of the master to -MasterBackupRoot.
#>
[CmdletBinding()]
param(
    # Cluster(s): a name, several (a,b), or all. Checked below, so an empty value gets a clear message.
    [AllowEmptyString()][AllowEmptyCollection()]
    [string[]]$Level,

    [Parameter(Mandatory)]
    [ValidateSet('Status', 'Sync', 'Install', 'Configure', 'Restart', 'Patch', 'Rollback', 'Deploy', 'AppRollback', 'Undeploy', 'SecurityReport', 'SetSecret', 'Decommission')]
    [string]$Action,

    [ValidatePattern('(?-i)^TC_[A-Z0-9_]+$')]
    [string]$Name,

    [string]$App,
    [string]$Instance,
    [switch]$Redeploy,
    [int]$CanaryMaxDays = 7,
    [string]$Version,
    [string]$ArtifactPath,
    [string]$ExpectedSha256,
    # Install: a JDK 17+ zip for Windows x64 on this manager (kept in <HostRoot>\java on each host); empty = the hosts' JDK.
    [string]$JdkZip,
    # Install: SHA-256 from a separately trusted/approved source; required with -JdkZip.
    [string]$ExpectedJdkSha256,
    [string[]]$OnlyHosts,
    # Approved change number; required for every change run on production and DR.
    [string]$ChangeRef,
    # Paths default to HostRoot and ManagerRoot in servers\master\settings.psd1.
    [string]$HostPlatformPath,
    [string]$HostTomcatRoot,
    [string]$LogRoot,
    [string]$MasterBackupRoot,
    [int]$KeepMasterBackups = 20,
    [int]$LogRetentionDays = 90,
    [int]$BusyAlertMinutes = 120,
    [switch]$AllowUnhealthy,
    # Names (file name without extension) of trusted-certs files whose removal is intended.
    [string[]]$RemoveTrust,
    [switch]$Force
)

$ErrorActionPreference = 'Stop'
$Level = @($Level | ForEach-Object { "$_" -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })
if (-not $Level) {
    $known = @(Get-ChildItem -Path (Join-Path $PSScriptRoot '..\servers\levels\*\level.psd1') -ErrorAction SilentlyContinue | ForEach-Object { $_.Directory.Name })
    Write-Host ''
    Write-Host ('=' * 90) -ForegroundColor Yellow
    Write-Host 'RESULT: BLOCKED - no cluster given; nothing was changed' -ForegroundColor Yellow
    Write-Host "Next:   add -Level with one of: $(if ($known) { ($known + 'all') -join ', ' } else { '(no cluster configured yet: run Initialize-Platform.ps1)' })" -ForegroundColor Yellow
    if ($known) { Write-Host "        for example: .\scripts\Invoke-Cluster.ps1 -Level $($known[0]) -Action $(if ($Action) { $Action } else { 'Status' })" -ForegroundColor Yellow }
    Write-Host ('=' * 90) -ForegroundColor Yellow
    exit 1
}
. (Join-Path $PSScriptRoot 'TomcatHost.ps1')
. (Join-Path $PSScriptRoot 'PlatformConfig.ps1')
$master = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
if (-not $HostTomcatRoot) { $HostTomcatRoot = Get-PlatformPath HostRoot }
if (-not $HostPlatformPath) { $HostPlatformPath = Join-Path $HostTomcatRoot 'platform' }
$managerHome = Get-PlatformPath ManagerRoot
if (-not $LogRoot) { $LogRoot = Join-Path $managerHome 'logs' }
if (-not $MasterBackupRoot) { $MasterBackupRoot = Join-Path $managerHome 'master-backups' }
$runId = Get-Date -Format 'yyyyMMdd-HHmmss'
New-Item -ItemType Directory -Force -Path $LogRoot | Out-Null
$logFile = Join-Path $LogRoot "cluster-$Action-$runId.log"
$historyFile = Join-Path $LogRoot 'cluster-history.csv'
$operator = "$env:USERDOMAIN\$env:USERNAME"
$changeSource = "manager $env:COMPUTERNAME run $runId"
$runDir = Join-Path $LogRoot 'active-runs'
$runMarker = $null
$runResults = New-Object System.Collections.Generic.List[string]

Get-ChildItem -Path $LogRoot -File | Where-Object { ($_.Name -like 'cluster-*.log' -or $_.Name -like 'status-*.csv') -and $_.LastWriteTime -lt (Get-Date).AddDays(-$LogRetentionDays) } | Remove-Item -Force

function Write-Log {
    param([string]$Message)
    $line = '{0} {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
    Write-Host $line
    Add-Content -Path $logFile -Value $line
}

# Last lines of every run: one RESULT the operator can read at a glance, and what to do next.
function Write-Result {
    param([ValidateSet('SUCCESS', 'FAILED', 'BLOCKED', 'CANCELLED', 'OK', 'PROBLEMS')][string]$Result, [string]$Summary, [string[]]$Next)
    $color = switch ($Result) { { $_ -in 'SUCCESS', 'OK' } { 'Green' } { $_ -in 'BLOCKED', 'CANCELLED', 'PROBLEMS' } { 'Yellow' } default { 'Red' } }
    $bar = '=' * 90
    $lines = @($bar, "RESULT: $Result - $Summary") + @($Next | Where-Object { $_ } | ForEach-Object { "Next:   $_" }) + @("Log:    $logFile", $bar)
    Write-Host ''
    foreach ($l in $lines) { Write-Host $l -ForegroundColor $color; Add-Content -Path $logFile -Value $l }
}

# The same command line, with some parameters replaced: shown so the operator can copy the next step exactly.
$runParams = @{} + $PSBoundParameters
$commandWith = {
    param([hashtable]$Changes)
    $p = [ordered]@{}
    $order = 'Level', 'Action', 'App', 'Instance', 'Name', 'Version', 'ArtifactPath', 'ExpectedSha256', 'JdkZip', 'ExpectedJdkSha256', 'OnlyHosts', 'ChangeRef'
    foreach ($k in @($order | Where-Object { $runParams.ContainsKey($_) }) + @($runParams.Keys | Where-Object { $order -notcontains $_ -and $_ -ne 'Force' })) { $p[$k] = $runParams[$k] }
    foreach ($k in $Changes.Keys) { if ($null -eq $Changes[$k]) { $p.Remove($k) } elseif ($p.Contains($k)) { $p[$k] = $Changes[$k] } else { $p.Insert([math]::Min($p.Count, 2), $k, $Changes[$k]) } }
    '.\scripts\Invoke-Cluster.ps1 ' + (@(foreach ($k in $p.Keys) {
        $v = $p[$k]
        if ($v -is [switch] -or $v -is [bool]) { if ($v) { "-$k" } }
        elseif ("$v" -eq '') { }
        elseif ("$v" -like '$*') { "-$k $v" }
        else { "-$k " + ((@($v) | ForEach-Object { if ("$_" -match '[\s,;]') { "'$_'" } else { "$_" } }) -join ',') }
    }) -join ' ')
}

# The manager command that installs Tomcat on hosts that do not have it yet, as lines to fill in and run.
function Get-InstallHint {
    param([string[]]$HostName)
    $changes = @{ Action = 'Install'; ArtifactPath = '$tomcatZip'; ExpectedSha256 = '$tomcatSha256'; JdkZip = '$jdkZip'; ExpectedJdkSha256 = '$jdkSha256'; App = $null; Instance = $null; Version = $null; Redeploy = $null; AllowUnhealthy = $null; Name = $null; RemoveTrust = $null }
    if ($HostName) { $changes.OnlyHosts = @($HostName) }
    @('Install Tomcat from this manager: fill in the values and run these lines in this folder:',
        "  `$tomcatZip = ''   # REQUIRED: the Tomcat Windows zip on this manager, for example $(Split-Path -Parent (Split-Path -Parent $PSScriptRoot))\artifacts\apache-tomcat-11.0.30-windows-x64.zip",
        "  `$tomcatSha256 = ''   # REQUIRED: SHA-256 from a separately trusted or approved source",
        "  `$jdkZip    = ''   # OPTIONAL: a JDK 17+ zip for Windows x64 on this manager; empty = the JDK already on the hosts",
        "  `$jdkSha256 = ''   # REQUIRED when `$jdkZip is filled in: SHA-256 from a separately trusted or approved source",
        "  if (-not `$tomcatZip -or -not `$tomcatSha256 -or (`$jdkZip -and -not `$jdkSha256)) { throw 'Fill in the REQUIRED values first.' }",
        "  $(& $commandWith $changes)")
}

trap {
    if ($runMarker) { Remove-Item -Path $runMarker -Force -ErrorAction SilentlyContinue }
    Write-Result -Result FAILED -Summary "$Action stopped with an error: $($_.Exception.Message)" -Next 'Nothing more was changed after this error. Fix the cause above and run the command again.'
    # The RESULT block above is the whole report: end with exit code 1 instead of printing the error a second time.
    exit 1
}

function Add-ClusterHistory {
    param([string]$LevelName, [string]$HostName, [string]$Result, [string]$Detail)
    $script:runResults.Add(('{0,-18} {1,-14} {2}{3}' -f $LevelName, $HostName, $Result, $(if ($Detail) { " - $Detail" })))
    [pscustomobject]@{
        Time = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'; RunId = $runId; Manager = $env:COMPUTERNAME; Operator = $operator
        Action = $Action; Level = $LevelName; Host = $HostName; Result = $Result; Detail = $Detail
    } | Export-Csv -Path $historyFile -Append -NoTypeInformation
}

Write-Log "Run $runId start: action=$Action level=$($Level -join ',') manager=$env:COMPUTERNAME operator=$operator master=$master"

# --- Scope: this manager may only touch its own regions -------------------------------------------
Assert-NoPlaceholder -Path @('managers.psd1', 'notify.psd1', 'manager-access.psd1', 'settings.psd1', 'regions.psd1', 'sizing.psd1' | ForEach-Object { Join-Path $master "servers\master\$_" })
# The whole configuration is checked before anything runs (same rules as Test-PlatformConfig.ps1 and the first-time setup).
$configProblems = Test-PlatformConfig -ServersDir (Join-Path $master 'servers')
if ($configProblems.Count) {
    foreach ($p in $configProblems) { Write-Log "CONFIG: $p" }
    Write-Result -Result BLOCKED -Summary "$Action not started: $($configProblems.Count) problem(s) in the configuration; nothing was changed" -Next @($configProblems | Select-Object -First 10) + 'Fix the files on the master (.\scripts\Test-PlatformConfig.ps1 checks them), then run again'
    exit 1
}
$managers = Import-PowerShellDataFile -Path (Join-Path $master 'servers\master\managers.psd1')
$myRegions = @($managers[$env:COMPUTERNAME])
if (-not $managers[$env:COMPUTERNAME]) { throw "$env:COMPUTERNAME is not a deployment manager (servers\master\managers.psd1)." }
# The host mirror's parent is HostRoot, which the service account must keep reading; locking it would stop Tomcat.
if ((Test-Path $HostPlatformPath) -and (Resolve-Path $HostPlatformPath).Path.TrimEnd('\') -eq $master.TrimEnd('\')) { throw "Run the manager from its master copy ($managerHome\platform), not from the host copy $HostPlatformPath." }

# The master holds every cluster's passwords: only Administrators and SYSTEM may read the manager folder.
$managerRoot = Split-Path -Parent $master
# Run only from <ManagerRoot>\platform (settings.psd1), and only when ManagerRoot is a folder of its own: it is locked down below.
if ($managerRoot.TrimEnd('\') -ne $managerHome.TrimEnd('\')) {
    throw "This copy is in $managerRoot, but ManagerRoot in servers\master\settings.psd1 is $managerHome. Run the manager from $managerHome\platform (to install it there: .\scripts\Initialize-Platform.ps1 -InstallManager from this folder)."
}
$sharedWith = @(Get-ChildItem -Path $managerRoot -Force | Where-Object { -not (Test-ManagerRootItem -Name $_.Name) } | ForEach-Object Name)
if ($sharedWith) {
    throw "ManagerRoot $managerRoot also holds $(($sharedWith | Select-Object -First 5) -join ', ')$(if ($sharedWith.Count -gt 5) { ', ...' }). The manager limits ManagerRoot to Administrators, so it must be a folder of its own: move those items out, or use another ManagerRoot (Initialize-Platform.ps1 -InstallManager after changing settings.psd1). Nothing was changed."
}
$managerReadGroup = "$((Import-PowerShellDataFile -Path (Join-Path $master 'servers\master\settings.psd1')).ReadAccessGroup)".Trim()
$managerAllowed = @('BUILTIN\Administrators', 'NT AUTHORITY\SYSTEM') + @($managerReadGroup | Where-Object { $_ })
$managerAcl = Get-Acl -Path $managerRoot
$groupMissing = $managerReadGroup -and -not @($managerAcl.Access | Where-Object { (Get-AccountSid $_.IdentityReference.Value) -eq (Get-AccountSid $managerReadGroup) }).Count
$extra = Get-UnexpectedIdentity -Acl $managerAcl -Allowed $managerAllowed
if ($groupMissing -or -not $managerAcl.AreAccessRulesProtected -or $extra) {
    $grants = @('BUILTIN\Administrators:(OI)(CI)F', 'NT AUTHORITY\SYSTEM:(OI)(CI)F') + @(if ($managerReadGroup) { "${managerReadGroup}:(OI)(CI)RX" })
    icacls $managerRoot /inheritance:r /grant:r @grants | Out-Null
    foreach ($id in $extra) { icacls $managerRoot /remove:g $id | Out-Null }
    if ($LASTEXITCODE -eq 0) { Write-Log "ACL: $managerRoot limited to Administrators and SYSTEM$(if ($managerReadGroup) { ", $managerReadGroup (read)" })$(if ($extra) { "; removed $($extra -join ', ')" })" }
    else { Write-Log "WARN: could not restrict $managerRoot (run from an elevated PowerShell)" }
}

# The master is mirrored to every host, so it must not hold other regions' clusters (their passwords would travel too).
$foreign = @(Get-ChildItem -Path (Join-Path $master 'servers\levels') -Directory | Where-Object {
    $f = Join-Path $_.FullName 'level.psd1'
    (Test-Path $f) -and ($myRegions -notcontains (Import-PowerShellDataFile -Path $f).Region)
} | ForEach-Object Name)
if ($foreign) { throw "This master holds clusters of other regions: $($foreign -join ', '). Remove them from servers\levels on this manager." }

$levelNames = if ($Level -contains 'all') {
    Get-ChildItem -Path (Join-Path $master 'servers\levels') -Directory | Where-Object {
        (Test-Path (Join-Path $_.FullName 'level.psd1')) -and ($myRegions -contains (Import-PowerShellDataFile -Path (Join-Path $_.FullName 'level.psd1')).Region)
    } | ForEach-Object Name
} else { $Level }

$plan = foreach ($lvl in $levelNames) {
    $file = Join-Path $master "servers\levels\$lvl\level.psd1"
    if (-not (Test-Path $file)) { throw "Unknown level '$lvl'." }
    Assert-NoPlaceholder -Path @('level.psd1', 'apps.psd1', 'manager-access.psd1', 'settings.psd1', 'sizing.psd1' | ForEach-Object { Join-Path $master "servers\levels\$lvl\$_" })
    $cfg = Import-PowerShellDataFile -Path $file
    if ($myRegions -notcontains $cfg.Region) { throw "Level $lvl is region '$($cfg.Region)'. This manager handles $($myRegions -join ', ') only." }
    $appsFile = Join-Path $master "servers\levels\$lvl\apps.psd1"
    $apps = if (Test-Path $appsFile) { @((Import-PowerShellDataFile -Path $appsFile).Apps) } else { @() }
    [pscustomobject]@{ Name = $lvl; Cfg = $cfg; Apps = $apps; Controlled = (Test-ChangeControlled -LevelCfg $cfg); Hosts = @($cfg.Servers | Where-Object { -not $OnlyHosts -or $OnlyHosts -contains $_ }) }
}
foreach ($h in $OnlyHosts) {
    if (-not ($plan | Where-Object { $_.Hosts -contains $h })) { throw "Host $h is not in level(s) $($levelNames -join ', ')." }
}
# -OnlyHosts with several clusters (-Level all): only the clusters those hosts are in.
if ($OnlyHosts) { $plan = @($plan | Where-Object { @($_.Hosts).Count }) }
if (@('Patch', 'Rollback') -contains $Action -and -not $Version) { throw "-Version is required for $Action." }
if ($Action -eq 'SetSecret') {
    if (-not $Name) { throw '-Name is required for SetSecret: the password name, for example -Name TC_JDBC_ORDERS_PASSWORD.' }
    if ($Name -eq 'TC_SERVICE_ACCOUNT_PASSWORD') { throw 'The service account password is not stored; set the service logon with Set-TomcatSecret.ps1 -SetMissing on the host.' }
    # A password goes only to the clusters that use it: a database password to its cluster, TC_MANAGER_PASSWORD to all of them.
    $users = @($plan | Where-Object { @(Get-RequiredSecrets -LevelDir (Join-Path $master "servers\levels\$($_.Name)") -LevelCfg $_.Cfg) -contains $Name })
    if (-not $users) {
        $known = @($plan | ForEach-Object { Get-RequiredSecrets -LevelDir (Join-Path $master "servers\levels\$($_.Name)") -LevelCfg $_.Cfg } | Sort-Object -Unique)
        Write-Result -Result BLOCKED -Summary "no cluster in $($levelNames -join ', ') uses $Name; nothing was changed" -Next "Password names these clusters use: $($known -join ', ')"
        exit 1
    }
    foreach ($lp in @($plan | Where-Object { $users -notcontains $_ })) { Write-Log "$($lp.Name) does not use $Name; not changed" }
    $plan = $users
}
# Deploy and AppRollback with -Level all find the app's cluster(s) from the hosts first, then check the change number.
function Assert-ChangeRef {
    if ($Action -in 'Status', 'SecurityReport' -or $ChangeRef) { return }
    $controlled = @($plan | Where-Object { $_.Controlled } | ForEach-Object Name)
    if ($controlled) {
        Write-Log "BLOCKED: no -ChangeRef for change-controlled level(s) $($controlled -join ', ')"
        Write-Result -Result BLOCKED -Summary "$Action not started; nothing was changed" -Next @(
            "Level(s) $($controlled -join ', ') are in a region under change control: every change needs the approved change number. Fill in `$change and run:",
            "  `$change = ''   # REQUIRED: the approved change number, for example CHG0012345",
            "  if (-not `$change) { throw 'Fill in the REQUIRED value first.' }",
            "  $(& $commandWith @{ ChangeRef = '$change' })")
        exit 1
    }
}
$findAppLevel = $Action -in 'Deploy', 'AppRollback', 'Undeploy' -and $Level -contains 'all'
if (-not $findAppLevel) { Assert-ChangeRef }
if ($ChangeRef) { Write-Log "Change $ChangeRef" }
if ($Action -eq 'Patch' -and $ArtifactPath -and -not $ExpectedSha256) { throw '-ExpectedSha256 is required with -ArtifactPath.' }
if ($ArtifactPath -and -not (Test-Path -Path $ArtifactPath -PathType Leaf)) { throw "Artifact not found on this manager: $ArtifactPath" }
if ($JdkZip -and $Action -ne 'Install') { throw '-JdkZip is used by -Action Install only.' }
if ($JdkZip -and -not (Test-Path -Path $JdkZip -PathType Leaf)) { throw "JDK zip not found on this manager: $JdkZip" }
if ($ExpectedJdkSha256 -and $Action -ne 'Install') { throw '-ExpectedJdkSha256 is used by -Action Install only.' }
if ($Action -eq 'Install' -and $ArtifactPath -and -not $ExpectedSha256) { throw '-ExpectedSha256 is required with the Tomcat zip (-ArtifactPath) for Install.' }
if ($Action -eq 'Install' -and $JdkZip -and -not $ExpectedJdkSha256) { throw '-ExpectedJdkSha256 is required with -JdkZip for Install.' }
if ($Action -eq 'Install' -and $ExpectedSha256 -and -not $ArtifactPath) { throw '-ExpectedSha256 requires the Tomcat zip (-ArtifactPath) for Install.' }
if ($Action -eq 'Install' -and $ExpectedJdkSha256 -and -not $JdkZip) { throw '-ExpectedJdkSha256 requires -JdkZip for Install.' }
if ($ArtifactPath -and $ExpectedSha256) { Assert-FileSha256 -Path $ArtifactPath -ExpectedSha256 $ExpectedSha256 -Description 'Artifact on the manager' }
if ($JdkZip -and $ExpectedJdkSha256) { Assert-FileSha256 -Path $JdkZip -ExpectedSha256 $ExpectedJdkSha256 -Description 'JDK archive on the manager' }
if (@('Deploy', 'AppRollback', 'Undeploy') -contains $Action) {
    if (-not $App) { throw "-App is required for $Action." }
    if ($Action -eq 'Deploy' -and -not $ArtifactPath) { throw '-ArtifactPath (the WAR on this manager) is required for Deploy.' }
    if ($Action -eq 'Undeploy' -and $ArtifactPath) { throw '-ArtifactPath is not used by Undeploy: it removes the deployed app.' }
    foreach ($lp in $plan) { if ($Instance -and -not $findAppLevel -and -not ($lp.Cfg.Instances | Where-Object { $_.Name -eq $Instance })) { throw "Instance '$Instance' is not in level $($lp.Name)." } }
}

# Open canaries: an app deployed to only some hosts of a level on purpose.
$canaryFile = Join-Path $LogRoot 'canaries.csv'
$canaries = @(if (Test-Path $canaryFile) { Import-Csv -Path $canaryFile })

# --- Helpers -------------------------------------------------------------------------------------
$hashBlock = {
    param([string]$Root)
    $map = @{}
    if (-not (Test-Path $Root)) { return $map }
    $rootLen = (Resolve-Path $Root).Path.TrimEnd('\').Length
    Get-ChildItem -Path $Root -Recurse -File | ForEach-Object {
        $rel = $_.FullName.Substring($rootLen).TrimStart('\')
        if ($rel -notmatch '(^|\\)logs\\') { $map[$rel] = (Get-FileHash -Algorithm SHA256 -Path $_.FullName).Hash }
    }
    $map
}

$statusBlock = {
    param([string]$TomcatRoot, $Instances, $Apps)
    $lock = Join-Path $TomcatRoot 'locks\operation.lock'
    $current = Join-Path $TomcatRoot 'current'
    $history = Join-Path $TomcatRoot 'logs\change-history.csv'
    $localChanges = @()
    if (Test-Path $history) {
        $rows = @(Import-Csv -Path $history)
        $lastManager = -1
        for ($n = 0; $n -lt $rows.Count; $n++) { if ($rows[$n].Source -like 'manager*') { $lastManager = $n } }
        # Passwords (Set-TomcatSecret.ps1) and installs (New-TomcatInstance.ps1, from the synced mirror) are run on each host by design,
        # so they are not drift from the master.
        $localChanges = @($rows | Select-Object -Skip ($lastManager + 1) | Where-Object { $_.Source -eq 'local' -and $_.Action -notin 'secret', 'install' })
    }
    [pscustomobject]@{
        Lock         = if (Test-Path $lock) { (Get-Content -Raw -Path $lock).Trim() } else { $null }
        LockAgeMin   = if (Test-Path $lock) { [int]((Get-Date) - (Get-Item $lock).LastWriteTime).TotalMinutes } else { $null }
        LocalChanges = @($localChanges | ForEach-Object { '{0} {1} {2} by {3}' -f $_.Time, $_.Action, $_.Result, $_.User })
        Tomcat    = if (Test-Path $current) { Split-Path -Leaf @((Get-Item $current).Target)[0] } else { $null }
        # JDK each service really runs on (Procrun Jvm), read from the JDK's release file.
        # Services not installed yet have no JDK to report (the Services column shows them as Missing).
        Java      = @(@(foreach ($i in $Instances) {
            if (-not (Get-Service -Name $i.Service -ErrorAction SilentlyContinue)) { continue }
            $jvm = (Get-ItemProperty -Path "HKLM:\SOFTWARE\Wow6432Node\Apache Software Foundation\Procrun 2.0\$($i.Service)\Parameters\Java" -ErrorAction SilentlyContinue).Jvm
            $jdk = if ($jvm -and $jvm -ne 'auto') { Split-Path (Split-Path (Split-Path $jvm)) } else { [Environment]::GetEnvironmentVariable('JAVA_HOME', 'Machine') }
            $rel = if ($jdk) { Join-Path $jdk 'release' }
            if (-not $rel -or -not (Test-Path $rel)) { "missing:$jdk"; continue }
            $lines = @(Get-Content -Path $rel)
            $v = @($lines | Where-Object { $_ -like 'JAVA_RUNTIME_VERSION=*' }) + @($lines | Where-Object { $_ -like 'JAVA_VERSION=*' })
            if ($v.Count) { ($v[0] -split '=', 2)[1].Trim('"') } else { "unknown:$jdk" }
        }) | Select-Object -Unique)
        Apps      = @(
            # Every deployed WAR, plus apps listed in apps.psd1 that are missing here.
            $wars = @{}
            foreach ($i in $Instances) {
                Get-ChildItem -Path (Join-Path $TomcatRoot "$($i.Name)\webapps") -Filter *.war -ErrorAction SilentlyContinue | ForEach-Object { $wars[$_.BaseName] = $_.FullName }
            }
            foreach ($a in $Apps) { if (-not $wars.ContainsKey($a.Name)) { $wars[$a.Name] = $null } }
            foreach ($name in $wars.Keys) {
                [pscustomobject]@{ Name = $name; Hash = if ($wars[$name]) { (Get-FileHash -Path $wars[$name] -Algorithm SHA256).Hash } else { 'missing' } }
            }
        )
        # Unpacked app folders show which apps Tomcat has deployed.
        Unpacked  = @(foreach ($i in $Instances) {
            Get-ChildItem -Path (Join-Path $TomcatRoot "$($i.Name)\webapps") -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -notin 'manager', 'ping' } | ForEach-Object Name
        })
        # Declared-app model: conf\apps.list is what may run; a WAR outside it never starts.
        Undeclared = @(foreach ($i in $Instances) {
            $list = Join-Path $TomcatRoot "$($i.Name)\conf\apps.list"
            if (-not (Test-Path $list)) { continue }
            $listed = @(Get-Content -Path $list | ForEach-Object { $_.Trim() })
            Get-ChildItem -Path (Join-Path $TomcatRoot "$($i.Name)\webapps") -Filter *.war -ErrorAction SilentlyContinue | Where-Object { $listed -notcontains $_.BaseName } | ForEach-Object { "$($i.Name)\$($_.Name)" }
        })
        NotDeclaredYet = @(foreach ($i in $Instances) {
            $list = Join-Path $TomcatRoot "$($i.Name)\conf\apps.list"
            $serverXml = Join-Path $TomcatRoot "$($i.Name)\conf\server.xml"
            if (-not (Test-Path $list) -or -not (Test-Path $serverXml)) { continue }
            $text = Get-Content -Raw -Path $serverXml
            if ($text -notmatch 'deployOnStartup="false"') { continue }
            Get-Content -Path $list | ForEach-Object { $_.Trim() } | Where-Object { $_ -and -not $text.Contains("<Context path=`"/$_`"") } | ForEach-Object { "$($i.Name)\$_" }
        })
        Instances = @(foreach ($i in $Instances) {
            $svc = Get-Service -Name $i.Service -ErrorAction SilentlyContinue
            $health = $null
            if ($svc -and $svc.Status -eq 'Running') {
                try { $health = [string](Invoke-WebRequest -Uri ('http://localhost:{0}{1}' -f $i.Port, $i.HealthPath) -UseBasicParsing -TimeoutSec 10).StatusCode }
                catch { $health = 'FAIL' }
            }
            [pscustomobject]@{ Service = $i.Service; Status = if ($svc) { [string]$svc.Status } else { 'Missing' }; StartType = if ($svc) { [string]$svc.StartType } else { $null }; Health = $health
                Built = Test-Path (Join-Path $TomcatRoot "$($i.Name)\conf\server.xml")
                HttpsPort = $i.HttpsPort; HttpsListening = if ($i.HttpsPort) { [bool](Get-NetTCPConnection -LocalPort $i.HttpsPort -State Listen -ErrorAction SilentlyContinue) } else { $null }
                AjpPort = $i.AjpPort; AjpListening = if ($i.AjpPort) { [bool](Get-NetTCPConnection -LocalPort $i.AjpPort -State Listen -ErrorAction SilentlyContinue) } else { $null } }
        })
    }
}

function Compare-Tree {
    param([hashtable]$Expected, [hashtable]$Actual)
    $diff = [System.Collections.Generic.List[string]]::new()
    foreach ($k in $Expected.Keys) {
        if (-not $Actual.ContainsKey($k)) { $diff.Add("missing $k") }
        elseif ($Actual[$k] -ne $Expected[$k]) { $diff.Add("differs $k") }
    }
    foreach ($k in $Actual.Keys) { if (-not $Expected.ContainsKey($k)) { $diff.Add("extra $k") } }
    return , $diff
}

# Change runs on this manager that are still going. Marker of a finished or killed run is removed.
function Get-ActiveRuns {
    foreach ($f in @(Get-ChildItem -Path $runDir -Filter '*.run' -ErrorAction SilentlyContinue)) {
        $p = (Get-Content -Raw -Path $f.FullName).Trim() -split '\|'
        $proc = Get-Process -Id ([int]$p[0]) -ErrorAction SilentlyContinue
        $started = $null
        if ($proc) { try { $started = $proc.StartTime.ToString('s') } catch { $started = $p[1] } }
        # Same PID as this run means an earlier run in this console that was interrupted.
        if (-not $proc -or $started -ne $p[1] -or [int]$p[0] -eq $PID) { Remove-Item -Path $f.FullName -Force -ErrorAction SilentlyContinue; continue }
        [pscustomobject]@{ RunId = $f.BaseName; File = $f.FullName; Operator = $p[2]; Action = $p[3]; Levels = @($p[4] -split ','); Started = [datetime]$p[5] }
    }
}

# ChangeControl regions: the operator types the cluster name(s), so a leftover -Level from an earlier command cannot slip through.
function Confirm-Run {
    $expected = if ($Action -eq 'Decommission' -or @($plan | Where-Object { $_.Controlled }).Count) { if ($Level -contains 'all') { 'all' } else { @($plan | ForEach-Object Name) -join ',' } } else { 'yes' }
    $prompt = if ($expected -eq 'yes') { 'Type yes to continue' } else { "Type the cluster name to continue ($expected)" }
    if ((Read-Host $prompt).Trim() -ne $expected) {
        Write-Log 'Cancelled by operator: confirmation did not match.'
        Write-Result -Result CANCELLED -Summary "$Action on $(@($plan | ForEach-Object Name) -join ', '): nothing was changed" -Next "To run it, type exactly: $expected"
        exit 1
    }
}

# A password typed twice at a hidden prompt; returned as a SecureString. An empty or mismatched value cancels the run.
function Read-TypedSecret {
    param([string]$Prompt)
    $secure = Read-Host "$Prompt (hidden)" -AsSecureString
    $again = Read-Host 'Type it again' -AsSecureString
    $typed = foreach ($s in $secure, $again) { (New-Object System.Management.Automation.PSCredential('x', $s)).GetNetworkCredential().Password }
    $same = $typed[0] -and ($typed[0] -ceq $typed[1])
    $typed = $null
    if (-not $same) {
        Write-Log "Empty value, or the two values differ, for $Prompt. Nothing was changed."
        Write-Result -Result CANCELLED -Summary 'empty value, or the two values differ; nothing was changed' -Next 'Run it again and type the same value twice'
        exit 1
    }
    $secure
}

function Exit-Run {
    param([int]$Code)
    if ($runMarker) { Remove-Item -Path $runMarker -Force -ErrorAction SilentlyContinue }
    $what = "$Action$(if ($App) { " $App" })$(if ($Name) { " $Name" }) on $(@($plan | ForEach-Object Name) -join ', ')"
    if ($Code -eq 0 -and $script:skipped) {
        Send-RunNotification -Outcome 'SUCCESS on available hosts, some SKIPPED'
        $skippedHosts = @($script:skipped | ForEach-Object Host | Select-Object -Unique)
        # Deploy skips hosts that already have the WAR, so the same command finishes; other actions would repeat everywhere, so they target the skipped hosts.
        $finish = if ($Action -eq 'Deploy') { & $commandWith @{} } else { & $commandWith @{ OnlyHosts = $skippedHosts } }
        $skippedNotInstalled = @($script:skipped | Where-Object { $_.Reason -like 'Tomcat not installed*' } | ForEach-Object Host)
        Write-Result -Result PROBLEMS -Summary "$what completed on $(@($plan | ForEach-Object { $_.Hosts } | Where-Object { $skippedHosts -notcontains $_ }).Count) host(s); $($skippedHosts.Count) host(s) SKIPPED and not changed: $($skippedHosts -join ', ')" -Next (@($script:skipped | ForEach-Object { "$($_.Host): $($_.Reason)" }) + @(if ($skippedNotInstalled) { Get-InstallHint -HostName $skippedNotInstalled }) + 'Make unreachable hosts reachable (WinRM)' + "Then finish the skipped host(s) with: $finish" + @($script:successNext))
        exit 1
    }
    Send-RunNotification -Outcome $(if ($Code -eq 0) { 'SUCCESS' } else { 'FAILED' })
    if ($Code -eq 0) { Write-Result -Result SUCCESS -Summary "$what completed on $(if ($OnlyHosts) { "$(@($plan | ForEach-Object { $_.Hosts }) -join ', ') only (-OnlyHosts)" } else { 'all hosts' })" -Next $script:successNext }
    else {
        $failed = @($script:runResults | Where-Object { $_ -match 'FAILED' })
        # A password named in the configuration but not set on the hosts: set it from here, on every host at once.
        $unsetSecrets = @($failed | ForEach-Object { [regex]::Matches($_, '(TC_[A-Z0-9_]+) not set') | ForEach-Object { $_.Groups[1].Value } } | Select-Object -Unique)
        $secretHint = @($unsetSecrets | ForEach-Object { "Set $_ on every host from this manager: .\scripts\Invoke-Cluster.ps1 -Level all -Action SetSecret -Name $_ (then run this $Action again)" })
        Write-Result -Result FAILED -Summary "$what failed" -Next (@($failed | ForEach-Object { $_.Trim() }) + $secretHint + 'Hosts after the failed one were not changed. The reason is in the lines above (and the host log); a failed host restores itself where it can. Run Status to see the state.')
    }
    exit $Code
}

# One mail per change run (Status sends none). Recipients: notify.psd1 plus NotifyTo of every level in the run.
function Send-RunNotification {
    param([string]$Outcome)
    $regions = (@($plan | ForEach-Object { $_.Cfg.Region } | Select-Object -Unique) -join ',')
    $what = "$Action$(if ($App) { " $App" })$(if ($Version) { " $Version" })$(if ($Name) { " $Name" })"
    $hostLines = if ($script:runResults.Count) { @($script:runResults | ForEach-Object { "  $_" }) } else { @('  (no host changed)') }
    $body = (@(
        "Result:   $Outcome", "Action:   $what", "Clusters: $(($plan | ForEach-Object { "$($_.Name) [$($_.Hosts -join ', ')]" }) -join '; ')",
        "Operator: $operator (manager $env:COMPUTERNAME, run $runId)", "Change:   $(if ($ChangeRef) { $ChangeRef } else { 'none (staging)' })",
        '', 'Hosts:') + $hostLines + @('', 'Changes applied by this run (master files that differed from the hosts):') + $(if ($script:changeText) { @($script:changeText | ForEach-Object { "  $_" }) } else { @('  (no configuration file changed)') }) + @('', "Log:      $logFile")) -join "`r`n"
    Send-Notification -Subject "[Tomcat $regions] $Outcome - $what on $(@($plan | ForEach-Object Name) -join ', ')" -Body $body -ExtraTo @($plan | ForEach-Object { $_.Cfg.NotifyTo })
}

# Dated copy of the master before each change run, skipped when nothing changed since the last copy.
function Backup-Master {
    New-Item -ItemType Directory -Force -Path $MasterBackupRoot | Out-Null
    $text = ($masterHashes.Keys | Sort-Object | ForEach-Object { '{0}={1}' -f $_, $masterHashes[$_] }) -join "`n"
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $fingerprint = [BitConverter]::ToString($sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($text))) -replace '-'
    $latest = Get-ChildItem -Path $MasterBackupRoot -Filter '*.sha256' | Sort-Object Name -Descending | Select-Object -First 1
    if ($latest -and (Get-Content -Raw -Path $latest.FullName).Trim() -eq $fingerprint) { Write-Log "Master unchanged since backup $($latest.BaseName)"; return }
    $dest = Join-Path $MasterBackupRoot $runId
    $null = robocopy $master $dest /E /XD logs /R:1 /W:1 /NP /NFL /NDL /NJH /NJS
    if ($LASTEXITCODE -ge 8) { throw "Master backup to $dest failed (robocopy $LASTEXITCODE)." }
    Set-Content -Path "$dest.sha256" -Value $fingerprint
    Get-ChildItem -Path $MasterBackupRoot -Directory | Sort-Object Name -Descending | Select-Object -Skip $KeepMasterBackups | ForEach-Object {
        Remove-Item -Path $_.FullName -Recurse -Force
        Remove-Item -Path "$($_.FullName).sha256" -Force -ErrorAction SilentlyContinue
    }
    Write-Log "Master backed up to $dest"
}

function Get-HostUnc {
    param([string]$HostName, [string]$Path)
    '\\{0}\{1}' -f $HostName, ($Path -replace '^([A-Za-z]):', '$1$')
}

# What this run changes on the hosts: master files that differ from each host's copy, with the changed lines of text configuration.
function Get-PendingChanges {
    $byFile = [ordered]@{}
    foreach ($r in @($reports | Where-Object { $_.RemoteHashes })) {
        foreach ($d in (Compare-Tree -Expected $masterHashes -Actual $r.RemoteHashes)) {
            $kind, $rel = $d -split ' ', 2
            if ($rel -notlike 'servers\*' -and $rel -notlike 'scripts\*') { continue }
            $change = @{ missing = 'ADDED'; differs = 'CHANGED'; extra = 'REMOVED' }[$kind]
            $key = "$change|$rel"
            if (-not $byFile.Contains($key)) { $byFile[$key] = [pscustomobject]@{ Change = $change; File = $rel; Hosts = [System.Collections.Generic.List[string]]::new(); Lines = @(); From = $r.Host } }
            $byFile[$key].Hosts.Add($r.Host)
        }
    }
    foreach ($c in $byFile.Values) {
        if ($c.File -notmatch '\.(xml|psd1|options|properties|tpl)$') { continue }
        $new = @(if ($c.Change -ne 'REMOVED') { Get-Content -Path (Join-Path $master $c.File) })
        $old = @(if ($c.Change -ne 'ADDED') { Get-Content -Path (Join-Path (Get-HostUnc -HostName $c.From -Path $HostPlatformPath) $c.File) -ErrorAction SilentlyContinue })
        $diffLines = if (-not $old.Count) { $new | ForEach-Object { "+ $_" } }
                     elseif (-not $new.Count) { $old | ForEach-Object { "- $_" } }
                     else { Compare-Object -ReferenceObject $old -DifferenceObject $new -CaseSensitive | Sort-Object SideIndicator | ForEach-Object { '{0} {1}' -f $(if ($_.SideIndicator -eq '=>') { '+' } else { '-' }), $_.InputObject } }
        # The change record goes to logs, every host and e-mail: a password value written in a file by mistake is masked.
        $secretAttr = '(?i)\b(\w*(?:password|secret|passwd|pwd|token|apikey|api_key)\w*)(\s*=\s*)(["''])(?!\$\{TC_[A-Z0-9_]+\})[^"'']+\3'
        $c.Lines = @($diffLines | ForEach-Object { $_.TrimEnd() -replace $secretAttr, '$1$2$3********$3' -replace '(?i)(-D[\w.-]*(?:password|secret|passwd|pwd|token)[\w.-]*=)(?!\$\{TC_)\S+', '$1********' } | Where-Object { $_.Trim().Length -gt 1 } | Select-Object -First 40)
    }
    @($byFile.Values)
}

function Format-Changes {
    param($Changes)
    foreach ($c in $Changes) {
        '{0,-8} {1}  ({2})' -f $c.Change, $c.File, (($c.Hosts | Select-Object -Unique) -join ', ')
        foreach ($l in $c.Lines) { "           $l" }
    }
}

function Test-IsSelfMirror {
    param([string]$HostName)
    ($HostName -eq $env:COMPUTERNAME) -and ((Test-Path $HostPlatformPath) -and ((Resolve-Path $HostPlatformPath).Path.TrimEnd('\') -eq $master.TrimEnd('\')))
}

function Get-HostReport {
    param($LevelPlan, [string]$HostName)
    $problems = [System.Collections.Generic.List[string]]::new()
    $report = [pscustomobject]@{ Level = $LevelPlan.Name; Host = $HostName; Reachable = $false; NotInstalled = $false; InstallNeeded = $false; NotStarted = $false; Busy = $false; MissingServices = @(); Tomcat = $null; Java = $null; Drift = $null; Lock = $null; LockAgeMin = $null; Services = $null; Apps = $null; AppHashes = @(); Running = 0; Problems = $problems; Notes = [System.Collections.Generic.List[string]]::new(); RemoteHashes = $null }
    try { Test-WSMan -ComputerName $HostName -ErrorAction Stop | Out-Null; $report.Reachable = $true }
    catch { $problems.Add("unreachable over WinRM: $($_.Exception.Message -replace '\s+', ' ')"); return $report }

    try {
        $remoteHashes = Invoke-Command -ComputerName $HostName -ScriptBlock $hashBlock -ArgumentList $HostPlatformPath
        $st = Invoke-Command -ComputerName $HostName -ScriptBlock $statusBlock -ArgumentList $HostTomcatRoot, $LevelPlan.Cfg.Instances, $LevelPlan.Apps
    }
    catch { $report.Reachable = $false; $problems.Add("remote command failed: $($_.Exception.Message)"); return $report }
    $diff = Compare-Tree -Expected $masterHashes -Actual $remoteHashes
    $report.RemoteHashes = $remoteHashes
    $report.Drift = $diff.Count
    if ($diff.Count) { $problems.Add("config drift: $($diff.Count) file(s), e.g. $(($diff | Select-Object -First 3) -join '; ')") }

    $report.Tomcat = $st.Tomcat
    $report.Java = @($st.Java) -join ','
    foreach ($j in @($st.Java) | Where-Object { $_ -match '^(missing|unknown):' }) { $problems.Add("JDK not found for a Tomcat service: $j") }
    if (@($st.Java).Count -gt 1) { $problems.Add("Tomcat services on this host run different JDKs: $($report.Java)") }
    $report.Lock = $st.Lock
    $report.LockAgeMin = $st.LockAgeMin
    $report.AppHashes = @($st.Apps)
    $report.Apps = ($st.Apps | ForEach-Object { '{0}={1}' -f $_.Name, $(if ($_.Hash -eq 'missing') { 'missing' } else { $_.Hash.Substring(0, 8) }) }) -join ' '
    if ($st.LocalChanges) { $problems.Add("$(@($st.LocalChanges).Count) local change(s) since the last manager run, latest: $(@($st.LocalChanges)[-1]). Make the same change on the master, then Sync") }
    if (-not $st.Tomcat) { $problems.Add("no $HostTomcatRoot\current") }
    $report.Services = ($st.Instances | ForEach-Object { '{0}={1}{2}' -f $_.Service, $_.Status, $(if ($_.Health) { "/$($_.Health)" }) }) -join ' '
    # A host where no instance of this cluster is built yet (never installed, or stopped after the installer's first run):
    # change runs skip it, and Install installs it.
    $report.NotInstalled = -not @($st.Instances | Where-Object { $_.Status -ne 'Missing' -and ($_.Built -or $_.Status -eq 'Running') }).Count
    $report.MissingServices = @($st.Instances | Where-Object { $_.Status -eq 'Missing' } | ForEach-Object Service)
    $report.InstallNeeded = [bool]@($st.Instances | Where-Object { $_.Status -eq 'Missing' -or (-not $_.Built -and $_.Status -ne 'Running') }).Count
    $isStandby = $LevelPlan.Cfg.Standby -and $LevelPlan.Cfg.Standby -eq $HostName
    if ($isStandby -and @($st.Unpacked).Count) { $problems.Add("STANDBY server has app(s) deployed: $(@($st.Unpacked) -join ', '). Jobs may run twice. Stop the service, then run Update-TomcatConfig.ps1 on it") }
    if (@($st.Undeclared).Count) { $problems.Add("WAR(s) in webapps not deployed through the platform (never started): $(@($st.Undeclared) -join ', '). Find out who placed them, then remove them") }
    if (-not $isStandby -and @($st.NotDeclaredYet).Count) { $report.Notes.Add("app(s) recorded but not declared until the next config update: $(@($st.NotDeclaredYet) -join ', ')") }
    foreach ($i in $st.Instances) {
        if ($isStandby) {
            if ($i.Status -eq 'Missing') { $problems.Add("$($i.Service) not installed") }
            elseif ($i.StartType -eq 'Automatic') { $problems.Add("STANDBY $($i.Service) start type is Automatic, must be Manual (run Update-TomcatConfig.ps1 on it)") }
            elseif ($i.Status -eq 'Running' -and $i.Health -ne '200') { $problems.Add("$($i.Service) health $($i.Health)") }
            elseif ($i.Status -eq 'Running' -and $i.HttpsPort -and -not $i.HttpsListening) { $problems.Add("$($i.Service) health: HTTPS port $($i.HttpsPort) not listening") }
            continue
        }
        if ($i.Status -eq 'Running') {
            $report.Running++
            if ($i.Health -ne '200') { $problems.Add("$($i.Service) health $($i.Health)") }
            if ($i.HttpsPort -and -not $i.HttpsListening) { $problems.Add("$($i.Service) health: HTTPS port $($i.HttpsPort) not listening             (the load balancer cannot reach it)") }
                        if ($i.AjpPort -and -not $i.AjpListening) { $problems.Add("$($i.Service) health: AJP port $($i.AjpPort) not listening (mod_jk cannot reach it)") }
        }
        elseif ($i.Status -eq 'Missing') { $problems.Add("$($i.Service) not installed") }
        elseif ($LevelPlan.Cfg.Ha -ne 'active-passive' -or $LevelPlan.Cfg.Standby) { $problems.Add("$($i.Service) is $($i.Status)") }
    }
    # Built, but nothing runs where it should (for example an Install that stopped at the start): Install finishes such a host.
    # Not a standby, and not active-passive without a standby, where stopped hosts are normal.
    $report.NotStarted = -not $report.InstallNeeded -and -not $report.Running -and -not $isStandby -and $LevelPlan.Cfg.Ha -ne 'active-passive' -and
        -not @($st.Instances | Where-Object { $_.Status -ne 'Stopped' }).Count
    # Any instance service not stopped (Running counts only the active node; a standby can run too): Install never touches it.
    $report.Busy = [bool]@($st.Instances | Where-Object { $_.Status -notin 'Missing', 'Stopped' }).Count
    return $report
}

function Get-Reports {
    $all = foreach ($lp in $plan) { foreach ($h in $lp.Hosts) { Get-HostReport -LevelPlan $lp -HostName $h } }
    # Cross-host checks within each level.
    foreach ($group in ($all | Group-Object Level)) {
        $versions = @($group.Group | Where-Object Tomcat | Select-Object -ExpandProperty Tomcat -Unique)
        if ($versions.Count -gt 1) { $group.Group | ForEach-Object { $_.Problems.Add("Tomcat version mismatch in level: $($versions -join ', ')") } }
        $javas = @($group.Group | Where-Object Java | Select-Object -ExpandProperty Java -Unique)
        if ($javas.Count -gt 1) { $group.Group | ForEach-Object { $_.Problems.Add("JDK version mismatch in level: $($javas -join ', '). A host missed the JDK update") } }
        $lp = $plan | Where-Object Name -eq $group.Name
        $appNames = @(@($group.Group | ForEach-Object { $_.AppHashes } | ForEach-Object Name) + @($lp.Apps | ForEach-Object Name) | Sort-Object -Unique)
        foreach ($appName in $appNames) {
            $a = [pscustomobject]@{ Name = $appName }
            $byHost = @($group.Group | Where-Object { $_.Reachable -and -not $_.NotInstalled } | ForEach-Object {
                $r = $_
                $h = ($r.AppHashes | Where-Object Name -eq $a.Name | Select-Object -First 1).Hash
                [pscustomobject]@{ Host = $r.Host; Hash = if ($h) { $h } else { 'missing' } }
            })
            if (@($byHost | Select-Object -ExpandProperty Hash -Unique).Count -le 1) { continue }
            $canary = $canaries | Where-Object { $_.Level -eq $group.Name -and $_.App -eq $a.Name } | Select-Object -First 1
            $summary = ($byHost | ForEach-Object { '{0}={1}' -f $_.Host, $(if ($_.Hash -eq 'missing') { 'missing' } else { $_.Hash.Substring(0, 8) }) }) -join ', '
            if ($canary) {
                $days = [int]((Get-Date) - [datetime]$canary.Since).TotalDays
                $text = "canary: $($a.Name) $($canary.War) on $($canary.Hosts) since $($canary.Since) ($days day(s)); $summary"
                if ($days -ge $CanaryMaxDays) { $group.Group | ForEach-Object { $_.Problems.Add("$text. Open longer than $CanaryMaxDays days: deploy to the rest or roll back") } }
                else { $group.Group | ForEach-Object { $_.Notes.Add($text) } }
            }
            else { $group.Group | ForEach-Object { $_.Problems.Add("app $($a.Name) differs across hosts: $summary") } }
        }
        # Only when the run covers every host of the level: with -OnlyHosts on the standby, the active host is not in the report.
        if ($lp.Cfg.Ha -eq 'active-passive' -and @($lp.Hosts).Count -eq @($lp.Cfg.Servers).Count -and @($group.Group | Where-Object Reachable).Count -eq $group.Count -and -not ($group.Group | Where-Object Running)) {
            $group.Group | ForEach-Object { $_.Problems.Add('no active node: jobs service stopped on every host') }
        }
    }
    # A planned operation (host lock or manager run) is a note while it runs, and a problem once it runs too long.
    $runs = @(Get-ActiveRuns)
    foreach ($r in $all) {
        $run = $runs | Where-Object { $_.Levels -contains $r.Level } | Select-Object -First 1
        $ages = @(if ($r.Lock) { $r.LockAgeMin }; if ($run) { [int]((Get-Date) - $run.Started).TotalMinutes })
        if (-not $ages.Count) { continue }
        $minutes = ($ages | Measure-Object -Maximum).Maximum
        $what = @(if ($r.Lock) { "host lock: $($r.Lock)" }; if ($run) { "manager run $($run.RunId) $($run.Action) by $($run.Operator)" }) -join '; '
        if ($minutes -ge $BusyAlertMinutes) { $r.Problems.Add("operation in progress for $minutes min, may be stuck: $what"); continue }
        $r.Notes.Add("operation in progress ($minutes min): $what")
        foreach ($p in @($r.Problems)) { $r.Notes.Add("during operation: $p") }
        $r.Problems.Clear()
    }
    return @($all)
}

function Sync-Host {
    param([string]$HostName)
    if (Test-IsSelfMirror -HostName $HostName) { Write-Log "$HostName : master and mirror are the same folder; sync skipped"; return }
    $dest = Get-HostUnc -HostName $HostName -Path $HostPlatformPath
    $null = robocopy $master $dest /MIR /XD logs /R:2 /W:5 /NP /NFL /NDL /NJH /NJS
    if ($LASTEXITCODE -ge 8) { throw "robocopy to $dest failed with code $LASTEXITCODE." }
    $diff = Compare-Tree -Expected $masterHashes -Actual (Invoke-Command -ComputerName $HostName -ScriptBlock $hashBlock -ArgumentList $HostPlatformPath)
    if ($diff.Count) { throw "Sync to $HostName not verified: $(($diff | Select-Object -First 5) -join '; ')" }
    Invoke-Command -ComputerName $HostName -ArgumentList $HostPlatformPath, $HostTomcatRoot, $changeSource, $ChangeRef -ScriptBlock {
        param($Platform, $TomcatRoot, $Source, $Ref)
        $env:TOMCAT_CHANGE_SOURCE = $Source
        $env:TOMCAT_CHANGE_REF = $Ref
        . (Join-Path $Platform 'scripts\TomcatHost.ps1')
        Write-ChangeRecord -TomcatRoot $TomcatRoot -Level '' -Action 'sync' -Result 'SUCCESS'
    }
    Write-Log "$HostName : synced and verified ($($masterHashes.Count) files)"
}

function Invoke-HostScript {
    param([string]$HostName, [string]$Script, [hashtable]$Arguments)
    $path = Join-Path $HostPlatformPath "scripts\$Script"
    Write-Log "$HostName : $Script $(($Arguments.GetEnumerator() | Sort-Object Key | ForEach-Object { "-$($_.Key) $($_.Value)" }) -join ' ')"
    $out = Invoke-Command -ComputerName $HostName -ErrorAction Stop -InformationVariable hostInfo -ArgumentList $path, $Arguments, $changeSource, $ChangeRef -ScriptBlock {
        param($Path, $ScriptArgs, $Source, $Ref)
        $env:TOMCAT_CHANGE_SOURCE = $Source
        $env:TOMCAT_CHANGE_REF = $Ref
        $global:LASTEXITCODE = 0
        & $Path @ScriptArgs
        "EXITCODE=$global:LASTEXITCODE"
    }
    $codeLine = @($out | Where-Object { "$_" -match '^EXITCODE=' }) | Select-Object -Last 1
    $code = if ($codeLine -match '^EXITCODE=(\d*)$' -and $Matches[1]) { [int]$Matches[1] } else { 0 }
    # The host's own reason (its ERROR or FAILED line), so the RESULT block says why without opening the host log.
    $script:hostReason = if ($code -ne 0) {
        @(@($hostInfo | ForEach-Object { "$($_.MessageData)" }) + @($out | ForEach-Object { "$_" }) | Where-Object { $_ -match 'ERROR: |FAILED|Tomcat log:|Pre-check failed' } | ForEach-Object { ($_ -replace '^\d{4}-\d\d-\d\d \d\d:\d\d:\d\d ', '').Trim() } | Select-Object -Unique -Last 2) -join ' / '
    } else { '' }
    Write-Log "$HostName : $Script exit code $code (host log under $HostTomcatRoot\logs)"
    return $code
}

# Install on one host, as an operator would by hand: the installer registers the services, the passwords and the service logon
# are set, the installer builds the instances, then Configure starts them (not on a standby), checks health and enables the
# host at the web tier.
function Install-Host {
    param($LevelPlan, [string]$HostName)
    Sync-Host -HostName $HostName
    foreach ($f in @(@{ From = $ArtifactPath; To = $hostArtifact }, @{ From = $JdkZip; To = $hostJdk }) | Where-Object { $_.From }) {
        $dir = Get-HostUnc -HostName $HostName -Path (Split-Path -Parent $f.To)
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
        Copy-Item -Path $f.From -Destination $dir -Force
        Write-Log "$HostName : copied $(Split-Path -Leaf $f.From) to $($f.To)"
    }
    $installArgs = @{ Level = $LevelPlan.Name; TomcatRoot = $HostTomcatRoot }
    if ($hostArtifact) { $installArgs.TomcatZip = $hostArtifact; $installArgs.ExpectedSha256 = $ExpectedSha256 }
    if ($hostJdk) { $installArgs.JdkZip = $hostJdk; $installArgs.ExpectedJdkSha256 = $ExpectedJdkSha256 }
    $report = $reports | Where-Object { $_.Host -eq $HostName -and $_.Level -eq $LevelPlan.Name } | Select-Object -First 1
    if (@($report.MissingServices).Count -and (Invoke-HostScript -HostName $HostName -Script 'New-TomcatInstance.ps1' -Arguments $installArgs) -ne 0) {
        throw "installer (Tomcat, JDK, services) failed: $script:hostReason"
    }
    $secrets = $installSecrets[$LevelPlan.Name]
    $done = Invoke-Command -ComputerName $HostName -ErrorAction Stop -ArgumentList $HostPlatformPath, $HostTomcatRoot, $changeSource, $ChangeRef, $LevelPlan.Name, $secrets.Values, $secrets.AccountPassword -ScriptBlock {
        param($Platform, $TomcatRoot, $Source, $Ref, $Lvl, [hashtable]$Values, [securestring]$AccountPassword)
        $ErrorActionPreference = 'Stop'
        $env:TOMCAT_CHANGE_SOURCE = $Source
        $env:TOMCAT_CHANGE_REF = $Ref
        function Write-Log { param([string]$Message) Write-Host $Message }
        . (Join-Path $Platform 'scripts\TomcatHost.ps1')
        $cfg = Import-PowerShellDataFile -Path (Join-Path $Platform "servers\levels\$Lvl\level.psd1")
        $account = Get-ServiceAccount -LevelCfg $cfg
        $svcs = @($cfg.Instances | ForEach-Object { $_.Service })
        $missing = @($svcs | Where-Object { -not (Get-Service -Name $_ -ErrorAction SilentlyContinue) })
        if ($missing) { throw "$($missing -join ', ') not registered on $env:COMPUTERNAME" }
        $set = @()
        # Only names not set yet: a value already on the host is never overwritten.
        foreach ($n in @($Values.Keys)) {
            $without = @($svcs | Where-Object { -not (Get-ServiceSecret -Service $_ -Name $n) })
            if (-not $without) { continue }
            $value = (New-Object System.Management.Automation.PSCredential('x', $Values[$n])).GetNetworkCredential().Password
            foreach ($svc in $without) {
                Set-ServiceSecret -Service $svc -Name $n -Value $value
                if ((Get-ServiceSecret -Service $svc -Name $n) -cne $value) { throw "$n could not be verified in $svc" }
            }
            $value = $null
            $set += $n
            Write-ChangeRecord -TomcatRoot $TomcatRoot -Level $Lvl -Action 'secret' -Result 'SET' -Detail $n
        }
        foreach ($svc in $svcs) { Protect-RegistryKey -Path "HKLM:\SYSTEM\CurrentControlSet\Services\$svc" -ReadOnly $account }
        # Install targets are stopped services: set the logon on every one when a password was typed (a retry after a wrong
        # password must replace it even though the account name is already right), else only where the account differs.
        $logonTargets = @(Get-CimInstance -ClassName Win32_Service | Where-Object { $svcs -contains $_.Name -and ($AccountPassword -or (Get-AccountSid $_.StartName) -ne (Get-AccountSid $account)) })
        [void](Grant-ServiceLogonRight -Account $account)
        if ($logonTargets) {
            $password = if ($AccountPassword) { (New-Object System.Management.Automation.PSCredential('x', $AccountPassword)).GetNetworkCredential().Password } else { '' }
            foreach ($s in $logonTargets) {
                if ($s.State -ne 'Stopped') { continue }
                $r = Invoke-CimMethod -InputObject $s -MethodName Change -Arguments @{ StartName = $account; StartPassword = $password }
                if ($r.ReturnValue -ne 0) { throw "Setting the logon of $($s.Name) to $account failed with code $($r.ReturnValue) (1069: wrong password or no 'Log on as a service' right)." }
            }
            $password = $null
            $set += "service logon $account"
        }
        if ($set) { $set -join ', ' } else { 'nothing to set' }
    }
    Write-Log "$HostName : passwords set (values not logged): $done"
    if ((Invoke-HostScript -HostName $HostName -Script 'New-TomcatInstance.ps1' -Arguments $installArgs) -ne 0) { throw "installer (build) failed: $script:hostReason" }
    if ((Invoke-HostScript -HostName $HostName -Script 'Update-TomcatConfig.ps1' -Arguments @{ Level = $LevelPlan.Name; TomcatRoot = $HostTomcatRoot; NonInteractive = $true }) -ne 0) { throw "start and health check failed: $script:hostReason" }
    Write-Log "$HostName : installed, started and healthy"
}

function Get-HostOrder {
    param($LevelPlan, $Reports)
    if ($LevelPlan.Cfg.Ha -ne 'active-passive') { return $LevelPlan.Hosts }
    # Passive (stopped) hosts first, so the active host is changed last.
    $LevelPlan.Hosts | Sort-Object {
        $hostName = $_
        ($Reports | Where-Object { $_.Host -eq $hostName -and $_.Level -eq $LevelPlan.Name } | Select-Object -First 1).Running
    }
}

# --- Security report (read-only) -------------------------------------------------------------------
function Test-IPv4InList {
    param([string]$Address, [string[]]$List)
    $ip = [BitConverter]::ToUInt32(([Net.IPAddress]::Parse($Address).GetAddressBytes()[3..0]), 0)
    foreach ($entry in @($List | Where-Object { $_ -match '^\d{1,3}(\.\d{1,3}){3}(/\d{1,2})?$' })) {
        $net, $bits = $entry -split '/'
        $bits = if ($bits) { [int]$bits } else { 32 }
        $mask = if ($bits -eq 0) { [uint32]0 } else { [uint32]([math]::Pow(2, 32) - [math]::Pow(2, 32 - $bits)) }
        $n = [BitConverter]::ToUInt32(([Net.IPAddress]::Parse($net).GetAddressBytes()[3..0]), 0)
        if (($ip -band $mask) -eq ($n -band $mask)) { return $true }
    }
    $false
}

# Connects from this manager to every Tomcat port of a host that the manager is not allowed to reach; one row per instance.
function Test-PortExposure {
    param($LevelPlan, [string]$HostName)
    $access = Import-PowerShellDataFile -Path $(if (Test-Path (Join-Path $master "servers\levels\$($LevelPlan.Name)\manager-access.psd1")) { Join-Path $master "servers\levels\$($LevelPlan.Name)\manager-access.psd1" } else { Join-Path $master 'servers\master\manager-access.psd1' })
    $mine = @(Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue | Where-Object { $_.IPAddress -notmatch '^(127\.|169\.254\.)' } | ForEach-Object IPAddress)
    $cfg = $LevelPlan.Cfg
    foreach ($inst in $cfg.Instances) {
        $open = @(); $tested = @()
        foreach ($p in @(
                @{ Kind = 'HTTP'; Port = $inst.Port; Allowed = @(@($access.AllowedAddresses) + @($cfg.HttpAllowedFrom)) }
                @{ Kind = 'HTTPS'; Port = $inst.HttpsPort; Allowed = @($cfg.HttpsAllowedFrom) }
                @{ Kind = 'AJP'; Port = $inst.AjpPort; Allowed = @($cfg.AjpAllowedFrom) }
                @{ Kind = 'JMX'; Port = $inst.JmxPort; Allowed = @($access.JmxAllowedFrom) }) | Where-Object { [int]$_.Port -gt 0 }) {
            if (@($mine | Where-Object { Test-IPv4InList -Address $_ -List $p.Allowed }).Count) { continue }
            $tested += "$($p.Kind) $($p.Port)"
            $client = New-Object Net.Sockets.TcpClient
            try { if ($client.ConnectAsync($HostName, [int]$p.Port).Wait(3000) -and $client.Connected) { $open += "$($p.Kind) $($p.Port)" } } catch { $null = $_ } finally { $client.Close() }
        }
        if (-not $tested) { continue }
        [pscustomobject]@{ Host = $HostName.ToUpper(); Level = $LevelPlan.Name; Scope = "app ($($inst.Service))"; Area = 'Network'; Control = 'Ports closed to addresses not on the allow-list (live test from the manager)'
            Result = $(if ($open) { 'FAIL' } else { 'PASS' })
            Detail = $(if ($open) { "This manager ($($mine -join ', ')) is not on the allow-list but reached $($open -join ', '). Inbound filtering is not enforced on the host: check that Windows Firewall is really filtering (no third-party firewall management overriding it) and that no other rule opens these ports" } else { "Closed to this manager: $($tested -join ', ')" })
            PciDss = '1.3' }
    }
}

if ($Action -eq 'SecurityReport') {
    $checkScript = Join-Path $HostPlatformPath 'scripts\Test-TomcatSecurity.ps1'
    $rows = foreach ($lp in $plan) {
        foreach ($h in $lp.Hosts) {
            try {
                Invoke-Command -ComputerName $h -ErrorAction Stop -ArgumentList $checkScript, $lp.Name, $HostTomcatRoot -ScriptBlock {
                    param($Path, $Lvl, $Root)
                    & $Path -Level $Lvl -TomcatRoot $Root -PassThru
                } | Select-Object Host, Level, Scope, Area, Control, Result, Detail, PciDss
                Write-Log "$h : security check done"
            }
            catch {
                Write-Log "$h : security check failed: $($_.Exception.Message)"
                [pscustomobject]@{ Host = $h; Level = $lp.Name; Scope = 'host'; Area = 'Report'; Control = 'Security check ran'; Result = 'FAIL'; Detail = "$($_.Exception.Message -replace '\s+', ' ') (Sync the host first if the script is missing)"; PciDss = '' }
            }
            # Live test from the network: a port this manager is not on the allow-list of must not answer it. The rule checks on
            # the host only read the configuration; this finds a firewall that is on but not enforced (or managed by other software).
            if ($h -ne $env:COMPUTERNAME) { Test-PortExposure -LevelPlan $lp -HostName $h }
        }
    }
    $rows = @($rows)
    $fails = @($rows | Where-Object Result -eq 'FAIL').Count
    $warns = @($rows | Where-Object Result -eq 'WARN').Count
    $csv = Join-Path $LogRoot "security-$runId.csv"
    $html = Join-Path $LogRoot "security-$runId.html"
    $rows | Export-Csv -Path $csv -NoTypeInformation
    $title = "Tomcat security report - $(@($plan | ForEach-Object Name) -join ', ')"
    ConvertTo-SecurityReportHtml -Rows $rows -Title $title | Set-Content -Path $html -Encoding UTF8
    $rows | Where-Object { $_.Result -in 'FAIL', 'WARN' } | Format-Table Host, Scope, Control, Result, Detail -AutoSize -Wrap | Out-String -Width 250 | Write-Host
    $regions = (@($plan | ForEach-Object { $_.Cfg.Region } | Select-Object -Unique) -join ',')
    $perHost = $rows | Group-Object Host | ForEach-Object { '  {0,-16} {1} FAIL, {2} WARN' -f $_.Name, @($_.Group | Where-Object Result -eq 'FAIL').Count, @($_.Group | Where-Object Result -eq 'WARN').Count }
    Send-Notification -Subject "[Tomcat $regions] Security report - $fails FAIL, $warns WARN" -ExtraTo @($plan | ForEach-Object { $_.Cfg.NotifyTo }) -Attachments $html, $csv `
        -Body ((@("$title", "Run $runId on $env:COMPUTERNAME by $operator, $(Get-Date -Format 'yyyy-MM-dd HH:mm')", "$($rows.Count) controls: $fails FAIL, $warns WARN", '', 'Per host:') + $perHost + @('', 'Details in the attached HTML and CSV.')) -join "`r`n")
    Write-Log "Security report: $($rows.Count) controls, $fails FAIL, $warns WARN. Files: $html, $csv"
    Write-Result -Result $(if ($fails) { 'PROBLEMS' } else { 'OK' }) -Summary "Security report: $($rows.Count) controls, $fails FAIL, $warns WARN" -Next $(if ($fails) { "Open $html and fix the FAIL rows" })
    exit $(if ($fails) { 1 } else { 0 })
}

# --- Set one password on every host of the cluster --------------------------------------------------
if ($Action -eq 'SetSecret') {
    $skipped = @()
    $secretSetOn = 0
    $others = @(Get-ActiveRuns)
    if ($others) { $others | ForEach-Object { Write-Log "BLOCKED: run $($_.RunId) ($($_.Action) by $($_.Operator)) is still running on this manager." }; Write-Result -Result BLOCKED -Summary 'another run is in progress on this manager; nothing was changed' -Next 'Wait for it to finish, then run this again'; exit 1 }
    $unreachable = @(foreach ($lp in $plan) { foreach ($h in $lp.Hosts) { try { Test-WSMan -ComputerName $h -ErrorAction Stop | Out-Null } catch { [pscustomobject]@{ Level = $lp.Name; Host = $h; Reason = 'unreachable over WinRM' } } } })
    if ($unreachable) {
        $skipped = $unreachable
        foreach ($s in $skipped) { Write-Log "SKIPPED: $($s.Host) ($($s.Level)): $($s.Reason). The run continues on the other hosts." }
        foreach ($lp in $plan) { $out = @($skipped | Where-Object Level -eq $lp.Name | ForEach-Object Host); $lp.Hosts = @($lp.Hosts | Where-Object { $out -notcontains $_ }) }
        $plan = @($plan | Where-Object { @($_.Hosts).Count })
        if (-not $plan) { Write-Result -Result BLOCKED -Summary "no host reachable; nothing was changed" -Next 'Make the hosts reachable (WinRM), or set the password on each host with Set-TomcatSecret.ps1'; exit 1 }
    }

    Write-Host "`nSet $Name on: $(($plan | ForEach-Object { "$($_.Name) [$($_.Hosts -join ', ')]" }) -join '; ')"
    foreach ($s in $skipped) { Write-Host "SKIPPED (not changed by this run): $($s.Host) ($($s.Level)): $($s.Reason)" -ForegroundColor Yellow }
    Confirm-Run
    $secure = Read-Host "$Name (hidden)" -AsSecureString
    $again = Read-Host 'Type it again' -AsSecureString
    $typed = foreach ($s in $secure, $again) { (New-Object System.Management.Automation.PSCredential('x', $s)).GetNetworkCredential().Password }
    $same = $typed[0] -and ($typed[0] -ceq $typed[1])
    $length = $typed[0].Length
    $typed = $null; $again = $null
    if (-not $same) { Write-Log 'Empty value, or the two values differ. Nothing was changed.'; Write-Result -Result CANCELLED -Summary 'empty value, or the two values differ; nothing was changed' -Next 'Run it again and type the same value twice'; exit 1 }

    New-Item -ItemType Directory -Force -Path $runDir | Out-Null
    $runMarker = Join-Path $runDir "$runId.run"
    Set-Content -Path $runMarker -Value ('{0}|{1}|{2}|{3}|{4}|{5}' -f $PID, (Get-Process -Id $PID).StartTime.ToString('s'), $operator, $Action, (@($plan | ForEach-Object Name) -join ','), (Get-Date -Format 's'))
    foreach ($lp in $plan) {
        foreach ($h in $lp.Hosts) {
            try {
                # The SecureString travels encrypted with the remoting session key; the host stores it as Set-TomcatSecret.ps1 does.
                $services = Invoke-Command -ComputerName $h -ErrorAction Stop -ArgumentList $HostPlatformPath, $HostTomcatRoot, $changeSource, $ChangeRef, $lp.Name, $Name, $secure -ScriptBlock {
                    param($Platform, $TomcatRoot, $Source, $Ref, $Lvl, $SecretName, $Secure)
                    $ErrorActionPreference = 'Stop'
                    $env:TOMCAT_CHANGE_SOURCE = $Source
                    $env:TOMCAT_CHANGE_REF = $Ref
                    . (Join-Path $Platform 'scripts\TomcatHost.ps1')
                    $cfg = Import-PowerShellDataFile -Path (Join-Path $Platform "servers\levels\$Lvl\level.psd1")
                    $account = "$($cfg.ServiceAccount)".Trim()
                    if (-not $account) { throw "Level $Lvl has no ServiceAccount in its level.psd1" }
                    $svcs = @($cfg.Instances | ForEach-Object { $_.Service })
                    $missing = @($svcs | Where-Object { -not (Get-Service -Name $_ -ErrorAction SilentlyContinue) })
                    if ($missing) { return 'NOT-INSTALLED' }
                    $value = (New-Object System.Management.Automation.PSCredential('x', $Secure)).GetNetworkCredential().Password
                    foreach ($svc in $svcs) {
                        Set-ServiceSecret -Service $svc -Name $SecretName -Value $value
                        Protect-RegistryKey -Path "HKLM:\SYSTEM\CurrentControlSet\Services\$svc" -ReadOnly $account
                        if ((Get-ServiceSecret -Service $svc -Name $SecretName) -cne $value) { throw "$SecretName could not be verified in $svc" }
                    }
                    $value = $null
                    Write-ChangeRecord -TomcatRoot $TomcatRoot -Level $Lvl -Action 'secret' -Result 'SET' -Detail $SecretName
                    $svcs -join ', '
                }
                if ($services -eq 'NOT-INSTALLED') {
                    $why = 'Tomcat not installed yet; nothing set (Install copies the passwords from an installed host)'
                    Write-Log "SKIPPED: $h ($($lp.Name)): $why"
                    $skipped = @($skipped) + [pscustomobject]@{ Level = $lp.Name; Host = $h; Reason = $why }
                    Add-ClusterHistory $lp.Name $h 'SKIPPED' $why
                    continue
                }
                Write-Log "$h : $Name set in $services ($length characters)"
                Add-ClusterHistory $lp.Name $h 'SUCCESS' $Name
                $secretSetOn++
            }
            catch {
                Write-Log "FAILED on $h : $($_.Exception.Message). Stopping; run again to set it on the remaining hosts."
                Add-ClusterHistory $lp.Name $h 'FAILED' $_.Exception.Message
                $secure = $null
                Exit-Run 1
            }
        }
    }
    $secure = $null
    if (-not $secretSetOn) {
        if ($runMarker) { Remove-Item -Path $runMarker -Force -ErrorAction SilentlyContinue }
        Write-Result -Result BLOCKED -Summary "$Name was set on no host: none of the hosts has Tomcat installed yet; nothing was changed" -Next 'Install Tomcat first (-Action Install); it asks for the passwords of a new cluster'
        exit 1
    }
    Write-Log "Run $runId complete: $Name set. Tomcat uses the new value after the next Restart (or Configure)."
    # The JMX, keystore and trust store passwords are written into files by the installer, so they need Configure.
    $apply = if ($Name -in 'TC_JMX_PASSWORD', 'TC_KEYSTORE_PASSWORD', 'TC_TRUSTSTORE_PASSWORD') { 'Configure' } else { 'Restart' }
    $script:successNext = @("Apply it: $(& $commandWith @{ Action = $apply; Name = $null; Level = (@($plan | ForEach-Object Name) -join ',') })")
    Exit-Run 0
}

# --- Master snapshot and pre-flight ---------------------------------------------------------------
$masterHashes = & $hashBlock $master
Write-Log "Master snapshot: $($masterHashes.Count) files"

$reports = @(Get-Reports)
$reports | Format-Table Level, Host, Reachable, Tomcat, Java, Drift, Services, Apps, @{ n = 'Problems'; e = { $_.Problems -join ' | ' } }, @{ n = 'Notes'; e = { $_.Notes -join ' | ' } } -AutoSize -Wrap | Out-String -Width 300 | Write-Host
$reports | Select-Object Level, Host, Reachable, Tomcat, Java, Drift, Lock, Services, Apps, @{ n = 'Problems'; e = { $_.Problems -join ' | ' } }, @{ n = 'Notes'; e = { $_.Notes -join ' | ' } } |
    Export-Csv -Path (Join-Path $LogRoot "status-$runId.csv") -NoTypeInformation

if ($Action -eq 'Status') {
    $bad = @($reports | Where-Object { $_.Problems.Count })
    foreach ($r in $reports) { Add-ClusterHistory $r.Level $r.Host $(if ($r.Problems.Count) { 'PROBLEM' } else { 'OK' }) ($r.Problems -join ' | ') }
    Write-Log "Status: $($reports.Count) host(s), $($bad.Count) with problems. Report: $(Join-Path $LogRoot "status-$runId.csv")"
    if ($bad.Count) { Write-Result -Result PROBLEMS -Summary "$($bad.Count) of $($reports.Count) host(s) have problems: $(@($bad | ForEach-Object Host) -join ', ')" -Next 'Read the Problems column above' }
    else { Write-Result -Result OK -Summary "all $($reports.Count) host(s) healthy, no problems" }
    exit $(if ($bad.Count) { 1 } else { 0 })
}

# Deploy / AppRollback with -Level all: the cluster(s) where the app is declared (apps.psd1) or deployed. A new app on a manager
# with one cluster goes there; with several, the first deploy names the cluster.
if ($findAppLevel) {
    $withApp = @($plan | Where-Object {
        $lp = $_
        @($lp.Apps | Where-Object { $_.Name -eq $App }).Count -or
        @($reports | Where-Object { $_.Level -eq $lp.Name } | ForEach-Object { $_.AppHashes } | Where-Object { $_.Name -eq $App -and $_.Hash -ne 'missing' }).Count
    } | ForEach-Object Name)
    if (-not $withApp -and $Action -eq 'Deploy' -and @($plan).Count -eq 1) { $withApp = @($plan[0].Name) }
    if (-not $withApp) {
        $names = @($plan | ForEach-Object Name)
        # Undeploy of an app that is already gone has nothing left to do: that is the wanted state, not an error.
        if ($Action -eq 'Undeploy') {
            Write-Log "$App is not deployed in any cluster of this manager"
            Write-Result -Result OK -Summary "Undeploy: $App is not deployed in $($names -join ', '); nothing to remove"
            exit 0
        }
        Write-Log "BLOCKED: $App is in no cluster yet"
        Write-Result -Result BLOCKED -Summary $(if ($Action -eq 'Deploy') { "Deploy not started: $App is new, and this manager has several clusters; nothing was changed" } else { "$Action not started: $App runs in no cluster of this manager; nothing was changed" }) -Next $(if ($Action -eq 'Deploy') { @(
            'For the first deploy of a new app, name its cluster. Fill in and run:',
            "  `$cluster = ''   # REQUIRED: the cluster for $App, one of: $($names -join ', ')",
            "  if (-not `$cluster) { throw 'Fill in the REQUIRED value first.' }",
            "  $(& $commandWith @{ Level = '$cluster' })") } else { "Nothing to roll back: $App runs in no cluster of this manager ($($names -join ', '))" })
        exit 1
    }
    foreach ($lp in @($plan | Where-Object { $withApp -notcontains $_.Name })) { Write-Log "$($lp.Name) does not run $App; not changed" }
    Write-Log "$App is in cluster(s) $($withApp -join ', ')"
    $plan = @($plan | Where-Object { $withApp -contains $_.Name })
    $reports = @($reports | Where-Object { $withApp -contains $_.Level })
    if ($Instance) { foreach ($lp in $plan) { if (-not ($lp.Cfg.Instances | Where-Object { $_.Name -eq $Instance })) { throw "Instance '$Instance' is not in level $($lp.Name)." } } }
    Assert-ChangeRef
}

$others = @(Get-ActiveRuns)
if ($others) {
    $others | ForEach-Object { Write-Log "BLOCKED: run $($_.RunId) ($($_.Action) on $($_.Levels -join ',') by $($_.Operator), started $($_.Started)) is still running on this manager. One change run at a time. If that run is dead, delete $($_.File)." }
    Write-Result -Result BLOCKED -Summary 'another run is in progress on this manager; nothing was changed' -Next 'Wait for it to finish, then run this again'
    exit 1
}

$pending = @(Get-PendingChanges)
$script:changeText = @(Format-Changes -Changes $pending)
Write-Host "`nChanges this run applies to the hosts (master files that differ from the hosts):"
if ($script:changeText) { $script:changeText | ForEach-Object { Write-Host "  $_" -ForegroundColor Cyan } } else { Write-Host '  none: master and hosts already match' }
$script:changeText | ForEach-Object { Add-Content -Path $logFile -Value "  $_" }

# A trusted certificate disappears silently at the next trust store build; only a named removal is accepted.
$trustAdded = @($pending | Where-Object { $_.Change -ne 'REMOVED' -and $_.File -match '\\trusted-certs\\' } | ForEach-Object { [IO.Path]::GetFileNameWithoutExtension($_.File) })
$trustRemoved = @($pending | Where-Object { $_.Change -eq 'REMOVED' -and $_.File -match '\\trusted-certs\\' } | ForEach-Object { [IO.Path]::GetFileNameWithoutExtension($_.File) } | Where-Object { $trustAdded -notcontains $_ } | Select-Object -Unique)
$trustUnnamed = @($trustRemoved | Where-Object { $RemoveTrust -notcontains $_ })
if ($trustUnnamed) {
    Write-Log "BLOCKED: trusted certificate(s) would be removed: $($trustUnnamed -join ', ')"
    Write-Result -Result BLOCKED -Summary "$Action not started; nothing was changed" -Next @("Trusted certificate(s) $($trustUnnamed -join ', ') are no longer in a trusted-certs folder on the master; apps calling those services would fail", "If that is a mistake: put the file(s) back ($MasterBackupRoot, or your configuration backup) and run again", "If it is intended: run the same command again with -RemoveTrust $($trustUnnamed -join ',')")
    exit 1
}
if ($trustRemoved) { Write-Log "Trusted certificate(s) removed on purpose (-RemoveTrust): $($trustRemoved -join ', ')" }

# Hosts that cannot take part (unreachable, or Tomcat not installed yet) are skipped; the run goes on with the other hosts.
# Install skips unreachable hosts only: the hosts without Tomcat are the ones it installs.
$skipped = @(if ($Action -in 'Sync', 'Install', 'Configure', 'Restart', 'Patch', 'Rollback', 'Deploy', 'AppRollback', 'Undeploy') {
    foreach ($r in $reports) {
        $why = if (-not $r.Reachable) { "unreachable ($(@($r.Problems)[0]))" }
               elseif ($r.NotInstalled -and $Action -notin 'Sync', 'Install') { "Tomcat not installed yet ($($r.Services))" }
        if ($why) { [pscustomobject]@{ Level = $r.Level; Host = $r.Host; Reason = $why } }
    }
})
$installedReports = @($reports | Where-Object { $_.Reachable -and -not $_.InstallNeeded })
if ($skipped) {
    foreach ($s in $skipped) { Write-Log "SKIPPED: $($s.Host) ($($s.Level)): $($s.Reason). The run continues on the other hosts." }
    foreach ($lp in $plan) {
        $out = @($skipped | Where-Object Level -eq $lp.Name | ForEach-Object Host)
        $lp.Hosts = @($lp.Hosts | Where-Object { $out -notcontains $_ })
    }
    $reports = @($reports | Where-Object { $r = $_; -not ($skipped | Where-Object { $_.Level -eq $r.Level -and $_.Host -eq $r.Host }) })
    $empty = @($plan | Where-Object { -not @($_.Hosts).Count } | ForEach-Object Name)
    if ($empty) {
        Write-Log "BLOCKED: no available host in $($empty -join ', ')"
        $notInstalledHosts = @($skipped | Where-Object { $_.Reason -like 'Tomcat not installed*' } | ForEach-Object Host)
        Write-Result -Result BLOCKED -Summary "$Action not started: no host of $($empty -join ', ') is available; nothing was changed" -Next (@($skipped | ForEach-Object { "$($_.Host): $($_.Reason)" }) + @(if ($notInstalledHosts) { Get-InstallHint -HostName $notInstalledHosts }) + 'Make unreachable hosts reachable (WinRM), then run this command again')
        exit 1
    }
}

# Install: only the hosts that need it: not built yet, or built but never started (an Install that stopped at the start).
# Running hosts are left alone (a new instance there needs its passwords, then Configure).
if ($Action -eq 'Install') {
    $running = @($reports | Where-Object { $_.InstallNeeded -and $_.Busy })
    foreach ($r in @($reports | Where-Object { -not $_.InstallNeeded -and -not $_.NotStarted })) { Write-Log "$($r.Host) ($($r.Level)): already installed; nothing to do" }
    foreach ($r in @($reports | Where-Object NotStarted)) { Write-Log "$($r.Host) ($($r.Level)): built but not running ($($r.Services)); Install finishes it (passwords, logon, build, start)" }
    foreach ($r in $running) { Write-Log "$($r.Host) ($($r.Level)): already runs Tomcat; not changed. For its new instance(s): SetSecret, then Configure" }
    $reports = @($reports | Where-Object { ($_.InstallNeeded -or $_.NotStarted) -and -not $_.Busy })
    foreach ($lp in $plan) { $lp.Hosts = @($lp.Hosts | Where-Object { $h = $_; $reports | Where-Object { $_.Level -eq $lp.Name -and $_.Host -eq $h } }) }
    $plan = @($plan | Where-Object { @($_.Hosts).Count })
    if (-not $plan) {
        $next = @(@($skipped | ForEach-Object { "$($_.Host): $($_.Reason)" }) + @($running | ForEach-Object { "$($_.Host): already runs Tomcat; for its new instance(s) set the passwords (SetSecret), then Configure" }))
        Write-Result -Result $(if ($next) { 'PROBLEMS' } else { 'OK' }) -Summary "Install: no host to install in $($levelNames -join ', '); nothing was changed" -Next $(if ($next) { $next } else { "Every host is installed. Check them: .\scripts\Invoke-Cluster.ps1 -Level $($levelNames -join ',') -Action Status" })
        exit $(if ($next) { 1 } else { 0 })
    }
    $noTomcat = @($reports | Where-Object { -not $_.Tomcat } | ForEach-Object Host)
    if ($noTomcat -and -not $ArtifactPath) {
        Write-Log "BLOCKED: no Tomcat zip given for $($noTomcat -join ', ')"
        Write-Result -Result BLOCKED -Summary "Install not started: $($noTomcat -join ', ') have no Tomcat yet and no Tomcat zip was given; nothing was changed" -Next (Get-InstallHint -HostName $null)
        exit 1
    }
    # A domain GPO that sets 'Log on as a service' replaces the local grant at its next refresh: warn before any host is changed.
    # Not a block: the right the installer grants works until that refresh, and the GPO may also be scoped differently.
    $logonCheck = [scriptblock]::Create(((@('Get-AccountSid', 'Grant-ServiceLogonRight', 'Get-ServiceLogonProblem') | ForEach-Object { "function $_ {`n$((Get-Item "function:$_").Definition)`n}" }) -join "`n") + "`nGet-ServiceLogonProblem -Account `$args[0]")
    $logonWarnings = @(foreach ($lp in $plan) {
        $account = Get-ServiceAccount -LevelCfg $lp.Cfg
        foreach ($h in $lp.Hosts) {
            $why = "$(Invoke-Command -ComputerName $h -ScriptBlock $logonCheck -ArgumentList $account -ErrorAction SilentlyContinue)"
            if ($why -like 'the domain GPO*') { "${h}: $why" }
        }
    })
    $logonWarnings | ForEach-Object { Write-Log "WARN: $_" }
}

$blockers = foreach ($r in $reports) {
    if (-not $r.Reachable) { "$($r.Host): unreachable" }
    if ($r.Lock) { "$($r.Host): busy ($($r.Lock))" }
    $r.Problems | Where-Object { $_ -like 'STANDBY server has app(s) deployed*' } | ForEach-Object { "$($r.Host): $_" }
    if ($Action -notin 'Sync', 'Install', 'Decommission' -and -not $AllowUnhealthy) {
        $r.Problems | Where-Object { $_ -match 'health|not installed| is (Stopped|Paused)|no active node' } | ForEach-Object { "$($r.Host): $_" }
    }
}
if ($blockers) {
    $blockers | ForEach-Object { Write-Log "BLOCKED: $_" }
    Write-Log 'Nothing was changed. Fix the hosts above, or use -OnlyHosts / -AllowUnhealthy.'
    $script:runResults.AddRange([string[]]@($blockers | ForEach-Object { "BLOCKED: $_" }))
    Send-RunNotification -Outcome 'BLOCKED (nothing changed)'
    $repairable = @($blockers | Where-Object { $_ -match 'health| is (Stopped|Paused)|no active node' })
    $notInstalled = @($blockers | Where-Object { $_ -match 'not installed' } | ForEach-Object { ($_ -split ':', 2)[0] } | Select-Object -Unique)
    $next = @($blockers | Select-Object -Unique)
    if ($notInstalled) {
        $blockedHosts = @($blockers | ForEach-Object { ($_ -split ':', 2)[0] } | Select-Object -Unique)
        $ready = @($plan | ForEach-Object { $_.Hosts } | Select-Object -Unique | Where-Object { $blockedHosts -notcontains $_ })
        $next += "Install Tomcat on $($notInstalled -join ', ') first, then run this command again."
        $next += Get-InstallHint -HostName $notInstalled
        if ($ready -and $Action -in 'Deploy', 'AppRollback', 'Restart', 'Configure') { $next += "Or now, only on the host(s) that are ready: $(& $commandWith @{ OnlyHosts = $ready })" }
    }
    if ($repairable -and $Action -eq 'Configure') { $next += 'Configure can repair a stopped or unhealthy server: run the same command again with -AllowUnhealthy' }
    elseif ($repairable) { $next += "Bring the server back first: $(& $commandWith @{ Action = 'Configure'; AllowUnhealthy = $true; App = $null; ArtifactPath = $null; ExpectedSha256 = $null; Version = $null; OnlyHosts = $null }), then run this $Action again" }
    Write-Result -Result BLOCKED -Summary "$Action not started; nothing was changed" -Next $next
    exit 1
}

# Install: the passwords every host of a cluster shares (same values on all hosts; the AJP secret must match the web servers).
# Copied from a host of the cluster that is already installed; asked once (hidden) when there is none.
$installSecrets = @{}
if ($Action -eq 'Install') {
    foreach ($lp in $plan) {
        $needed = @(Get-RequiredSecrets -LevelDir (Join-Path $master "servers\levels\$($lp.Name)") -LevelCfg $lp.Cfg)
        # Read-only source: an installed host of this run, else any other server of the cluster (one left out by -OnlyHosts).
        $candidates = @(@($installedReports | Where-Object Level -eq $lp.Name | ForEach-Object Host) + @($lp.Cfg.Servers | Where-Object { $lp.Hosts -notcontains $_ }) | Select-Object -Unique)
        $source = $null
        $values = @{}
        foreach ($candidate in $candidates) {
            $found = try {
                Invoke-Command -ComputerName $candidate -ErrorAction Stop -ArgumentList @($lp.Cfg.Instances | ForEach-Object { $_.Service }), $needed -ScriptBlock {
                    param($Services, $Names)
                    $out = @{}
                    $envLines = @((Get-ItemProperty -Path "HKLM:\SYSTEM\CurrentControlSet\Services\$($Services[0])" -ErrorAction SilentlyContinue).Environment)
                    foreach ($n in $Names) {
                        $line = $envLines | Where-Object { $_ -like "$n=*" } | Select-Object -First 1
                        if ($line -and ($line -split '=', 2)[1]) { $out[$n] = ConvertTo-SecureString -String ($line -split '=', 2)[1] -AsPlainText -Force }
                    }
                    $out
                }
            }
            catch { Write-Log "WARN: could not read the passwords of $($lp.Name) from ${candidate}: $($_.Exception.Message)"; $null }
            # A host with every password wins; a partial one is kept only if no candidate is complete.
            if ($found -and $found.Count -gt $values.Count) { $values = $found; $source = $candidate }
            if ($values.Count -ge @($needed).Count) { break }
        }
        $account = Get-ServiceAccount -LevelCfg $lp.Cfg
        $installSecrets[$lp.Name] = [pscustomobject]@{
            Values = $values; Source = $source; Ask = @($needed | Where-Object { -not $values.ContainsKey($_) })
            Account = $account; AccountPassword = $null
            AskAccount = -not ($account -match '^(NT AUTHORITY|NT SERVICE)\\' -or $account -eq 'LocalSystem' -or $account.EndsWith('$'))
        }
    }
}

if (-not $Force) {
    $scope = if (@('Deploy', 'AppRollback') -contains $Action -and $OnlyHosts) { ' (CANARY: only the hosts listed)' } else { '' }
    Write-Host "`n$Action$(if ($App) { " $App" })$scope on: $(($plan | ForEach-Object { "$($_.Name) [$($_.Hosts -join ', ')]" }) -join '; ')"
    foreach ($s in $skipped) { Write-Host "SKIPPED (not changed by this run): $($s.Host) ($($s.Level)): $($s.Reason)" -ForegroundColor Yellow }
    foreach ($k in $installSecrets.Keys) {
        $i = $installSecrets[$k]
        if ($i.Values.Count) { Write-Host "Passwords for ${k} copied from $($i.Source): $(@($i.Values.Keys | Sort-Object) -join ', ')" }
        if ($i.Ask) { Write-Host "Passwords for $k you will be asked for (no installed host to copy them from): $($i.Ask -join ', ')" }
        if ($i.AskAccount) { Write-Host "Password of the service account $($i.Account) will be asked (sets the service logon; checked against the domain; not stored)" }
    }
    foreach ($w in @($logonWarnings | Where-Object { $_ })) { Write-Host "WARNING: $w. If the service stops starting after a policy refresh, that is the cause." -ForegroundColor Yellow }
    Confirm-Run
}
foreach ($k in @($installSecrets.Keys)) {
    $i = $installSecrets[$k]
    foreach ($n in $i.Ask) { $i.Values[$n] = Read-TypedSecret -Prompt "$n for $k" }
    if ($i.AskAccount) {
        # Windows accepts any password when the logon is set and only the start fails, so check it now, before any change.
        for ($try = 1; $try -le 3; $try++) {
            $i.AccountPassword = Read-TypedSecret -Prompt "Password of $($i.Account)"
            $valid = Test-AccountPassword -Account $i.Account -Password $i.AccountPassword
            if ($valid -ne $false) {
                Write-Log "Password of $($i.Account) $(if ($valid) { 'checked against the domain: correct' } else { 'could not be checked against the domain; used as typed' })"
                break
            }
            Write-Host "The domain rejects this password for $($i.Account) (wrong password, or the account is locked or disabled)." -ForegroundColor Yellow
            if ($try -eq 3) {
                Write-Log "The domain rejected the password of $($i.Account) 3 times. Nothing was changed."
                Write-Result -Result CANCELLED -Summary "the password of $($i.Account) was rejected by the domain; nothing was changed" -Next "Check the account's password (and that it is not locked or disabled), then run the same command again"
                exit 1
            }
        }
    }
}
foreach ($s in $skipped) { Add-ClusterHistory $s.Level $s.Host 'SKIPPED' $s.Reason }

# Record of this run's changes: one CSV row per file on the manager (kept, not rotated), the full text per run, and a copy on each host.
if ($script:changeText) {
    $changesFile = Join-Path $LogRoot "changes-$runId.txt"
    $header = @("Run $runId  $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')  operator $operator  manager $env:COMPUTERNAME", "Action $Action$(if ($App) { " $App" })  change $(if ($ChangeRef) { $ChangeRef } else { 'none (staging)' })  clusters $(@($plan | ForEach-Object Name) -join ', ')", '')
    Set-Content -Path $changesFile -Value ($header + $script:changeText) -Encoding UTF8
    foreach ($c in $pending) {
        [pscustomobject]@{
            Time = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'; RunId = $runId; Operator = $operator; ChangeRef = $ChangeRef; Action = $Action
            Clusters = (@($plan | ForEach-Object Name) -join ','); Change = $c.Change; File = $c.File; Hosts = (($c.Hosts | Select-Object -Unique) -join ','); Detail = ($c.Lines -join ' | ')
        } | Export-Csv -Path (Join-Path $LogRoot 'change-log.csv') -Append -NoTypeInformation -Encoding UTF8
    }
    Write-Log "Changes recorded: $changesFile and $(Join-Path $LogRoot 'change-log.csv')"
}

function Copy-ChangeRecord {
    param([string]$HostName)
    if (-not $changesFile) { return }
    try {
        $dir = Get-HostUnc -HostName $HostName -Path (Join-Path $HostTomcatRoot 'logs\changes')
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
        Copy-Item -Path $changesFile -Destination $dir -Force
    }
    catch { Write-Log "WARN: could not copy the change record to $HostName : $($_.Exception.Message)" }
}

Backup-Master
New-Item -ItemType Directory -Force -Path $runDir | Out-Null
$runMarker = Join-Path $runDir "$runId.run"
Set-Content -Path $runMarker -Value ('{0}|{1}|{2}|{3}|{4}|{5}' -f $PID, (Get-Process -Id $PID).StartTime.ToString('s'), $operator, $Action, (@($plan | ForEach-Object Name) -join ','), (Get-Date -Format 's'))

# Patch, Rollback, Deploy, AppRollback: every host is synced, staged, and pre-checked before any host is changed.
$hostArtifact = $null
if ($ArtifactPath) {
    $hash = (Get-FileHash -Algorithm SHA256 -Path $ArtifactPath).Hash
    if ($ExpectedSha256 -and $hash -ne $ExpectedSha256) { throw "Artifact SHA256 mismatch on the manager (got $hash)." }
    $ExpectedSha256 = $hash
    $sub = if ($Action -eq 'Deploy') { 'artifacts\apps' } else { 'artifacts' }
    $hostArtifact = Join-Path $HostTomcatRoot "$sub\$(Split-Path -Leaf $ArtifactPath)"
}
$hostJdk = if ($JdkZip) { Join-Path $HostTomcatRoot "artifacts\$(Split-Path -Leaf $JdkZip)" }
if (@('Patch', 'Rollback', 'Deploy', 'AppRollback', 'Undeploy') -contains $Action) {
    $checkScript = if (@('Deploy', 'AppRollback', 'Undeploy') -contains $Action) { 'Deploy-App.ps1' } else { 'Patch-Tomcat.ps1' }
    foreach ($lp in $plan) {
        foreach ($h in $lp.Hosts) {
            try {
                Sync-Host -HostName $h
                $checkArgs = if ($checkScript -eq 'Deploy-App.ps1') { @{ Level = $lp.Name; App = $App; NonInteractive = $true; PreCheckOnly = $true } }
                             else { @{ Level = $lp.Name; Version = $Version; NonInteractive = $true; PreCheckOnly = $true } }
                if ($Action -in 'Rollback', 'AppRollback') { $checkArgs.Rollback = $true }
                if ($Action -eq 'Undeploy') { $checkArgs.Remove = $true }
                if ($Instance -and $checkScript -eq 'Deploy-App.ps1') { $checkArgs.Instance = $Instance }
                if ($Redeploy -and $Action -eq 'Deploy') { $checkArgs.Redeploy = $true }
                if ($hostArtifact) {
                    $dir = Get-HostUnc -HostName $h -Path (Split-Path -Parent $hostArtifact)
                    New-Item -ItemType Directory -Force -Path $dir | Out-Null
                    Copy-Item -Path $ArtifactPath -Destination $dir -Force
                    $checkArgs[$(if ($checkScript -eq 'Deploy-App.ps1') { 'WarPath' } else { 'ArtifactPath' })] = $hostArtifact
                    $checkArgs.ExpectedSha256 = $ExpectedSha256
                }
                if ((Invoke-HostScript -HostName $h -Script $checkScript -Arguments $checkArgs) -ne 0) { throw "pre-check failed: $script:hostReason" }
            }
            catch {
                Write-Log "PRE-CHECK FAILED on $h : $($_.Exception.Message). No host was changed."
                Add-ClusterHistory $lp.Name $h 'PRECHECK-FAILED' $_.Exception.Message
                Exit-Run 1
            }
        }
    }
}

# --- Change hosts one at a time ------------------------------------------------------------------
foreach ($lp in $plan) {
    foreach ($h in (Get-HostOrder -LevelPlan $lp -Reports $reports)) {
        try {
            switch ($Action) {
                'Sync' { Sync-Host -HostName $h }
                'Install' { Install-Host -LevelPlan $lp -HostName $h }
                'Configure' {
                    Sync-Host -HostName $h
                    if ((Invoke-HostScript -HostName $h -Script 'Update-TomcatConfig.ps1' -Arguments @{ Level = $lp.Name; NonInteractive = $true }) -ne 0) { throw "Update-TomcatConfig.ps1 failed: $script:hostReason" }
                }
                'Restart' {
                    Sync-Host -HostName $h
                    if ((Invoke-HostScript -HostName $h -Script 'Restart-Tomcat.ps1' -Arguments @{ Level = $lp.Name; NonInteractive = $true }) -ne 0) { throw "Restart-Tomcat.ps1 failed: $script:hostReason" }
                }
                'Decommission' {
                    Sync-Host -HostName $h
                    if ((Invoke-HostScript -HostName $h -Script 'Remove-TomcatInstance.ps1' -Arguments @{ Level = $lp.Name; NonInteractive = $true }) -ne 0) { throw "Remove-TomcatInstance.ps1 failed: $script:hostReason" }
                }
                { $_ -in 'Patch', 'Rollback' } {
                    $patchArgs = @{ Level = $lp.Name; Version = $Version; NonInteractive = $true }
                    if ($Action -eq 'Rollback') { $patchArgs.Rollback = $true }
                    if ($hostArtifact) { $patchArgs.ArtifactPath = $hostArtifact; $patchArgs.ExpectedSha256 = $ExpectedSha256 }
                    if ((Invoke-HostScript -HostName $h -Script 'Patch-Tomcat.ps1' -Arguments $patchArgs) -ne 0) { throw "Patch-Tomcat.ps1 failed: $script:hostReason" }
                }
                { $_ -in 'Deploy', 'AppRollback', 'Undeploy' } {
                    $deployArgs = @{ Level = $lp.Name; App = $App; NonInteractive = $true }
                    if ($Instance) { $deployArgs.Instance = $Instance }
                    if ($Redeploy -and $Action -eq 'Deploy') { $deployArgs.Redeploy = $true }
                    if ($Action -eq 'AppRollback') { $deployArgs.Rollback = $true }
                    if ($Action -eq 'Undeploy') { $deployArgs.Remove = $true }
                    if ($hostArtifact) { $deployArgs.WarPath = $hostArtifact; $deployArgs.ExpectedSha256 = $ExpectedSha256 }
                    if ((Invoke-HostScript -HostName $h -Script 'Deploy-App.ps1' -Arguments $deployArgs) -ne 0) { throw "Deploy-App.ps1 failed: $script:hostReason" }
                }
            }
            Add-ClusterHistory $lp.Name $h 'SUCCESS' ''
            Copy-ChangeRecord -HostName $h
        }
        catch {
            Write-Log "FAILED on $h : $($_.Exception.Message). Stopping; remaining hosts were not changed."
            Add-ClusterHistory $lp.Name $h 'FAILED' $_.Exception.Message
            Copy-ChangeRecord -HostName $h
            Exit-Run 1
        }
    }
}
Write-Log "Run $runId complete: $Action succeeded on all hosts."

# A decommissioned cluster leaves the master (kept with this run's master backup); a partly decommissioned one keeps its folder.
if ($Action -eq 'Decommission') {
    foreach ($lp in $plan) {
        if (@($lp.Hosts).Count -eq @($lp.Cfg.Servers).Count) {
            $dest = Join-Path $MasterBackupRoot "removed\$($lp.Name)-$runId"
            New-Item -ItemType Directory -Force -Path (Split-Path -Parent $dest) | Out-Null
            Move-Item -Path (Join-Path $master "servers\levels\$($lp.Name)") -Destination $dest
            Write-Log "Cluster $($lp.Name) removed from the master; its folder is kept in $dest. Remove its members from the web tier configuration."
        }
        else { Write-Log "NEXT: remove $($lp.Hosts -join ', ') from Servers (and Routes) in servers\levels\$($lp.Name)\level.psd1 on the master, then Sync $($lp.Name)." }
    }
}

# A deploy to part of a level opens (or updates) a canary; reaching every host, or an app rollback, closes it.
if (@('Deploy', 'AppRollback', 'Undeploy') -contains $Action) {
    $keep = @($canaries | Where-Object { -not ($_.App -eq $App -and ($plan | Where-Object Name -eq $_.Level)) })
    foreach ($lp in $plan) {
        $partial = $Action -eq 'Deploy' -and @($lp.Hosts).Count -lt @($lp.Cfg.Servers).Count
        if ($partial) {
            $old = $canaries | Where-Object { $_.Level -eq $lp.Name -and $_.App -eq $App -and $_.Sha256 -eq $ExpectedSha256 } | Select-Object -First 1
            $keep += [pscustomobject]@{
                Level = $lp.Name; App = $App; War = (Split-Path -Leaf $ArtifactPath); Sha256 = $ExpectedSha256; Hosts = ($lp.Hosts -join ' ')
                Since = if ($old) { $old.Since } else { Get-Date -Format 'yyyy-MM-dd HH:mm' }; Operator = $operator
            }
            Write-Log "Canary open: $App on $($lp.Hosts -join ', ') of $($lp.Name). Run Deploy again without -OnlyHosts to finish, or AppRollback to undo."
        }
        else { Write-Log "No canary open for $App on $($lp.Name)." }
    }
    if ($keep) { $keep | Export-Csv -Path $canaryFile -NoTypeInformation } elseif (Test-Path $canaryFile) { Remove-Item -Path $canaryFile }
}

# An undeployed app still listed in apps.psd1 would be expected again by Status: say so.
if ($Action -eq 'Undeploy') { $script:successNext = @($plan | Where-Object { @($_.Apps | Where-Object { $_.Name -eq $App }).Count } | ForEach-Object { "Remove $App from servers\levels\$($_.Name)\apps.psd1 on this manager, then Sync" }) + "$App is removed; its last WAR is kept in $HostTomcatRoot\app-releases\$App on each host" }

# Staged copies are not needed after success (releases and version folders keep what rollback uses).
foreach ($staged in @($hostArtifact, $hostJdk) | Where-Object { $_ }) {
    foreach ($lp in $plan) {
        foreach ($h in $lp.Hosts) {
            try {
                $dir = Get-HostUnc -HostName $h -Path (Split-Path -Parent $staged)
                Remove-Item -Path (Join-Path $dir (Split-Path -Leaf $staged)) -Force -ErrorAction SilentlyContinue
                Get-ChildItem -Path $dir -File | Where-Object CreationTime -lt (Get-Date).AddDays(-30) | Remove-Item -Force
            }
            catch { Write-Log "WARN: could not clean $dir on $h : $($_.Exception.Message)" }
        }
    }
    Write-Log "Removed the staged $(Split-Path -Leaf $staged) from the hosts."
}

# A new host has no applications: name the ones the cluster's other hosts run, so the operator deploys them next.
if ($Action -eq 'Install') {
    $script:successNext = foreach ($lp in $plan) {
        $apps = @($installedReports | Where-Object Level -eq $lp.Name | ForEach-Object { $_.AppHashes } | Where-Object { $_.Hash -ne 'missing' } | ForEach-Object Name | Sort-Object -Unique)
        "Tomcat runs on $($lp.Hosts -join ', ') ($($lp.Name)), with no applications yet."
        if ($apps) { "Deploy $($apps -join ', ') there: run your usual Deploy command for each app again (hosts that already have the WAR are skipped)." }
        "Check: .\scripts\Invoke-Cluster.ps1 -Level $($lp.Name) -Action Status"
    }
    if (@($plan | Where-Object { $_.Cfg.Frontend -and $_.Cfg.Frontend -ne 'None' }).Count) { $script:successNext += 'Add the new host(s) to the web servers or load balancer if they are not there yet (web-tier/README.md).' }
}
Exit-Run 0

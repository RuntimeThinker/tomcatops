#Requires -Version 5.1
<#
Builds the CATALINA_BASE folders, renders server.xml, and registers the Windows services for the local host.
Run as Administrator. On a new host, give the Tomcat Windows zip once with -TomcatZip (extracted into <HostRoot>\versions,
<HostRoot>\current points at it) and its trusted -ExpectedSha256 value. Unless the host has a JDK 17+ in JAVA_HOME,
give a JDK zip with -JdkZip and its trusted -ExpectedJdkSha256 value (kept in <HostRoot>\java).

.EXAMPLE
    .\scripts\New-TomcatInstance.ps1 -TomcatZip C:\install\apache-tomcat-11.0.30-windows-x64.zip -ExpectedSha256 <trusted-sha256> -JdkZip C:\install\OpenJDK21U-jdk_x64_windows_hotspot_21.0.5_11.zip -ExpectedJdkSha256 <trusted-sha256>
#>
[CmdletBinding()]
param(
    # Default: every cluster whose level.psd1 lists this host, one after another.
    [string]$Level,

    # Default: HostRoot in servers\master\settings.psd1.
    [string]$TomcatRoot,
    # Folder of the instance folders (CATALINA_BASE). Default: TomcatRoot.
    [string]$BaseRoot,
    # Default: ServiceAccount in the level's level.psd1.
    [string]$ServiceAccount,
    [string]$BackupStamp = (Get-Date -Format 'yyyyMMdd-HHmmss'),
    # Set by Update-TomcatConfig.ps1, which already holds the host lock.
    [switch]$HostLockHeld,
    # Check the files only (XML, CHANGE_ME); change nothing.
    [switch]$ValidateOnly,
    # Change number; required on production and DR when run on its own (Update-TomcatConfig.ps1 passes it on).
    [string]$ChangeRef,
    # New host only: the Tomcat Windows zip (apache-tomcat-<version>-windows-x64.zip), used when <HostRoot>\current does not exist yet.
    [string]$TomcatZip,
    # SHA-256 from a separately trusted/approved source; required with -TomcatZip.
    [string]$ExpectedSha256,
    # A JDK 17+ zip for Windows x64 (for example from adoptium.net): extracted into <HostRoot>\java and used by the services, so no
    # JDK install or machine JAVA_HOME is needed on the host. Without it: JAVA_HOME, or the JDK of the Tomcat services already here.
    [string]$JdkZip,
    # SHA-256 from a separately trusted/approved source; required with -JdkZip.
    [string]$ExpectedJdkSha256
)

$ErrorActionPreference = 'Stop'
# Set once the host is confirmed in the level; only failures after that are recorded in the change history.
$recordFailure = $false
. (Join-Path $PSScriptRoot 'TomcatHost.ps1')
if (-not $TomcatRoot) { $TomcatRoot = Get-PlatformPath HostRoot }
if (-not $BaseRoot) { $BaseRoot = $TomcatRoot }
if ($ExpectedSha256 -and -not $TomcatZip) { throw '-ExpectedSha256 is only used with -TomcatZip.' }
if ($ExpectedJdkSha256 -and -not $JdkZip) { throw '-ExpectedJdkSha256 is only used with -JdkZip.' }

# Without -Level: the clusters of this host (usually one). Several are installed one after another, each a run of its own.
if (-not $Level) {
    $mine = @(Get-HostLevels -LevelsDir (Join-Path $PSScriptRoot '..\servers\levels'))
    if (-not $mine.Count) { throw "$env:COMPUTERNAME is in no cluster: no servers\levels\*\level.psd1 lists it in Servers. Check the computer name there (on the manager), then Sync." }
    if ($mine.Count -eq 1) { $Level = $mine[0]; Write-Host "Cluster $Level (the cluster of $env:COMPUTERNAME)" -ForegroundColor Cyan }
    else {
        Write-Host "Clusters of ${env:COMPUTERNAME}: $($mine -join ', '), one after another" -ForegroundColor Cyan
        $each = @{} + $PSBoundParameters
        foreach ($l in $mine) {
            Write-Host "`n--- Cluster $l ---" -ForegroundColor Cyan
            $each['Level'] = $l
            & $PSCommandPath @each
            if ($LASTEXITCODE) { exit $LASTEXITCODE }
        }
        exit 0
    }
}

$levelDir = Join-Path $PSScriptRoot "..\servers\levels\$Level"
if (-not (Test-Path (Join-Path $levelDir 'level.psd1') -PathType Leaf)) { throw "Unknown level '$Level': no servers\levels\$Level\level.psd1." }

$principal = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'Run this script from an elevated PowerShell (Run as Administrator).'
}

$logDir = Join-Path $PSScriptRoot 'logs\installer'
New-Item -ItemType Directory -Force -Path $logDir | Out-Null
$logFile = Join-Path $logDir ("New-TomcatInstance-$Level-$(Get-Date -Format 'yyyyMMdd-HHmmss').log")
function Write-Log {
    param([string]$Message, [string]$Severity = 'INFO')
    Add-Content -Path $logFile -Value ('{0} [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss zzz'), $Severity, $Message) -Encoding UTF8
    Write-Host $Message
}
# Native tools write warnings to stderr; over WinRM PowerShell turns those into errors. Merge them in cmd and judge by exit code.
function Invoke-NativeTool {
    param([string]$Path, [string[]]$Arguments)
    $lines = & cmd.exe /c "`"$Path`" $($Arguments -join ' ') 2>&1"
    $code = $LASTEXITCODE
    foreach ($line in $lines) { if ("$line".Trim()) { Write-Log "  $line" } }
    return $code
}
$runStart = Get-Date
$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
trap {
    Write-Log "Failed at line $($_.InvocationInfo.ScriptLineNumber): $($_.Exception.Message)" 'ERROR'
    Write-Log "Run ended with FAILED status after $([int]((Get-Date) - $runStart).TotalSeconds) s" 'ERROR'
    if (-not $ValidateOnly -and $recordFailure) { Write-ChangeRecord -TomcatRoot $TomcatRoot -Level $Level -Action 'install' -Result 'FAILED' -Detail $_.Exception.Message -NoNotify:$HostLockHeld }
    Exit-HostLock
    # Run by an operator: one clear result. Run by Update-TomcatConfig (HostLockHeld): rethrow, so it restores the previous configuration.
    if (-not $HostLockHeld) {
        Write-Host ''
        Write-Host ('=' * 90) -ForegroundColor Red
        Write-Host "RESULT: FAILED - $($_.Exception.Message)" -ForegroundColor Red
        Write-Host "Log:    $logFile" -ForegroundColor Red
        Write-Host ('=' * 90) -ForegroundColor Red
        exit 1
    }
    break
}
Write-Log "AUDIT run start: level=$Level"
Write-Log "AUDIT user=$($identity.Name) sid=$($identity.User.Value) elevated=$($principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator))"
Write-Log "AUDIT host=$env:COMPUTERNAME os=$((Get-CimInstance -ClassName Win32_OperatingSystem).Caption) ps=$($PSVersionTable.PSVersion) pid=$PID"
Write-Log "AUDIT script=$PSCommandPath sha256=$((Get-FileHash -Path $PSCommandPath -Algorithm SHA256).Hash)"
Write-Log "AUDIT parameters: Level=$Level TomcatRoot=$TomcatRoot BaseRoot=$BaseRoot ServiceAccount=$ServiceAccount"
Write-Log "AUDIT log file=$logFile"
# A file (or the lib folder) in the cluster folder replaces the one in servers\master for this cluster only.
function Get-ConfigPath {
    param([string]$Name)
    $own = Join-Path $levelDir $Name
    if (Test-Path $own) { return $own }
    return (Join-Path $PSScriptRoot "..\servers\master\$Name")
}
foreach ($f in 'server.xml.tpl', 'context.xml', 'web.xml', 'logging.properties', 'jvm.options', 'sizing.psd1', 'manager-access.psd1', 'settings.psd1', 'truststore.p12', 'keystore.p12', 'level.psd1', 'global-resources.xml') {
    $p = Get-ConfigPath $f
    $source = if ($p.StartsWith($levelDir)) { "cluster $Level" } else { 'master' }
    if (Test-Path $p -PathType Leaf) { Write-Log "AUDIT $f from $source sha256=$((Get-FileHash -Path $p -Algorithm SHA256).Hash)" }
}

Assert-NoPlaceholder -Path @(@('level.psd1', 'apps.psd1') | ForEach-Object { Join-Path $levelDir $_ }) + @('manager-access.psd1', 'settings.psd1', 'sizing.psd1' | ForEach-Object { Get-ConfigPath $_ }) + @(Join-Path $PSScriptRoot '..\servers\master\notify.psd1')
$levelCfg = Import-PowerShellDataFile -Path (Join-Path $levelDir 'level.psd1')
$hostName = $env:COMPUTERNAME
if ($levelCfg.Servers -notcontains $hostName) { throw "Host $hostName is not in level '$Level'." }
$recordFailure = $true
if (-not $ServiceAccount) {
    $ServiceAccount = Get-ServiceAccount -LevelCfg $levelCfg
    Write-Log "AUDIT service account from level file: $ServiceAccount"
}
$monitoring = Import-PowerShellDataFile -Path (Get-ConfigPath 'manager-access.psd1')
$privilegeMembership = @(Get-PrivilegedMembership -Account $ServiceAccount)
Assert-ServiceAccountUnprivileged -Account $ServiceAccount -Membership $privilegeMembership
$jmxSsl = [bool]$monitoring.JmxSsl
Assert-JmxTlsConfiguration -AllowedAddresses @($monitoring.JmxAllowedFrom) -TlsEnabled $jmxSsl
if ($jmxSsl -and @($levelCfg.Instances | Where-Object { -not $_.HttpsPort }).Count) { throw "JmxSsl uses the instance certificate: every instance in level $Level needs an HttpsPort." }
if (-not $HostLockHeld) { Set-ChangeRef -LevelCfg $levelCfg -ChangeRef $ChangeRef -CheckOnly:$ValidateOnly }
if (-not $HostLockHeld) { Enter-HostLock -TomcatRoot $TomcatRoot -Operation "install $Level" }
# Standby job server: Tomcat may run, but it never starts on its own (Manual) and declares no apps (only manager and ping).
$isStandby = Test-StandbyHost -LevelCfg $levelCfg -HostName $hostName
$startupType = if ($isStandby) { 'Manual' } else { 'Automatic' }
if ($isStandby) { Write-Log "AUDIT $hostName is a standby job server: service start Manual, apps not declared (only manager and ping)" }

# HostRoot must belong to the platform alone: refuse a root that a Windows service outside the platform runs from (for example a
# Tomcat installed by hand in the same folder), before anything is changed.
$platformServices = @(@(Get-ChildItem -Path (Join-Path $PSScriptRoot '..\servers\levels\*\level.psd1') | ForEach-Object { Import-PowerShellDataFile -Path $_.FullName } | Where-Object { @($_.Servers) -contains $hostName } | ForEach-Object { $_.Instances } | ForEach-Object { $_.Service }) + @($levelCfg.Instances | ForEach-Object { $_.Service }))
$rootPrefix = $TomcatRoot.TrimEnd('\') + '\'
$foreign = @(Get-CimInstance -ClassName Win32_Service | Where-Object { $platformServices -notcontains $_.Name } | Where-Object {
    $svcName = $_.Name
    $paths = @("$($_.PathName)".Trim('"')) + @((Get-ItemProperty -Path "HKLM:\SOFTWARE\Wow6432Node\Apache Software Foundation\Procrun 2.0\$svcName\Parameters\Java" -ErrorAction SilentlyContinue).Options | Where-Object { $_ -match '^-Dcatalina\.(base|home)=' } | ForEach-Object { ($_ -split '=', 2)[1] })
    @($paths | Where-Object { "$_\".StartsWith($rootPrefix, [StringComparison]::OrdinalIgnoreCase) }).Count -gt 0
} | ForEach-Object Name)
if ($foreign) { throw "HostRoot $TomcatRoot is used by service(s) outside the platform: $($foreign -join ', '). Choose another HostRoot in servers\master\settings.psd1 (an empty folder), so the platform never changes that installation." }

$catalinaHome = Join-Path $TomcatRoot 'current'
# First install: put Tomcat in place from the Windows zip (versions\<zip folder>, current junction to it).
if (-not (Test-Path $catalinaHome) -and $TomcatZip -and -not $ValidateOnly) {
    if (-not (Test-Path $TomcatZip -PathType Leaf)) { throw "Tomcat zip not found: $TomcatZip" }
    if (-not $ExpectedSha256) { throw '-ExpectedSha256 is required with -TomcatZip. Use a SHA-256 value from a separately trusted or approved source.' }
    Assert-FileSha256 -Path $TomcatZip -ExpectedSha256 $ExpectedSha256 -Description 'Tomcat archive'
    $versions = Join-Path $TomcatRoot 'versions'
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $archive = [IO.Compression.ZipFile]::OpenRead((Resolve-Path $TomcatZip).Path)
    try {
        $top = Get-SafeZipRoot -Archive $archive -Destination $versions -Description 'Tomcat'
        $hasService = @($archive.Entries | Where-Object { $_.FullName -ceq "$top/bin/service.bat" }).Count -gt 0
    }
    finally { $archive.Dispose() }
    if (-not $hasService) { throw "$TomcatZip is not a Tomcat Windows zip (one top folder with bin\service.bat): use apache-tomcat-<version>-windows-x64.zip." }
    $versionDir = Join-Path $versions $top
    New-Item -ItemType Directory -Force -Path $versions | Out-Null
    if (Test-Path (Join-Path $versionDir 'bin\service.bat')) { Write-Log "Tomcat $top already in $versions" }
    else {
        Expand-Archive -Path $TomcatZip -DestinationPath $versions
        Write-Log "AUDIT extracted $TomcatZip (sha512 $((Get-FileHash -Path $TomcatZip -Algorithm SHA512).Hash)) into $versionDir"
    }
    New-Item -ItemType Junction -Path $catalinaHome -Target $versionDir | Out-Null
    Write-Log "AUDIT $catalinaHome -> $versionDir"
}
if (-not (Test-Path (Join-Path $catalinaHome 'bin\catalina.bat'))) {
    if (Test-Path $catalinaHome) { throw "Tomcat not found at $catalinaHome (no bin\catalina.bat): point the junction at an extracted Tomcat Windows zip in $TomcatRoot\versions." }
    throw "Tomcat is not installed on this host yet ($catalinaHome does not exist). Run again with -TomcatZip and its trusted -ExpectedSha256 value, for example -TomcatZip 'C:\install\apache-tomcat-11.0.30-windows-x64.zip' -ExpectedSha256 '<64-hex-digits>'."
}
# JDK for service.bat (new services) and keytool: JAVA_HOME (process, else machine) when it holds a JDK; otherwise the JDK the
# level's existing services already run (a stale machine JAVA_HOME must not stop a configuration update). Tomcat 11 needs Java 17+.
function Get-JdkMajor {
    param([string]$JavaHome)
    $release = Join-Path $JavaHome 'release'
    if (-not (Test-Path $release)) { return 0 }
    $v = [regex]::Match((Get-Content -Raw -Path $release), 'JAVA_VERSION="(\d+)(\.(\d+))?').Groups
    if ($v[1].Value -eq '1') { [int]$v[3].Value } else { [int]$v[1].Value }
}
$hostServices = @(Get-ChildItem -Path (Join-Path $PSScriptRoot '..\servers\levels\*\level.psd1') | ForEach-Object { Import-PowerShellDataFile -Path $_.FullName } | Where-Object { @($_.Servers) -contains $hostName } | ForEach-Object { $_.Instances } | ForEach-Object { $_.Service })
# This level's services first, then those of the other clusters on this host (a new cluster on a host that already runs Tomcat).
$jdkCandidates = @($env:JAVA_HOME, [Environment]::GetEnvironmentVariable('JAVA_HOME', 'Machine')) + @(foreach ($svc in @(@($levelCfg.Instances | ForEach-Object { $_.Service }) + $hostServices | Select-Object -Unique)) {
    $jvm = (Get-ItemProperty -Path "HKLM:\SOFTWARE\Wow6432Node\Apache Software Foundation\Procrun 2.0\$svc\Parameters\Java" -ErrorAction SilentlyContinue).Jvm
    if ($jvm -and $jvm -like '*\bin\server\jvm.dll') { Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $jvm)) }
})
# -JdkZip: a JDK kept by the platform in <HostRoot>\java\<zip folder>, chosen before any other.
if ($JdkZip -and -not $ValidateOnly) {
    if (-not (Test-Path $JdkZip -PathType Leaf)) { throw "JDK zip not found: $JdkZip" }
    if (-not $ExpectedJdkSha256) { throw '-ExpectedJdkSha256 is required with -JdkZip. Use a SHA-256 value from a separately trusted or approved source.' }
    Assert-FileSha256 -Path $JdkZip -ExpectedSha256 $ExpectedJdkSha256 -Description 'JDK archive'
    $javaRoot = Join-Path $TomcatRoot 'java'
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $archive = [IO.Compression.ZipFile]::OpenRead((Resolve-Path $JdkZip).Path)
    try {
        $top = Get-SafeZipRoot -Archive $archive -Destination $javaRoot -Description 'JDK'
        $hasJava = @($archive.Entries | Where-Object { $_.FullName -ceq "$top/bin/java.exe" }).Count -gt 0
        $hasRelease = @($archive.Entries | Where-Object { $_.FullName -ceq "$top/release" }).Count -gt 0
    }
    finally { $archive.Dispose() }
    if (-not ($hasJava -and $hasRelease)) { throw "$JdkZip is not a JDK zip for Windows (one top folder with bin\java.exe and release)." }
    $zipJdk = Join-Path $javaRoot $top
    New-Item -ItemType Directory -Force -Path $javaRoot | Out-Null
    if (Test-Path (Join-Path $zipJdk 'bin\java.exe')) { Write-Log "JDK $top already in $javaRoot" }
    else {
        Expand-Archive -Path $JdkZip -DestinationPath $javaRoot
        Write-Log "AUDIT extracted $JdkZip (sha256 $((Get-FileHash -Path $JdkZip -Algorithm SHA256).Hash)) into $zipJdk"
    }
    $jdkCandidates = @($zipJdk) + $jdkCandidates
}
# The first candidate that is a JDK 17 or later; older or missing ones (a stale JAVA_HOME) are skipped with a note.
$jdk = $null
foreach ($c in @($jdkCandidates | Where-Object { $_ } | Select-Object -Unique)) {
    if (-not (Test-Path (Join-Path $c 'bin\java.exe'))) { if ($c -eq $env:JAVA_HOME -or $c -eq [Environment]::GetEnvironmentVariable('JAVA_HOME', 'Machine')) { Write-Log "JAVA_HOME '$c' is not a JDK; skipped" 'WARN' }; continue }
    $major = Get-JdkMajor -JavaHome $c
    if ($major -lt 17) { Write-Log "JDK $c is Java $(if ($major) { $major } else { '(unknown version)' }); Tomcat 11 needs 17 or later; skipped" 'WARN'; continue }
    $jdk = $c; break
}
if (-not $jdk) { throw "No JDK 17 or later found on $hostName. Run again with -JdkZip followed by the path of a JDK zip for Windows x64 on this host, for example -JdkZip 'C:\install\OpenJDK21U-jdk_x64_windows_hotspot.zip' (the platform keeps it in $TomcatRoot\java), or install a JDK and set JAVA_HOME (guide section 4)." }
if ($jdk -ne $env:JAVA_HOME) { Write-Log "Using JDK $jdk" }
$env:JAVA_HOME = $jdk
$jdkMajor = Get-JdkMajor -JavaHome $jdk
if ($jdkMajor -lt 17) { throw "JDK at $jdk is Java $(if ($jdkMajor) { $jdkMajor } else { 'of unknown version (no release file)' }); Tomcat 11 needs Java 17 or later. Set JAVA_HOME to a newer JDK." }
# service.bat prefers JRE_HOME over JAVA_HOME; a stale JRE_HOME would register the service with the wrong Java or fail.
if ($env:JRE_HOME) { Write-Log "Ignoring JRE_HOME '$($env:JRE_HOME)' for this run; Tomcat uses $jdk" 'WARN'; Remove-Item Env:JRE_HOME }
Write-Log "AUDIT JDK $jdk (Java $jdkMajor)"
if (-not ($jdkMajor -in 17, 21 -or ($jdkMajor -ge 25 -and ($jdkMajor - 25) % 4 -eq 0))) { Write-Log "WARN: Java $jdkMajor is not a long-term-support release and receives no security updates. Use a JDK 21 (or 25) zip with -JdkZip, the same on every host of $Level." 'WARN' }

$template = Get-Content -Raw -Path (Get-ConfigPath 'server.xml.tpl')
$resourcesFile = Join-Path $levelDir 'global-resources.xml'
if (-not (Test-Path $resourcesFile)) { throw "Missing $resourcesFile." }
$globalResources = (Get-Content -Raw -Path $resourcesFile).TrimEnd()
$activeResources = $globalResources -replace '(?s)<!--.*?-->', ''
if ($activeResources -match 'CHANGE_ME') { throw "Replace every CHANGE_ME in $resourcesFile before installing." }
# Values left from the templates, and password names Tomcat reads but the platform would never ask for.
$templateLeft = @([regex]::Matches($activeResources, '(?-i)username="USER"|@HOST:|channel="CHANNEL"|\b(DB_USER|DB_HOST|MQ_HOST|SERVICE_NAME|QUEUE_MANAGER|POOL_NAME|FACTORY_NAME|QUEUE_NAME|MQ\.QUEUE\.NAME)\b') | ForEach-Object Value | Select-Object -Unique)
if ($templateLeft) { throw "$resourcesFile still has example values from the template: $($templateLeft -join ', '). Replace them with the real values." }
$badNames = @([regex]::Matches($activeResources, '\$\{(TC_[^}]*)\}') | ForEach-Object { $_.Groups[1].Value } | Where-Object { $_ -cnotmatch '^TC_[A-Z0-9_]+$' } | Select-Object -Unique)
if ($badNames) { throw "$resourcesFile has password name(s) $($badNames -join ', '): use capital letters, digits and _ only, for example $($badNames[0].ToUpper())." }
$plainSecrets = @([regex]::Matches($activeResources, '(?i)\b(\w*(?:password|secret|passwd|pwd)\w*)="(?!\$\{TC_[A-Z0-9_]+\}")[^"]*"') | ForEach-Object { $_.Groups[1].Value })
if ($plainSecrets) { throw "$resourcesFile has $($plainSecrets.Count) password value(s) written in clear ($($plainSecrets -join ', ')). Write `${TC_<NAME>} instead and set the value on each host with Set-TomcatSecret.ps1 (guide 6.4)." }
# One ResourceLink per Resource in the fragment, so names cannot drift between the two files.
$resourceLinks = @([regex]::Matches($activeResources, '<Resource\s+name="([^"]+)"[^>]*?\btype="([^"]+)"') | ForEach-Object {
    '    <ResourceLink name="{0}" global="{0}" auth="Container" type="{1}" />' -f $_.Groups[1].Value, $_.Groups[2].Value
}) -join "`n"

# Heap and thread limits come from this host's RAM and vCPU count, not the level file.
$sizing = Import-PowerShellDataFile -Path (Get-ConfigPath 'sizing.psd1')
$masterSettings = Import-PowerShellDataFile -Path (Get-ConfigPath 'settings.psd1')
$readGroup = "$($masterSettings.ReadAccessGroup)".Trim()
if ($readGroup) {
    try { (New-Object System.Security.Principal.NTAccount($readGroup)).Translate([System.Security.Principal.SecurityIdentifier]) | Out-Null }
    catch { throw "ReadAccessGroup '$readGroup' in settings.psd1 is not a known account or group on $hostName. Use DOMAIN\name of an existing group, or leave it empty." }
}
# No passwords in the master: every ${TC_...} comes from the Tomcat service's own environment (guide 6.4).
# A new host: register the services first, so their passwords can be set before anything else is done.
$newServices = @($levelCfg.Instances | Where-Object { -not (Get-Service -Name $_.Service -ErrorAction SilentlyContinue) })
if ($newServices -and -not $ValidateOnly) {
    foreach ($inst in $newServices) {
        $env:CATALINA_HOME = $catalinaHome
        $env:CATALINA_BASE = Join-Path $BaseRoot $inst.Name
        New-Item -ItemType Directory -Force -Path (Join-Path $env:CATALINA_BASE 'logs') | Out-Null
        $installExit = Invoke-NativeTool -Path (Join-Path $catalinaHome 'bin\service.bat') -Arguments 'install', $inst.Service
        Remove-Item Env:CATALINA_HOME, Env:CATALINA_BASE -ErrorAction SilentlyContinue
        if ($installExit -ne 0) { throw "service.bat install failed for $($inst.Service)." }
        Set-Service -Name $inst.Service -StartupType Manual
        Write-Log "Registered new service $($inst.Service) (not started)"
    }
}
$secretServices = @($levelCfg.Instances | ForEach-Object { $_.Service })
$neededSecrets = Get-RequiredSecrets -LevelDir $levelDir -LevelCfg $levelCfg
$secretProblems = @(foreach ($n in $neededSecrets) {
    $values = @($secretServices | ForEach-Object { Get-ServiceSecret -Service $_ -Name $n })
    $without = @($secretServices | Where-Object { -not (Get-ServiceSecret -Service $_ -Name $n) })
    if ($without) { "$n not set in $($without -join ', ')" }
    elseif (@($values | Where-Object { $_ -cne $values[0] }).Count) { "$n differs between $($secretServices -join ', ')" }
})
$secretProblems += @(Get-CimInstance -ClassName Win32_Service | Where-Object { $secretServices -contains $_.Name -and (Get-AccountSid $_.StartName) -ne (Get-AccountSid $ServiceAccount) } | ForEach-Object { "$($_.Name) logs on as $($_.StartName), not $ServiceAccount" })
if ($secretProblems) {
    # Run on its own on a new host, stopping here is the expected end of the first run: say so plainly instead of failing.
    if (-not $HostLockHeld -and -not $ValidateOnly) {
        Exit-HostLock
        $registered = @($newServices | ForEach-Object { $_.Service })
        $color = if ($registered) { 'Green' } else { 'Yellow' }
        Write-Host ''
        Write-Host ('=' * 90) -ForegroundColor $color
        if ($registered) { Write-Host "RESULT: STEP 1 OF 3 DONE - service(s) $($registered -join ', ') registered (not started). Still needed on ${hostName}:" -ForegroundColor $color }
        else { Write-Host "RESULT: BLOCKED - nothing was changed. Still needed on ${hostName}:" -ForegroundColor $color }
        foreach ($p in $secretProblems) { Write-Host "  - $p" -ForegroundColor $color }
        Write-Host "Next:   .\scripts\Set-TomcatSecret.ps1 -Level $Level -SetMissing     (asks each password; nothing is written to a file)" -ForegroundColor $color
        Write-Host "Then:   .\scripts\New-TomcatInstance.ps1 -Level $Level               (builds everything)" -ForegroundColor $color
        Write-Host ('=' * 90) -ForegroundColor $color
        if ($registered) { exit 0 } else { exit 1 }
    }
    throw "Passwords on ${hostName}: $($secretProblems -join '; '). Set them with .\scripts\Set-TomcatSecret.ps1 -Level $Level -SetMissing, or by hand in the service's Environment value (guide 6.4), then run again."
}
if (-not $ValidateOnly -and (Grant-ServiceLogonRight -Account $ServiceAccount)) { Write-Log "AUDIT 'Log on as a service' granted to $ServiceAccount on $hostName (it was missing: the services would fail to start with error 1069)" }
$logonProblem = Get-ServiceLogonProblem -Account $ServiceAccount
if ($logonProblem) { Write-Log "WARN: $logonProblem" 'WARN' }
function Get-HostSecret { param([string]$Name) Get-ServiceSecret -Service $secretServices[0] -Name $Name }

# Every port of an instance that is not running must be free: a taken JMX port makes the JVM exit at start (code 1) before
# Tomcat writes any log. A port can be taken without a listener (an outbound connection using it), so binding is the test.
# Run by an operator or the manager's Install; Configure (HostLockHeld) stops the instance first and checks its health after.
if (-not $HostLockHeld -and -not $ValidateOnly) {
    $portsTaken = @(foreach ($inst in $levelCfg.Instances) {
        if ((Get-Service -Name $inst.Service -ErrorAction SilentlyContinue).Status -eq 'Running') { continue }
        # HTTP, HTTPS and JMX listen on every address; AJP only on its internal address (AjpAddresses, else chosen later).
        $ajpBind = if ($levelCfg.AjpAddresses -and $levelCfg.AjpAddresses[$hostName]) { $levelCfg.AjpAddresses[$hostName] }
        foreach ($p in @(@{ Kind = 'HTTP'; Port = $inst.Port }, @{ Kind = 'HTTPS'; Port = $inst.HttpsPort }, @{ Kind = 'AJP'; Port = $(if ($ajpBind) { $inst.AjpPort }); Address = $ajpBind }, @{ Kind = 'JMX'; Port = $inst.JmxPort }) | Where-Object { [int]$_.Port -gt 0 }) {
            $listener = [Net.Sockets.TcpListener]::new($(if ($p.Address) { [Net.IPAddress]::Parse($p.Address) } else { [Net.IPAddress]::Any }), [int]$p.Port)
            try { $listener.Start(); $listener.Stop() }
            catch {
                $holders = @(Get-NetTCPConnection -LocalPort $p.Port -ErrorAction SilentlyContinue | ForEach-Object {
                    $proc = Get-Process -Id $_.OwningProcess -ErrorAction SilentlyContinue
                    "$(if ($proc) { $proc.Name } else { 'process' }) (PID $($_.OwningProcess), $($_.State))"
                } | Select-Object -Unique)
                "$($inst.Name) $($p.Kind) port $($p.Port) is in use on $hostName$(if ($holders) { " by $($holders -join ', ')" })"
            }
        }
    })
    if ($portsTaken) {
        throw "$($portsTaken -join '; '). Tomcat cannot start with a port that is taken (a taken JMX port stops the JVM before any Tomcat log). Free the port, or choose another one for the instance in servers\levels\$Level\level.psd1 on the manager (Port, HttpsPort, AjpPort, JmxPort), then run again."
    }
}

# Permission tools run only when a permission is missing, so a routine Configure changes no ACL (and raises no SOC alert).
function Test-InheritedGrant {
    param([string]$Path, [string]$Identity, [System.Security.AccessControl.FileSystemRights]$Rights)
    @((Get-Acl -Path $Path).Access | Where-Object {
        (Get-AccountSid $_.IdentityReference.Value) -eq (Get-AccountSid $Identity) -and $_.AccessControlType -eq 'Allow' -and ($_.FileSystemRights -band $Rights) -eq $Rights -and
        ($_.InheritanceFlags -band [System.Security.AccessControl.InheritanceFlags]::ContainerInherit) -and ($_.InheritanceFlags -band [System.Security.AccessControl.InheritanceFlags]::ObjectInherit)
    }).Count -gt 0
}
Write-Log "Secrets from the service environment of $($secretServices -join ', '): $($neededSecrets -join ', ') (values not logged)"
# The JDK password file is "user password" per line, so the JMX password cannot contain spaces.
if ((Get-HostSecret 'TC_JMX_PASSWORD') -match '\s') { throw "TC_JMX_PASSWORD on $hostName contains a space; the JMX password file cannot hold it. Set another value (guide 6.4)." }
$managerUser = 'admin'
$jmxUser = 'admin'
$cs = Get-CimInstance -ClassName Win32_ComputerSystem
$hostRamMb = [math]::Floor($cs.TotalPhysicalMemory / 1MB)
$hostVcpu = [int]$cs.NumberOfLogicalProcessors
# RAM and CPU are shared by every platform instance on the host, of every cluster that lists it, so a second cluster on the
# same host gets its share instead of sizing itself as if it were alone.
$instanceCount = [math]::Max(@($levelCfg.Instances).Count, @($hostServices | Select-Object -Unique).Count)
$heapMb = [math]::Floor(($hostRamMb - $sizing.OsReserveMb) * $sizing.HeapShare / $instanceCount)
# Optional limits in sizing.psd1: hosts with much RAM (MaxHeapMb), and a floor so a small host still gets a usable heap.
if ($sizing.MaxHeapMb -and $heapMb -gt [int]$sizing.MaxHeapMb) { $heapMb = [int]$sizing.MaxHeapMb }
$minHeap = if ($sizing.MinHeapMb) { [int]$sizing.MinHeapMb } else { 256 }
if ($heapMb -lt $minHeap) { throw "Host ${hostName}: $hostRamMb MB RAM leaves $heapMb MB heap per instance for $instanceCount instance(s), below $minHeap MB. Lower OsReserveMb in sizing.psd1, run fewer instances, or add RAM." }
$threadCap = [math]::Floor($sizing.ThreadsPerCpu * $hostVcpu / $instanceCount)
Write-Log "Host ${hostName}: $hostRamMb MB RAM, $hostVcpu vCPU, $instanceCount platform instance(s) on the host in all clusters -> heap $heapMb MB, thread cap $threadCap"
# The JVM commits its whole heap at start (-Xms = -Xmx); it fails with Windows error 1455 when the commit limit (RAM + paging
# file) cannot hold it beside everything else running. Memory of this cluster's own running instances is freed at their restart.
$os = Get-CimInstance -ClassName Win32_OperatingSystem
$ownMb = [math]::Floor((@(Get-CimInstance -ClassName Win32_Process -Filter "Name LIKE 'tomcat%.exe'" -ErrorAction SilentlyContinue | Where-Object { $c = $_.CommandLine; @($levelCfg.Instances | Where-Object { $c -match "//RS//$([regex]::Escape($_.Service))(`"|\s|$)" }).Count } | Measure-Object -Property PageFileUsage -Sum).Sum) / 1KB)
$commitFreeMb = [math]::Floor($os.FreeVirtualMemory / 1KB) + $ownMb
$commitNeedMb = ($heapMb + 768) * @($levelCfg.Instances | Where-Object { -not (Test-StandbyHost -LevelCfg $levelCfg -HostName $hostName) }).Count
if (-not $ValidateOnly -and $commitNeedMb -gt $commitFreeMb) { Write-Log "WARN: the instances of $Level need about $commitNeedMb MB of committed memory (heap + JVM), but only $commitFreeMb MB can be committed on $hostName now (paging file $([math]::Floor(($os.TotalVirtualMemorySize - $os.TotalVisibleMemorySize) / 1KB)) MB). Tomcat may fail to start with 'Failed to commit memory (1455)'. Set MaxHeapMb in sizing.psd1, or enlarge the paging file." 'WARN' }

# HTTPS (load balancer): a supplied certificate (keystore-<host>.p12, or keystore.p12 in the cluster/master folder) wins;
# otherwise the host uses its own self-signed certificate, created once and kept outside the platform mirror.
$keystoreSource = $null
if (@($levelCfg.Instances | Where-Object { $_.HttpsPort }).Count) {
    $keystorePassword = Get-HostSecret 'TC_KEYSTORE_PASSWORD'
    function Read-Keystore {
        param([string]$Path)
        $certs = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2Collection
        try { $certs.Import($Path, $keystorePassword, [System.Security.Cryptography.X509Certificates.X509KeyStorageFlags]::EphemeralKeySet) }
        catch { throw "$Path cannot be opened with TC_KEYSTORE_PASSWORD: $($_.Exception.InnerException.Message)" }
        $cert = @($certs | Where-Object HasPrivateKey) | Select-Object -First 1
        if (-not $cert) { throw "$Path has no certificate with a private key. Export it as .pfx/.p12 including the private key." }
        $cert
    }
    $hostKeystore = Join-Path $levelDir "keystore-$hostName.p12"
    $keystoreSource = if (Test-Path $hostKeystore) { $hostKeystore } elseif (Test-Path (Get-ConfigPath 'keystore.p12')) { Get-ConfigPath 'keystore.p12' }
    if (-not $keystoreSource) {
        if ((Test-ChangeControlled -LevelCfg $levelCfg) -and -not $levelCfg.SelfSignedCertificate) { throw "Level $Level is $($levelCfg.Region): self-signed certificates need SelfSignedCertificate = `$true in its level.psd1. Otherwise put the CA-issued certificate at $levelDir\keystore.p12 (whole cluster) or $hostKeystore (this host); guide 6.3." }
        $certDir = Join-Path $TomcatRoot 'certs'
        $keystoreSource = Join-Path $certDir "https-$hostName.p12"
        $reuse = $false
        if (Test-Path $keystoreSource) {
            try { $reuse = (Read-Keystore $keystoreSource).NotAfter -gt (Get-Date).AddDays(30) }
            catch { Write-Log "WARN: $($_.Exception.Message). A new self-signed certificate will be created." 'WARN' }
        }
        $selfSignedPending = -not $reuse -and $ValidateOnly
        if ($selfSignedPending) { Write-Log "Self-signed HTTPS certificate $keystoreSource will be created during the install." }
        elseif (-not $reuse) {
            New-Item -ItemType Directory -Force -Path $certDir | Out-Null
            icacls $certDir /inheritance:r /grant:r 'BUILTIN\Administrators:(OI)(CI)F' 'NT AUTHORITY\SYSTEM:(OI)(CI)F' | Out-Null
            Remove-Item -Path $keystoreSource -Force -ErrorAction SilentlyContinue
            $fqdn = if ($cs.PartOfDomain) { "$hostName.$($cs.Domain)".ToLower() } else { $hostName.ToLower() }
            $years = if ($masterSettings.SelfSignedCertYears) { [int]$masterSettings.SelfSignedCertYears } else { 50 }
            $newCert = New-SelfSignedCertificate -Subject "CN=$fqdn" -DnsName $fqdn, $hostName.ToLower(), 'localhost' -CertStoreLocation 'Cert:\LocalMachine\My' `
                -KeyAlgorithm RSA -KeyLength 2048 -HashAlgorithm SHA256 -KeyExportPolicy Exportable -NotAfter (Get-Date).AddYears($years) -FriendlyName "Tomcat HTTPS $hostName"
            try { Export-PfxCertificate -Cert $newCert -FilePath $keystoreSource -Password (ConvertTo-SecureString $keystorePassword -AsPlainText -Force) -CryptoAlgorithmOption AES256_SHA256 | Out-Null }
            finally { Remove-Item -Path "Cert:\LocalMachine\My\$($newCert.Thumbprint)" -DeleteKey }
            Write-Log "AUDIT created self-signed HTTPS certificate $keystoreSource for $fqdn, valid $years years"
        }
    }
    if ((Test-Path $keystoreSource) -and -not $selfSignedPending) {
        $serverCert = Read-Keystore $keystoreSource
        if ($serverCert.NotAfter -lt (Get-Date)) { throw "The certificate in $keystoreSource expired on $($serverCert.NotAfter)." }
        if ($serverCert.NotAfter -lt (Get-Date).AddDays(30)) { Write-Log "WARN: the certificate in $keystoreSource expires on $($serverCert.NotAfter). Renew it." 'WARN' }
        $names = @($serverCert.DnsNameList | ForEach-Object Unicode) -join ', '
        Write-Log "AUDIT keystore from $keystoreSource sha256=$((Get-FileHash -Path $keystoreSource -Algorithm SHA256).Hash) subject=$($serverCert.Subject) names=$names expires=$($serverCert.NotAfter.ToString('yyyy-MM-dd'))"
    }
}

# Inbound allow-lists, one Windows Firewall rule per port. A port without a list has no rule, so the firewall blocks it.
function Get-AllowList {
    param($Value, [string]$What)
    $list = @($Value | Where-Object { $_ })
    $bad = @($list | Where-Object { $_ -notmatch '^\d{1,3}(\.\d{1,3}){3}(/\d{1,2})?$' })
    if ($bad) { throw "$What has entries that are not IPv4 addresses or ranges: $($bad -join ', ')" }
    , $list
}
$httpAllowedFrom = Get-AllowList (@($monitoring.AllowedAddresses | Where-Object { $_ -notmatch ':|^127\.' }) + @($levelCfg.HttpAllowedFrom)) "AllowedAddresses in $(Get-ConfigPath 'manager-access.psd1') and HttpAllowedFrom in level $Level"
$jmxAllowedFrom = Get-AllowList $monitoring.JmxAllowedFrom "JmxAllowedFrom in $(Get-ConfigPath 'manager-access.psd1')"
$httpsAllowedFrom = Get-AllowList $levelCfg.HttpsAllowedFrom "HttpsAllowedFrom in level $Level"
$ajpAllowedFrom = Get-AllowList $levelCfg.AjpAllowedFrom "AjpAllowedFrom in level $Level"
$fwOff = @(Get-NetFirewallProfile -PolicyStore ActiveStore | Where-Object { -not $_.Enabled -or $_.DefaultInboundAction -eq 'Allow' } | ForEach-Object Name)
if ($fwOff) { Write-Log "WARN: Windows Firewall profile(s) $($fwOff -join ', ') off or allowing all inbound: the Tomcat port allow-lists have no effect there." 'WARN' }
# Any other allow rule covering a Tomcat port makes it reachable whatever the platform's allow-list says.
$exposedBy = @(Get-FirewallExposure -Port @($levelCfg.Instances | ForEach-Object { $_.Port, $_.HttpsPort, $_.AjpPort, $_.JmxPort } | Where-Object { [int]$_ -gt 0 } | ForEach-Object { [int]$_ }))
if ($exposedBy) { Write-Log "WARN: other Windows Firewall rule(s) open the Tomcat ports to the network, so the allow-lists below have no effect: $($exposedBy -join '; '). Have the server team disable them or limit them to other ports." 'WARN' }
# AJP (IHS / Apache httpd mod_jk): bound to this host's internal IPv4 address, never all interfaces; shared secret required.
$ajpAddress = $null
$jkRoute = Get-LevelRoute -LevelCfg $levelCfg -HostName $hostName
$gracefulMs = 1000 * (Get-GracefulStopSeconds -LevelCfg $levelCfg)
if (@($levelCfg.Instances | Where-Object { $_.AjpPort }).Count) {
    $ajpAddress = if ($levelCfg.AjpAddresses -and $levelCfg.AjpAddresses[$hostName]) { $levelCfg.AjpAddresses[$hostName] }
    else {
        $ips = @(Get-NetIPConfiguration | Where-Object { $_.IPv4DefaultGateway -and $_.NetAdapter.Status -eq 'Up' } | ForEach-Object { $_.IPv4Address.IPAddress })
        if ($ips.Count -ne 1) { throw "Cannot choose the AJP address: this host has $($ips.Count) IPv4 addresses with a gateway ($($ips -join ', ')). Set AjpAddresses = @{ '$hostName' = '$(@($ips)[0])' } in level.psd1, with the address the web server uses to reach this host." }
        $ips[0]
    }
    if (-not $ajpAllowedFrom.Count) { throw "Set AjpAllowedFrom in $(Join-Path $levelDir 'level.psd1'): the IP addresses of the web servers (IHS, Apache httpd, IIS), the only clients allowed on the AJP port." }
    Write-Log "AJP bound to $ajpAddress, secret required, clients limited to $($ajpAllowedFrom -join ', ')"
}
# jvmRoute <route>_<instance>: sticky sessions for mod_jk and mod_proxy_balancer, and the member name the drain addresses.
Write-Log "jvmRoute prefix $(if ($jkRoute) { $jkRoute } else { 'none (no Routes entry for this host)' })"

# Declared apps: ping, manager (its META-INF\context.xml is not read for declared Contexts, so its settings are copied in),
# and the apps in conf\apps.list that have a WAR. A standby server declares no apps.
function Get-AppContexts {
    param($Instance)
    $base = Join-Path $BaseRoot $Instance.Name
    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add('<Context path="/ping" docBase="ping" />')
    $managerXml = Join-Path $base 'webapps\manager\META-INF\context.xml'
    if (Test-Path $managerXml) {
        $doc = Read-XmlChecked -Text (Get-Content -Raw -Path $managerXml) -What $managerXml
        $doc.DocumentElement.SetAttribute('path', '/manager')
        $doc.DocumentElement.SetAttribute('docBase', 'manager')
        $lines.Add($doc.DocumentElement.OuterXml)
    }
    if (-not $isStandby) {
        foreach ($app in @(Get-DeclaredApps -Base $base)) {
            $war = Join-Path $base "webapps\$app.war"
            if (-not (Test-Path $war)) { Write-Log "WARN: $app is in $base\conf\apps.list but $app.war is missing; not declared. Deploy it again or remove it from the list." 'WARN' }
            elseif (-not (Test-WarFile -Path $war)) { Write-Log "WARN: $war is not a valid WAR; not declared, so it cannot stop Tomcat from starting. Deploy the app again." 'WARN' }
            else { $lines.Add((Get-AppContextLine -App $app)) }
        }
    }
    ($lines | ForEach-Object { "        $_" }) -join "`r`n"
}

function Get-ServerXml {
    param($Instance)
    $maxThreads = [math]::Min($Instance.MaxThreads, $threadCap)
    $text = $template.Replace('__INSTANCE__', $Instance.Name).
        Replace('__HTTP_PORT__', [string]$Instance.Port).
        Replace('__SHUTDOWN_PORT__', [string]$Instance.ShutdownPort).
        Replace('__MAX_THREADS__', [string]$maxThreads).
        Replace('__GLOBAL_RESOURCES__', $globalResources).
        Replace('__GRACEFUL_STOP_MS__', [string]$gracefulMs).
        Replace('__APP_CONTEXTS__', (Get-AppContexts -Instance $Instance)).
        Replace(' jvmRoute="__JVM_ROUTE__"', $(if ($jkRoute) { " jvmRoute=`"${jkRoute}_$($Instance.Name)`"" } else { '' }))
    # A thread pool cannot keep more spare threads than its maximum: Tomcat would not start (small host, several instances).
    $text = [regex]::Replace($text, 'minSpareThreads="(\d+)"', { param($m) if ([int]$m.Groups[1].Value -gt $maxThreads) { "minSpareThreads=`"$maxThreads`"" } else { $m.Value } })
    $text = if ($Instance.HttpsPort) {
        $text.Replace('<!--HTTPS__BEGIN', '').Replace('HTTPS__END-->', '').Replace('__HTTPS_PORT__', [string]$Instance.HttpsPort)
    }
    else { [regex]::Replace($text, '(?s)\s*<!--HTTPS__BEGIN.*?HTTPS__END-->', '') }
    if ($Instance.AjpPort) {
        $text.Replace('<!--AJP__BEGIN', '').Replace('AJP__END-->', '').Replace('__AJP_PORT__', [string]$Instance.AjpPort).Replace('__AJP_ADDRESS__', $ajpAddress)
    }
    else { [regex]::Replace($text, '(?s)\s*<!--AJP__BEGIN.*?AJP__END-->', '') }
}

# Parses XML; on failure reports only the parser message and position, never the content (it holds passwords).
function Read-XmlChecked {
    param([string]$Text, [string]$What)
    $doc = New-Object System.Xml.XmlDocument
    try { $doc.LoadXml($Text) }
    catch {
        $e = $_.Exception
        while ($e.InnerException) { $e = $e.InnerException }
        throw "$What is not valid XML: $($e.Message)"
    }
    return $doc
}

# Check everything before the first file changes, so a bad edit cannot leave a host half-configured.
foreach ($name in 'web.xml', 'context.xml') {
    $text = (Get-Content -Raw -Path (Get-ConfigPath $name)).Replace('__RESOURCE_LINKS__', $resourceLinks)
    Read-XmlChecked -Text $text -What (Get-ConfigPath $name) | Out-Null
}
# The fragment alone first, so the reported line number is the line in global-resources.xml.
Read-XmlChecked -Text "<r>$globalResources</r>" -What $resourcesFile | Out-Null
# Comments are dropped so nothing commented out in the master reaches server.xml.
$globalResources = $activeResources.Trim()
$sourceJars = @(Get-ChildItem -Path (Get-ConfigPath 'lib') -Filter *.jar -ErrorAction SilentlyContinue)
foreach ($inst in $levelCfg.Instances) {
    $rendered = Read-XmlChecked -Text (Get-ServerXml -Instance $inst) -What "server.xml for $($inst.Name) (from $(Get-ConfigPath 'server.xml.tpl'))"
    $unset = @([regex]::Matches($rendered.OuterXml, '\$\{(TC_[A-Z0-9_]+)\}') | ForEach-Object { $_.Groups[1].Value } | Select-Object -Unique | Where-Object { -not (Get-HostSecret $_) })
    if ($unset) { throw "server.xml for $($inst.Name) uses $($unset -join ', '), not set in $($inst.Service). Set it with Set-TomcatSecret.ps1 (guide 6.4)." }
    if (-not $rendered.SelectSingleNode("//Host[@deployOnStartup='false'][@autoDeploy='false']")) { throw "$(Get-ConfigPath 'server.xml.tpl') must keep autoDeploy=`"false`" deployOnStartup=`"false`" on <Host>: apps are declared as Contexts." }
    if ($template -notmatch '__APP_CONTEXTS__') { throw "$(Get-ConfigPath 'server.xml.tpl') has no __APP_CONTEXTS__ inside <Host>, so no app would start." }
    $appContexts = @($rendered.SelectNodes("//Host/Context[@path!='/ping' and @path!='/manager']"))
    if ($isStandby -and $appContexts.Count) { throw "server.xml for this standby server would declare apps ($(($appContexts | ForEach-Object path) -join ', '))." }
    if ($inst.HttpsPort -and -not $rendered.SelectSingleNode("//Connector[@port='$($inst.HttpsPort)']")) { throw "$(Get-ConfigPath 'server.xml.tpl') has no HTTPS block (<!--HTTPS__BEGIN ... HTTPS__END-->), so HttpsPort $($inst.HttpsPort) would not be opened." }
    if ($inst.AjpPort -and -not $rendered.SelectSingleNode("//Connector[@port='$($inst.AjpPort)'][@protocol='AJP/1.3'][@secretRequired='true']")) { throw "$(Get-ConfigPath 'server.xml.tpl') has no AJP block with secretRequired (<!--AJP__BEGIN ... AJP__END-->), so AjpPort $($inst.AjpPort) would not be opened safely." }
    if ($gracefulMs -gt 0 -and -not $rendered.SelectSingleNode("/Server/Service[@gracefulStopAwaitMillis='$gracefulMs']")) { Write-Log "WARN: $(Get-ConfigPath 'server.xml.tpl') has no gracefulStopAwaitMillis=`"__GRACEFUL_STOP_MS__`" on <Service> (and bindOnInit=`"false`" on the Connectors): open requests are cut when Tomcat stops. See platform\templates or the guide." 'WARN' }
    # Text between elements means a broken tag (for example a missing '<'), which Tomcat would silently ignore.
    $stray = "$($rendered.SelectSingleNode('/Server/GlobalNamingResources').InnerText)".Trim()
    if ($stray) { throw "$resourcesFile has text outside any element, probably a missing '<' before: '$($stray.Substring(0, [math]::Min(40, $stray.Length)))'" }

    $svc = Get-Service -Name $inst.Service -ErrorAction SilentlyContinue
    if (-not $ValidateOnly -and $svc -and $svc.Status -ne 'Stopped') {
        $libDir = Join-Path (Join-Path $BaseRoot $inst.Name) 'lib'
        $changed = @($sourceJars | Where-Object {
            $target = Join-Path $libDir $_.Name
            -not (Test-Path $target) -or (Get-FileHash -Path $target).Hash -ne (Get-FileHash -Path $_.FullName).Hash
        })
        $changed += @(Get-ChildItem -Path $libDir -Filter *.jar -ErrorAction SilentlyContinue | Where-Object { ($sourceJars | ForEach-Object Name) -notcontains $_.Name })
        # Tomcat locks its jars while running; copying would fail halfway.
        if ($changed) { throw "Jar change for running $($inst.Service): $(($changed | ForEach-Object Name) -join ', '). Use Update-TomcatConfig.ps1 (Configure from the manager), which stops the service first." }
    }
}

# Trust store = truststore.p12 (cluster or master) plus every signer file in servers\master\trusted-certs and the cluster's trusted-certs.
$trustSource = Get-ConfigPath 'truststore.p12'
$builtTrust = $null
$trustedCerts = @(foreach ($d in (Join-Path $PSScriptRoot '..\servers\master\trusted-certs'), (Join-Path $levelDir 'trusted-certs')) {
    Get-ChildItem -Path (Join-Path $d '*') -File -Include *.cer, *.crt, *.pem, *.der -ErrorAction SilentlyContinue
})
if ($trustedCerts) {
    $javaHome = if ($env:JAVA_HOME) { $env:JAVA_HOME } else { [Environment]::GetEnvironmentVariable('JAVA_HOME', 'Machine') }
    $keytool = Join-Path "$javaHome" 'bin\keytool.exe'
    if (-not $javaHome -or -not (Test-Path $keytool)) { throw "keytool.exe not found under JAVA_HOME '$javaHome'. It is needed to add the trusted-certs files to the trust store." }
    function Invoke-Keytool {
        param([string[]]$KeytoolArgs)
        $ErrorActionPreference = 'Continue'
        $out = & $keytool @KeytoolArgs 2>&1 | Out-String
        [pscustomobject]@{ Exit = $LASTEXITCODE; Output = $out.Trim() }
    }
    $builtTrust = Join-Path ([IO.Path]::GetTempPath()) "truststore-$Level-$PID.p12"
    Remove-Item -Path $builtTrust -Force -ErrorAction SilentlyContinue
    if (Test-Path $trustSource) { Copy-Item -Path $trustSource -Destination $builtTrust -Force }
    else {
        # No truststore.p12 of the site: start from the JDK's own CA list (kept current by Java patches), under the platform's password.
        $cacerts = Join-Path $javaHome 'lib\security\cacerts'
        if (-not (Test-Path $cacerts)) { throw "No truststore.p12 in the master and no $cacerts to start the trust store from." }
        Copy-Item -Path $cacerts -Destination $builtTrust -Force
        $r = Invoke-Keytool @('-storepasswd', '-keystore', $builtTrust, '-storetype', 'PKCS12', '-storepass', 'changeit', '-new', (Get-HostSecret 'TC_TRUSTSTORE_PASSWORD'))
        if ($r.Exit -ne 0) { throw "Could not take over $cacerts as the trust store (its password is not the JDK default 'changeit'?): $($r.Output)" }
    }
    $storeArgs = @('-keystore', $builtTrust, '-storetype', 'PKCS12', '-storepass', (Get-HostSecret 'TC_TRUSTSTORE_PASSWORD'))
    foreach ($f in $trustedCerts) {
        try { $cert = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2 -ArgumentList $f.FullName }
        catch { throw "$($f.FullName) is not a certificate file. Save it as .cer or .crt (DER or Base-64)." }
        if ($cert.NotAfter -lt (Get-Date)) { Write-Log "WARN: trusted certificate $($f.FullName) expired on $($cert.NotAfter). Replace or remove it." 'WARN' }
        # The file name is the alias; a file with the same name as an entry in the base store replaces that entry.
        $alias = $f.BaseName.ToLower()
        if ((Invoke-Keytool (@('-list', '-alias', $alias) + $storeArgs)).Exit -eq 0) { Invoke-Keytool (@('-delete', '-alias', $alias) + $storeArgs) | Out-Null }
        $r = Invoke-Keytool (@('-importcert', '-noprompt', '-trustcacerts', '-alias', $alias, '-file', $f.FullName) + $storeArgs)
        if ($r.Exit -ne 0) { throw "keytool could not add $($f.FullName) to the trust store: $($r.Output)" }
        Write-Log "AUDIT trusted cert $($f.FullName) alias=$alias subject=$($cert.Subject) issuer=$($cert.Issuer) expires=$($cert.NotAfter.ToString('yyyy-MM-dd')) thumbprint=$($cert.Thumbprint)"
    }
    $trustSource = $builtTrust
    Write-Log "Trust store built: $(if (Test-Path (Get-ConfigPath 'truststore.p12')) { Get-ConfigPath 'truststore.p12' } else { "the JDK's cacerts" }) + $($trustedCerts.Count) trusted-certs file(s)"
}
# A wrong TC_TRUSTSTORE_PASSWORD stops the HTTPS connector at start-up; refuse it here instead.
if (Test-Path $trustSource) {
    $trustCheck = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2Collection
    try { $trustCheck.Import($trustSource, (Get-HostSecret 'TC_TRUSTSTORE_PASSWORD'), [System.Security.Cryptography.X509Certificates.X509KeyStorageFlags]::EphemeralKeySet) }
    catch { throw "TC_TRUSTSTORE_PASSWORD does not open $trustSource. Set it again: .\scripts\Set-TomcatSecret.ps1 -Level $Level -Name TC_TRUSTSTORE_PASSWORD (guide 6.4)." }
}
Write-Log 'Pre-checks passed: XML valid, no jar change on a running instance'
if ($ValidateOnly) { if ($builtTrust) { Remove-Item -Path $builtTrust -Force }; Write-Log 'Validate only: no change made.'; return }

# Only Administrators and SYSTEM may change files under the Tomcat root; the service account reads, and writes only to the folders granted below.
# Every cluster on this host shares HostRoot, so the service accounts of all of them keep read access (a cluster's install must not
# take it away from another cluster's account: its Tomcat could no longer read its own instance folder).
$hostAccounts = @(@($ServiceAccount) + @(Get-HostServiceAccounts -LevelsDir (Join-Path $PSScriptRoot '..\servers\levels') -HostName $hostName) | Group-Object { Get-AccountSid $_ } | ForEach-Object { $_.Group[0] })
$expectedAcl = @('BUILTIN\Administrators', 'NT AUTHORITY\SYSTEM') + $hostAccounts + @($readGroup | Where-Object { $_ })
foreach ($root in @($TomcatRoot, $BaseRoot | Select-Object -Unique)) {
    $acl = Get-Acl -Path $root
    $extra = Get-UnexpectedIdentity -Acl $acl -Allowed $expectedAcl
    $missing = @($hostAccounts | Where-Object { $a = Get-AccountSid $_; -not @($acl.Access | Where-Object { (Get-AccountSid $_.IdentityReference.Value) -eq $a }).Count })
    $hasGroup = -not $readGroup -or @($acl.Access | Where-Object { (Get-AccountSid $_.IdentityReference.Value) -eq (Get-AccountSid $readGroup) }).Count -gt 0
    if ($acl.AreAccessRulesProtected -and -not $extra -and -not $missing -and $hasGroup) { continue }
    $grants = @('BUILTIN\Administrators:(OI)(CI)F', 'NT AUTHORITY\SYSTEM:(OI)(CI)F') + @($hostAccounts | ForEach-Object { "${_}:(OI)(CI)RX" }) + @(if ($readGroup) { "${readGroup}:(OI)(CI)RX" })
    icacls $root /inheritance:r /grant:r @grants | Out-Null
    foreach ($id in $extra) { icacls $root /remove:g $id | Out-Null }
    Write-Log "ACL: $root limited to Administrators and SYSTEM (full), $($hostAccounts -join ', ')$(if ($readGroup) { " and $readGroup" }) (read)$(if ($extra) { "; removed $($extra -join ', ')" })"
}
Clear-TomcatHome -CatalinaHome $catalinaHome
$distDefaults = Join-Path $catalinaHome 'dist-defaults'

foreach ($inst in $levelCfg.Instances) {
    $base = Join-Path $BaseRoot $inst.Name
    $confDir = Join-Path $base 'conf'
    $maxThreads = [math]::Min($inst.MaxThreads, $threadCap)
    Write-Log "Instance $($inst.Name): service $($inst.Service), HTTP $($inst.Port), HTTPS $(if ($inst.HttpsPort) { $inst.HttpsPort } else { 'off' }), AJP $(if ($inst.AjpPort) { "$ajpAddress`:$($inst.AjpPort)" } else { 'off' }), shutdown $($inst.ShutdownPort), JMX $($inst.JmxPort), MaxThreads $maxThreads, heap $heapMb MB, base $base"

    foreach ($dir in 'conf', 'webapps', 'logs', 'temp', 'work', 'bin', 'lib') {
        New-Item -ItemType Directory -Force -Path (Join-Path $base $dir) | Out-Null
    }
    $backup = Backup-InstanceConfig -TomcatRoot $TomcatRoot -Base $base -Instance $inst.Name -Service $inst.Service -Stamp $BackupStamp
    if ($backup) { Write-Log "Backed up conf and lib of $($inst.Name) to $backup" }
    # Service account reads the instance; it writes only to its working folders.
    if (Test-InheritedGrant -Path $base -Identity $ServiceAccount -Rights ReadAndExecute) { Write-Log "ACL: $ServiceAccount read/execute on $base already in place" }
    else { icacls $base /grant "${ServiceAccount}:(OI)(CI)RX" | Out-Null; Write-Log "ACL: granted $ServiceAccount read/execute on $base" }
    # logs: granted after the Procrun update below, which resets it.
    foreach ($dir in 'temp', 'work', 'webapps') {
        if (Test-InheritedGrant -Path (Join-Path $base $dir) -Identity $ServiceAccount -Rights Modify) { continue }
        icacls (Join-Path $base $dir) /grant "${ServiceAccount}:(OI)(CI)M" | Out-Null
        Write-Log "ACL: granted $ServiceAccount modify on $(Join-Path $base $dir)"
    }
    # After a ServiceAccount change, the previous account keeps no access.
    foreach ($path in @($base) + @('logs', 'temp', 'work', 'webapps' | ForEach-Object { Join-Path $base $_ })) {
        $acl = Get-Acl -Path $path
        $old = @(Get-UnexpectedIdentity -Acl ([pscustomobject]@{ Access = @($acl.Access | Where-Object { -not $_.IsInherited }) }) -Allowed $expectedAcl)
        foreach ($id in $old) {
            icacls $path /remove:g $(if ($id -like 'S-1-*') { "*$id" } else { $id }) | Out-Null
            Write-Log "ACL: removed $id from $path"
        }
    }
    # Tomcat creates this at start-up; conf is read-only for the service account.
    New-Item -ItemType Directory -Force -Path (Join-Path $confDir 'Catalina\localhost') | Out-Null

    if (-not (Test-Path (Join-Path $confDir 'web.xml'))) {
        if (-not (Test-Path (Join-Path $distDefaults 'conf'))) { throw "Stock Tomcat conf not found in $distDefaults. Extract the Tomcat zip again into $TomcatRoot\versions." }
        Copy-Item -Path (Join-Path $distDefaults 'conf\*') -Destination $confDir -Recurse -Force
        Write-Log "Copied stock Tomcat conf to $confDir"
    }
    # Master files override the stock copies on every run.
    foreach ($master in 'web.xml', 'context.xml', 'logging.properties') {
        Copy-Item -Path (Get-ConfigPath $master) -Destination (Join-Path $confDir $master) -Force
        Write-Log "Copied master $master to $confDir (sha256 $((Get-FileHash -Path (Join-Path $confDir $master) -Algorithm SHA256).Hash))"
    }


    # The instance lib holds only the shared jars, so it mirrors the source: a renamed upgrade cannot leave two versions.
    Get-ChildItem -Path (Join-Path $base 'lib') -Filter *.jar | Where-Object { ($sourceJars | ForEach-Object Name) -notcontains $_.Name } | ForEach-Object {
        Remove-Item -Path $_.FullName -Force
        Write-Log "Removed jar $($_.Name) from $base\lib (not in the shared lib any more)"
    }
    foreach ($jar in $sourceJars) {
        $target = Join-Path $base "lib\$($jar.Name)"
        if ((Test-Path $target) -and (Get-FileHash -Path $target).Hash -eq (Get-FileHash -Path $jar.FullName).Hash) { continue }
        Copy-Item -Path $jar.FullName -Destination (Join-Path $base 'lib') -Force
        Write-Log "Copied shared jar $($jar.Name) (sha256 $((Get-FileHash -Path $jar.FullName -Algorithm SHA256).Hash)) to $base\lib"
    }

    $ctxFile = Join-Path $confDir 'context.xml'
    $ctxText = (Get-Content -Raw -Path $ctxFile).Replace('__RESOURCE_LINKS__', $resourceLinks)
    Set-Content -Path $ctxFile -Value $ctxText -Encoding UTF8
    Write-Log "Wrote resource links into $ctxFile"

    if (Test-Path $trustSource) {
        Copy-Item -Path $trustSource -Destination (Join-Path $confDir 'truststore.p12') -Force
        Write-Log "Copied truststore.p12 to $confDir (sha256 $((Get-FileHash -Path $trustSource -Algorithm SHA256).Hash))"
    }
    elseif (Test-Path (Join-Path $confDir 'truststore.p12')) {
        Remove-Item -Path (Join-Path $confDir 'truststore.p12') -Force
        Write-Log "Removed $confDir\truststore.p12: no truststore.p12 or trusted-certs in the master any more; Java uses the JDK's cacerts"
    }
    if ($inst.HttpsPort) {
        Copy-Item -Path $keystoreSource -Destination (Join-Path $confDir 'keystore.p12') -Force
        Write-Log "Copied $(Split-Path -Leaf $keystoreSource) to $confDir\keystore.p12 for HTTPS port $($inst.HttpsPort)"
    }
    elseif (Test-Path (Join-Path $confDir 'keystore.p12')) {
        Remove-Item -Path (Join-Path $confDir 'keystore.p12') -Force
        Write-Log "Removed $confDir\keystore.p12 (no HttpsPort for $($inst.Name))"
    }
    if ($levelCfg.ContainsKey('SecureCookies') -and -not $levelCfg.SecureCookies) {
        (Get-Content -Raw -Path (Join-Path $confDir 'web.xml')) -replace '<secure>true</secure>', '<secure>false</secure>' | Set-Content -Path (Join-Path $confDir 'web.xml') -Encoding UTF8
        Write-Log "WARN: secure cookies disabled in web.xml for level $Level" 'WARN'
    }

    # JMX login for APM: the JDK replaces the clear password with a hash when Tomcat starts. The file is rewritten only when
    # the password or the service account changed (fingerprint in the service key, next to the password itself).
    $jmxAccess = Join-Path $confDir 'jmxremote.access'
    $jmxPassword = Join-Path $confDir 'jmxremote.password'
    Set-Content -Path $jmxAccess -Value "$jmxUser readonly" -Encoding ASCII
    $svcKey = "HKLM:\SYSTEM\CurrentControlSet\Services\$($inst.Service)"
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $jmxStamp = [BitConverter]::ToString($sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes("$($inst.Service)`n$ServiceAccount`n$jmxUser`n$(Get-HostSecret 'TC_JMX_PASSWORD')"))) -replace '-'
    # Administrators cannot read this file or its ACL (sole entry is the service account), so the fingerprint is the check.
    $jmxOk = (Test-Path $jmxPassword) -and (Get-ItemProperty -Path $svcKey -ErrorAction SilentlyContinue).TcJmxPasswordStamp -eq $jmxStamp
    if ($jmxOk) { Write-Log "JMX login $jmxUser unchanged since the last write; jmxremote.password left as it is" }
    else {
        # JDK rejects the password file unless the service account owns it and it is its only ACL entry.
        # Take ownership first; a previous run may have left another owner or a restrictive ACL.
        if (Test-Path $jmxPassword) {
            takeown /F $jmxPassword | Out-Null
            icacls $jmxPassword /grant 'BUILTIN\Administrators:F' | Out-Null
        }
        Set-Content -Path $jmxPassword -Value "$jmxUser $(Get-HostSecret 'TC_JMX_PASSWORD')" -Encoding ASCII
        icacls $jmxPassword /reset | Out-Null
        icacls $jmxPassword /setowner $ServiceAccount | Out-Null
        icacls $jmxPassword /inheritance:r /grant:r "${ServiceAccount}:F" | Out-Null
        Set-ItemProperty -Path $svcKey -Name TcJmxPasswordStamp -Value $jmxStamp
        Write-Log "JMX login $jmxUser from TC_JMX_PASSWORD (new or changed); jmxremote.password owner $ServiceAccount, sole entry ${ServiceAccount}:F"
    }

    # Manager app: addresses come from manager-access.psd1 (cluster folder or servers\master).
    $managerDir = Join-Path $base 'webapps\manager'
    if (-not (Test-Path $managerDir)) {
        if (-not (Test-Path (Join-Path $distDefaults 'manager'))) { throw "Stock Manager app not found in $distDefaults. Extract the Tomcat zip again into $TomcatRoot\versions." }
        Copy-Item -Path (Join-Path $distDefaults 'manager') -Destination $managerDir -Recurse -Force
    }
    $managerCtx = Join-Path $managerDir 'META-INF\context.xml'
    $access = Import-PowerShellDataFile -Path (Get-ConfigPath 'manager-access.psd1')
    $localOnly = $access.AllowedAddresses -join ','
    (Get-Content -Raw -Path $managerCtx) -replace '(RemoteCIDRValve[^>]*?\sallow=")[^"]*(")', "`${1}$localOnly`${2}" |
        Set-Content -Path $managerCtx -Encoding UTF8
    Write-Log "Manager RemoteCIDRValve allow list for $($inst.Service): $localOnly"

    # Static page for the instance health check; apps have no health endpoint of their own.
    $pingDir = Join-Path $base 'webapps\ping'
    New-Item -ItemType Directory -Force -Path $pingDir | Out-Null
    Set-Content -Path (Join-Path $pingDir 'index.html') -Value 'OK' -Encoding ASCII
    Write-Log "Health page $pingDir\index.html (served at /ping/index.html)"
    # Load balancer health check page; taken offline by the HealthCheck drain (lb.html.drained), so never recreate it during a drain.
    $lbPage = Join-Path $pingDir 'lb.html'
    if (-not (Test-Path "$lbPage.drained")) { Set-Content -Path $lbPage -Value 'OK' -Encoding ASCII }
    else { Write-Log "Load balancer page $lbPage is offline (drain in progress); left offline" }

    # Manager login: the password is ${TC_MANAGER_PASSWORD}, filled by Tomcat from the service environment.
    $usersFile = Join-Path $confDir 'tomcat-users.xml'
    Set-Content -Path $usersFile -Encoding UTF8 -Value @"
<?xml version="1.0" encoding="UTF-8"?>
<tomcat-users>
  <role rolename="manager-gui"/>
  <user username="$managerUser" password="`${TC_MANAGER_PASSWORD}" roles="manager-gui"/>
</tomcat-users>
"@
    Write-Log "Manager login $managerUser from TC_MANAGER_PASSWORD in $usersFile"

    $xml = Get-ServerXml -Instance $inst
    $declared = @(Get-DeclaredApps -Base $base)
    if (-not (Test-Path (Join-Path $confDir 'apps.list'))) { Write-Log "Declared apps adopted from the WARs in $base\webapps: $(if ($declared) { $declared -join ', ' } else { 'none' })" }
    Set-Content -Path (Join-Path $confDir 'apps.list') -Value $declared -Encoding ASCII
    Set-Content -Path (Join-Path $confDir 'server.xml') -Value $xml -Encoding UTF8
    Write-Log "Rendered server.xml for $($inst.Service) at $base (sha256 $((Get-FileHash -Path (Join-Path $confDir 'server.xml') -Algorithm SHA256).Hash))"

    # AJP: Tomcat cannot filter AJP clients itself (mod_jk forwards the browser address), so the firewall does.
    foreach ($fw in @(
            @{ Kind = 'HTTP'; Port = $inst.Port; From = $httpAllowedFrom; Local = 'Any'; Who = 'monitoring (manager-access.psd1) and web tier (HttpAllowedFrom)' }
            @{ Kind = 'HTTPS'; Port = $inst.HttpsPort; From = $httpsAllowedFrom; Local = 'Any';             Who = 'load balancer (HttpsAllowedFrom)' }
                        @{ Kind = 'AJP'; Port = $inst.AjpPort; From = $ajpAllowedFrom; Local = $(if ($ajpAddress) { $ajpAddress } else { 'Any' }); Who = 'web servers (AjpAllowedFrom)' }
            @{ Kind = 'JMX'; Port = $inst.JmxPort; From = $jmxAllowedFrom; Local = 'Any'; Who = 'APM (JmxAllowedFrom)' })) {
        $rule = "Tomcat-$($fw.Kind)-$($inst.Service)"
        Remove-NetFirewallRule -Name $rule -ErrorAction SilentlyContinue
        if (-not $fw.Port -or $fw.Port -lt 1) { continue }
        if ($fw.From.Count) {
            New-NetFirewallRule -Name $rule -DisplayName "Tomcat $($fw.Kind) $($inst.Service)" -Direction Inbound -Protocol TCP -LocalPort $fw.Port -LocalAddress $fw.Local -RemoteAddress $fw.From -Action Allow -Profile Any | Out-Null
            Write-Log "Firewall rule ${rule}: inbound TCP $($fw.Port) allowed only from $($fw.From -join ', ')"
        }
        else { Write-Log "Firewall: $($fw.Kind) port $($fw.Port) of $($inst.Service) has no allow-list for $($fw.Who); $(if ($fwOff) { 'reachable from any address: Windows Firewall is off' } elseif ($exposedBy) { 'reachable from the network through the other rule(s) above' } else { 'no firewall rule allows it, so it is blocked where Windows Firewall is enforced (the security report tests this live from the manager)' })" }
    }

    $jmxOptions = @(
        '-Dcom.sun.management.jmxremote=true',
        "-Dcom.sun.management.jmxremote.port=$($inst.JmxPort)",
        "-Dcom.sun.management.jmxremote.rmi.port=$($inst.JmxPort)",
        '-Dcom.sun.management.jmxremote.authenticate=true',
        "-Dcom.sun.management.jmxremote.access.file=$confDir\jmxremote.access",
        "-Dcom.sun.management.jmxremote.password.file=$confDir\jmxremote.password",
        "-Djava.rmi.server.hostname=$hostName"
    )
    # Protect both the RMI registry lookup and the JMX connection when remote JMX is enabled.
    $jmxOptions += if ($jmxSsl) {
        '-Dcom.sun.management.jmxremote.ssl=true'
        '-Dcom.sun.management.jmxremote.registry.ssl=true'
        '-Dcom.sun.management.jmxremote.ssl.enabled.protocols=TLSv1.2,TLSv1.3'
        '-Dcom.sun.management.jmxremote.ssl.enabled.cipher.suites=TLS_AES_256_GCM_SHA384,TLS_AES_128_GCM_SHA256,TLS_CHACHA20_POLY1305_SHA256,TLS_ECDHE_RSA_WITH_AES_256_GCM_SHA384,TLS_ECDHE_RSA_WITH_AES_128_GCM_SHA256,TLS_ECDHE_RSA_WITH_CHACHA20_POLY1305_SHA256,TLS_ECDHE_ECDSA_WITH_AES_256_GCM_SHA384,TLS_ECDHE_ECDSA_WITH_AES_128_GCM_SHA256,TLS_ECDHE_ECDSA_WITH_CHACHA20_POLY1305_SHA256'
        "-Djavax.net.ssl.keyStore=$confDir\keystore.p12"
        '-Djavax.net.ssl.keyStoreType=PKCS12'
        "-Djavax.net.ssl.keyStorePassword=$keystorePassword"
    }
    else {
        '-Dcom.sun.management.jmxremote.ssl=false'
        '-Dcom.sun.management.jmxremote.registry.ssl=false'
    }
    Write-Log "JMX for $($inst.Service): port $($inst.JmxPort), password required, $(if ($jmxSsl) { 'TLS 1.2/1.3' } else { 'no TLS (JmxSsl off)' })"
    # Java-level master settings: servers/master/jvm.options.
    $masterJvm = Get-Content -Path (Get-ConfigPath 'jvm.options') |
        Where-Object { $_.Trim() -and $_ -notmatch '^\s*#' } |
        ForEach-Object { $_.Trim().Replace('__BASE__', $base) }

    $existingSvc = Get-Service -Name $inst.Service -ErrorAction SilentlyContinue
    if ($existingSvc) { Write-Log "Service $($inst.Service) already exists (status $($existingSvc.Status)); updating settings" } else { Write-Log "Service $($inst.Service) not found; installing" }
    if (-not $existingSvc) {
        $env:CATALINA_HOME = $catalinaHome
        $env:CATALINA_BASE = $base
        $installExit = Invoke-NativeTool -Path (Join-Path $catalinaHome 'bin\service.bat') -Arguments 'install', $inst.Service
        Remove-Item Env:CATALINA_HOME, Env:CATALINA_BASE -ErrorAction SilentlyContinue
        if ($installExit -ne 0) { throw "service.bat install failed for $($inst.Service)." }
        Write-Log "Installed $($inst.Service) with service.bat (CATALINA_BASE $base)"
    }

    $exe = Join-Path $catalinaHome 'bin\tomcat11.exe'
    $updateExit = Invoke-NativeTool -Path $exe -Arguments "//US//$($inst.Service)", "--JvmMs=$heapMb", "--JvmMx=$heapMb", '--StartMode=jvm', '--StartClass=org.apache.catalina.startup.Bootstrap', '--StartParams=start', '--StopMode=jvm', '--StopClass=org.apache.catalina.startup.Bootstrap', '--StopParams=stop'
    if ($updateExit -ne 0) { throw "tomcat11.exe failed to update $($inst.Service)." }
    Write-Log "Procrun heap set for $($inst.Service): JvmMs/JvmMx $heapMb MB, StartMode jvm, StopMode jvm"
    # Procrun resets the service user's rights on its log folder (CATALINA_BASE\logs) to read and write without delete on every
    # update, so Tomcat could not remove old log files. Put Modify back when it is missing.
    $logsDir = Join-Path $base 'logs'
    if (-not (Test-InheritedGrant -Path $logsDir -Identity $ServiceAccount -Rights Modify)) {
        icacls $logsDir /grant "${ServiceAccount}:(OI)(CI)M" | Out-Null
        Write-Log "ACL: modify for $ServiceAccount on $logsDir restored after the Procrun update"
    }

    # Procrun reads JVM options from this key, not from setenv.bat.
    $procrunKey = "HKLM:\SOFTWARE\Wow6432Node\Apache Software Foundation\Procrun 2.0\$($inst.Service)\Parameters\Java"
    if (-not (Test-Path $procrunKey)) { throw "Procrun settings not found for $($inst.Service)." }
    # Keep catalina.* entries from service.bat; rebuild all other options from master and JMX.
    $keep = '^-Dcatalina\.|^-Djava\.io\.tmpdir=|^-Djava\.util\.logging\.'
    $existing = @((Get-ItemProperty -Path $procrunKey).Options) | Where-Object { $_ -and $_ -match $keep }
    if (-not $existing) { throw "No catalina.* options found for $($inst.Service); reinstall the service." }
    $trustOptions = @()
    $trustFile = Join-Path $confDir 'truststore.p12'
    if (Test-Path $trustFile) {
        $trustOptions = @(
            "-Djavax.net.ssl.trustStore=$trustFile",
            '-Djavax.net.ssl.trustStoreType=PKCS12',
            "-Djavax.net.ssl.trustStorePassword=$(Get-HostSecret 'TC_TRUSTSTORE_PASSWORD')"
        )
    }
    $secretOptions = @('-Dorg.apache.tomcat.util.digester.PROPERTY_SOURCE=org.apache.tomcat.util.digester.EnvironmentPropertySource')
    Set-ItemProperty -Path $procrunKey -Name Options -Value @($existing + $masterJvm + $jmxOptions + $trustOptions + $secretOptions) -Type MultiString
    Write-Log "Procrun Options for $($inst.Service) rewritten: $(@($existing).Count) catalina entries kept, $(@($masterJvm).Count) master JVM options, $(@($jmxOptions).Count) JMX options, $(@($trustOptions).Count) truststore options, environment property source (values not logged)"

    # The service environment holds the passwords and the Procrun key the trust store (and JMX key) password: no read access for ordinary users.
    $svcKey = "HKLM:\SYSTEM\CurrentControlSet\Services\$($inst.Service)"
    Remove-ItemProperty -Path $svcKey -Name EnvironmentBeforeChange -ErrorAction SilentlyContinue
    foreach ($regKey in $svcKey, (Split-Path -Parent (Split-Path -Parent $procrunKey))) { Protect-RegistryKey -Path $regKey -ReadOnly $ServiceAccount }
    Write-Log "Service and Procrun registry keys of $($inst.Service) limited to Administrators, SYSTEM (full) and $ServiceAccount (read)"

    # Two automatic restarts a day, then none: a service that keeps failing (wrong password, port taken) must not restart
    # forever, which floods the logs and can lock the service account with repeated failed logons.
    sc.exe failure $inst.Service reset= 86400 actions= restart/60000/restart/120000/""/0 | Out-Null
    if ($LASTEXITCODE -eq 0) { Write-Log "Recovery set for $($inst.Service): restart after 60 s, then after 120 s, then no more until the counter resets (86400 s)" }
    else {
        sc.exe failure $inst.Service reset= 86400 actions= restart/60000/restart/120000 | Out-Null
        if ($LASTEXITCODE -eq 0) { Write-Log "WARN: Windows did not keep the 'no action' step for $($inst.Service): recovery is restart after 60 s, then every 120 s while it keeps failing. Watch for a service that restarts in a loop (wrong password, port taken)." 'WARN' }
        else { Write-Log "WARN: could not set the recovery actions of $($inst.Service) (sc.exe exit $LASTEXITCODE); a crash is not restarted automatically." 'WARN' }
    }

    Set-Service -Name $inst.Service -StartupType $startupType
    Write-Log "Registered $($inst.Service): heap $heapMb MB, MaxThreads $maxThreads, startup $startupType, logon $ServiceAccount"
}

# One archive task per host; re-running the installer updates it in place.
$archiveScript = Join-Path $PSScriptRoot 'Archive-TomcatLogs.ps1'
$archiveAction = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -ExecutionPolicy Bypass -File `"$archiveScript`""
$archiveTrigger = New-ScheduledTaskTrigger -Daily -At 02:00
$archiveSettings = New-ScheduledTaskSettingsSet -StartWhenAvailable -Priority 7
Register-ScheduledTask -TaskName 'Tomcat-Archive-Logs' -Action $archiveAction -Trigger $archiveTrigger -Settings $archiveSettings -User 'SYSTEM' -RunLevel Highest -Force | Out-Null
Write-Log "Registered scheduled task Tomcat-Archive-Logs (daily 02:00, user SYSTEM, every cluster of this host, script $archiveScript)"

Write-Log "AUDIT run end: status=SUCCESS duration=$([int]((Get-Date) - $runStart).TotalSeconds) s user=$($identity.Name)"
Write-ChangeRecord -TomcatRoot $TomcatRoot -Level $Level -Action 'install' -Result 'SUCCESS' -Detail "backup $BackupStamp" -NoNotify:$HostLockHeld
if ($builtTrust) { Remove-Item -Path $builtTrust -Force -ErrorAction SilentlyContinue }
Exit-HostLock
if (-not $HostLockHeld) {
    Write-Log 'Done. Services are installed but not started. Start them after WAR deployment checks.'
    $names = @($levelCfg.Instances | ForEach-Object { $_.Service })
    Write-Host ''
    Write-Host ('=' * 90) -ForegroundColor Green
    Write-Host "RESULT: SUCCESS - $Level installed on $hostName ($($names -join ', '); not started)." -ForegroundColor Green
    if ($isStandby) { Write-Host 'Next:   standby host: leave the services stopped; they are started only on a failover.' -ForegroundColor Green }
    else {
        Write-Host "Next:   start and check:  $(($names | ForEach-Object { "Start-Service $_" }) -join '; ')" -ForegroundColor Green
        foreach ($i in $levelCfg.Instances) { Write-Host "        (Invoke-WebRequest -UseBasicParsing http://localhost:$($i.Port)$(if ($i.HealthPath) { $i.HealthPath } else { '/ping/index.html' })).StatusCode    # 200" -ForegroundColor Green }
    }
    $otherHosts = @($levelCfg.Servers | Where-Object { $_ -ne $hostName })
    if ($otherHosts -and $env:TOMCAT_CHANGE_SOURCE -notlike 'manager*') {
        Write-Host "        This script installs only on this computer ($hostName). To install the other host(s) of ${Level} ($($otherHosts -join ', '))" -ForegroundColor Green
        Write-Host "        in one run, use the deployment manager: Invoke-Cluster.ps1 -Level $Level -Action Install with the Tomcat zip and its -ExpectedSha256 (and the JDK zip with -ExpectedJdkSha256, if used; guide section 4)." -ForegroundColor Green
    }
    Write-Host ('=' * 90) -ForegroundColor Green
}
exit 0

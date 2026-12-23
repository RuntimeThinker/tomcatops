#Requires -Version 5.1
<#
First-time setup of the platform configuration for a new organisation or location.

Asks the questions (or reads them from -AnswerFile), checks the answers, and writes the site configuration into
servers\ of this platform folder:
  servers\master\settings.psd1        HostRoot, ManagerRoot, ReadAccessGroup
  servers\master\regions.psd1         region names and which are under change control
  servers\master\managers.psd1        deployment managers and the regions each may change
  servers\master\notify.psd1          e-mail notification
  servers\master\manager-access.psd1  monitoring and APM addresses
  servers\levels\<cluster>\           level.psd1, apps.psd1, global-resources.xml for each cluster
Writes no passwords and changes no server. Every interactive run first saves the answers to -SaveAnswerFile,
so the same setup can be repeated (or corrected and re-run) with -AnswerFile.

Refuses to overwrite a configured platform unless -Force is given; with -Force the current servers folder is
first copied next to the platform folder (servers-backup-<time>).

  .\scripts\Initialize-Platform.ps1                                    # interactive
  .\scripts\Initialize-Platform.ps1 -AnswerFile .\site-answers.psd1    # from a file (example: templates\site-answers.example.psd1)
  .\scripts\Initialize-Platform.ps1 -AddCluster                        # add a cluster later (questions, or -AnswerFile with Levels only)
  .\scripts\Initialize-Platform.ps1 -InstallManager                    # on a manager: install this configured folder as its master
Remove a cluster with Invoke-Cluster.ps1 -Action Decommission, for example: .\scripts\Invoke-Cluster.ps1 -Level web-test -Action Decommission
#>
[CmdletBinding()]
param(
    [string]$AnswerFile,
    # Interactive runs save the answers here before anything is written. Default: next to the platform folder.
    [string]$SaveAnswerFile,
    # Add one or more clusters to a configured platform: only the cluster questions (or Levels of -AnswerFile); nothing else changes.
    [switch]$AddCluster,
    # Copy this configured platform folder to <ManagerRoot>\platform on this computer (a manager in managers.psd1).
    [switch]$InstallManager,
    [switch]$Force
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TomcatHost.ps1')
. (Join-Path $PSScriptRoot 'PlatformConfig.ps1')
function Write-Log { param([string]$Message) Write-Host $Message }

$platform = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$servers = Join-Path $platform 'servers'
$master = Join-Path $servers 'master'
$levelsDir = Join-Path $servers 'levels'
$levelTemplate = Join-Path $platform 'templates\level'
if (-not $SaveAnswerFile) { $SaveAnswerFile = Join-Path (Split-Path -Parent $platform) 'site-answers.psd1' }



# UTF-8 with BOM: Windows PowerShell 5.1 reads a .psd1 without BOM as ANSI.
function Write-DataFile {
    param([string]$Path, [string[]]$Lines)
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $Path) | Out-Null
    [IO.File]::WriteAllText($Path, (($Lines -join "`r`n") + "`r`n"), (New-Object System.Text.UTF8Encoding($true)))
    $null = Import-PowerShellDataFile -Path $Path
    Write-Host "  wrote $($Path.Substring($platform.Length + 1))"
}

# --- Questions --------------------------------------------------------------------------------------
function Read-Value {
    param([string]$Prompt, [string]$Default, [string]$Pattern, [string]$Hint, [switch]$AllowEmpty)
    while ($true) {
        $answer = Read-Host $(if ($Default) { "$Prompt [$Default]" } else { $Prompt })
        $answer = "$answer".Trim()
        if (-not $answer) { $answer = $Default }
        if (-not $answer) { if ($AllowEmpty) { return '' } else { Write-Host '  A value is required.' -ForegroundColor Yellow; continue } }
        if ($Pattern -and $answer -notmatch $Pattern) { Write-Host "  Not valid. $Hint" -ForegroundColor Yellow; continue }
        return $answer
    }
}

function Read-List {
    param([string]$Prompt, [string[]]$Default, [string]$Pattern, [string]$Hint, [switch]$AllowEmpty)
    while ($true) {
        $raw = Read-Value -Prompt "$Prompt (comma-separated)" -Default ($Default -join ',') -AllowEmpty:$AllowEmpty
        $items = @($raw -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
        $bad = @($items | Where-Object { $Pattern -and $_ -notmatch $Pattern })
        if ($bad) { Write-Host "  Not valid: $($bad -join ', '). $Hint" -ForegroundColor Yellow; continue }
        return , $items
    }
}

function Read-YesNo {
    param([string]$Prompt, [bool]$Default)
    $answer = Read-Value -Prompt "$Prompt (y/n)" -Default $(if ($Default) { 'y' } else { 'n' }) -Pattern '^(y|n|yes|no)$' -Hint 'Answer y or n.'
    return $answer -like 'y*'
}

function Read-Port {
    param([string]$Prompt, [int]$Default, [switch]$AllowNone)
    $hint = if ($AllowNone) { 'A port 1024-65535, or 0 for none.' } else { 'A port 1024-65535.' }
    while ($true) {
        $v = [int](Read-Value -Prompt $Prompt -Default "$Default" -Pattern '^\d+$' -Hint $hint)
        if (($AllowNone -and $v -eq 0) -or ($v -ge 1024 -and $v -le 65535)) { return $v }
        Write-Host "  $hint" -ForegroundColor Yellow
    }
}

function Read-Answers {
    Write-Host ''
    Write-Host 'Tomcat platform - first-time setup. Press Enter to accept the value in [brackets].' -ForegroundColor Cyan
    Write-Host ''
    Write-Host '1. Install folders (full local paths, the same on every server)' -ForegroundColor Cyan
    $a = [ordered]@{}
    $a.HostRoot = Read-Value 'Tomcat root on every Tomcat host' 'D:\tomcat' '^[A-Za-z]:\\[^\\]' 'For example D:\tomcat.'
    # The folder that holds this platform folder: extracting the package into the manager folder makes it the master in place.
    # Offered only when that folder holds nothing but platform files (the manager limits ManagerRoot to Administrators).
    $here = Split-Path -Parent $platform
    $hereOwn = -not @(Get-ChildItem -Path $here -Force | Where-Object { -not (Test-ManagerRootItem -Name $_.Name) }).Count
    $a.ManagerRoot = Read-Value 'Root on the deployment manager(s): a folder of its own, only for the platform' $(if ($hereOwn) { $here } else { 'D:\tomcat-manager' }) '^[A-Za-z]:\\[^\\]' 'For example D:\tomcat-manager.'
    $a.ReadAccessGroup = Read-Value 'AD group with read-only access to those folders (DOMAIN\group, Enter for none)' '' '^[^\\\s]+\\[^\\]+$' 'Use DOMAIN\group.' -AllowEmpty

    Write-Host ''
    Write-Host '2. Regions (environments), for example staging, production, dr' -ForegroundColor Cyan
    $regionNames = Read-List 'Region names' @('staging', 'production') $namePattern 'Lower-case letters, digits and -.'
    $a.Regions = [ordered]@{}
    foreach ($r in $regionNames) {
        $a.Regions[$r] = @{ ChangeControl = (Read-YesNo "Is '$r' under change control (change number and typed confirmation required)" ($r -match 'prod|dr|live')) }
    }

    Write-Host ''
    Write-Host '3. Deployment managers: the server that runs every change for a region' -ForegroundColor Cyan
    $a.Managers = [ordered]@{}
    foreach ($r in $regionNames) {
        $m = Read-Value "Computer name of the manager for '$r'" $env:COMPUTERNAME '^[A-Za-z0-9][A-Za-z0-9-]{0,14}$' 'A computer name (up to 15 letters, digits, -).'
        $m = $m.ToUpper()
        if (-not $a.Managers.Contains($m)) { $a.Managers[$m] = @() }
        $a.Managers[$m] = @($a.Managers[$m]) + $r
    }

    Write-Host ''
    Write-Host '4. E-mail notification after every change' -ForegroundColor Cyan
    $a.Notify = [ordered]@{ Enabled = $false; SmtpServer = ''; Port = 25; From = ''; To = @() }
    if (Read-YesNo 'Send e-mail notifications' $false) {
        $a.Notify.Enabled = $true
        $a.Notify.SmtpServer = Read-Value 'SMTP relay (accepts mail from every server without authentication)' '' '^[A-Za-z0-9.-]+$' 'A host name.'
        $a.Notify.Port = [int](Read-Value 'SMTP port' '25' '^\d+$' 'A number.')
        $a.Notify.From = Read-Value 'Sender, for example Tomcat Manager <tomcat@example.com>' '' '@' 'An e-mail address.'
        $a.Notify.To = Read-List 'Recipients' @() '^[^@\s]+@[^@\s]+$' 'E-mail addresses.'
    }

    Write-Host ''
    Write-Host '5. Monitoring access (Enter for none: local access only)' -ForegroundColor Cyan
    $a.ManagerAccess = [ordered]@{
        AllowedAddresses = Read-List 'Monitoring addresses allowed to the Tomcat Manager app and HTTP ports, as CIDR (for example 192.0.2.50/32)' @() '^[0-9.]+/\d{1,2}$' 'IPv4 CIDR, for example 192.0.2.50/32.' -AllowEmpty
        JmxAllowedFrom   = Read-List 'APM addresses allowed on the JMX ports (IPv4 or CIDR)' @() '^[0-9.]+(/\d{1,2})?$' 'IPv4 address or CIDR.' -AllowEmpty
    }

    Write-Host ''
    Write-Host '6. Clusters: hosts that run the same Tomcat instances with the same configuration' -ForegroundColor Cyan
    $a.Levels = Read-Clusters -RegionNames $regionNames -Regions $a.Regions
    return $a
}

# Cluster questions; also used alone by -AddCluster. NextPort: first HTTP port offered.
function Read-Clusters {
    param([string[]]$RegionNames, $Regions, [int]$NextPort = 18080)
    $regionNames = $RegionNames
    $levels = @()
    $nextPort = $NextPort
    while ($true) {
        Write-Host ''
        $name = Read-Value "Cluster name (for example web-$($regionNames[0]); Enter to finish)" '' $namePattern 'Lower-case letters, digits and -.' -AllowEmpty
        if (-not $name) { if ($levels.Count) { break } else { Write-Host '  Add at least one cluster.' -ForegroundColor Yellow; continue } }
        $l = [ordered]@{ Name = $name }
        $l.Region = if ($regionNames.Count -eq 1) { $regionNames[0] } else { Read-Value "Region ($($regionNames -join ', '))" $regionNames[0] "^($($regionNames -join '|'))$" "One of: $($regionNames -join ', ')." }
        $l.ServiceAccount = Read-Value 'Service account the Tomcat services log on as (DOMAIN\account, DOMAIN\gmsa$, or NT AUTHORITY\LocalService)' '' '^[^\\]+\\[^\\\s]+$' 'Use DOMAIN\account.'
        $l.Servers = Read-List 'Tomcat host computer names' @() '^[A-Za-z0-9][A-Za-z0-9.-]*$' 'Computer names.'
        $l.Frontend = Read-Value "Front end: None; ModJk (IHS, Apache httpd or IIS with mod_jk); ApacheProxy (Apache httpd mod_proxy_balancer); HealthCheck (load balancer that checks /ping/lb.html: HAProxy, F5, Kemp, nginx Plus, IIS ARR, cloud); Nginx (nginx open source)" 'None' "^($($frontends -join '|'))$" "One of: $($frontends -join ', ')."
        $type = ConvertTo-FrontendType $l.Frontend
        $useAjp = $false
        if ($type -in 'HealthCheck', 'Nginx') {
            $who = if ($type -eq 'Nginx') { 'nginx' } else { 'The load balancer' }
            $proto = Read-Value "$who connects to Tomcat over (http/https)" 'https' '^(http|https)$' 'http or https.'
            $lbAddr = Read-List "$who addresses allowed on those ports" @() '^[0-9.]+(/\d{1,2})?$' 'IPv4 address or CIDR.'
            if ($proto -eq 'https') { $l.HttpsAllowedFrom = $lbAddr } else { $l.HttpAllowedFrom = $lbAddr }
            if ($type -eq 'HealthCheck') { $l.DrainSeconds = [int](Read-Value 'Seconds the load balancer needs to take a host out (check interval x failures, plus margin)' '30' '^\d+$' 'A number.') }
            else { $l.DrainSeconds = [int](Read-Value 'Seconds nginx needs to use a restarted host again (fail_timeout of the upstream, plus margin)' '15' '^\d+$' 'A number.') }
        }
        if ($type -in 'ModJk', 'ApacheProxy') {
            $useAjp = $type -eq 'ModJk' -or (Read-Value 'mod_proxy connects to Tomcat over (ajp/http)' 'ajp' '^(ajp|http)$' 'ajp or http.') -eq 'ajp'
            $webAddr = Read-List 'Web server addresses allowed on those ports' @() '^[0-9.]+(/\d{1,2})?$' 'IPv4 address or CIDR.'
            if ($useAjp) { $l.AjpAllowedFrom = $webAddr } else { $l.HttpAllowedFrom = $webAddr }
            $what = if ($type -eq 'ModJk') { 'jkstatus URL on each web server, for example http://192.0.2.10:8090/jkstatus' } else { 'balancer-manager URL on each web server, for example http://192.0.2.10:8090/balancer-manager' }
            $l.StatusUrls = Read-List $what @() '^https?://' 'A URL.'
            $l.Routes = [ordered]@{}
            $i = 1
            foreach ($s in $l.Servers) { $l.Routes[$s] = Read-Value "Route for $s (jvmRoute prefix and balancer member name)" ('node{0:D2}' -f $i) '^[A-Za-z0-9_]+$' 'Letters, digits and _.'; $i++ }
        }
        $l.Ha = 'none'
        if (@($l.Servers).Count -eq 2 -and (Read-YesNo 'Active-passive (apps run on one host only, for example scheduled jobs)' $false)) {
            $l.Ha = 'active-passive'
            $l.Standby = Read-Value "Standby host ($($l.Servers -join ', '))" $l.Servers[1] "^($(($l.Servers | ForEach-Object { [regex]::Escape($_) }) -join '|'))$" 'One of the cluster hosts.'
        }
        $l.Instances = @()
        foreach ($instName in (Read-List 'Tomcat instance names on each host (for example app, or critical,standard)' @('app') $namePattern 'Lower-case letters, digits and -.')) {
            Write-Host "  Instance '$instName'"
            $inst = [ordered]@{ Name = $instName }
            $inst.Port = Read-Port '    HTTP port' $nextPort
            $inst.HttpsPort = Read-Port '    HTTPS port (0 = none)' ($inst.Port + 400) -AllowNone
            if ($useAjp) { $inst.AjpPort = Read-Port '    AJP port' ($inst.Port + 10) }
            $inst.JmxPort = Read-Port '    JMX port' ($inst.Port + 100)
            $inst.MaxThreads = [int](Read-Value '    Max threads' '200' '^\d+$' 'A number.')
            if (-not $inst.HttpsPort) { $inst.Remove('HttpsPort') }
            $l.Instances += $inst
            $nextPort = $inst.Port + 1
        }
        if ($Regions[$l.Region].ChangeControl -and @($l.Instances | Where-Object { $_.HttpsPort }).Count) {
            $l.SelfSignedCertificate = Read-YesNo 'Use a self-signed HTTPS certificate on each host (n = you will supply a CA-issued keystore)' $true
        }
        $levels += $l
    }
    return , $levels
}




# --- Output files ---------------------------------------------------------------------------------
function Write-Site {
    param($Site)
    $current = if (Test-Path (Join-Path $master 'settings.psd1')) { Import-PowerShellDataFile -Path (Join-Path $master 'settings.psd1') } else { @{} }
    $certYears = [int](Get-Default $current 'SelfSignedCertYears' 50)
    Write-DataFile (Join-Path $master 'settings.psd1') @(
        '@{'
        '    # Install locations (full local paths). Scripts use these unless -TomcatRoot (or another path parameter) is given.'
        '    # HostRoot: on every Tomcat host - Tomcat versions (current), instances, logs, backups; the platform mirror is HostRoot\platform.'
        '    # ManagerRoot: on each deployment manager - the master (ManagerRoot\platform), logs, master-backups, artifacts.'
        '    # Changing them for an existing platform means moving the folders and re-registering the services (guide section 2).'
        "    HostRoot               = $(ConvertTo-Literal $Site.HostRoot)"
        "    ManagerRoot            = $(ConvertTo-Literal $Site.ManagerRoot)"
        '    # No passwords here. Each host keeps its own, set with Set-TomcatSecret.ps1 (guide 6.4).'
        "    SelfSignedCertYears    = $certYears          # validity of the self-signed HTTPS certificate each host creates for itself"
        '    # AD group of the platform admins (DOMAIN\name): read-only on HostRoot and ManagerRoot, so File Explorer opens them'
        '    # without the UAC prompt. Certificates and jmxremote.password stay excluded. Empty: Administrators only.'
        "    ReadAccessGroup        = $(ConvertTo-Literal $Site.ReadAccessGroup)"
        '}'
    )
    Write-DataFile (Join-Path $master 'regions.psd1') (@(
        '# Rules of each region. Every level.psd1 names its Region; that region must be listed here.'
        '# ChangeControl = $true (production-like): -ChangeRef required, the operator types the cluster name(s) to confirm,'
        '#   self-signed HTTPS only with SelfSignedCertificate = $true in level.psd1, strict cookie and certificate checks.'
        '# ChangeControl = $false (test-like): none of the above.'
        '@{'
    ) + @(foreach ($r in $Site.Regions.Keys) { "    $(ConvertTo-Literal $r) = @{ ChangeControl = $(ConvertTo-Literal $Site.Regions[$r].ChangeControl) }" }) + '}')
    Write-DataFile (Join-Path $master 'managers.psd1') (@(
        '# Deployment managers and the regions each may change. A manager refuses levels from any other region.'
        '# Key: the manager''s computer name ($env:COMPUTERNAME). Each region belongs to exactly one manager.'
        '@{'
    ) + @(foreach ($m in $Site.Managers.Keys) { "    $(ConvertTo-Literal $m) = $(ConvertTo-Literal @($Site.Managers[$m]))" }) + '}')
    $nt = $Site.Notify
    Write-DataFile (Join-Path $master 'notify.psd1') @(
        '# E-mail notification for every change (install, config update, restart, deploy, rollback, patch, sync).'
        '# Local runs send one mail per host; manager runs one mail per run. A cluster adds its own team with NotifyTo in level.psd1.'
        '# A mail failure never stops a change.'
        '@{'
        "    Enabled    = $(ConvertTo-Literal $nt.Enabled)"
        "    SmtpServer = $(ConvertTo-Literal $nt.SmtpServer)"
        "    Port       = $($nt.Port)                    # relay without authentication"
        "    From       = $(ConvertTo-Literal $nt.From)"
        "    To         = $(ConvertTo-Literal @($nt.To))"
        '}'
    )
    $local = @('127.0.0.0/8', '::1/128')
    $jmxSsl = (@($Site.ManagerAccess.JmxAllowedFrom | Where-Object { $_ }).Count -gt 0)
    Write-DataFile (Join-Path $master 'manager-access.psd1') @(
        '# Client addresses allowed to open the Tomcat Manager app, as CIDR ranges (RemoteCIDRValve). Localhost is always included.'
        '# The non-local addresses are also the only remote clients allowed on the HTTP port (Windows Firewall rule per instance).'
        '@{'
        "    AllowedAddresses = $(ConvertTo-Literal @($local + @($Site.ManagerAccess.AllowedAddresses | Where-Object { $local -notcontains $_ })))"
        '    # APM servers allowed on the JMX ports (IPv4 or CIDR). Remote access requires TLS and an HTTPS certificate on every instance.'
        "    JmxAllowedFrom   = $(ConvertTo-Literal @($Site.ManagerAccess.JmxAllowedFrom))"
        '    # Remote JMX automatically enables TLS; APM clients must trust the instance certificate and support TLS for the RMI registry.'
        "    JmxSsl = $(ConvertTo-Literal $jmxSsl)"
        '}'
    )
    New-Item -ItemType Directory -Force -Path (Join-Path $master 'trusted-certs'), (Join-Path $master 'lib') | Out-Null
    foreach ($l in $Site.Levels) { Write-Level $l }
}

# One cluster folder: level.psd1 from the site object, apps.psd1 and global-resources.xml from the template.
function Write-Level {
    param($l)
    $dir = Join-Path $levelsDir $l.Name
    $lines = @(
        "# Cluster $($l.Name). Written by Initialize-Platform.ps1 on $(Get-Date -Format 'yyyy-MM-dd'); edit here from now on (guide section 3)."
        '# MaxThreads is a ceiling; heap and threads come from host sizing (servers/master/sizing.psd1).'
        '# Every key is explained in templates\level\level.psd1.'
        '@{'
        "    Level          = $(ConvertTo-Literal $l.Name)"
        "    Region         = $(ConvertTo-Literal $l.Region)"
        "    ServiceAccount = $(ConvertTo-Literal $l.ServiceAccount)"
        "    Frontend       = $(ConvertTo-Literal $l.Frontend)"
        "    Ha             = $(ConvertTo-Literal $l.Ha)"
        "    Servers        = $(ConvertTo-Literal @($l.Servers))"
    )
    foreach ($k in $optionalLevelKeys) {
        if ($l.Contains($k)) {
            $v = $l[$k]
            if ($v -is [System.Collections.IDictionary] -or $v -is [bool] -or $v -is [string] -or $v -is [int] -or $v -is [long]) { $lines += "    $k = $(ConvertTo-Literal $v)" }
            else { $lines += "    $k = $(ConvertTo-Literal @($v))" }
        }
    }
    $lines += ''
    $lines += '    Instances = @('
    $lines += @(foreach ($i in $l.Instances) { "        $(ConvertTo-Literal $i)" })
    $lines += '    )'
    $lines += '}'
    Write-DataFile (Join-Path $dir 'level.psd1') $lines
    foreach ($f in 'apps.psd1', 'global-resources.xml') {
        Copy-Item -Path (Join-Path $levelTemplate $f) -Destination (Join-Path $dir $f) -Force
        Write-Host "  wrote $((Join-Path $dir $f).Substring($platform.Length + 1))"
    }
}

# --- Run ------------------------------------------------------------------------------------------
# Answers in the same format as -AnswerFile; -LevelsOnly writes only Levels (for -AddCluster).
function Save-Answers {
    param($Site, [string]$Path, [switch]$LevelsOnly)
    $text = @('# Answers for Initialize-Platform.ps1. Re-run with: .\scripts\Initialize-Platform.ps1 ' + $(if ($LevelsOnly) { '-AddCluster ' } else { '' }) + "-AnswerFile '$Path'", '@{')
    if (-not $LevelsOnly) { foreach ($k in 'HostRoot', 'ManagerRoot', 'ReadAccessGroup', 'Regions', 'Managers', 'Notify', 'ManagerAccess') { $text += "    $k = $(ConvertTo-Literal $Site[$k])" } }
    $text += '    Levels = @('
    foreach ($l in $Site.Levels) {
        $copy = [ordered]@{}
        foreach ($k in $l.Keys) { if ($k -ne 'Instances') { $copy[$k] = $l[$k] } }
        $lit = ConvertTo-Literal $copy
        $text += "        @{ $($lit.Substring(3, $lit.Length - 5)); Instances = @("
        $text += @(foreach ($i in $l.Instances) { "            $(ConvertTo-Literal $i)" })
        $text += '        ) }'
    }
    $text += '    )'
    $text += '}'
    [IO.File]::WriteAllText($Path, (($text -join "`r`n") + "`r`n"), (New-Object System.Text.UTF8Encoding($true)))
    Write-Host ''
    Write-Host "Answers saved to $Path (no passwords). To change something, edit it and run with -AnswerFile."
}

function Write-Blocked {
    param($Problems, [string]$Next)
    Write-Host ''
    Write-Host "RESULT: BLOCKED - $(@($Problems).Count) problem(s); nothing was written:" -ForegroundColor Yellow
    foreach ($p in $Problems) { Write-Host "  - $p" -ForegroundColor Yellow }
    Write-Host "Next:   $Next" -ForegroundColor Yellow
    exit 1
}

foreach ($f in 'level.psd1', 'apps.psd1', 'global-resources.xml') {
    if (-not (Test-Path (Join-Path $levelTemplate $f))) { throw "Template missing: $(Join-Path $levelTemplate $f). Copy the whole platform folder from the repository." }
}
$existingLevels = @(Get-ChildItem -Path $levelsDir -Directory -ErrorAction SilentlyContinue)
$managersFile = Join-Path $master 'managers.psd1'
$configured = $existingLevels.Count -or ((Test-Path $managersFile) -and -not @(Find-Placeholder -Data (Import-PowerShellDataFile -Path $managersFile)).Count)

# --- Install the master on this manager --------------------------------------------------------------
# Copies this configured platform folder to <ManagerRoot>\platform (both read from the configuration), keeping only the clusters
# of the regions this manager owns, unblocks the files and checks the result.
if ($InstallManager) {
    if (-not $configured) { Write-Blocked @('This platform folder has no configuration yet.') 'run .\scripts\Initialize-Platform.ps1 first (getting-started step 4).' }
    $problems = Test-PlatformConfig -ServersDir $servers
    if ($problems.Count) { Write-Blocked @($problems) 'fix the configuration first (.\scripts\Test-PlatformConfig.ps1).' }
    $managerRoot = (Import-PowerShellDataFile -Path (Join-Path $master 'settings.psd1')).ManagerRoot
    $managers = Import-PowerShellDataFile -Path $managersFile
    $me = $env:COMPUTERNAME.ToUpper()
    $myRegions = @($managers.Keys | Where-Object { $_.ToUpper() -eq $me } | ForEach-Object { $managers[$_] })
    if (-not $myRegions.Count) { Write-Blocked @("This computer ($me) is not a deployment manager in servers\master\managers.psd1 (managers: $(@($managers.Keys) -join ', ')).") 'copy this whole platform folder to the manager and run this command there.' }
    $dest = Join-Path $managerRoot 'platform'
    $sharedWith = @(Get-ChildItem -Path $managerRoot -Force -ErrorAction SilentlyContinue | Where-Object { -not (Test-ManagerRootItem -Name $_.Name) } | ForEach-Object Name)
    if ($sharedWith -and $platform.TrimEnd('\') -ne $dest.TrimEnd('\')) { Write-Blocked @("ManagerRoot $managerRoot also holds $(($sharedWith | Select-Object -First 5) -join ', '): it must be a folder of its own (the manager limits it to Administrators).") 'use an empty folder as ManagerRoot (settings.psd1), or move those items out, then run again.' }
    if ($platform.TrimEnd('\') -eq $dest.TrimEnd('\')) {
        Write-Host "RESULT: OK - this folder is already the master ($dest)." -ForegroundColor Green
        exit 0
    }
    if (Test-Path $dest) {
        if (-not $Force) { Write-Blocked @("A master is already installed at $dest.") "to update its scripts and docs keep its configuration: guide section 12. To replace it with this folder, run again with -InstallManager -Force (the current one is kept as platform-backup-<time>)." }
        $previous = Join-Path $managerRoot "platform-backup-$(Get-Date -Format 'yyyyMMdd-HHmmss')"
        Move-Item -Path $dest -Destination $previous
        Write-Host "Previous master moved to $previous"
    }
    Write-Host ''
    Write-Host "Installing the master: $platform -> $dest (regions of $me : $($myRegions -join ', '))" -ForegroundColor Cyan
    New-Item -ItemType Directory -Force -Path $managerRoot | Out-Null
    $null = robocopy $platform $dest /E /XD (Join-Path $platform 'scripts\logs') /R:1 /W:1 /NP /NFL /NDL /NJH /NJS
    if ($LASTEXITCODE -ge 8) { throw "Copying $platform to $dest failed (robocopy code $LASTEXITCODE)." }
    # A master holds only its own regions' clusters: they are mirrored to its hosts, with everything in them.
    foreach ($d in @(Get-ChildItem -Path (Join-Path $dest 'servers\levels') -Directory -ErrorAction SilentlyContinue)) {
        $f = Join-Path $d.FullName 'level.psd1'
        if ((Test-Path $f) -and $myRegions -notcontains (Import-PowerShellDataFile -Path $f).Region) {
            Remove-Item -Path $d.FullName -Recurse -Force
            Write-Host "  cluster $($d.Name) left out: its region is managed by another manager"
        }
    }
    Get-ChildItem -Path $dest -Recurse -File | Unblock-File
    $after = Test-PlatformConfig -ServersDir (Join-Path $dest 'servers')
    if ($after.Count) { throw "The installed master has configuration problems: $($after -join '; ')" }
    $clusters = @(Get-ChildItem -Path (Join-Path $dest 'servers\levels') -Directory | Where-Object { Test-Path (Join-Path $_.FullName 'level.psd1') } | ForEach-Object Name)
    $signed = @('MachinePolicy', 'UserPolicy' | Where-Object { (Get-ExecutionPolicy -Scope $_) -eq 'AllSigned' })
    Write-Host ''
    Write-Host ('=' * 90) -ForegroundColor Green
    Write-Host "RESULT: SUCCESS - master installed at $dest (clusters: $($clusters -join ', '))." -ForegroundColor Green
    if ($signed) { Write-Host "First:  execution policy AllSigned: sign the scripts in $dest\scripts (guide 5.2)." -ForegroundColor Green }
    Write-Host "Next:   allow this manager to reach every host (getting-started step 6), then from now on work in the master:" -ForegroundColor Green
    Write-Host "        cd '$dest'" -ForegroundColor Green
    Write-Host "        .\scripts\Invoke-Cluster.ps1 -Level $($clusters -join ',') -Action Sync" -ForegroundColor Green
    Write-Host ('=' * 90) -ForegroundColor Green
    exit 0
}

# --- Add clusters to a configured platform ---------------------------------------------------------
if ($AddCluster) {
    if (-not $configured) { throw 'Nothing is configured yet: run Initialize-Platform.ps1 without -AddCluster first.' }
    $existing = Test-PlatformConfig -ServersDir $servers
    if ($existing.Count) { Write-Blocked @($existing) 'the current configuration has problems: fix them first (Test-PlatformConfig.ps1).' }
    $site = Read-PlatformSite -ServersDir $servers
    if ($AnswerFile) {
        if (-not (Test-Path $AnswerFile -PathType Leaf)) { throw "Answer file not found: $AnswerFile" }
        $newLevels = @((Import-PowerShellDataFile -Path $AnswerFile).Levels)
        Write-Host "Clusters from $((Resolve-Path $AnswerFile).Path)"
    }
    else {
        $usedPorts = @($site.Levels | ForEach-Object { $_.Instances } | ForEach-Object { $_.Port } | Where-Object { $_ })
        $start = if ($usedPorts) { [int](($usedPorts | Measure-Object -Maximum).Maximum) + 1 } else { 18080 }
        Write-Host "Existing clusters: $(@($site.Levels | ForEach-Object Name) -join ', '). Regions: $(@($site.Regions.Keys) -join ', ')." -ForegroundColor Cyan
        $newLevels = Read-Clusters -RegionNames @($site.Regions.Keys) -Regions $site.Regions -NextPort $start
    }
    $added = @((ConvertTo-Site ([ordered]@{ Regions = $site.Regions; Managers = $site.Managers; Levels = $newLevels })).Levels)
    if (-not $AnswerFile) { Save-Answers -Site @{ Levels = $added } -Path (Join-Path (Split-Path -Parent $platform) "cluster-answers-$(Get-Date -Format 'yyyyMMdd-HHmmss').psd1") -LevelsOnly }
    if (-not $added.Count) { Write-Blocked @('No cluster in the answers.') 'add Levels to the answers file.' }
    $taken = @($site.Levels | ForEach-Object Name)
    $clash = @($added | Where-Object { $taken -contains $_.Name } | ForEach-Object { "Cluster '$($_.Name)' already exists." })
    $site.Levels = @($site.Levels) + $added
    $siteProblems = Test-Site $site
    $problems = @($clash) + @($siteProblems)
    if ($problems.Count) { Write-Blocked $problems 'fix the cluster answers and run again with -AddCluster -AnswerFile.' }
    Write-Host ''
    Write-Host 'Clusters to add:' -ForegroundColor Cyan
    foreach ($l in $added) { Write-Host ("  {0} ({1}, {2}): {3}; instances {4}" -f $l.Name, $l.Region, $l.Frontend, (@($l.Servers) -join ', '), ((@($l.Instances) | ForEach-Object { "$($_.Name):$($_.Port)" }) -join ', ')) }
    if (-not $AnswerFile -and (Read-Host 'Add them? Type yes to continue') -ne 'yes') { Write-Host 'Cancelled: nothing was written.'; exit 1 }
    foreach ($l in $added) { Write-Level $l }
    $after = Test-PlatformConfig -ServersDir $servers
    if ($after.Count) { throw "The configuration has problems after adding: $($after -join '; ')" }
    $names = @($added | ForEach-Object Name) -join ','
    Write-Host ''
    Write-Host ('=' * 90) -ForegroundColor Green
    Write-Host "RESULT: SUCCESS - cluster(s) $names added to the master. Next steps (guide section 3.3):" -ForegroundColor Green
    Write-Host @"
  1. Review level.psd1 in servers\levels\ for $names, add resources to global-resources.xml.
  2. On each new host: a JDK 17 or later, the Tomcat Windows zip copied to the host, WinRM (guide section 4).
  3. From the manager: Invoke-Cluster.ps1 -Level $names -Action Install -ArtifactPath and -ExpectedSha256 for the Tomcat zip
     (and -JdkZip with -ExpectedJdkSha256 for a JDK zip); then Invoke-Cluster.ps1 -Level $names -Action Status. (guide section 4)
"@ -ForegroundColor Green
    Write-Host ('=' * 90) -ForegroundColor Green
    exit 0
}

# --- First-time setup --------------------------------------------------------------------------------
if ($configured -and -not $Force) {
    $what = if ($existingLevels) { "clusters: $(($existingLevels | ForEach-Object Name) -join ', ')" } else { 'managers.psd1 is filled in' }
    Write-Blocked @("This platform is already configured ($what); the setup never overwrites a configuration.") (@(
            'nothing to do if the configuration above is the one you want: continue with guide sections 4 and 5.'
            '        To add clusters:                 .\scripts\Initialize-Platform.ps1 -AddCluster'
            '        To check it:                     .\scripts\Test-PlatformConfig.ps1'
            '        To replace it (backup is taken): .\scripts\Initialize-Platform.ps1 -Force'
        ) -join "`r`n")
}

if ($AnswerFile) {
    if (-not (Test-Path $AnswerFile -PathType Leaf)) { throw "Answer file not found: $AnswerFile" }
    $answers = Import-PowerShellDataFile -Path $AnswerFile
    Write-Host "Answers from $((Resolve-Path $AnswerFile).Path)"
}
else {
    $answers = Read-Answers
    Save-Answers -Site (ConvertTo-Site $answers) -Path $SaveAnswerFile
}

$site = ConvertTo-Site $answers
$problems = Test-Site $site
if ($problems.Count) { Write-Blocked $problems "fix the answers$(if ($AnswerFile) { " in $AnswerFile" } else { " in $SaveAnswerFile" }) and run with -AnswerFile." }
Write-Host ''
Write-Host 'Configuration to write:' -ForegroundColor Cyan
Write-Host "  HostRoot $($site.HostRoot); ManagerRoot $($site.ManagerRoot)"
foreach ($m in $site.Managers.Keys) { Write-Host "  Manager $m : regions $(@($site.Managers[$m]) -join ', ')" }
foreach ($l in $site.Levels) { Write-Host ("  Cluster {0} ({1}, {2}): {3}; instances {4}" -f $l.Name, $l.Region, $l.Frontend, (@($l.Servers) -join ', '), ((@($l.Instances) | ForEach-Object { "$($_.Name):$($_.Port)" }) -join ', ')) }
if (-not $AnswerFile -and (Read-Host 'Write this configuration? Type yes to continue') -ne 'yes') { Write-Host 'Cancelled: nothing was written.'; exit 1 }

if ($configured) {
    $backup = Join-Path (Split-Path -Parent $platform) "servers-backup-$(Get-Date -Format 'yyyyMMdd-HHmmss')"
    Copy-Item -Path $servers -Destination $backup -Recurse
    Write-Host "Backup of the previous configuration: $backup"
    foreach ($d in $existingLevels) { Remove-Item -Path $d.FullName -Recurse -Force }
}
Write-Host ''
Write-Site $site
Assert-NoPlaceholder -Path @((Get-ChildItem -Path $servers -Recurse -Filter *.psd1).FullName)

$hosts = @($site.Levels | ForEach-Object { $_.Servers } | Select-Object -Unique)
# Configured inside <ManagerRoot>\platform on a manager with only its own regions: this folder is the master already.
$inPlace = (Join-Path $site.ManagerRoot 'platform').TrimEnd('\') -eq $platform.TrimEnd('\') -and @($site.Managers.Keys).Count -eq 1 -and @($site.Managers.Keys)[0] -eq $env:COMPUTERNAME.ToUpper()
Write-Host ''
Write-Host ('=' * 90) -ForegroundColor Green
Write-Host 'RESULT: SUCCESS - configuration written. Next: platform\docs\getting-started.md, step 4 (check) and step 5 onwards. In short:' -ForegroundColor Green
Write-Host @"
  1. Review servers\levels\*\level.psd1, add JDBC/JMS resources to global-resources.xml, driver jars to
     servers\master\lib, and private CA certificates to servers\master\trusted-certs.
  2. $(if ($inPlace) { "This folder is already the master of $env:COMPUTERNAME ($platform): nothing to copy." } else { "On each manager ($(@($site.Managers.Keys) -join ', ')), from this platform folder (copy it there first if this is another computer):`r`n     .\scripts\Initialize-Platform.ps1 -InstallManager      (installs it as $($site.ManagerRoot)\platform, with only that manager's clusters)" })
  3. Each Tomcat host ($($hosts -join ', ')):
     JDK 17 or later (Tomcat 11 minimum) with JAVA_HOME set; the Tomcat Windows zip (apache-tomcat-11.0.x-windows-x64.zip)
     copied to the host; WinRM reachable from its manager. HostRoot $($site.HostRoot) must not be used by another Tomcat.
  4. From the manager: Invoke-Cluster.ps1 -Level $((@($site.Levels | ForEach-Object Name)) -join ',') -Action Install with -ArtifactPath and -ExpectedSha256
     for the Tomcat zip (and -JdkZip with -ExpectedJdkSha256 for a JDK zip): it installs and starts every host (guide section 4).
  5. From the manager: Invoke-Cluster.ps1 -Level all -Action Status.
"@ -ForegroundColor Green
Write-Host ('=' * 90) -ForegroundColor Green

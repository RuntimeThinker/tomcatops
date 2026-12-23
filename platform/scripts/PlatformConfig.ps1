# Shared configuration model of the platform: the answers of Initialize-Platform.ps1 and the files in servers\ are turned into
# one site object (ConvertTo-Site) and checked with one set of rules (Test-Site). Used by Initialize-Platform.ps1 and
# Test-PlatformConfig.ps1. Dot-source after TomcatHost.ps1.

$namePattern = '^[a-z0-9][a-z0-9-]*$'
$frontends = 'None', 'ModJk', 'IHS', 'ApacheProxy', 'HealthCheck', 'LoadBalancer', 'Nginx'
$instanceKeys = 'Name', 'Service', 'Port', 'HttpsPort', 'AjpPort', 'JmxPort', 'ShutdownPort', 'MaxThreads', 'HealthPath', 'Balancer'
$optionalLevelKeys = 'Standby', 'SelfSignedCertificate', 'SecureCookies', 'NotifyTo', 'HttpsAllowedFrom', 'HttpAllowedFrom', 'AjpAllowedFrom', 'StatusUrls', 'Routes', 'AjpAddresses', 'DrainSeconds', 'GracefulStopSeconds'

function ConvertTo-FrontendType { param([string]$Frontend) Get-FrontendType -LevelCfg @{ Frontend = $Frontend } }

# --- Writing PowerShell data files ------------------------------------------------------------------
function ConvertTo-Literal {
    param($Value)
    if ($null -eq $Value) { return '$null' }
    if ($Value -is [bool]) { if ($Value) { return '$true' } else { return '$false' } }
    if ($Value -is [int] -or $Value -is [long] -or $Value -is [double] -or $Value -is [decimal]) { return "$Value" }
    if ($Value -is [string]) { return "'" + $Value.Replace("'", "''") + "'" }
    if ($Value -is [System.Collections.IDictionary]) {
        # A plain hashtable has no key order; sort it so the same answers always write the same file.
        $keys = if ($Value -is [System.Collections.Specialized.OrderedDictionary]) { @($Value.Keys) } else { @($Value.Keys | Sort-Object) }
        $parts = foreach ($k in $keys) {
            $key = if ("$k" -match '^[A-Za-z_][A-Za-z0-9_]*$') { "$k" } else { ConvertTo-Literal "$k" }
            "$key = $(ConvertTo-Literal $Value[$k])"
        }
        return '@{ ' + ($parts -join '; ') + ' }'
    }
    if ($Value -is [System.Collections.IEnumerable]) { return '@(' + ((@($Value) | ForEach-Object { ConvertTo-Literal $_ }) -join ', ') + ')' }
    throw "Cannot write a value of type $($Value.GetType().Name)."
}

# --- Normalising and checking ---------------------------------------------------------------------
function Get-Default { param($Table, [string]$Key, $Default) if ($Table -is [System.Collections.IDictionary] -and $Table.Contains($Key) -and $null -ne $Table[$Key]) { $Table[$Key] } else { $Default } }

function ConvertTo-Site {
    param($Answers)
    $site = [ordered]@{
        HostRoot        = "$(Get-Default $Answers 'HostRoot' 'D:\tomcat')".Trim().TrimEnd('\')
        ManagerRoot     = "$(Get-Default $Answers 'ManagerRoot' 'D:\tomcat-manager')".Trim().TrimEnd('\')
        ReadAccessGroup = "$(Get-Default $Answers 'ReadAccessGroup' '')".Trim()
        Regions         = [ordered]@{}
        Managers        = [ordered]@{}
        Notify          = [ordered]@{}
        ManagerAccess   = [ordered]@{}
        Levels          = @()
    }
    $regions = Get-Default $Answers 'Regions' @{}
    foreach ($r in @($regions.Keys | Sort-Object)) { $site.Regions["$r"] = [ordered]@{ ChangeControl = [bool](Get-Default $regions[$r] 'ChangeControl' $true) } }
    $managers = Get-Default $Answers 'Managers' @{}
    foreach ($m in @($managers.Keys | Sort-Object)) { $site.Managers["$m".ToUpper()] = @($managers[$m] | ForEach-Object { "$_" }) }

    $n = Get-Default $Answers 'Notify' @{}
    $site.Notify = [ordered]@{
        Enabled = [bool](Get-Default $n 'Enabled' $false); SmtpServer = "$(Get-Default $n 'SmtpServer' '')"; Port = [int](Get-Default $n 'Port' 25)
        From = "$(Get-Default $n 'From' '')"; To = @(Get-Default $n 'To' @() | ForEach-Object { "$_" })
    }
    $ma = Get-Default $Answers 'ManagerAccess' @{}
    $site.ManagerAccess = [ordered]@{
        AllowedAddresses = @(Get-Default $ma 'AllowedAddresses' @() | ForEach-Object { "$_" })
        JmxAllowedFrom   = @(Get-Default $ma 'JmxAllowedFrom' @() | ForEach-Object { "$_" })
    }

    foreach ($l in @(Get-Default $Answers 'Levels' @())) {
        $name = "$(Get-Default $l 'Name' '')"
        $frontend = "$(Get-Default $l 'Frontend' 'None')"
        $level = [ordered]@{
            Name = $name; Region = "$(Get-Default $l 'Region' '')"; ServiceAccount = "$(Get-Default $l 'ServiceAccount' '')"
            Frontend = $frontend; Ha = "$(Get-Default $l 'Ha' 'none')"; Servers = @(Get-Default $l 'Servers' @() | ForEach-Object { "$_" })
        }
        foreach ($k in $optionalLevelKeys) {
            if ($l.Contains($k)) { $level[$k] = $l[$k] }
        }
        # Old mod_jk names are read as the generic ones.
        if (-not $level.Contains('StatusUrls') -and $l.Contains('JkStatusUrls')) { $level.StatusUrls = $l.JkStatusUrls }
        if (-not $level.Contains('Routes') -and $l.Contains('JkRoutes')) { $level.Routes = $l.JkRoutes }
        if (-not $level.Contains('HttpsAllowedFrom')) { $level.HttpsAllowedFrom = @() }
        $usesBalancer = (ConvertTo-FrontendType $frontend) -in 'ModJk', 'ApacheProxy'
        $level.Instances = @(foreach ($i in @(Get-Default $l 'Instances' @())) {
            $iname = "$(Get-Default $i 'Name' '')"
            $title = (Get-Culture).TextInfo.ToTitleCase(($iname -replace '-', ' ')) -replace ' ', ''
            $inst = [ordered]@{}
            foreach ($k in $instanceKeys) {
                $v = switch ($k) {
                    'Name'         { $iname }
                    'Service'      { Get-Default $i 'Service' "Tomcat11-$title" }
                    'ShutdownPort' { [int](Get-Default $i 'ShutdownPort' -1) }
                    'MaxThreads'   { [int](Get-Default $i 'MaxThreads' 200) }
                    'HealthPath'   { Get-Default $i 'HealthPath' '/ping/index.html' }
                    'Balancer'     { if ($usesBalancer) { Get-Default $i 'Balancer' (Get-Default $i 'JkWorker' (("$name`_$iname") -replace '[^A-Za-z0-9_]', '_')) } }
                    default        { if ($i.Contains($k) -and $i[$k]) { [int]$i[$k] } }
                }
                if ($null -ne $v -and "$v" -ne '') { $inst[$k] = $v }
            }
            $inst
        })
        $site.Levels += $level
    }
    return $site
}

function Test-Site {
    param($Site)
    $e = New-Object System.Collections.Generic.List[string]
    foreach ($k in 'HostRoot', 'ManagerRoot') { if ($Site[$k] -notmatch '^[A-Za-z]:\\[^\\]') { $e.Add("${k}: '$($Site[$k])' is not a full local path such as D:\tomcat.") } }
    if ($Site.HostRoot -eq $Site.ManagerRoot) { $e.Add('HostRoot and ManagerRoot must be different folders: a manager can also be a Tomcat host.') }
    elseif ("$($Site.ManagerRoot)\".StartsWith("$($Site.HostRoot)\", [StringComparison]::OrdinalIgnoreCase) -or "$($Site.HostRoot)\".StartsWith("$($Site.ManagerRoot)\", [StringComparison]::OrdinalIgnoreCase)) {
        $e.Add('HostRoot and ManagerRoot must not be inside each other: the host mirror would overwrite the master.')
    }
    if ($Site.ReadAccessGroup -and $Site.ReadAccessGroup -notmatch '^[^\\\s]+\\[^\\]+$') { $e.Add("ReadAccessGroup '$($Site.ReadAccessGroup)': use DOMAIN\group.") }
    if (-not $Site.Regions.Count) { $e.Add('Regions: define at least one region.') }
    foreach ($r in $Site.Regions.Keys) { if ($r -notmatch $namePattern) { $e.Add("Region '$r': lower-case letters, digits and - only.") } }
    if (-not $Site.Managers.Count) { $e.Add('Managers: define at least one deployment manager.') }
    $owners = @{}
    foreach ($m in $Site.Managers.Keys) {
        if ($m -notmatch '^[A-Za-z0-9][A-Za-z0-9-]{0,14}$') { $e.Add("Manager '$m': a computer name of up to 15 letters, digits and -.") }
        foreach ($r in $Site.Managers[$m]) {
            if (-not $Site.Regions.Contains($r)) { $e.Add("Manager $m owns region '$r', which is not in Regions.") }
            if ($owners[$r]) { $e.Add("Region '$r' is owned by both $($owners[$r]) and ${m}: each region needs exactly one manager.") }
            $owners[$r] = $m
        }
    }
    foreach ($r in $Site.Regions.Keys) { if (-not $owners[$r]) { $e.Add("Region '$r' has no manager in Managers.") } }
    if ($Site.Notify.Enabled -and (-not $Site.Notify.SmtpServer -or -not $Site.Notify.From -or -not @($Site.Notify.To).Count)) { $e.Add('Notify: Enabled needs SmtpServer, From and at least one To address.') }
    foreach ($c in @($Site.ManagerAccess.AllowedAddresses)) { if ($c -notmatch '^[0-9.]+/\d{1,2}$' -and $c -notmatch ':') { $e.Add("ManagerAccess.AllowedAddresses '$c': use CIDR, for example 192.0.2.50/32.") } }
    foreach ($c in @($Site.ManagerAccess.JmxAllowedFrom)) { if ($c -notmatch '^\d{1,3}(\.\d{1,3}){3}(/\d{1,2})?$') { $e.Add("ManagerAccess.JmxAllowedFrom '$c': use an IPv4 address or range.") } }
    $remoteJmx = @($Site.ManagerAccess.JmxAllowedFrom | Where-Object { $_ }).Count -gt 0

    if (-not @($Site.Levels).Count) { $e.Add('Levels: define at least one cluster.') }
    $seen = @{}
    $perHost = @{}
    foreach ($l in $Site.Levels) {
        $n = $l.Name
        if ($n -notmatch $namePattern) { $e.Add("Cluster '$n': lower-case letters, digits and - only (it is the folder name).") }
        if ($seen[$n]) { $e.Add("Cluster '$n' is defined twice.") }
        $seen[$n] = $true
        if (-not $Site.Regions.Contains($l.Region)) { $e.Add("Cluster ${n}: region '$($l.Region)' is not in Regions.") }
        if ($l.ServiceAccount -notmatch '^[^\\]+\\[^\\\s]+$') { $e.Add("Cluster ${n}: ServiceAccount '$($l.ServiceAccount)': use DOMAIN\account.") }
        if (-not @($l.Servers).Count) { $e.Add("Cluster ${n}: Servers is empty.") }
        if (@($l.Servers | Select-Object -Unique).Count -ne @($l.Servers).Count) { $e.Add("Cluster ${n}: a host is listed twice in Servers.") }
        foreach ($s in $l.Servers) { if ($s -notmatch '^[A-Za-z0-9][A-Za-z0-9.-]*$') { $e.Add("Cluster ${n}: host '$s' is not a valid computer name.") } }
        if ($l.Frontend -notin $frontends) { $e.Add("Cluster ${n}: Frontend '$($l.Frontend)' must be one of $($frontends -join ', ').") }
        if ($l.Ha -notin 'none', 'active-passive') { $e.Add("Cluster ${n}: Ha must be none or active-passive.") }
        if ($l.Ha -eq 'active-passive' -and @($l.Servers) -notcontains $l.Standby) { $e.Add("Cluster ${n}: active-passive needs Standby set to one of its Servers.") }
        if ($l.Ha -ne 'active-passive' -and $l.Standby) { $e.Add("Cluster ${n}: Standby is set but Ha is not active-passive.") }
        $type = ConvertTo-FrontendType $l.Frontend
        $has = { param($v) [bool]@($v | Where-Object { $_ }).Count }
        if ($type -in 'ModJk', 'ApacheProxy') {
            $label = if ($type -eq 'ModJk') { 'mod_jk' } else { 'mod_proxy_balancer' }
            if ($type -eq 'ModJk' -and -not (& $has $l.AjpAllowedFrom)) { $e.Add("Cluster ${n}: mod_jk needs AjpAllowedFrom (the web server addresses).") }
            if ($type -eq 'ApacheProxy' -and -not (& $has $l.AjpAllowedFrom) -and -not (& $has $l.HttpAllowedFrom)) { $e.Add("Cluster ${n}: mod_proxy_balancer needs AjpAllowedFrom (ajp://) or HttpAllowedFrom (http://): the web server addresses.") }
            if (@($l.Servers).Count -gt 1) {
                if (-not (& $has $l.StatusUrls)) { $e.Add("Cluster ${n}: $label needs StatusUrls to drain hosts.") }
                foreach ($s in $l.Servers) { if (-not ($l.Routes -and $l.Routes[$s])) { $e.Add("Cluster ${n}: Routes has no route for $s.") } }
            }
            $routeValues = @(if ($l.Routes) { $l.Routes.Values })
            if (@($routeValues | Select-Object -Unique).Count -ne $routeValues.Count) { $e.Add("Cluster ${n}: two hosts have the same route.") }
            foreach ($i in $l.Instances) { if (-not $i.Balancer) { $e.Add("Cluster $n instance $($i.Name): $label needs Balancer.") } }
        }
        elseif (& $has $l.StatusUrls) { $e.Add("Cluster ${n}: StatusUrls is used only with Frontend ModJk or ApacheProxy.") }
        if (($type -in 'HealthCheck', 'Nginx') -and -not (& $has $l.HttpAllowedFrom) -and -not (& $has $l.HttpsAllowedFrom)) { $e.Add("Cluster ${n}: $type needs HttpAllowedFrom or HttpsAllowedFrom (the load balancer addresses).") }
        if ($l.Contains('GracefulStopSeconds') -and ("$($l.GracefulStopSeconds)" -notmatch '^\d+$' -or [int]$l.GracefulStopSeconds -gt 3600)) { $e.Add("Cluster ${n}: GracefulStopSeconds must be 0-3600.") }
        if ($l.Contains('DrainSeconds') -and ("$($l.DrainSeconds)" -notmatch '^\d+$' -or [int]$l.DrainSeconds -gt 3600)) { $e.Add("Cluster ${n}: DrainSeconds must be 0-3600.") }
        if ((& $has $l.AjpAllowedFrom) -and -not @($l.Instances | Where-Object { $_.AjpPort }).Count) { $e.Add("Cluster ${n}: AjpAllowedFrom is set but no instance has an AjpPort.") }
        foreach ($k in 'AjpAllowedFrom', 'HttpAllowedFrom', 'HttpsAllowedFrom') { foreach ($a in @($l[$k] | Where-Object { $_ })) { if ("$a" -notmatch '^\d{1,3}(\.\d{1,3}){3}(/\d{1,2})?$') { $e.Add("Cluster ${n}: $k '$a' is not an IPv4 address or range.") } } }
        if (-not @($l.Instances).Count) { $e.Add("Cluster ${n}: define at least one instance.") }
        $hasHttps = $false
        foreach ($i in $l.Instances) {
            $iname = $i.Name
            if ($iname -notmatch $namePattern) { $e.Add("Cluster $n instance '$iname': lower-case letters, digits and - only (it is the instance folder).") }
            if ($iname -in 'versions', 'current', 'java', 'platform', 'logs', 'backups', 'certs', 'locks', 'artifacts', 'app-releases') { $e.Add("Cluster $n instance '$iname': reserved folder name under HostRoot.") }
            if (-not $i.Port) { $e.Add("Cluster $n instance ${iname}: Port is required.") }
            if (-not $i.JmxPort) { $e.Add("Cluster $n instance ${iname}: JmxPort is required.") }
            if ($remoteJmx -and -not $i.HttpsPort) { $e.Add("Cluster $n instance ${iname}: remote JMX requires HttpsPort because JMX TLS uses the instance certificate.") }
            if ($i.HttpsPort) { $hasHttps = $true }
            if ((ConvertTo-FrontendType $l.Frontend) -eq 'ModJk' -and -not $i.AjpPort) { $e.Add("Cluster $n instance ${iname}: mod_jk needs AjpPort.") }
            foreach ($pk in 'Port', 'HttpsPort', 'AjpPort', 'JmxPort') { if ($i[$pk] -and ($i[$pk] -lt 1024 -or $i[$pk] -gt 65535)) { $e.Add("Cluster $n instance ${iname}: $pk $($i[$pk]) is outside 1024-65535.") } }
            foreach ($s in $l.Servers) {
                if (-not $perHost[$s]) { $perHost[$s] = @() }
                $perHost[$s] += [pscustomobject]@{ Level = $n; Instance = $iname; Service = $i.Service; Ports = @(foreach ($pk in 'Port', 'HttpsPort', 'AjpPort', 'JmxPort', 'ShutdownPort') { if ($i[$pk] -and $i[$pk] -gt 0) { [pscustomobject]@{ Kind = $pk; Port = $i[$pk] } } }) }
            }
        }
        if ($hasHttps -and $Site.Regions[$l.Region].ChangeControl -and -not $l.Contains('SelfSignedCertificate')) {
            $e.Add("Cluster ${n}: region '$($l.Region)' is under change control and has HTTPS: set SelfSignedCertificate = `$true, or `$false if you will supply a CA-issued keystore.")
        }
    }
    foreach ($h in $perHost.Keys) {
        $items = $perHost[$h]
        foreach ($g in @($items | Group-Object Instance | Where-Object Count -gt 1)) { $e.Add("Host ${h}: instance folder '$($g.Name)' is used by $(($g.Group | ForEach-Object Level) -join ' and ').") }
        foreach ($g in @($items | Group-Object Service | Where-Object Count -gt 1)) { $e.Add("Host ${h}: service '$($g.Name)' is used twice ($(($g.Group | ForEach-Object { "$($_.Level)/$($_.Instance)" }) -join ', ')).") }
        $ports = @(foreach ($it in $items) { foreach ($p in $it.Ports) { [pscustomobject]@{ Port = $p.Port; Who = "$($it.Level)/$($it.Instance) $($p.Kind)" } } })
        foreach ($g in @($ports | Group-Object Port | Where-Object Count -gt 1)) { $e.Add("Host ${h}: port $($g.Name) is used by $(($g.Group | ForEach-Object Who) -join ', ').") }
    }
    return , $e
}

# The site object of an existing configuration (servers\ of a platform folder), in the same shape as the setup answers.
function Read-PlatformSite {
    param([Parameter(Mandatory)][string]$ServersDir)
    $m = Join-Path $ServersDir 'master'
    $load = { param($f) $p = Join-Path $m $f; if (Test-Path $p) { Import-PowerShellDataFile -Path $p } else { @{} } }
    $settings = & $load 'settings.psd1'
    $answers = [ordered]@{
        HostRoot = $settings.HostRoot; ManagerRoot = $settings.ManagerRoot; ReadAccessGroup = $settings.ReadAccessGroup
        Regions = & $load 'regions.psd1'; Managers = & $load 'managers.psd1'; Notify = & $load 'notify.psd1'; ManagerAccess = & $load 'manager-access.psd1'
        Levels = @(foreach ($d in @(Get-ChildItem -Path (Join-Path $ServersDir 'levels') -Directory -ErrorAction SilentlyContinue | Sort-Object Name)) {
            $f = Join-Path $d.FullName 'level.psd1'
            if (-not (Test-Path $f)) { continue }
            $cfg = Import-PowerShellDataFile -Path $f
            $cfg['Name'] = $d.Name
            $cfg
        })
    }
    ConvertTo-Site $answers
}

# Checks that need the files themselves (Test-Site sees only the normalised model). Returns the problems found.
function Test-PlatformFiles {
    param([Parameter(Mandatory)][string]$ServersDir)
    $e = New-Object System.Collections.Generic.List[string]
    $levelKeys = @('Level', 'Region', 'ServiceAccount', 'Frontend', 'Ha', 'Servers', 'Instances', 'JkStatusUrls', 'JkRoutes') + $optionalLevelKeys
    $instKeys = @($instanceKeys) + 'JkWorker'
    $managerAccess = $null
    foreach ($f in 'settings.psd1', 'regions.psd1', 'managers.psd1', 'notify.psd1', 'manager-access.psd1', 'sizing.psd1') {
        $p = Join-Path $ServersDir "master\$f"
        if (-not (Test-Path $p)) { $e.Add("servers\master\$f is missing."); continue }
        try {
            $data = Import-PowerShellDataFile -Path $p
            if ($f -eq 'manager-access.psd1') { $managerAccess = $data }
        } catch { $e.Add("servers\master\${f}: $($_.Exception.Message)") }
    }
    if ($null -ne $managerAccess) {
        $remoteJmx = @($managerAccess.JmxAllowedFrom | Where-Object { $_ }).Count -gt 0
        if ($remoteJmx -and -not [bool]$managerAccess.JmxSsl) {
            $e.Add('servers\master\manager-access.psd1: remote JMX requires JmxSsl = $true.')
        }
    }
    foreach ($d in @(Get-ChildItem -Path (Join-Path $ServersDir 'levels') -Directory -ErrorAction SilentlyContinue)) {
        $where = "servers\levels\$($d.Name)"
        $f = Join-Path $d.FullName 'level.psd1'
        if (-not (Test-Path $f)) { $e.Add("${where}: no level.psd1 (remove the folder, or add the file)."); continue }
        try { $cfg = Import-PowerShellDataFile -Path $f } catch { $e.Add("$where\level.psd1: $($_.Exception.Message)"); continue }
        if ($cfg.Level -ne $d.Name) { $e.Add("$where\level.psd1: Level is '$($cfg.Level)' but the folder is '$($d.Name)'; they must be the same.") }
        foreach ($k in $cfg.Keys) { if ($levelKeys -notcontains $k) { $e.Add("$where\level.psd1: unknown setting '$k' (misspelled?).") } }
        foreach ($i in @($cfg.Instances)) {
            foreach ($k in $i.Keys) { if ($instKeys -notcontains $k) { $e.Add("$where\level.psd1: instance $($i.Name): unknown setting '$k' (misspelled?).") } }
            foreach ($k in 'Port', 'HttpsPort', 'AjpPort', 'JmxPort', 'ShutdownPort', 'MaxThreads') { if ($i.Contains($k) -and "$($i[$k])" -notmatch '^-?\d+$') { $e.Add("$where\level.psd1: instance $($i.Name): $k must be a number.") } }
            if (-not $i.Service) { $e.Add("$where\level.psd1: instance $($i.Name): Service (the Windows service name) is required.") }
            if ($i.HealthPath -and $i.HealthPath -notmatch '^/') { $e.Add("$where\level.psd1: instance $($i.Name): HealthPath must start with /.") }
        }
        $res = Join-Path $d.FullName 'global-resources.xml'
        if (-not (Test-Path $res)) { $e.Add("${where}: global-resources.xml is missing (an empty file with comments is fine).") }
        else {
            $resText = Get-Content -Raw -Path $res
            $doc = New-Object System.Xml.XmlDocument
            # The fragment is wrapped in one root element; the parser's line and position are those of the file.
            try { $doc.LoadXml("<r>$resText</r>") } catch { $e.Add("$where\global-resources.xml is not valid XML: $(($_.Exception.InnerException, $_.Exception | Where-Object { $_ } | Select-Object -First 1).Message -replace '\s+', ' ')") }
            # Checked on the manager, before anything is copied: a password value must never reach a host or a backup.
            $active = "$resText" -replace '(?s)<!--.*?-->', ''
            $clear = @([regex]::Matches($active, '(?i)\b(\w*(?:password|secret|passwd|pwd)\w*)="(?!\$\{TC_[A-Z0-9_]+\}")[^"]*"') | ForEach-Object { $_.Groups[1].Value } | Select-Object -Unique)
            if ($clear) { $e.Add("$where\global-resources.xml has a password written in clear ($($clear -join ', ')). Write the name only, for example password=`"`${TC_JDBC_ORDERS_PASSWORD}`", and set the value with -Action SetSecret (guide 6.4).") }
        }
        $apps = Join-Path $d.FullName 'apps.psd1'
        if (Test-Path $apps) {
            try {
                $instNames = @($cfg.Instances | ForEach-Object { $_.Name })
                foreach ($a in @((Import-PowerShellDataFile -Path $apps).Apps)) {
                    if ($a.Instance -and $instNames -notcontains $a.Instance) { $e.Add("$where\apps.psd1: app $($a.Name) names instance '$($a.Instance)', which is not in level.psd1.") }
                    if ($a.HealthPath -and $a.HealthPath -notmatch '^/') { $e.Add("$where\apps.psd1: app $($a.Name): HealthPath must start with /.") }
                }
            } catch { $e.Add("$where\apps.psd1: $($_.Exception.Message)") }
        }
    }
    # JVM options are logged by Tomcat at start and visible in the service settings: a password there is not protected.
    foreach ($jo in @(Get-ChildItem -Path $ServersDir -Recurse -Filter 'jvm.options' -File -ErrorAction SilentlyContinue)) {
        $rel = $jo.FullName.Substring((Split-Path -Parent $ServersDir).Length).TrimStart('\')
        $bad = @(Get-Content -Path $jo.FullName | Where-Object { $_ -notmatch '^\s*#' -and $_ -match '(?i)-D[\w.-]*(?:password|secret|passwd|pwd|token)[\w.-]*=(?!\$\{TC_)\S' } | ForEach-Object { ($_ -split '=', 2)[0].Trim() })
        if ($bad) { $e.Add("$rel holds a password value ($($bad -join ', ')). JVM options are shown in the service settings and logs, so they cannot hold secrets: the platform sets the key store and trust store passwords itself (TC_KEYSTORE_PASSWORD, TC_TRUSTSTORE_PASSWORD, guide 6.3-6.4); put other secrets in global-resources.xml as `${TC_...} names.") }
    }
    , $e
}

# Every problem of an existing configuration: file checks plus the model rules of the setup.
function Test-PlatformConfig {
    param([Parameter(Mandatory)][string]$ServersDir)
    $problems = New-Object System.Collections.Generic.List[string]
    foreach ($p in (Test-PlatformFiles -ServersDir $ServersDir)) { $problems.Add($p) }
    if (-not $problems.Count) {
        try { foreach ($p in (Test-Site (Read-PlatformSite -ServersDir $ServersDir))) { $problems.Add($p) } }
        catch { $problems.Add("The configuration could not be read: $($_.Exception.Message)") }
    }
    , $problems
}

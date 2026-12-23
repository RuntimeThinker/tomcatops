#Requires -Version 5.1
<#
Read-only security check of the Tomcat platform on this host: one row per control with PASS, WARN, FAIL or INFO,
and the PCI DSS v4 requirement it supports. Changes nothing.

Run locally: writes CSV and HTML to <HostRoot>\logs\reports (security-<host>-<time>.*); -Email sends them
(servers\master\notify.psd1). Exit code 1 when any control fails.
The manager runs it on every host of a cluster with Invoke-Cluster.ps1 -Action SecurityReport (-PassThru).
#>
[CmdletBinding()]
param(
    # Optional: by default the cluster whose level.psd1 lists this host.
    [string]$Level,
    # Default: HostRoot in servers\master\settings.psd1.
    [string]$TomcatRoot,
    [switch]$Email,
    [switch]$PassThru
)

$ErrorActionPreference = 'Stop'
function Write-Log { param([string]$Message) if (-not $PassThru) { Write-Host $Message } }
. (Join-Path $PSScriptRoot 'TomcatHost.ps1')
if (-not $TomcatRoot) { $TomcatRoot = Get-PlatformPath HostRoot }

$hostName = $env:COMPUTERNAME
$mine = @(Get-ChildItem -Path (Join-Path $PSScriptRoot '..\servers\levels\*\level.psd1') | Where-Object { @((Import-PowerShellDataFile -Path $_.FullName).Servers) -contains $hostName } | ForEach-Object { $_.Directory.Name })
if (-not $Level) {
    if ($mine.Count -ne 1) { throw "$hostName is in $(if ($mine) { "several clusters ($($mine -join ', ')). Add -Level with one of them, for example -Level $($mine[0])" } else { 'no cluster: add it to Servers in a level.psd1 on the master, then Sync' })." }
    $Level = $mine[0]
}
elseif ($mine -notcontains $Level) { throw "$hostName is not a server of $Level$(if ($mine) { "; it belongs to $($mine -join ', '). Run with -Level $($mine[0]), or without -Level" } else { ' nor of any other cluster' })." }
$levelDir = Join-Path $PSScriptRoot "..\servers\levels\$Level"
$levelCfg = Import-PowerShellDataFile -Path (Join-Path $levelDir 'level.psd1')
$accessPath = Join-Path $levelDir 'manager-access.psd1'
if (-not (Test-Path $accessPath)) { $accessPath = Join-Path $PSScriptRoot '..\servers\master\manager-access.psd1' }
$access = Import-PowerShellDataFile -Path $accessPath
$serviceAccount = Get-ServiceAccount -LevelCfg $levelCfg
$controlled = Test-ChangeControlled -LevelCfg $levelCfg
$expected = @('BUILTIN\Administrators', 'NT AUTHORITY\SYSTEM', $serviceAccount)
$current = Join-Path $TomcatRoot 'current'
$rows = New-Object System.Collections.Generic.List[object]

function Add-Check {
    param([string]$Scope, [string]$Area, [string]$Control, [string]$Result, [string]$Detail, [string]$Pci)
    $rows.Add([pscustomobject]@{ Host = $hostName; Level = $Level; Scope = $Scope; Area = $Area; Control = $Control; Result = $Result; Detail = $Detail; PciDss = $Pci })
}
function Get-OtherIdentities {
    param($Acl)
    Get-UnexpectedIdentity -Acl $Acl -Allowed $expected
}
function Get-Attr {
    param([string]$Text, [string]$Name)
    if ($Text -match "\s$Name=`"([^`"]*)`"") { $Matches[1] }
}

# --- Host ------------------------------------------------------------------------------------------
$tomcat = if (Test-Path $current) { Split-Path -Leaf @((Get-Item $current).Target)[0] }
Add-Check 'host' 'Patching' 'Tomcat version' $(if ($tomcat) { 'INFO' } else { 'FAIL' }) $(if ($tomcat) { $tomcat } else { "no $current" }) '6.3.3'

# The JDK the Tomcat services run (Procrun Jvm), which is what matters; JAVA_HOME only when no service is registered yet.
$serviceJdk = @(@(foreach ($i in $levelCfg.Instances) {
    $jvm = (Get-ItemProperty -Path "HKLM:\SOFTWARE\Wow6432Node\Apache Software Foundation\Procrun 2.0\$($i.Service)\Parameters\Java" -ErrorAction SilentlyContinue).Jvm
    if ($jvm -like '*\bin\server\jvm.dll') { Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $jvm)) }
}) | Select-Object -Unique)
$javaHome = if ($serviceJdk) { $serviceJdk[0] } else { [Environment]::GetEnvironmentVariable('JAVA_HOME', 'Machine') }
$release = if ($javaHome) { Join-Path $javaHome 'release' }
$java = if ($release -and (Test-Path $release)) { (@(Get-Content -Path $release | Where-Object { $_ -like 'JAVA_RUNTIME_VERSION=*' -or $_ -like 'JAVA_VERSION=*' })[0] -split '=', 2)[1].Trim('"') }
Add-Check 'host' 'Patching' 'JDK version' $(if ($java -and @($serviceJdk).Count -le 1) { 'INFO' } else { 'WARN' }) $(if (@($serviceJdk).Count -gt 1) { "Tomcat services run different JDKs: $($serviceJdk -join ', ')" } elseif ($java) { "$java ($javaHome)" } else { "JDK release file not found under '$javaHome'" }) '6.3.3'
# Only long-term-support Java releases (17, 21, 25, then every two years) keep receiving security updates; the others stop
# six months after their release.
if ($java -match '^(\d+)') {
    $major = [int]$Matches[1]
    $lts = $major -in 17, 21 -or ($major -ge 25 -and ($major - 25) % 4 -eq 0)
    Add-Check 'host' 'Patching' 'JDK is a long-term-support release' $(if ($lts) { 'PASS' } else { 'FAIL' }) $(if ($lts) { "Java $major (LTS)" } else { "Java $major is not a long-term-support release and receives no security updates: move to Java 21 or 25 with Patch-Java.ps1 (guide 8)" }) '6.3.3'
}

if (Test-Path $current) {
    $samples = @('ROOT', 'docs', 'examples', 'host-manager' | Where-Object { Test-Path (Join-Path $current "webapps\$_") })
    Add-Check 'host' 'Secure configuration' 'No sample apps in the Tomcat installation' $(if ($samples) { 'FAIL' } else { 'PASS' }) $(if ($samples) { "Present: $($samples -join ', ')" } else { 'ROOT, docs, examples, host-manager absent' }) '2.2'
    $leftover = @('conf', 'webapps' | Where-Object { Test-Path (Join-Path $current $_) })
    Add-Check 'host' 'Secure configuration' 'Tomcat installation holds program files only' $(if ($leftover) { 'WARN' } else { 'PASS' }) $(if ($leftover) { "Still has: $($leftover -join ', ') (removed by the next Configure or patch)" } else { 'No conf or webapps folder' }) '2.2'
}

$rootAcl = Get-Acl -Path $TomcatRoot
$readGroup = "$((Import-PowerShellDataFile -Path (Join-Path $PSScriptRoot '..\servers\master\settings.psd1')).ReadAccessGroup)".Trim()
$hostAccounts = @(Get-HostServiceAccounts -LevelsDir (Join-Path $PSScriptRoot '..\servers\levels'))
$other = @(Get-OtherIdentities $rootAcl | Where-Object { $id = Get-AccountSid $_; (-not $readGroup -or $id -ne (Get-AccountSid $readGroup)) -and -not @($hostAccounts | Where-Object { (Get-AccountSid $_) -eq $id }).Count })
$groupWrite = $readGroup -and @($rootAcl.Access | Where-Object { (Get-AccountSid $_.IdentityReference.Value) -eq (Get-AccountSid $readGroup) -and ($_.FileSystemRights -band [System.Security.AccessControl.FileSystemRights]::Write) }).Count
if ($groupWrite) { $other += "$readGroup (has write access; must be read-only)" }
$svcRead = @($rootAcl.Access | Where-Object { (Get-AccountSid $_.IdentityReference.Value) -eq (Get-AccountSid $serviceAccount) }).Count -gt 0
Add-Check 'host' 'Access control' "Permissions on $TomcatRoot" $(if ($rootAcl.AreAccessRulesProtected -and -not $other -and $svcRead) { 'PASS' } else { 'FAIL' }) $(if ($other) { "Also granted: $($other -join ', ')" } elseif (-not $rootAcl.AreAccessRulesProtected) { 'Inherits permissions from the drive' } elseif (-not $svcRead) { "$serviceAccount has no read access: the service cannot start. Run Configure" } else { "Administrators, SYSTEM, $serviceAccount$(if ($readGroup) { ", $readGroup (read)" }) only" }) '7.2'

$privilegedAll = @(Get-PrivilegedMembership -Account $serviceAccount)
$privileged = @($privilegedAll | Where-Object { $_ -notlike 'UNKNOWN:*' })
$privilegeUnknown = @($privilegedAll | Where-Object { $_ -like 'UNKNOWN:*' })
Add-Check 'host' 'Access control' "Service account $serviceAccount has no administrative rights" $(if ($privileged -or $privilegeUnknown) { 'FAIL' } else { 'PASS' }) $(if ($privileged) { "Member of $($privileged -join ', '), directly or through nested groups: every deployed app runs with these rights. Use a dedicated account or gMSA" } elseif ($privilegeUnknown) { "Cannot verify all privileged group membership: $($privilegeUnknown -replace '^UNKNOWN: ', ''). Installation is refused until verified." } else { 'Not in Domain/Enterprise/Schema Admins nor in the local Administrators group (nested groups included)' }) '7.2'
$logonProblem = Get-ServiceLogonProblem -Account $serviceAccount
Add-Check 'host' 'Availability' "Service account $serviceAccount can log on as a service, also after a policy refresh" $(if ($logonProblem) { 'FAIL' } else { 'PASS' }) $(if ($logonProblem) { $logonProblem } else { 'Right held, and no domain GPO overrides it without the account' }) '7.2'

# The effective settings (local and domain GPO merged): a GPO can switch the firewall on although the local settings say off.
$profiles = @(Get-NetFirewallProfile -PolicyStore ActiveStore)
$weak = @($profiles | Where-Object { -not $_.Enabled -or $_.DefaultInboundAction -eq 'Allow' } | ForEach-Object Name)
Add-Check 'host' 'Network' 'Windows Firewall on, inbound blocked by default' $(if ($weak) { 'FAIL' } else { 'PASS' }) $(if ($weak) { "Off or allowing inbound: $($weak -join ', ')" } else { "Profiles: $(($profiles | ForEach-Object Name) -join ', ')" }) '1.3'

$sysVars = @(([Environment]::GetEnvironmentVariables('Machine')).Keys | Where-Object { $_ -like 'TC_*' -or $_ -match 'PASSWORD|SECRET' })
Add-Check 'host' 'Passwords' 'No passwords in system environment variables' $(if ($sysVars) { 'FAIL' } else { 'PASS' }) $(if ($sysVars) { "Names: $($sysVars -join ', ')" } else { 'None' }) '8.6.2'
Add-Check 'host' 'Passwords' 'Password values encrypted at rest' 'WARN' 'Kept in the Tomcat service registry (Administrators, SYSTEM, service account only), not encrypted; closed by a password vault integration (guide 6.4)' '8.3.2'

$archive = Get-ScheduledTask -TaskName 'Tomcat-Archive-Logs' -ErrorAction SilentlyContinue
Add-Check 'host' 'Logging' 'Log archive job registered' $(if ($archive) { 'PASS' } else { 'WARN' }) $(if ($archive) { "Tomcat-Archive-Logs, state $($archive.State)" } else { 'Tomcat-Archive-Logs not found' }) '10.5.1'

# --- Each instance ----------------------------------------------------------------------------------
$required = Get-RequiredSecrets -LevelDir $levelDir -LevelCfg $levelCfg
foreach ($inst in $levelCfg.Instances) {
    $svc = $inst.Service
    $scope = "$($inst.Name) ($svc)"
    $base = Join-Path $TomcatRoot $inst.Name
    $conf = Join-Path $base 'conf'
    $serverXml = Join-Path $conf 'server.xml'
    $win = Get-CimInstance -ClassName Win32_Service -Filter "Name='$svc'"
    if (-not $win -or -not (Test-Path $serverXml)) { Add-Check $scope 'Installation' 'Instance installed' 'FAIL' "Service $(if ($win) { 'found' } else { 'missing' }), server.xml $(if (Test-Path $serverXml) { 'found' } else { 'missing' })" '2.2'; continue }
    $xml = (Get-Content -Raw -Path $serverXml) -replace '(?s)<!--.*?-->', ''
    $procrun = @("HKLM:\SOFTWARE\Wow6432Node\Apache Software Foundation\Procrun 2.0\$svc", "HKLM:\SOFTWARE\Apache Software Foundation\Procrun 2.0\$svc") | Where-Object { Test-Path $_ } | Select-Object -First 1
    $options = if ($procrun) { @((Get-ItemProperty -Path "$procrun\Parameters\Java").Options) } else { @() }

    Add-Check $scope 'Access control' 'Service logs on as the service account' $(if ((Get-AccountSid $win.StartName) -eq (Get-AccountSid $serviceAccount)) { 'PASS' } else { 'FAIL' }) "Logon $($win.StartName); state $($win.State); start $($win.StartMode)" '7.2'
    foreach ($key in @("HKLM:\SYSTEM\CurrentControlSet\Services\$svc", $procrun) | Where-Object { $_ }) {
        $other = Get-OtherIdentities (Get-Acl -Path $key)
        Add-Check $scope 'Access control' "Registry key $(Split-Path -Leaf (Split-Path -Parent $key))\$svc locked" $(if ($other) { 'FAIL' } else { 'PASS' }) $(if ($other) { "Also granted: $($other -join ', ')" } else { "Administrators, SYSTEM, $serviceAccount only" }) '7.2'
    }

    $missing = @($required | Where-Object { -not (Get-ServiceSecret -Service $svc -Name $_) })
    Add-Check $scope 'Passwords' 'Every password name set in the service' $(if ($missing) { 'FAIL' } else { 'PASS' }) $(if ($missing) { "Missing: $($missing -join ', ')" } else { "$($required.Count) names set (values not shown)" }) '8.6.2'
    $clear = @([regex]::Matches($xml, '(?i)\s(\w*(password|secret|keystorePass)\w*)="(?!\$\{)[^"]+"') | ForEach-Object { $_.Groups[1].Value } | Where-Object { $_ -ne 'secretRequired' })
    $users = Join-Path $conf 'tomcat-users.xml'
    if ((Test-Path $users) -and ((Get-Content -Raw -Path $users) -replace '(?s)<!--.*?-->', '') -match '\spassword="(?!\$\{)[^"]+"') { $clear += 'tomcat-users.xml password' }
    Add-Check $scope 'Passwords' 'No password written in clear in server.xml or tomcat-users.xml' $(if ($clear) { 'FAIL' } else { 'PASS' }) $(if ($clear) { "Clear attribute(s): $(($clear | Select-Object -Unique) -join ', ')" } else { 'Only ${TC_...} names' }) '8.6.2'
    $propertySource = [bool]($options | Where-Object { $_ -like '*digester.PROPERTY_SOURCE=*EnvironmentPropertySource' })
    $logArgs = (Get-Attr ([regex]::Match($xml, '<Listener[^>]*VersionLoggerListener[^>]*>').Value) 'logArgs') -eq 'false'
    Add-Check $scope 'Passwords' 'Passwords read from the service; JVM options not logged' $(if ($propertySource -and $logArgs) { 'PASS' } else { 'FAIL' }) "EnvironmentPropertySource $(if ($propertySource) { 'on' } else { 'off' }); VersionLoggerListener logArgs $(if ($logArgs) { 'false' } else { 'not false' })" '8.6.2'

    $shutdown = [regex]::Match($xml, '<Server\s[^>]*port="(-?\d+)"').Groups[1].Value
    Add-Check $scope 'Secure configuration' 'Shutdown port disabled' $(if ($shutdown -eq '-1') { 'PASS' } else { 'FAIL' }) "Server port $shutdown" '2.2'
    $hostTag = [regex]::Match($xml, '<Host\s[^>]*>').Value
    $noAuto = (Get-Attr $hostTag 'autoDeploy') -eq 'false' -and (Get-Attr $hostTag 'deployOnStartup') -eq 'false'
    Add-Check $scope 'Secure configuration' 'No auto-deployment (declared apps only)' $(if ($noAuto) { 'PASS' } else { 'FAIL' }) "autoDeploy $(Get-Attr $hostTag 'autoDeploy'), deployOnStartup $(Get-Attr $hostTag 'deployOnStartup')" '2.2'
    $connectors = @([regex]::Matches($xml, '<Connector\s[^>]*>') | ForEach-Object Value)
    $leaky = @($connectors | Where-Object { $_ -match 'xpoweredBy="true"|allowTrace="true"' -or ($_ -notmatch 'AJP/1.3' -and $_ -notmatch '\sserver="') })
    $errorValve = [regex]::Match($xml, '<Valve[^>]*ErrorReportValve[^>]*>').Value
    $quietErrors = (Get-Attr $errorValve 'showServerInfo') -eq 'false' -and (Get-Attr $errorValve 'showReport') -eq 'false'
    Add-Check $scope 'Secure configuration' 'Server version hidden, TRACE off' $(if (-not $leaky -and $quietErrors) { 'PASS' } else { 'FAIL' }) "$($connectors.Count) connector(s), $($leaky.Count) exposing; error pages $(if ($quietErrors) { 'without' } else { 'WITH' }) server info" '2.2'

    $webapps = Join-Path $base 'webapps'
    $defaults = @('ROOT', 'docs', 'examples', 'host-manager' | Where-Object { Test-Path (Join-Path $webapps $_) })
    Add-Check $scope 'Secure configuration' 'No default apps in the instance' $(if ($defaults) { 'FAIL' } else { 'PASS' }) $(if ($defaults) { "Present: $($defaults -join ', ')" } else { 'ROOT, docs, examples, host-manager absent' }) '2.2'
    $list = Join-Path $conf 'apps.list'
    $listed = if (Test-Path $list) { @(Get-Content -Path $list | ForEach-Object { $_.Trim() } | Where-Object { $_ }) } else { @() }
    $undeclared = @(Get-ChildItem -Path $webapps -Filter *.war -ErrorAction SilentlyContinue | Where-Object { $listed -notcontains $_.BaseName } | ForEach-Object Name)
    Add-Check $scope 'Change control' 'Only apps deployed through the platform' $(if ($undeclared) { 'FAIL' } else { 'PASS' }) $(if ($undeclared) { "Not deployed by the platform: $($undeclared -join ', ')" } else { "Declared: $(if ($listed) { $listed -join ', ' } else { 'none' })" }) '6.5.1'

    $web = Join-Path $conf 'web.xml'
    $webText = if (Test-Path $web) { (Get-Content -Raw -Path $web) -replace '(?s)<!--.*?-->', '' } else { '' }
    $listings = $webText -match '<param-name>listings</param-name>\s*<param-value>true</param-value>'
    $headers = $webText -match 'HttpHeaderSecurityFilter'
    Add-Check $scope 'Secure configuration' 'Directory listings off, security headers on' $(if (-not $listings -and $headers) { 'PASS' } else { 'FAIL' }) "Listings $(if ($listings) { 'ON' } else { 'off' }); HttpHeaderSecurityFilter $(if ($headers) { 'on' } else { 'missing' })" '2.2'
    $httpOnly = $webText -match '<http-only>true</http-only>'
    $secure = $webText -match '<secure>true</secure>'
    $cookieResult = if ($httpOnly -and $secure) { 'PASS' } elseif ($httpOnly -and -not $controlled) { 'WARN' } else { 'FAIL' }
    Add-Check $scope 'Secure configuration' 'Session cookie HttpOnly and Secure' $cookieResult "HttpOnly $httpOnly; Secure $secure$(if (-not $secure -and -not $controlled) { " (SecureCookies = `$false on $($levelCfg.Region))" })" '6.2.4'

    $accessLog = $xml -match 'AccessLogValve'
    Add-Check $scope 'Logging' 'HTTP access log on' $(if ($accessLog) { 'PASS' } else { 'FAIL' }) "logs\access_log.*" '10.2.1'

    # Manager app
    $usersText = if (Test-Path $users) { (Get-Content -Raw -Path $users) -replace '(?s)<!--.*?-->', '' } else { '' }
    $roles = @([regex]::Matches($usersText, 'roles="([^"]*)"') | ForEach-Object { $_.Groups[1].Value -split ',' } | ForEach-Object { $_.Trim() } | Select-Object -Unique)
    $readonlyDb = (Get-Attr ([regex]::Match($xml, '<Resource\s[^>]*name="UserDatabase"[^>]*>').Value) 'readonly') -eq 'true'
    $lockout = $xml -match 'LockOutRealm'
    $okRoles = -not @($roles | Where-Object { $_ -ne 'manager-gui' }).Count
    Add-Check $scope 'Access control' 'Manager app: one GUI user, lockout, read-only user file' $(if ($okRoles -and $readonlyDb -and $lockout) { 'PASS' } else { 'FAIL' }) "Roles: $($roles -join ', '); lockout $lockout; UserDatabase read-only $readonlyDb" '8.3.4'
    $mctx = Join-Path $webapps 'manager\META-INF\context.xml'
    $allow = if (Test-Path $mctx) { Get-Attr ([regex]::Match((Get-Content -Raw -Path $mctx), '<Valve[^>]*RemoteCIDRValve[^>]*>').Value) 'allow' }
    Add-Check $scope 'Network' 'Manager app limited by address' $(if ($allow) { 'PASS' } else { 'FAIL' }) $(if ($allow) { "Allowed: $allow" } else { 'No RemoteCIDRValve' }) '1.3'

    # JMX
    $jmxAuth = [bool]($options | Where-Object { $_ -eq '-Dcom.sun.management.jmxremote.authenticate=true' })
    $jmxAccessFile = Join-Path $conf 'jmxremote.access'
    $jmxReadOnly = (Test-Path $jmxAccessFile) -and -not ((Get-Content -Path $jmxAccessFile) | Where-Object { $_ -and $_ -notmatch '^\s*#' -and $_ -notmatch '\sreadonly\s*$' })
    Add-Check $scope 'Access control' 'JMX requires a password, read-only user' $(if ($jmxAuth -and $jmxReadOnly) { 'PASS' } else { 'FAIL' }) "authenticate $jmxAuth; read-only $jmxReadOnly; port $($inst.JmxPort)" '8.3.1'
    $jmxSsl = [bool]($options | Where-Object { $_ -eq '-Dcom.sun.management.jmxremote.ssl=true' })
    $jmxRegistrySsl = [bool]($options | Where-Object { $_ -eq '-Dcom.sun.management.jmxremote.registry.ssl=true' })
    $jmxTls12And13 = [bool]($options | Where-Object { $_ -eq '-Dcom.sun.management.jmxremote.ssl.enabled.protocols=TLSv1.2,TLSv1.3' })
    $remoteJmx = @($access.JmxAllowedFrom | Where-Object { $_ }).Count -gt 0
    $jmxTlsReady = $jmxSsl -and $jmxRegistrySsl -and $jmxTls12And13
    $jmxTlsStatus = if ($jmxTlsReady) { 'PASS' } elseif ($remoteJmx) { 'FAIL' } else { 'WARN' }
    $jmxTlsDetail = if ($jmxTlsReady) { 'TLS 1.2/1.3 for JMX and RMI registry' } elseif ($remoteJmx) { "Remote JMX is allowed, but JMX TLS=$jmxSsl, RMI registry TLS=$jmxRegistrySsl, TLS 1.2/1.3=$jmxTls12And13" } else { 'No remote JMX clients configured; TLS is recommended' }
    Add-Check $scope 'Encryption in transit' 'JMX over TLS' $jmxTlsStatus $jmxTlsDetail '4.2.1'

    # HTTPS
    if ($inst.HttpsPort) {
        $sslCfg = [regex]::Match($xml, '<SSLHostConfig\s[^>]*>').Value
        $protocols = Get-Attr $sslCfg 'protocols'
        $ciphers = Get-Attr $sslCfg 'ciphers'
        $weakCipher = $ciphers -match 'CBC|RC4|3DES|_DES_|NULL|MD5|EXPORT|anon'
        Add-Check $scope 'Encryption in transit' 'HTTPS: TLS 1.2/1.3, strong ciphers only' $(if ($protocols -eq 'TLSv1.2+TLSv1.3' -and $ciphers -and -not $weakCipher) { 'PASS' } else { 'FAIL' }) "Protocols $protocols; ciphers $(if ($weakCipher) { 'include weak suites' } elseif ($ciphers) { 'AEAD only' } else { 'default' })" '4.2.1'
        $tcp = $null; $ssl = $null
        try {
            $tcp = New-Object System.Net.Sockets.TcpClient
            $tcp.Connect('localhost', $inst.HttpsPort)
            $ssl = New-Object System.Net.Security.SslStream($tcp.GetStream(), $false, ([System.Net.Security.RemoteCertificateValidationCallback] { $true }))
            $ssl.AuthenticateAsClient('localhost', $null, [System.Security.Authentication.SslProtocols]::Tls12, $false)
            $cert = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2($ssl.RemoteCertificate)
            $days = [int]($cert.NotAfter - (Get-Date)).TotalDays
            $selfSigned = $cert.Subject -eq $cert.Issuer
            $certResult = if ($days -lt 0) { 'FAIL' } elseif ($selfSigned -and $controlled) { $(if ($levelCfg.SelfSignedCertificate) { 'WARN' } else { 'FAIL' }) } elseif ($days -lt 30) { 'WARN' } else { 'PASS' }
            Add-Check $scope 'Encryption in transit' "HTTPS certificate (port $($inst.HttpsPort))" $certResult "$($cert.Subject); issuer $(if ($selfSigned) { 'self-signed' } else { $cert.Issuer })$(if ($selfSigned -and $levelCfg.SelfSignedCertificate) { ' (accepted: SelfSignedCertificate in level.psd1)' }); expires $($cert.NotAfter.ToString('yyyy-MM-dd')) ($days days); live test $($ssl.SslProtocol) $($ssl.CipherAlgorithm)" '4.2.1'
        }
        catch { Add-Check $scope 'Encryption in transit' "HTTPS certificate (port $($inst.HttpsPort))" 'FAIL' "TLS 1.2 connection failed: $($_.Exception.Message)" '4.2.1' }
        finally { if ($ssl) { $ssl.Dispose() }; if ($tcp) { $tcp.Dispose() } }
    }

    # AJP
    $ajp = @($connectors | Where-Object { $_ -match 'AJP/1.3' })
    if ($inst.AjpPort) {
        $a = $ajp | Select-Object -First 1
        $address = Get-Attr $a 'address'
        $ok = $a -and (Get-Attr $a 'secretRequired') -eq 'true' -and (Get-Attr $a 'secret') -eq '${TC_AJP_SECRET}' -and $address -and $address -notin '0.0.0.0', '::'
        Add-Check $scope 'Network' 'AJP: secret required, bound to the internal address' $(if ($ok) { 'PASS' } else { 'FAIL' }) "Port $($inst.AjpPort); address $address; secretRequired $(Get-Attr $a 'secretRequired')" '2.2'
    }
    elseif ($ajp) { Add-Check $scope 'Network' 'No AJP connector on an instance without AjpPort' 'FAIL' "$($ajp.Count) AJP connector(s) found" '2.2' }

    # Firewall: platform rules allow listed addresses only; other enabled rules must not open the Tomcat ports.
    $rules = @(Get-NetFirewallRule -Name "Tomcat-*-$svc" -ErrorAction SilentlyContinue | Where-Object Enabled -eq 'True')
    $open = @($rules | Where-Object { @((Get-NetFirewallAddressFilter -AssociatedNetFirewallRule $_).RemoteAddress) -contains 'Any' } | ForEach-Object Name)
    $kinds = @($rules | ForEach-Object { ($_.Name -split '-')[1] })
    $needed = @(if (@(@($access.AllowedAddresses | Where-Object { $_ -notmatch ':|^127\.' }) + @($levelCfg.HttpAllowedFrom | Where-Object { $_ })).Count) { 'HTTP' }; if ($inst.HttpsPort -and @($levelCfg.HttpsAllowedFrom | Where-Object { $_ }).Count) { 'HTTPS' }; if ($inst.AjpPort) { 'AJP' }; if (@($access.JmxAllowedFrom | Where-Object { $_ }).Count) { 'JMX' })
    $absent = @($needed | Where-Object { $kinds -notcontains $_ })
    Add-Check $scope 'Network' 'Firewall rules allow listed addresses only' $(if ($open -or $absent) { 'FAIL' } else { 'PASS' }) "Rules: $(if ($kinds) { $kinds -join ', ' } else { 'none' })$(if ($open) { "; open to Any: $($open -join ', ')" })$(if ($absent) { "; missing: $($absent -join ', ')" })" '1.3'
    $ports = @($inst.Port, $inst.HttpsPort, $inst.AjpPort, $inst.JmxPort | Where-Object { [int]$_ -gt 0 } | ForEach-Object { [int]$_ })
    $broad = @(Get-FirewallExposure -Port $ports)
    Add-Check $scope 'Network' 'No other firewall rule opens the Tomcat ports' $(if ($broad) { 'FAIL' } else { 'PASS' }) $(if ($broad) { "Also allowed by: $($broad -join '; '). The allow-lists have no effect while these rules are on (server team to disable them or limit them to other ports)" } else { "Ports $($ports -join ', ')" }) '1.3'
}

# --- Output -----------------------------------------------------------------------------------------
if ($PassThru) { return $rows }

$rows | Format-Table Scope, Area, Control, Result, Detail -AutoSize -Wrap | Out-String -Width 250 | Write-Host
$fails = @($rows | Where-Object Result -eq 'FAIL').Count
$warns = @($rows | Where-Object Result -eq 'WARN').Count
$dir = Join-Path $TomcatRoot 'logs\reports'
New-Item -ItemType Directory -Force -Path $dir | Out-Null
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$csv = Join-Path $dir "security-$hostName-$stamp.csv"
$html = Join-Path $dir "security-$hostName-$stamp.html"
$rows | Export-Csv -Path $csv -NoTypeInformation
ConvertTo-SecurityReportHtml -Rows $rows -Title "Tomcat security report - $hostName ($Level)" | Set-Content -Path $html -Encoding UTF8
Write-Host "Security report: $($rows.Count) controls, $fails FAIL, $warns WARN. Files: $html, $csv"
if ($Email) {
    Send-Notification -Subject "[Tomcat $($levelCfg.Region)] Security report $hostName - $fails FAIL, $warns WARN" -ExtraTo $levelCfg.NotifyTo -Attachments $html, $csv `
        -Body "Security report for $hostName ($Level), $(Get-Date -Format 'yyyy-MM-dd HH:mm').`r`n$($rows.Count) controls: $fails FAIL, $warns WARN.`r`nDetails in the attached HTML and CSV."
}
exit $(if ($fails) { 1 } else { 0 })

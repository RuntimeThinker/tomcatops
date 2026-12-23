# Shared host-side functions. Dot-source after defining Write-Log.

# One operation at a time per host, whether started locally or by the deployment manager.
function Enter-HostLock {
    param([Parameter(Mandatory)][string]$TomcatRoot, [Parameter(Mandatory)][string]$Operation, [int]$StaleHours = 6)
    $dir = Join-Path $TomcatRoot 'locks'
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    $path = Join-Path $dir 'operation.lock'
    if (Test-Path $path) {
        $holder = (Get-Content -Raw -Path $path).Trim()
        $fields = $holder -split '\|'
        $alive = Get-Process -Id ([int]$fields[0]) -ErrorAction SilentlyContinue
        $age = (Get-Date) - (Get-Item $path).LastWriteTime
        if ($alive -and $age.TotalHours -lt $StaleHours) { throw "Host is busy ($holder). Wait for it to finish, or delete $path if that run is dead." }
        Remove-Item -Path $path -Force
        Write-Log "Removed stale lock: $holder"
    }
    $stream = [System.IO.File]::Open($path, 'CreateNew', 'Write', 'None')
    try {
        $writer = New-Object System.IO.StreamWriter($stream)
        $writer.Write(('{0}|{1}\{2}|{3}|{4}' -f $PID, $env:USERDOMAIN, $env:USERNAME, $Operation, (Get-Date -Format s)))
        $writer.Flush()
    }
    finally { $stream.Dispose() }
    $script:HostLockPath = $path
}

function Exit-HostLock {
    if ($script:HostLockPath -and (Test-Path $script:HostLockPath)) { Remove-Item -Path $script:HostLockPath -Force }
    $script:HostLockPath = $null
}

# One row per change on this host; Status on the manager reports local changes since the last manager run.
function Write-ChangeRecord {
    param([string]$TomcatRoot, [string]$Level, [string]$Action, [string]$Result, [string]$Detail = '', [switch]$NoNotify)
    $dir = Join-Path $TomcatRoot 'logs'
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    $source = if ($env:TOMCAT_CHANGE_SOURCE) { $env:TOMCAT_CHANGE_SOURCE } else { 'local' }
    if ($env:TOMCAT_CHANGE_REF) { $Detail = "change $env:TOMCAT_CHANGE_REF; $Detail" }
    $user = "$env:USERDOMAIN\$env:USERNAME"
    [pscustomobject]@{
        Time = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'; Host = $env:COMPUTERNAME; Level = $Level; Action = $Action
        Result = $Result; Source = $source; User = $user; Detail = $Detail
    } | Export-Csv -Path (Join-Path $dir 'change-history.csv') -Append -NoTypeInformation
    # Manager runs are reported once per run by Invoke-Cluster.ps1.
    if ($NoNotify -or $source -ne 'local') { return }
    $levelFile = Join-Path $PSScriptRoot "..\servers\levels\$Level\level.psd1"
    $levelCfg = if ($Level -and (Test-Path $levelFile)) { Import-PowerShellDataFile -Path $levelFile }
    $body = @(
        "Result:  $Result", "Action:  $Action", "Host:    $env:COMPUTERNAME", "Cluster: $Level ($($levelCfg.Region))",
        "User:    $user (run on the host, not through the manager)", "Time:    $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')",
        "Detail:  $Detail", '', "Log:     $dir"
    ) -join "`r`n"
    Send-Notification -Subject "[Tomcat $($levelCfg.Region)] $Result - $Action on $env:COMPUTERNAME" -Body $body -ExtraTo $levelCfg.NotifyTo
}

# Mail to the addresses in servers\master\notify.psd1 plus -ExtraTo. A mail failure never stops the change.
function Send-Notification {
    param([string]$Subject, [string]$Body, [string[]]$ExtraTo, [string[]]$Attachments)
    try {
        $file = Join-Path $PSScriptRoot '..\servers\master\notify.psd1'
        if (-not (Test-Path $file)) { return }
        $n = Import-PowerShellDataFile -Path $file
        if (-not $n.Enabled) { return }
        $to = @(@($n.To) + @($ExtraTo) | Where-Object { $_ } | Select-Object -Unique)
        if (-not $to) { return }
        $mail = @{ SmtpServer = $n.SmtpServer; Port = $n.Port; From = $n.From; To = $to; Subject = $Subject; Body = $Body; Encoding = 'UTF8'; ErrorAction = 'Stop' }
        if ($Attachments) { $mail.Attachments = $Attachments }
        Send-MailMessage @mail
    }
    catch { if (Get-Command Write-Log -ErrorAction SilentlyContinue) { Write-Log "WARN: notification e-mail not sent: $($_.Exception.Message)" } }
}

# Security report as an HTML table, one row per control, coloured by result.
function ConvertTo-SecurityReportHtml {
    param($Rows, [string]$Title)
    $summary = ($Rows | Group-Object Result | Sort-Object Name | ForEach-Object { "$($_.Name) $($_.Count)" }) -join ', '
    $style = '<style>body{font-family:Segoe UI,Arial,sans-serif;font-size:12px}table{border-collapse:collapse}th,td{border:1px solid #bbb;padding:3px 6px;text-align:left;vertical-align:top}th{background:#e8e8e8}td.FAIL{background:#f4c7c3}td.WARN{background:#fce8b2}td.PASS{background:#d9ead3}td.INFO{background:#dbe5f1}</style>'
    $pre = "<h2>$([Net.WebUtility]::HtmlEncode($Title))</h2><p>$(Get-Date -Format 'yyyy-MM-dd HH:mm') - $($Rows.Count) controls: $summary. PciDss = PCI DSS v4.0 requirement the control supports.</p>"
    $html = $Rows | Select-Object Host, Level, Scope, Area, Control, Result, Detail, PciDss | ConvertTo-Html -Head $style -PreContent $pre | Out-String
    $html -replace '<td>(PASS|WARN|FAIL|INFO)</td>', '<td class="$1">$1</td>'
}

# Region rules from servers\master\regions.psd1. True when the level's region is under change control.
function Test-ChangeControlled {
    param($LevelCfg)
    $file = Join-Path $PSScriptRoot '..\servers\master\regions.psd1'
    if (-not (Test-Path $file -PathType Leaf)) { throw "servers\master\regions.psd1 is missing: it defines the rules of each region." }
    $policy = (Import-PowerShellDataFile -Path $file)[[string]$LevelCfg.Region]
    if (-not $policy) { throw "Region '$($LevelCfg.Region)' of level $($LevelCfg.Level) is not defined in servers\master\regions.psd1." }
    [bool]$policy.ChangeControl
}

# The account the level's Tomcat services log on as. Required in level.psd1; there is no default.
function Get-ServiceAccount {
    param($LevelCfg)
    $account = "$($LevelCfg.ServiceAccount)".Trim()
    if (-not $account) { throw "Level $($LevelCfg.Level) has no ServiceAccount in its level.psd1 (DOMAIN\account the Tomcat services log on as)." }
    $account
}

# Template placeholders (templates\servers): every key or value that still holds CHANGE_ME, as 'Key.SubKey[index]'. Comments are not data, so they are never reported.
function Find-Placeholder {
    param($Data, [string]$Where = '')
    if ($Data -is [System.Collections.IDictionary]) {
        foreach ($key in $Data.Keys) {
            $at = if ($Where) { "$Where.$key" } else { "$key" }
            if ("$key" -match 'CHANGE_ME') { "$at (name)" }
            Find-Placeholder -Data $Data[$key] -Where $at
        }
    }
    elseif ($Data -is [System.Collections.IEnumerable] -and $Data -isnot [string]) {
        $i = 0
        foreach ($item in $Data) { Find-Placeholder -Data $item -Where "$Where[$i]"; $i++ }
    }
    elseif ("$Data" -match 'CHANGE_ME') { $Where }
}

# Stops before anything is changed while a .psd1 file still holds a template placeholder. Missing files are skipped.
function Assert-NoPlaceholder {
    param([string[]]$Path)
    $found = foreach ($p in @($Path | Where-Object { $_ -and (Test-Path $_ -PathType Leaf) })) {
        foreach ($at in @(Find-Placeholder -Data (Import-PowerShellDataFile -Path $p))) { "$([IO.Path]::GetFullPath($p)): $at" }
    }
    if ($found) { throw "Replace every CHANGE_ME before running:`n  $($found -join "`n  ")" }
}

# Accounts compared by SID: Windows shows one account under several spellings (NT AUTHORITY\LocalService and NT AUTHORITY\LOCAL SERVICE,
# DOMAIN\name and domain\Name), so text comparison would remove a grant it has just made. An unknown name compares as itself.
function Get-AccountSid {
    param([string]$Name)
    if (-not $script:SidCache) { $script:SidCache = @{} }
    if (-not $script:SidCache.ContainsKey($Name)) {
        $script:SidCache[$Name] = try { (New-Object System.Security.Principal.NTAccount($Name)).Translate([System.Security.Principal.SecurityIdentifier]).Value } catch { $Name }
    }
    $script:SidCache[$Name]
}

function Assert-FileSha256 {
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$ExpectedSha256, [Parameter(Mandatory)][string]$Description)
    if ($ExpectedSha256 -notmatch '^[A-Fa-f0-9]{64}$') { throw "$Description expected SHA-256 must contain exactly 64 hexadecimal characters." }
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw "$Description not found: $Path" }
    $actual = (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash
    if (-not [string]::Equals($actual, $ExpectedSha256, [StringComparison]::OrdinalIgnoreCase)) {
        throw "$Description SHA-256 mismatch (expected $ExpectedSha256, got $actual)."
    }
}

function Get-SafeZipRoot {
    param([Parameter(Mandatory)]$Archive, [Parameter(Mandatory)][string]$Destination, [Parameter(Mandatory)][string]$Description)
    $tops = @{}
    $destinationRoot = [IO.Path]::GetFullPath($Destination).TrimEnd('\') + '\'
    foreach ($entry in $Archive.Entries) {
        $name = [string]$entry.FullName
        if (-not $name -or $name.StartsWith('/') -or $name.Contains('\') -or $name.Contains(':') -or $name -match '[\x00-\x1f]') {
            throw "$Description archive contains an invalid entry path."
        }
        $relative = $name.TrimEnd('/')
        $parts = @($relative.Split('/'))
        if (-not $relative -or @($parts | Where-Object { -not $_ -or $_ -eq '.' -or $_ -eq '..' -or $_.EndsWith('.') -or $_.EndsWith(' ') -or $_ -match '[<>:\"|?*]' }).Count) {
            throw "$Description archive contains an unsafe entry path."
        }
        if ($parts.Count -eq 1 -and -not $name.EndsWith('/')) { throw "$Description archive contains a file outside its top-level folder." }
        $target = [IO.Path]::GetFullPath((Join-Path $Destination ($name -replace '/', '\')))
        if (-not $target.StartsWith($destinationRoot, [StringComparison]::OrdinalIgnoreCase)) {
            throw "$Description archive entry escapes its extraction folder."
        }
        $tops[$parts[0]] = $true
    }
    if ($tops.Count -ne 1) { throw "$Description archive must have exactly one top-level folder." }
    @($tops.Keys)[0]
}

function Assert-JmxTlsConfiguration {
    param([string[]]$AllowedAddresses, [bool]$TlsEnabled)
    if (@($AllowedAddresses | Where-Object { $_ }).Count -and -not $TlsEnabled) {
        throw 'Remote JMX is allowed by JmxAllowedFrom; enable JmxSsl before configuring the host.'
    }
}

function Assert-ServiceAccountUnprivileged {
    param([Parameter(Mandatory)][string]$Account, [string[]]$Membership)
    $unknown = @($Membership | Where-Object { $_ -like 'UNKNOWN:*' })
    if ($unknown) { throw "Cannot verify whether service account $Account is privileged: $($unknown -join '; '). Refusing to configure Tomcat." }
    $privileged = @($Membership | Where-Object { $_ })
    if ($privileged) { throw "Service account $Account has privileged membership: $($privileged -join ', '). Refusing to configure Tomcat." }
}

# Clusters (servers\levels\<name>) whose level.psd1 lists this host, by folder name.
function Get-HostLevels {
    param([Parameter(Mandatory)][string]$LevelsDir, [string]$HostName = $env:COMPUTERNAME)
    @(Get-ChildItem -Path (Join-Path $LevelsDir '*\level.psd1') -ErrorAction SilentlyContinue | Where-Object {
        @((Import-PowerShellDataFile -Path $_.FullName).Servers) -contains $HostName
    } | ForEach-Object { $_.Directory.Name } | Sort-Object)
}

# Service accounts of every cluster (servers\levels\*\level.psd1) that lists this host: they share HostRoot, so each needs read there.
function Get-HostServiceAccounts {
    param([Parameter(Mandatory)][string]$LevelsDir, [string]$HostName = $env:COMPUTERNAME)
    $seen = @{}
    foreach ($f in Get-ChildItem -Path (Join-Path $LevelsDir '*\level.psd1') -ErrorAction SilentlyContinue) {
        $cfg = Import-PowerShellDataFile -Path $f.FullName
        if (@($cfg.Servers) -notcontains $HostName -or -not $cfg.ServiceAccount) { continue }
        $sid = Get-AccountSid $cfg.ServiceAccount
        if (-not $seen.ContainsKey($sid)) { $seen[$sid] = $cfg.ServiceAccount }
    }
    @($seen.Values)
}

# SIDs of the access rules of an ACL whose account is not in -Allowed (names); returns the account names as shown in the ACL.
function Get-UnexpectedIdentity {
    param($Acl, [string[]]$Allowed)
    $allowedSids = @($Allowed | Where-Object { $_ } | ForEach-Object { Get-AccountSid $_ })
    @($Acl.Access | Where-Object { $allowedSids -notcontains (Get-AccountSid $_.IdentityReference.Value) } | ForEach-Object { $_.IdentityReference.Value } | Select-Object -Unique)
}

# "Log on as a service" (SeServiceLogonRight) for a domain account or gMSA, as services.msc grants it when a logon is set there.
# Setting the logon through WMI or sc.exe does not grant it, and the service then fails to start with error 1069.
# Built-in accounts (NT AUTHORITY\..., NT SERVICE\..., LocalSystem) have it already. Returns $true when the right was added.
# Where a domain GPO defines this right, the GPO replaces the local list at the next refresh: add the account to that GPO.
function Grant-ServiceLogonRight {
    # -CheckOnly: change nothing; return $true when the account holds the right.
    param([Parameter(Mandatory)][string]$Account, [switch]$CheckOnly)
    if ($Account -match '^(NT AUTHORITY|NT SERVICE)\\' -or $Account -eq 'LocalSystem') { return [bool]$CheckOnly }
    $sidText = Get-AccountSid $Account
    if ($sidText -notmatch '^S-1-') { throw "Account $Account is not known on $env:COMPUTERNAME." }
    if (-not ('TcLsaRights' -as [type])) {
        Add-Type -TypeDefinition @'
using System; using System.Runtime.InteropServices;
public static class TcLsaRights {
    [StructLayout(LayoutKind.Sequential)] struct LsaString { public ushort Length; public ushort MaximumLength; [MarshalAs(UnmanagedType.LPWStr)] public string Buffer; }
    [StructLayout(LayoutKind.Sequential)] struct LsaAttributes { public int Length; public IntPtr RootDirectory; public IntPtr ObjectName; public uint Attributes; public IntPtr SecurityDescriptor; public IntPtr SecurityQualityOfService; }
    [StructLayout(LayoutKind.Sequential)] struct LsaStringOut { public ushort Length; public ushort MaximumLength; public IntPtr Buffer; }
    [DllImport("advapi32.dll")] static extern uint LsaOpenPolicy(IntPtr system, ref LsaAttributes attributes, uint access, out IntPtr policy);
    [DllImport("advapi32.dll")] static extern uint LsaAddAccountRights(IntPtr policy, byte[] sid, LsaString[] rights, uint count);
    [DllImport("advapi32.dll")] static extern uint LsaEnumerateAccountRights(IntPtr policy, byte[] sid, out IntPtr rights, out uint count);
    [DllImport("advapi32.dll")] static extern uint LsaFreeMemory(IntPtr buffer);
    [DllImport("advapi32.dll")] static extern uint LsaClose(IntPtr policy);
    [DllImport("advapi32.dll")] static extern int LsaNtStatusToWinError(uint status);
    static IntPtr Open() {
        LsaAttributes a = new LsaAttributes(); IntPtr p;
        uint s = LsaOpenPolicy(IntPtr.Zero, ref a, 0x811, out p);   // VIEW_LOCAL_INFORMATION | CREATE_ACCOUNT | LOOKUP_NAMES
        if (s != 0) throw new System.ComponentModel.Win32Exception(LsaNtStatusToWinError(s));
        return p;
    }
    public static bool Has(byte[] sid, string right) {
        IntPtr p = Open();
        try {
            IntPtr buf; uint n;
            uint s = LsaEnumerateAccountRights(p, sid, out buf, out n);
            if (s == 0xC0000034) return false;   // no rights at all
            if (s != 0) throw new System.ComponentModel.Win32Exception(LsaNtStatusToWinError(s));
            try {
                int size = Marshal.SizeOf(typeof(LsaStringOut));
                for (int i = 0; i < n; i++) {
                    LsaStringOut r = (LsaStringOut)Marshal.PtrToStructure(new IntPtr(buf.ToInt64() + i * size), typeof(LsaStringOut));
                    if (Marshal.PtrToStringUni(r.Buffer, r.Length / 2) == right) return true;
                }
                return false;
            } finally { LsaFreeMemory(buf); }
        } finally { LsaClose(p); }
    }
    public static void Add(byte[] sid, string right) {
        IntPtr p = Open();
        try {
            LsaString[] r = new LsaString[1];
            r[0].Buffer = right; r[0].Length = (ushort)(right.Length * 2); r[0].MaximumLength = (ushort)((right.Length + 1) * 2);
            uint s = LsaAddAccountRights(p, sid, r, 1);
            if (s != 0) throw new System.ComponentModel.Win32Exception(LsaNtStatusToWinError(s));
        } finally { LsaClose(p); }
    }
}
'@
    }
    $sid = New-Object System.Security.Principal.SecurityIdentifier($sidText)
    $bytes = New-Object byte[] $sid.BinaryLength
    $sid.GetBinaryForm($bytes, 0)
    $has = [TcLsaRights]::Has($bytes, 'SeServiceLogonRight')
    if ($CheckOnly) { return $has }
    if ($has) { return $false }
    [TcLsaRights]::Add($bytes, 'SeServiceLogonRight')
    return $true
}

# Why a service account cannot (or will soon not) log on as a service; nothing when it can. Checks the local right and, where a
# domain GPO sets "Log on as a service", whether the GPO lists the account: the GPO replaces the local list at every refresh
# (about 90 minutes), so a local grant would vanish and the next Tomcat start would fail with error 1069.
function Get-ServiceLogonProblem {
    param([Parameter(Mandatory)][string]$Account)
    if ($Account -match '^(NT AUTHORITY|NT SERVICE)\\' -or $Account -eq 'LocalSystem') { return }
    $sid = Get-AccountSid $Account
    $gpo = @(Get-CimInstance -Namespace root\rsop\computer -ClassName RSOP_UserPrivilegeRight -Filter "UserRight='SeServiceLogonRight' AND precedence=1" -ErrorAction SilentlyContinue)
    if ($gpo.Count) {
        $listed = @($gpo[0].AccountList | Where-Object { $_ } | ForEach-Object { Get-AccountSid ($_ -replace '^\*', '') })
        if ($listed -notcontains $sid) {
            $name = try { (Get-CimInstance -Namespace root\rsop\computer -ClassName RSOP_GPO -Filter "id='$($gpo[0].GPOID)'" -ErrorAction Stop).name } catch { $gpo[0].GPOID }
            return "the domain GPO '$name' sets 'Log on as a service' ($($gpo[0].AccountList -join ', ')) without $Account; a local grant is removed at the next policy refresh. Add the account (or a group holding it) to that GPO, or use an account it lists"
        }
        return
    }
    $hasRight = try { Grant-ServiceLogonRight -Account $Account -CheckOnly } catch { return "cannot check 'Log on as a service' for ${Account}: $($_.Exception.Message)" }
    if (-not $hasRight) { return "$Account does not have 'Log on as a service' on $env:COMPUTERNAME (the installer grants it; or grant it in Local Security Policy)" }
}

# Other enabled inbound allow rules (not the platform's Tomcat-* rules) that let remote clients reach these TCP ports: a rule for
# one of the ports, a rule for any port without a program or service condition, or a program rule for the Tomcat executable.
# Windows Firewall allows a connection when any rule allows it, so such a rule makes the platform's allow-lists ineffective.
function Get-FirewallExposure {
    param([Parameter(Mandatory)][int[]]$Port)
    $rules = @(Get-NetFirewallRule -Direction Inbound -Action Allow -Enabled True -PolicyStore ActiveStore -ErrorAction SilentlyContinue | Where-Object { $_.Name -notlike 'Tomcat-*' })
    if (-not $rules) { return }
    $byId = { param($Filters) $map = @{}; foreach ($f in $Filters) { $map[$f.InstanceID] = $f }; $map }
    $portFilters = & $byId @($rules | Get-NetFirewallPortFilter -ErrorAction SilentlyContinue)
    $appFilters = & $byId @($rules | Get-NetFirewallApplicationFilter -ErrorAction SilentlyContinue)
    $svcFilters = & $byId @($rules | Get-NetFirewallServiceFilter -ErrorAction SilentlyContinue)
    $addrFilters = & $byId @($rules | Get-NetFirewallAddressFilter -ErrorAction SilentlyContinue)
    foreach ($r in $rules) {
        $pf = $portFilters[$r.InstanceID]; $af = $appFilters[$r.InstanceID]; $sf = $svcFilters[$r.InstanceID]; $ad = $addrFilters[$r.InstanceID]
        if (-not $pf -or $pf.Protocol -notin 'TCP', 'Any', '6') { continue }
        $remote = @($ad.RemoteAddress)
        if ($remote.Count -and -not @($remote | Where-Object { $_ -notmatch '^(127\.|::1$|LocalHost$)' }).Count) { continue }
        $program = "$($af.Program)"
        $tomcatProgram = $program -match '(?i)\\(tomcat\d*|prunsrv)\.exe$'
        # Rules of Windows Store apps carry a package condition or an owner (app capability rules): they never apply to Tomcat.
        $anyProgram = $program -in '', 'Any' -and "$($sf.Service)" -in '', 'Any' -and "$($af.Package)" -in '', 'Any', '*' -and -not "$($r.Owner)"
        if (-not $tomcatProgram -and -not $anyProgram) { continue }
        $local = @($pf.LocalPort)
        $covers = $local -contains 'Any' -or @($Port | Where-Object {
            $p = $_
            @($local | Where-Object { ($_ -match '^\d+$' -and [int]$_ -eq $p) -or ($_ -match '^(\d+)-(\d+)$' -and $p -ge [int]$Matches[1] -and $p -le [int]$Matches[2]) }).Count
        }).Count
        if ($covers) { "$($r.DisplayName) ($(if ($tomcatProgram) { "program $program" } else { "TCP $($local -join ',')" }), from $(if ($remote.Count) { $remote -join ',' } else { 'Any' }))" }
    }
}

# Privileged groups an account is a member of, directly or nested: Domain/Enterprise/Schema Admins, or the local Administrators
# group of this host. A Tomcat service account with such rights hands them to every deployed application.
function Get-PrivilegedMembership {
    param([Parameter(Mandatory)][string]$Account)
    if ($Account -match '^(NT AUTHORITY\\SYSTEM|LocalSystem)$') { return @('LocalSystem (full control of the host)') }
    $sids = @()
    $lookupError = $null
    $wellKnownServiceAccount = $Account -match '^(NT AUTHORITY\\(LocalService|NetworkService)|NT SERVICE\\[^\\]+)$'
    if (-not $wellKnownServiceAccount) {
        $domain, $user = $Account -split '\\', 2
        try {
            Add-Type -AssemblyName System.DirectoryServices.AccountManagement
            $type = if ($domain -in '.', $env:COMPUTERNAME) { [System.DirectoryServices.AccountManagement.ContextType]::Machine } else { [System.DirectoryServices.AccountManagement.ContextType]::Domain }
            $context = New-Object System.DirectoryServices.AccountManagement.PrincipalContext($type, $(if ($type -eq 'Machine') { $env:COMPUTERNAME } else { $domain }))
            try {
                $principal = [System.DirectoryServices.AccountManagement.Principal]::FindByIdentity($context, $user)
                if ($principal) { $sids = @($principal.GetAuthorizationGroups() | ForEach-Object { $_.Sid.Value }) } else { $lookupError = "$Account not found" }
            }
            finally { $context.Dispose() }
        }
        catch { $lookupError = $_.Exception.Message -replace '\s+', ' ' }
    }
    $found = @()
    foreach ($s in $sids) {
        if ($s -match '-512$') { $found += 'Domain Admins' }
        elseif ($s -match '-519$') { $found += 'Enterprise Admins' }
        elseif ($s -match '-518$') { $found += 'Schema Admins' }
        elseif ($s -eq 'S-1-5-32-544') { $found += 'Administrators' }
    }
    # Local Administrators of this host, directly or through a domain group that is a member of it.
    try {
        $accountSid = Get-AccountSid $Account
        if ($accountSid -notmatch '^S-1-') { throw "Could not resolve the SID for $Account." }
        $adminGroups = @(Get-CimInstance -ClassName Win32_Group -Filter "SID='S-1-5-32-544'" -ErrorAction Stop)
        if ($adminGroups.Count -ne 1) { throw 'Could not identify the local Administrators group by SID.' }
        $adminName = $adminGroups[0].Name -replace "'", "''"
        $adminDomain = $adminGroups[0].Domain -replace "'", "''"
        $localMembers = @(Get-CimInstance -ClassName Win32_GroupUser -Filter "GroupComponent=`"Win32_Group.Domain='$adminDomain',Name='$adminName'`"" -ErrorAction Stop)
        if (-not $localMembers.Count) { throw 'The local Administrators membership query returned no members.' }
        $localAdmins = @($localMembers | ForEach-Object { Get-AccountSid "$($_.PartComponent.Domain)\$($_.PartComponent.Name)" })
        if (@($localAdmins | Where-Object { $_ -notmatch '^S-1-' }).Count) { throw 'Could not resolve every local Administrators member SID.' }
        if ($localAdmins -contains $accountSid -or @($sids | Where-Object { $localAdmins -contains $_ }).Count) { $found += "local Administrators of $env:COMPUTERNAME" }
    }
    catch {
        $localLookupError = $_.Exception.Message -replace '\s+', ' '
        $lookupError = @(@($lookupError, $localLookupError) | Where-Object { $_ }) -join '; '
    }
    # Not a finding, but the nested groups could not be checked: callers report it as unknown, not as a pass.
    if ($lookupError) { $found += "UNKNOWN: group membership could not be read ($lookupError)" }
    @($found | Select-Object -Unique)
}

# What may live in ManagerRoot: the master and what the platform writes next to it. Anything else means the folder is shared
# with other content, which the manager must not lock down (it limits ManagerRoot to Administrators and SYSTEM).
function Test-ManagerRootItem {
    param([string]$Name)
    # The platform's own files, and the rest of the repository when the whole release was extracted into ManagerRoot.
    $Name -in 'platform', 'logs', 'master-backups', 'artifacts', 'site-answers.psd1',
        'build', 'tests', 'web-tier', '.github', '.git', '.gitignore', '.gitattributes', 'PSScriptAnalyzerSettings.psd1',
        'README.md', 'LICENSE', 'NOTICE', 'CHANGELOG.md', 'CONTRIBUTING.md', 'CODE_OF_CONDUCT.md', 'SECURITY.md' -or
    $Name -like 'servers-backup-*' -or $Name -like 'platform-backup-*' -or $Name -like 'cluster-answers-*.psd1'
}

# Install locations from servers\master\settings.psd1: HostRoot on every Tomcat host, ManagerRoot on the deployment managers.
function Get-PlatformPath {
    param([Parameter(Mandatory)][ValidateSet('HostRoot', 'ManagerRoot')][string]$Name)
    $file = Join-Path $PSScriptRoot '..\servers\master\settings.psd1'
    if (-not (Test-Path $file -PathType Leaf)) { throw "servers\master\settings.psd1 is missing: it defines HostRoot and ManagerRoot." }
    $value = "$((Import-PowerShellDataFile -Path $file).$Name)".Trim().TrimEnd('\')
    if ($value -notmatch '^[A-Za-z]:\\[^\\]') { throw "$Name in servers\master\settings.psd1 must be a full local path, for example D:\tomcat (now '$value')." }
    $value
}

# Formal change control: changes on a ChangeControl region carry a change number (-ChangeRef, or set by the manager).
function Set-ChangeRef {
    param($LevelCfg, [string]$ChangeRef, [switch]$CheckOnly)
    if ($ChangeRef) { $env:TOMCAT_CHANGE_REF = $ChangeRef.Trim() }
    if ($CheckOnly -or -not (Test-ChangeControlled -LevelCfg $LevelCfg)) { return }
    if (-not $env:TOMCAT_CHANGE_REF) { throw "Level $($LevelCfg.Level) is $($LevelCfg.Region), under change control: run the same command again with -ChangeRef followed by the approved change number, for example -ChangeRef CHG0012345." }
    Write-Log "Change $env:TOMCAT_CHANGE_REF"
}

# The Tomcat installation holds program files only; live settings and apps are in each instance folder.
# The stock conf and Manager app, used only to build a new instance, move to dist-defaults; the rest of conf and webapps is removed.
function Clear-TomcatHome {
    param([string]$CatalinaHome)
    $defaults = Join-Path $CatalinaHome 'dist-defaults'
    foreach ($item in @(@{ From = 'conf'; To = 'conf' }, @{ From = 'webapps\manager'; To = 'manager' })) {
        $from = Join-Path $CatalinaHome $item.From
        $to = Join-Path $defaults $item.To
        if ((Test-Path $from) -and -not (Test-Path $to)) {
            New-Item -ItemType Directory -Force -Path $defaults | Out-Null
            Move-Item -Path $from -Destination $to
            Write-Log "Moved $from to $to"
        }
    }
    foreach ($dir in 'conf', 'webapps') {
        $path = Join-Path $CatalinaHome $dir
        if (Test-Path $path) { Remove-Item -Path $path -Recurse -Force; Write-Log "Removed $path from the Tomcat installation" }
    }
}

# conf files the installer manages; a restore removes the ones the backup did not have.
$script:ManagedConfFiles = 'server.xml', 'web.xml', 'context.xml', 'logging.properties', 'truststore.p12', 'keystore.p12', 'apps.list', 'tomcat-users.xml'

# Passwords for the ${TC_...} placeholders: in each Tomcat service's own environment (registry value Environment of the
# service key, readable by Administrators, SYSTEM and the service account only). The JMX authentication password is also
# written to an ACL-restricted jmxremote.password file; JMX TLS store passwords are passed as JVM properties (see SECURITY.md).
function Get-ServiceSecret {
    param([string]$Service, [string]$Name)
    $line = @((Get-ItemProperty -Path "HKLM:\SYSTEM\CurrentControlSet\Services\$Service" -ErrorAction SilentlyContinue).Environment) | Where-Object { $_ -like "$Name=*" } | Select-Object -First 1
    if ($line) { ($line -split '=', 2)[1] }
}

function Set-ServiceSecret {
    param([string]$Service, [string]$Name, [string]$Value)
    $key = "HKLM:\SYSTEM\CurrentControlSet\Services\$Service"
    $lines = @(@((Get-ItemProperty -Path $key).Environment) | Where-Object { $_ -and $_ -notlike "$Name=*" })
    if ($Value) { $lines += "$Name=$Value" }
    if ($lines.Count) { Set-ItemProperty -Path $key -Name Environment -Value ([string[]]$lines) -Type MultiString }
    else { Remove-ItemProperty -Path $key -Name Environment -ErrorAction SilentlyContinue }
}

# Names a cluster needs on each of its hosts: the placeholders in its global-resources.xml, plus keystore, AJP, and trust store.
function Get-RequiredSecrets {
    param([string]$LevelDir, $LevelCfg)
    $text = (Get-Content -Raw -Path (Join-Path $LevelDir 'global-resources.xml')) -replace '(?s)<!--.*?-->', ''
    $names = @([regex]::Matches($text, '\$\{(TC_[A-Z0-9_]+)\}') | ForEach-Object { $_.Groups[1].Value })
    if (@($LevelCfg.Instances | Where-Object { $_.HttpsPort }).Count) { $names += 'TC_KEYSTORE_PASSWORD' }
    if (@($LevelCfg.Instances | Where-Object { $_.AjpPort }).Count) { $names += 'TC_AJP_SECRET' }
    # The trust store password only when the platform builds a trust store: a truststore.p12 of the site or trusted-certs files.
    # Without either, Java uses the JDK's cacerts as it is.
    $masterDir = Join-Path $LevelDir '..\..\master'
    $trust = @(@((Join-Path $LevelDir 'truststore.p12'), (Join-Path $masterDir 'truststore.p12')) | Where-Object { Test-Path $_ }) +
        @(foreach ($d in (Join-Path $masterDir 'trusted-certs'), (Join-Path $LevelDir 'trusted-certs')) { Get-ChildItem -Path (Join-Path $d '*') -File -Include *.cer, *.crt, *.pem, *.der -ErrorAction SilentlyContinue })
    if ($trust.Count) { $names += 'TC_TRUSTSTORE_PASSWORD' }
    @($names + 'TC_MANAGER_PASSWORD', 'TC_JMX_PASSWORD' | Select-Object -Unique)
}

# Replaces a registry key's permissions: Administrators and SYSTEM full control, -ReadOnly accounts read.
function Protect-RegistryKey {
    param([string]$Path, [string[]]$ReadOnly)
    $acl = New-Object System.Security.AccessControl.RegistrySecurity
    $acl.SetAccessRuleProtection($true, $false)
    foreach ($id in 'BUILTIN\Administrators', 'NT AUTHORITY\SYSTEM') { $acl.AddAccessRule((New-Object System.Security.AccessControl.RegistryAccessRule($id, 'FullControl', 'ContainerInherit', 'None', 'Allow'))) }
    foreach ($id in $ReadOnly) { $acl.AddAccessRule((New-Object System.Security.AccessControl.RegistryAccessRule($id, 'ReadKey', 'ContainerInherit', 'None', 'Allow'))) }
    Set-Acl -Path $Path -AclObject $acl
}

# Copies an instance's conf files, lib jars, and service JVM settings aside before the installer changes them. Keeps the newest 10.
function Backup-InstanceConfig {
    param([string]$TomcatRoot, [string]$Base, [string]$Instance, [string]$Service, [string]$Stamp, [int]$Keep = 10)
    $root = Join-Path $TomcatRoot "backups\$Instance"
    $dest = Join-Path $root $Stamp
    if (Test-Path $dest) { return $dest }
    if (-not (Test-Path (Join-Path $Base 'conf\server.xml'))) { return $null }
    New-Item -ItemType Directory -Force -Path (Join-Path $dest 'conf'), (Join-Path $dest 'lib') | Out-Null
    foreach ($f in $script:ManagedConfFiles) {
        $p = Join-Path $Base "conf\$f"
        if (Test-Path $p) { Copy-Item -Path $p -Destination (Join-Path $dest 'conf') }
    }
    Get-ChildItem -Path (Join-Path $Base 'lib') -Filter *.jar -ErrorAction SilentlyContinue | Copy-Item -Destination (Join-Path $dest 'lib')
    $key = "HKLM:\SOFTWARE\Wow6432Node\Apache Software Foundation\Procrun 2.0\$Service\Parameters\Java"
    if ($Service -and (Test-Path $key)) {
        Get-ItemProperty -Path $key | Select-Object Options, JvmMs, JvmMx | Export-Clixml -Path (Join-Path $dest 'procrun.xml')
    }
    Get-ChildItem -Path $root -Directory | Sort-Object Name -Descending | Select-Object -Skip $Keep | Remove-Item -Recurse -Force
    return $dest
}

function Restore-InstanceConfig {
    param([string]$Base, [string]$BackupDir, [string]$Service)
    Copy-Item -Path (Join-Path $BackupDir 'conf\*') -Destination (Join-Path $Base 'conf') -Force
    foreach ($f in $script:ManagedConfFiles) {
        if (-not (Test-Path (Join-Path $BackupDir "conf\$f"))) { Remove-Item -Path (Join-Path $Base "conf\$f") -Force -ErrorAction SilentlyContinue }
    }
    Get-ChildItem -Path (Join-Path $Base 'lib') -Filter *.jar | Remove-Item -Force
    Get-ChildItem -Path (Join-Path $BackupDir 'lib') -Filter *.jar | Copy-Item -Destination (Join-Path $Base 'lib')
    $saved = Join-Path $BackupDir 'procrun.xml'
    if ($Service -and (Test-Path $saved)) {
        $p = Import-Clixml -Path $saved
        $key = "HKLM:\SOFTWARE\Wow6432Node\Apache Software Foundation\Procrun 2.0\$Service\Parameters\Java"
        Set-ItemProperty -Path $key -Name Options -Value @($p.Options) -Type MultiString
        if ($null -ne $p.JvmMs) { Set-ItemProperty -Path $key -Name JvmMs -Value $p.JvmMs -Type DWord }
        if ($null -ne $p.JvmMx) { Set-ItemProperty -Path $key -Name JvmMx -Value $p.JvmMx -Type DWord }
    }
}

function Test-InstanceHealthy {
    param([Parameter(Mandatory)]$Instance, [int]$TimeoutSec = 120)
    $url = 'http://localhost:{0}{1}' -f $Instance.Port, $Instance.HealthPath
    # HTTPS (load balancer) and AJP (mod_jk) can fail while HTTP works; the front end would then lose the node.
    $extraPorts = @(@{ Name = 'HTTPS'; Port = $Instance.HttpsPort }, @{ Name = 'AJP'; Port = $Instance.AjpPort } | Where-Object { $_.Port })
    $portsNote = ($extraPorts | ForEach-Object { " and $($_.Name) port $($_.Port)" }) -join ''
    $portsList = ($extraPorts | ForEach-Object { "$($_.Name) port $($_.Port)" }) -join ', '
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ((Get-Date) -lt $deadline) {
        try {
            $resp = Invoke-WebRequest -Uri $url -UseBasicParsing -TimeoutSec 10
            if ($resp.StatusCode -eq 200) {
                $missing = @($extraPorts | Where-Object { -not (Get-NetTCPConnection -LocalPort $_.Port -State Listen -ErrorAction SilentlyContinue) })
                if ($missing) { Write-Verbose "Not listening yet: $(($missing | ForEach-Object { "$($_.Name) $($_.Port)" }) -join ', ')" }
                else { Write-Log "Healthy: $($Instance.Service) $url$portsNote"; return $true }
            }
        }
        catch { Write-Verbose $_.Exception.Message }
        # A stopped service (it failed to start, or its JVM exited) will not become healthy: say so now instead of waiting.
        $svc = Get-Service -Name $Instance.Service -ErrorAction SilentlyContinue
        if ($svc -and $svc.Status -eq 'Stopped') {
            Write-Log "Not healthy: $($Instance.Service) is stopped (it did not start, or stopped again; check the newest catalina and stderr logs)"
            return $false
        }
        Start-Sleep -Seconds 5
    }
    $portNote = if ($extraPorts) { " or $portsList not listening (check the newest catalina log for the cause)" } else { ' (check the newest catalina log for the cause)' }
    Write-Log "Not healthy within $TimeoutSec seconds: $url$portNote"
    return $false
}

# --- Web tier --------------------------------------------------------------------------------------
# Frontend in level.psd1: how a host is taken out of the web tier before a change and put back after it.
#   ModJk        IHS, Apache httpd or IIS (isapi_redirect) with mod_jk: members set Disabled/Stopped/Active through jkstatus (StatusUrls)
#   ApacheProxy  Apache httpd mod_proxy_balancer: members set Drain/Disabled/active through balancer-manager (StatusUrls)
#   HealthCheck  any load balancer with an active health check on /ping/lb.html (HAProxy, F5, Kemp, nginx Plus, IIS ARR, cloud):
#                the page is taken offline, then the platform waits DrainSeconds before stopping; put back after the start
#   Nginx        nginx open source (no health check, no API): Tomcat closes its ports on stop and finishes open requests
#                (GracefulStopSeconds); nginx retries the other servers. nginx Plus: use HealthCheck.
#   None         no web tier, or one that needs nothing (the instance is simply restarted)
# Old names still accepted: IHS = ModJk, LoadBalancer = HealthCheck; JkRoutes = Routes, JkStatusUrls = StatusUrls, JkWorker = Balancer.
function Get-FrontendType {
    param($LevelCfg)
    switch ("$($LevelCfg.Frontend)") {
        { $_ -in 'ModJk', 'IHS' } { 'ModJk'; break }
        'ApacheProxy' { 'ApacheProxy'; break }
        { $_ -in 'HealthCheck', 'LoadBalancer' } { 'HealthCheck'; break }
        'Nginx' { 'Nginx'; break }
        default { 'None' }
    }
}

# Seconds Tomcat waits on stop for open requests, after closing its ports (server.xml gracefulStopAwaitMillis).
# Default 30; 0 for ModJk and ApacheProxy, whose drain already waits until no request is busy (idle pooled
# connections from the web server would otherwise hold every stop for the full time).
function Get-GracefulStopSeconds {
    param($LevelCfg)
    if ($LevelCfg.Contains('GracefulStopSeconds')) { return [int]$LevelCfg.GracefulStopSeconds }
    if ((Get-FrontendType -LevelCfg $LevelCfg) -in 'ModJk', 'ApacheProxy') { return 0 }
    return 30
}
function Get-LevelRoute {
    param($LevelCfg, [string]$HostName)
    $routes = if ($LevelCfg.Routes) { $LevelCfg.Routes } else { $LevelCfg.JkRoutes }
    if ($routes) { foreach ($k in $routes.Keys) { if ($k -eq $HostName) { return $routes[$k] } } }
}
function Get-LevelStatusUrls { param($LevelCfg) @(@($LevelCfg.StatusUrls) + @($LevelCfg.JkStatusUrls) | Where-Object { $_ }) }
function Get-InstanceBalancer { param($Instance) if ($Instance.Balancer) { $Instance.Balancer } else { $Instance.JkWorker } }

function Get-JkMemberValue {
    param([string]$StatusUrl, [string]$Lb, [string]$Member, [string]$Key)
    $content = (Invoke-WebRequest -Uri "$($StatusUrl.TrimEnd('/'))?cmd=show&w=$Lb&mime=prop" -UseBasicParsing -TimeoutSec 15).Content
    $m = [regex]::Match($content, "(?m)^worker\.$([regex]::Escape($Member))\.$Key=(.*)$")
    if ($m.Success) { return $m.Groups[1].Value.Trim() }
    return $null
}

# Drains or re-enables this host's instances at the level's web tier. Single-host levels are never drained:
# there is no other host to take the traffic, so the change is an outage whatever the web tier does.
function Set-HostWebTierState {
    param(
        [Parameter(Mandatory)]$LevelCfg,
        [Parameter(Mandatory)][string]$HostName,
        [Parameter(Mandatory)][ValidateSet('drain', 'enable')][string]$Action,
        [int]$DrainTimeoutSec = 300,
        # Limit to these instance names (app deploy); default is every instance on the host.
        [string[]]$InstanceNames,
        # HealthCheck only: the Tomcat root of this host. Default: HostRoot in settings.psd1.
        [string]$TomcatRoot
    )
    $type = Get-FrontendType -LevelCfg $LevelCfg
    if ($type -eq 'None') { Write-Log "Web tier is $(if ($LevelCfg.Frontend) { $LevelCfg.Frontend } else { 'None' }): no $Action for $HostName"; return }
    if (@($LevelCfg.Servers).Count -lt 2) { Write-Log "Single-host level: no $Action for $HostName"; return }
    $instances = @($LevelCfg.Instances | Where-Object { -not $InstanceNames -or $InstanceNames -contains $_.Name })
    switch ($type) {
        'HealthCheck' { Set-HealthCheckState -LevelCfg $LevelCfg -HostName $HostName -Action $Action -Instances $instances -TomcatRoot $TomcatRoot }
        'ApacheProxy' { Set-ProxyBalancerState -LevelCfg $LevelCfg -HostName $HostName -Action $Action -Instances $instances -DrainTimeoutSec $DrainTimeoutSec }
        'ModJk' { Set-ModJkState -LevelCfg $LevelCfg -HostName $HostName -Action $Action -Instances $instances -DrainTimeoutSec $DrainTimeoutSec }
        'Nginx' { Set-NginxState -LevelCfg $LevelCfg -HostName $HostName -Action $Action }
    }
}

# Nginx: nginx open source has no API to drain a server. The drain is done by Tomcat itself: on stop it closes its ports
# and finishes the open requests (GracefulStopSeconds); nginx gets "connection refused" and sends new requests to the
# other servers (proxy_next_upstream error, max_fails / fail_timeout; see web-tier\nginx.conf). Enable waits DrainSeconds
# (default 15, at least the fail_timeout of the upstream) so nginx uses the host again before the next host stops.
function Set-NginxState {
    param($LevelCfg, [string]$HostName, [string]$Action)
    if ($Action -eq 'drain') {
        $graceful = Get-GracefulStopSeconds -LevelCfg $LevelCfg
        if ($graceful -le 0) { Write-Log "WARN: GracefulStopSeconds is 0: requests open on $HostName when Tomcat stops will fail" }
        else { Write-Log "nginx: $HostName closes its ports on stop and finishes open requests (up to $graceful s); nginx sends new requests to the other servers" }
        return
    }
    $wait = if ($LevelCfg.Contains('DrainSeconds')) { [int]$LevelCfg.DrainSeconds } else { 15 }
    Write-Log "Waiting $wait s (DrainSeconds) for nginx to use $HostName again (fail_timeout)"
    Start-Sleep -Seconds $wait
}

# Members of this host in the level's balancers: route <host route>_<instance>, the same value as Tomcat's jvmRoute.
function Get-WebTierMembers {
    param($LevelCfg, [string]$HostName, $Instances)
    $route = Get-LevelRoute -LevelCfg $LevelCfg -HostName $HostName
    $urls = Get-LevelStatusUrls -LevelCfg $LevelCfg
    if (-not $urls -or -not $route) { throw "Set StatusUrls and Routes (with an entry for $HostName) in level $($LevelCfg.Level), or set Frontend = 'None'." }
    foreach ($inst in $Instances) {
        $lb = Get-InstanceBalancer -Instance $inst
        if (-not $lb) { throw "Set Balancer for instance $($inst.Name) in level $($LevelCfg.Level)." }
        [pscustomobject]@{ Lb = $lb; Member = "${route}_$($inst.Name)" }
    }
}

function Set-ModJkState {
    param($LevelCfg, [string]$HostName, [string]$Action, $Instances, [int]$DrainTimeoutSec)
    $urls = Get-LevelStatusUrls -LevelCfg $LevelCfg
    $members = @(Get-WebTierMembers -LevelCfg $LevelCfg -HostName $HostName -Instances $Instances)
    # vwa: 0 = Active, 1 = Disabled (no new sessions), 2 = Stopped (no traffic)
    $setActivation = {
        param([int]$Vwa)
        foreach ($url in $urls) {
            foreach ($m in $members) {
                Invoke-WebRequest -Uri "$($url.TrimEnd('/'))?cmd=update&from=list&w=$($m.Lb)&sw=$($m.Member)&vwa=$Vwa" -UseBasicParsing -TimeoutSec 15 | Out-Null
                Write-Log "jkstatus $url : $($m.Lb)/$($m.Member) activation -> $Vwa"
            }
        }
    }

    if ($Action -eq 'enable') {
        & $setActivation 0
        foreach ($url in $urls) {
            foreach ($m in $members) {
                $state = Get-JkMemberValue -StatusUrl $url -Lb $m.Lb -Member $m.Member -Key 'activation'
                if ($state -and $state -ne 'ACT') { throw "$($m.Member) on $url is $state after enable." }
            }
        }
        return
    }

    & $setActivation 1
    $deadline = (Get-Date).AddSeconds($DrainTimeoutSec)
    do {
        $busy = 0; $known = $true
        foreach ($url in $urls) {
            foreach ($m in $members) {
                $v = Get-JkMemberValue -StatusUrl $url -Lb $m.Lb -Member $m.Member -Key 'busy'
                if ($null -eq $v) { $known = $false } else { $busy += [int]$v }
            }
        }
        if ($known -and $busy -eq 0) { break }
        Start-Sleep -Seconds 5
    } while ((Get-Date) -lt $deadline)
    if (-not $known) { Write-Log "jkstatus did not report busy counts; waited the full $DrainTimeoutSec seconds" }
    elseif ($busy -gt 0) { Write-Log "WARN: $busy request(s) still busy after $DrainTimeoutSec seconds; stopping anyway" }
    else { Write-Log "Drained: no busy requests for $HostName" }
    & $setActivation 2
}

# ApacheProxy: Apache httpd mod_proxy_balancer, through the balancer-manager page (StatusUrls). Members are found by route.
# Drain = status N (only existing sticky sessions), wait until Busy is 0, then D (disabled). Enable clears both.
function Get-ProxyBalancerMembers {
    param([string]$StatusUrl, [string]$Balancer)
    $html = (Invoke-WebRequest -Uri $StatusUrl -UseBasicParsing -TimeoutSec 15).Content
    $b = [regex]::Escape($Balancer)
    $head = [regex]::Match($html, "<h3>LoadBalancer Status for <a href=`"[^`"]*\?b=$b&amp;nonce=([0-9a-fA-F-]+)`"")
    if (-not $head.Success) { throw "Balancer '$Balancer' not found on $StatusUrl." }
    $section = $html.Substring($head.Index)
    $next = $section.IndexOf('<h3>', 4)
    if ($next -gt 0) { $section = $section.Substring(0, $next) }
    foreach ($row in [regex]::Matches($section, "(?s)<tr>\s*<td>\s*<a href=`"[^`"]*\?b=$b&amp;w=([^`"&]+)&amp;nonce=[^`"]*`">.*?</tr>")) {
        $cells = @([regex]::Matches($row.Value, '(?s)<td>(.*?)</td>') | ForEach-Object { [Net.WebUtility]::HtmlDecode(($_.Groups[1].Value -replace '<[^>]+>', '').Trim()) })
        [pscustomobject]@{ Worker = [Net.WebUtility]::HtmlDecode($row.Groups[1].Value); Route = $cells[1]; Status = $cells[5]; Busy = $(if ($cells[7] -match '^\d+$') { [int]$cells[7] } else { $null }); Nonce = $head.Groups[1].Value }
    }
}

function Set-ProxyBalancerMember {
    param([string]$StatusUrl, [string]$Balancer, $Member, [hashtable]$Flags)
    $body = @{ b = $Balancer; w = $Member.Worker; nonce = $Member.Nonce }
    foreach ($k in $Flags.Keys) { $body["w_status_$k"] = $Flags[$k] }
    # balancer-manager accepts changes only from its own page (Referer) and with the balancer's nonce.
    Invoke-WebRequest -Uri $StatusUrl -Method Post -Body $body -ContentType 'application/x-www-form-urlencoded' -Headers @{ Referer = $StatusUrl } -UseBasicParsing -TimeoutSec 15 | Out-Null
}

function Set-ProxyBalancerState {
    param($LevelCfg, [string]$HostName, [string]$Action, $Instances, [int]$DrainTimeoutSec)
    $urls = Get-LevelStatusUrls -LevelCfg $LevelCfg
    $wanted = @(Get-WebTierMembers -LevelCfg $LevelCfg -HostName $HostName -Instances $Instances)
    $find = {
        param([string]$Url, $W)
        $m = @(Get-ProxyBalancerMembers -StatusUrl $Url -Balancer $W.Lb | Where-Object { $_.Route -eq $W.Member })
        if ($m.Count -ne 1) { throw "balancer $($W.Lb) on $Url has $($m.Count) member(s) with route $($W.Member); set route=$($W.Member) on exactly one BalancerMember." }
        $m[0]
    }
    if ($Action -eq 'enable') {
        foreach ($url in $urls) {
            foreach ($w in $wanted) {
                Set-ProxyBalancerMember -StatusUrl $url -Balancer $w.Lb -Member (& $find $url $w) -Flags @{ D = 0; N = 0 }
                $state = (& $find $url $w).Status
                if ($state -match 'Dis|Drn|Stop') { throw "$($w.Member) on $url is '$state' after enable." }
                Write-Log "balancer-manager $url : $($w.Lb)/$($w.Member) active ($state)"
            }
        }
        return
    }
    foreach ($url in $urls) {
        foreach ($w in $wanted) {
            Set-ProxyBalancerMember -StatusUrl $url -Balancer $w.Lb -Member (& $find $url $w) -Flags @{ N = 1 }
            Write-Log "balancer-manager $url : $($w.Lb)/$($w.Member) drain (no new sessions)"
        }
    }
    $deadline = (Get-Date).AddSeconds($DrainTimeoutSec)
    do {
        $busy = 0; $known = $true
        foreach ($url in $urls) { foreach ($w in $wanted) { $b = (& $find $url $w).Busy; if ($null -eq $b) { $known = $false } else { $busy += $b } } }
        if ($known -and $busy -eq 0) { break }
        Start-Sleep -Seconds 2
    } while ((Get-Date) -lt $deadline)
    if (-not $known) { Write-Log "balancer-manager did not report busy counts; waited the full $DrainTimeoutSec seconds" }
    elseif ($busy -gt 0) { Write-Log "WARN: $busy request(s) still busy after $DrainTimeoutSec seconds; stopping anyway" }
    else { Write-Log "Drained: no busy requests for $HostName" }
    foreach ($url in $urls) {
        foreach ($w in $wanted) {
            Set-ProxyBalancerMember -StatusUrl $url -Balancer $w.Lb -Member (& $find $url $w) -Flags @{ D = 1 }
            Write-Log "balancer-manager $url : $($w.Lb)/$($w.Member) disabled"
        }
    }
}

# HealthCheck: the load balancer checks /ping/lb.html. Drain renames it (the check fails, the balancer takes the member out),
# then waits DrainSeconds (level.psd1, default 30) for the balancer to notice and the open requests to finish.
# Enable puts it back once Tomcat is started, checks it answers 200 and waits DrainSeconds again, so the balancer has the
# host back before the next host is drained. The platform's own health check uses /ping/index.html, which is never removed.
function Set-HealthCheckState {
    param($LevelCfg, [string]$HostName, [string]$Action, $Instances, [string]$TomcatRoot)
    if (-not $TomcatRoot) { $TomcatRoot = Get-PlatformPath HostRoot }
    $wait = if ($LevelCfg.DrainSeconds) { [int]$LevelCfg.DrainSeconds } else { 30 }
    foreach ($inst in $Instances) {
        $page = Join-Path $TomcatRoot "$($inst.Name)\webapps\ping\lb.html"
        if ($Action -eq 'drain') {
            if (Test-Path $page) { Move-Item -Path $page -Destination "$page.drained" -Force }
            elseif (-not (Test-Path "$page.drained")) { Write-Log "WARN: $page not found; the load balancer may not use it" }
            Write-Log "Health check page /ping/lb.html of $($inst.Name) taken offline"
        }
        else {
            if (Test-Path "$page.drained") { Move-Item -Path "$page.drained" -Destination $page -Force }
            elseif (-not (Test-Path $page)) { Set-Content -Path $page -Value 'OK' -Encoding ASCII }
            # Tomcat caches a missing file for a few seconds (resource cache TTL): retry before calling it a failure.
            $deadline = (Get-Date).AddSeconds(30)
            do {
                $code = try { (Invoke-WebRequest -Uri "http://localhost:$($inst.Port)/ping/lb.html" -UseBasicParsing -TimeoutSec 15).StatusCode } catch { if ($_.Exception.Response) { [int]$_.Exception.Response.StatusCode } else { 'no answer' } }
                if ($code -eq 200) { break }
                Start-Sleep -Seconds 2
            } while ((Get-Date) -lt $deadline)
            if ($code -ne 200) { throw "/ping/lb.html of $($inst.Name) answers $code 30 s after enable." }
            Write-Log "Health check page /ping/lb.html of $($inst.Name) back online (200)"
        }
    }
    Write-Log "Waiting $wait s (DrainSeconds) for the load balancer to $(if ($Action -eq 'drain') { 'take' } else { 'put' }) $HostName $(if ($Action -eq 'drain') { 'out' } else { 'back' })"
    Start-Sleep -Seconds $wait
}

# Starts (or restarts) a Tomcat service. A start that fails is tried once more after 10 s: a JVM can fail to start while memory
# is briefly short or a port is still held by the process that just stopped. Throws when the second try fails too.
function Start-TomcatService {
    param([Parameter(Mandatory)][string]$Service, [switch]$Restart)
    # A restart is a stop, a wait until the old process has exited, then a start: the new JVM commits its whole heap at once,
    # and it fails (Windows error 1455) while the old process still holds the same amount of memory.
    if ($Restart -and (Get-Service -Name $Service).Status -ne 'Stopped') { Stop-Service -Name $Service -Force -ErrorAction Stop -WarningAction SilentlyContinue }
    Wait-ServiceProcessExit -Service $Service
    $since = (Get-Date).AddSeconds(-5)
    try {
        Start-Service -Name $Service -ErrorAction Stop -WarningAction SilentlyContinue
        return
    }
    catch { Write-Log "WARN: start of $Service failed ($($_.Exception.Message)$(Get-ServiceStartError -Service $Service -Since $since)); trying again in 10 s" }
    Start-Sleep -Seconds 10
    $svc = Get-Service -Name $Service
    if ($svc.Status -eq 'Running') { Write-Log "$Service is running"; return }
    # A stop that takes longer than a minute is left to the start attempt below, which reports the real error.
    if ($svc.Status -ne 'Stopped') { try { $svc.WaitForStatus('Stopped', '00:01:00') } catch { Write-Log "WARN: $Service still $($svc.Status) after 60 s" } }
    Wait-ServiceProcessExit -Service $Service
    $since = (Get-Date).AddSeconds(-5)
    try { Start-Service -Name $Service -ErrorAction Stop -WarningAction SilentlyContinue }
    catch {
        $reason = Get-ServiceStartError -Service $Service -Since $since
        # The GPO is named only when Windows reports the missing logon right; never as a guess.
        $logon = (Get-CimInstance -ClassName Win32_Service -Filter "Name='$Service'").StartName
        $why = if ($logon -and $reason -match 'logon type|1385') { Get-ServiceLogonProblem -Account $logon }
        $memory = if ($reason -match 'Failed to commit memory|1455|allocate initial Java heap') { ' Not enough memory for the heap (Windows error 1455: the paging file is too small): lower MaxHeapMb or HeapShare, or raise OsReserveMb, in sizing.psd1 on the manager, or enlarge the paging file of this host.' }
        throw "$($_.Exception.Message)$reason$(if ($why) { " Likely cause: $why." })$memory"
    }
    Write-Log "$Service started on the second try"
}

# Waits until the process of a stopped service has exited: Windows reports a service Stopped while its process may still be
# releasing memory, and a new JVM that commits its whole heap at start fails in that window.
function Wait-ServiceProcessExit {
    param([Parameter(Mandatory)][string]$Service, [int]$TimeoutSec = 60)
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    $waited = $false
    while ((Get-Date) -lt $deadline) {
        # Procrun runs a service as '<exe> //RS//<service>'; the boundary keeps Tomcat11-App from matching Tomcat11-App2.
        $mine = "//RS//$([regex]::Escape($Service))(`"|\s|$)"
        if (-not @(Get-CimInstance -ClassName Win32_Process -Filter "CommandLine LIKE '%//RS//$Service%'" -ErrorAction SilentlyContinue | Where-Object { $_.CommandLine -match $mine -and $_.ProcessId -ne $PID }).Count) { break }
        $waited = $true
        Start-Sleep -Seconds 1
    }
    if ($waited) { Write-Log "Waited for the previous $Service process to exit" }
}

# Why a service start failed. Windows' reason when it refused to start the service (Service Control Manager events 7000, 7038,
# 7041, for example a wrong service account password); otherwise the service ran and Tomcat's JVM stopped, so the last error
# lines of the instance's commons-daemon, stderr and catalina logs.
function Get-ServiceStartError {
    param([Parameter(Mandatory)][string]$Service, [datetime]$Since = (Get-Date).AddMinutes(-2))
    $display = (Get-Service -Name $Service -ErrorAction SilentlyContinue).DisplayName
    # Service Control Manager: 7038 (logon failed, with the reason), 7041 (logon type not granted), 7009/7011 (start timeout:
    # the JVM hung while starting), 7031/7034/7024/7023 (stopped unexpectedly); they say more than the 7000 logged with them.
    $evt = Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = 'Service Control Manager'; Id = 7000, 7009, 7011, 7023, 7024, 7031, 7034, 7038, 7041; StartTime = $Since } -MaxEvents 40 -ErrorAction SilentlyContinue |
        Where-Object { $_.Message -match [regex]::Escape($Service) -or ($display -and $_.Message -match [regex]::Escape($display)) } |
        Sort-Object { if ($_.Id -eq 7000) { 1 } else { 0 } } | Select-Object -First 1
    $evtText = ''
    if ($evt) {
        $hint = if ($evt.Id -in 7009, 7011) { ' Windows stopped waiting after its service start timeout: the JVM hung while starting (often a host name or DNS lookup for JMX/RMI, or an antivirus scan of the new files). Run it once in a console to see where: tomcat11.exe //TS//' + $Service + ' in the Tomcat bin folder.' }
        $evtText = " Windows says (event $($evt.Id)): $(($evt.Message -replace '\s+', ' ').Trim())$hint"
        # Logon failures and timeouts are explained by Windows; a process that stopped by itself (7031, 7034, 7023, 7024) is not.
        if ($evt.Id -notin 7023, 7024, 7031, 7034) { return $evtText }
    }
    # A crash of a Tomcat process (Windows Error Reporting). Every instance runs the same tomcat11.exe, so it cannot be tied to
    # this service: shown as context next to the service's own logs.
    $crash = Get-WinEvent -FilterHashtable @{ LogName = 'Application'; ProviderName = 'Application Error'; Id = 1000; StartTime = $Since } -MaxEvents 10 -ErrorAction SilentlyContinue |
        Where-Object { $_.Message -match 'tomcat\d*\.exe|prunsrv' } | Select-Object -First 1
    if ($crash) { $evtText += " A Tomcat process crashed at $($crash.TimeCreated.ToString('HH:mm:ss')) (this or another instance): $((($crash.Message -split "`n") | Select-Object -First 3 | ForEach-Object { $_.Trim() }) -join ' ')." }

    $procrun = "HKLM:\SOFTWARE\Wow6432Node\Apache Software Foundation\Procrun 2.0\$Service\Parameters"
    $base = @((Get-ItemProperty -Path "$procrun\Java" -ErrorAction SilentlyContinue).Options | Where-Object { $_ -like '-Dcatalina.base=*' } | ForEach-Object { ($_ -split '=', 2)[1] }) | Select-Object -First 1
    $logDir = "$((Get-ItemProperty -Path "$procrun\Log" -ErrorAction SilentlyContinue).Path)"
    if (-not $logDir -and $base) { $logDir = Join-Path $base 'logs' }
    if (-not $logDir -or -not (Test-Path $logDir)) { return "$evtText The service started and stopped again; no log folder found for $Service." }
    $recent = { param($Filter) Get-ChildItem -Path $logDir -Filter $Filter -File -ErrorAction SilentlyContinue | Where-Object LastWriteTime -ge $Since.AddMinutes(-1) | Sort-Object LastWriteTime -Descending | Select-Object -First 1 }
    # A JVM that dies by itself writes to stdout (for example "insufficient memory") and an hs_err_pid crash file, not to stderr.
    $crashFile = foreach ($d in @($base, (Split-Path -Parent $logDir), "$env:SystemRoot\System32") | Where-Object { $_ } | Select-Object -Unique) {
        Get-ChildItem -Path $d -Filter 'hs_err_pid*.log' -File -ErrorAction SilentlyContinue | Where-Object LastWriteTime -ge $Since.AddMinutes(-1)
    }
    $crashFile = $crashFile | Sort-Object LastWriteTime -Descending | Select-Object -First 1
    # Only what this start attempt wrote: the day's log files also hold earlier failures, which would point the wrong way.
    $from = $Since.AddSeconds(-2)
    $sinceStamp = {
        param($Path, [string]$Pattern, [string]$Format)
        $keep = $false
        foreach ($l in (Get-Content -Path $Path -Tail 400)) {
            if ($l -match $Pattern) { $keep = [datetime]::ParseExact($Matches[1], $Format, [Globalization.CultureInfo]::InvariantCulture) -ge $from }
            if ($keep) { $l }
        }
    }
    # procrun stdout/stderr: the JVM's own lines carry no time; each start writes a timestamped 'initialized' marker before them.
    $marker = '^(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d) Apache Commons Daemon procrun (stdout|stderr) initialized'
    $lines = @(
        & $recent 'commons-daemon*.log' | ForEach-Object { & $sinceStamp $_.FullName '^\[(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d)\]' 'yyyy-MM-dd HH:mm:ss' | Where-Object { $_ -match '\[error\]' } | Select-Object -Last 3 }
        & $recent '*stderr*.log' | ForEach-Object { & $sinceStamp $_.FullName $marker 'yyyy-MM-dd HH:mm:ss' | Where-Object { $_ -match '(?i)error|exception|caused by|refused|denied|SEVERE|already in use' } | Select-Object -Last 4 }
        & $recent '*stdout*.log' | ForEach-Object { & $sinceStamp $_.FullName $marker 'yyyy-MM-dd HH:mm:ss' | Where-Object { $_ -match '(?i)error|exception|insufficient|hs_err|could not|failed|already in use' } | Select-Object -Last 4 }
        & $recent 'catalina*.log' | ForEach-Object { & $sinceStamp $_.FullName '^(\d\d-[A-Za-z]{3}-\d{4} \d\d:\d\d:\d\d)' 'dd-MMM-yyyy HH:mm:ss' | Where-Object { $_ -match 'SEVERE' } | Select-Object -Last 2 }
        if ($crashFile) { "crash file $($crashFile.FullName): $((Get-Content -Path $crashFile.FullName -TotalCount 12 | Where-Object { $_ -match '\S' -and $_ -notmatch '^#\s*$' } | Select-Object -First 4) -join ' ')" }
    ) | ForEach-Object { $l = "$_".Trim(); if ($l.Length -gt 300) { $l.Substring(0, 300) + '...' } else { $l } } | Where-Object { $_ }
    if ($lines) { return "$evtText The service started and Tomcat stopped again. From $logDir : $($lines -join ' || ')" }
    # Nothing logged: a JVM whose JMX (or connector) port is taken exits that way. Test the instance's own ports, once the failed
    # process is gone (it would otherwise show as holding them).
    Wait-ServiceProcessExit -Service $Service -TimeoutSec 15
    $ports = @(
        @((Get-ItemProperty -Path "$procrun\Java" -ErrorAction SilentlyContinue).Options | Where-Object { $_ -match '^-Dcom\.sun\.management\.jmxremote\.port=(\d+)$' } | ForEach-Object { [int]$Matches[1] })
        $serverXml = if ($base) { Join-Path $base 'conf\server.xml' }
        if ($serverXml -and (Test-Path $serverXml)) { @(([xml](Get-Content -Raw -Path $serverXml)).SelectNodes('//Connector') | ForEach-Object { [int]$_.port }) }
    ) | Where-Object { $_ -gt 0 } | Select-Object -Unique
    $taken = @(foreach ($p in $ports) {
        $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Any, $p)
        try { $listener.Start(); $listener.Stop() }
        catch { "$p ($(@(Get-NetTCPConnection -LocalPort $p -ErrorAction SilentlyContinue | ForEach-Object { "$((Get-Process -Id $_.OwningProcess -ErrorAction SilentlyContinue).Name) PID $($_.OwningProcess)" } | Select-Object -Unique) -join ', '))" }
    })
    if ($taken) { "$evtText The service started and Tomcat stopped again without logging a reason, and port(s) of this instance are in use by another process: $($taken -join '; '). Free them or move the instance to other ports in level.psd1." }
    else { "$evtText The service started and Tomcat stopped again, with no error line in $logDir since the start (see the commons-daemon, stdout, stderr and catalina logs there, and any hs_err_pid file)." }
}

# Checks a domain account's password against the domain before it is set as a service logon (Windows accepts any password when
# the logon is set, and only the start fails). $true or $false; $null when it cannot be checked (local account, domain unreachable).
function Test-AccountPassword {
    param([Parameter(Mandatory)][string]$Account, [Parameter(Mandatory)][securestring]$Password)
    $domain, $user = $Account -split '\\', 2
    if (-not $user -or $domain -in '.', $env:COMPUTERNAME) { return $null }
    try {
        Add-Type -AssemblyName System.DirectoryServices.AccountManagement
        $context = New-Object System.DirectoryServices.AccountManagement.PrincipalContext([System.DirectoryServices.AccountManagement.ContextType]::Domain, $domain)
        try { return $context.ValidateCredentials($user, (New-Object System.Management.Automation.PSCredential('x', $Password)).GetNetworkCredential().Password) }
        finally { $context.Dispose() }
    }
    catch { return $null }
}

# Standby job server: level.psd1 Standby = '<host>'. Tomcat may run there, but the apps are never deployed.
function Test-StandbyHost {
    param($LevelCfg, [string]$HostName)
    return [bool]($LevelCfg.Standby -and $LevelCfg.Standby -eq $HostName)
}

# A declared app with a WAR that is not a valid archive stops the whole Tomcat start, so every WAR is checked first.
function Test-WarFile {
    param([string]$Path)
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    try { $zip = [System.IO.Compression.ZipFile]::OpenRead($Path); $zip.Dispose(); return $true }
    catch { return $false }
}

# conf\apps.list holds the apps an instance may start; server.xml declares one Context per app (no auto-deployment).
function Get-DeclaredApps {
    param([string]$Base)
    $list = Join-Path $Base 'conf\apps.list'
    $apps = if (Test-Path $list) { @(Get-Content -Path $list | ForEach-Object { $_.Trim() } | Where-Object { $_ }) }
            else {
                # First run of the declared model: adopt the valid WARs already deployed.
                @(Get-ChildItem -Path (Join-Path $Base 'webapps') -Filter *.war -ErrorAction SilentlyContinue | Where-Object { $_.BaseName -notin 'manager', 'ping', 'ROOT' } | ForEach-Object {
                    if (Test-WarFile -Path $_.FullName) { $_.BaseName } else { Write-Log "WARN: $($_.FullName) is not a valid WAR; not adopted" }
                })
            }
    $bad = @($apps | Where-Object { $_ -notmatch '^[A-Za-z0-9._-]+$' -or $_ -in 'manager', 'ping', 'ROOT' })
    if ($bad) { throw "$list has invalid app names: $($bad -join ', ')" }
    return $apps
}

function Get-AppContextLine {
    param([string]$App)
    "<Context path=`"/$App`" docBase=`"$App.war`" />"
}

# Adds or removes an app in conf\apps.list and, unless -ListOnly (standby), its Context in conf\server.xml.
function Set-AppDeclared {
    param([string]$Base, [string]$App, [bool]$Declared, [switch]$ListOnly)
    $apps = @(Get-DeclaredApps -Base $Base)
    $apps = if ($Declared) { @($apps | Where-Object { $_ -ne $App }) + $App } else { @($apps | Where-Object { $_ -ne $App }) }
    Set-Content -Path (Join-Path $Base 'conf\apps.list') -Value $apps -Encoding ASCII
    if ($ListOnly) { return }
    $serverXml = Join-Path $Base 'conf\server.xml'
    $text = Get-Content -Raw -Path $serverXml
    # A server.xml from before this model still auto-deploys; a Context there would deploy the app twice. The next config update converts it.
    if ($text -notmatch 'deployOnStartup="false"') { return }
    $line = Get-AppContextLine -App $App
    $has = $text.Contains($line)
    if ($Declared -and -not $has) { $text = $text.Replace('</Host>', "  $line`r`n      </Host>"); Write-Log "Declared $App in $serverXml" }
    elseif (-not $Declared -and $has) { $text = [regex]::Replace($text, '[ \t]*' + [regex]::Escape($line) + '\r?\n?', ''); Write-Log "Removed $App from $serverXml" }
    else { return }
    Set-Content -Path $serverXml -Value $text -Encoding UTF8 -NoNewline
}

function Get-CatalinaLogOffsets {
    param([string]$Base)
    $offsets = @{}
    Get-ChildItem -Path (Join-Path $Base 'logs') -Filter 'catalina.*.log' -ErrorAction SilentlyContinue | ForEach-Object {
        $fs = [System.IO.File]::Open($_.FullName, 'Open', 'Read', 'ReadWrite')
        try { $offsets[$_.FullName] = $fs.Length } finally { $fs.Dispose() }
    }
    return $offsets
}

# Works for apps with no health URL: Tomcat logs a failed app; with no failure by 'Server startup', the declared app is up.
function Wait-AppStarted {
    param([string]$Base, [string]$App, [hashtable]$Offsets, [int]$TimeoutSec = 180, [string]$Service)
    $ok = "Deployment of web application archive \[[^\]]*\\$([regex]::Escape($App))\.war\] has finished"
    $bad = "Context \[/$([regex]::Escape($App))\] startup failed|Error deploying web application archive \[[^\]]*\\$([regex]::Escape($App))\.war\]"
    # On any failure, the first error lines of this start go to the deploy log, so the cause is visible without opening catalina.
    $showCause = { param($t) @($t -split "`n" | Where-Object { $_ -match 'ORA-\d+|MQRC|SEVERE|Caused by' } | Select-Object -Unique -First 6) | ForEach-Object { Write-Log "  Tomcat log: $($_.Trim())" } }
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ((Get-Date) -lt $deadline) {
        $text = foreach ($log in Get-ChildItem -Path (Join-Path $Base 'logs') -Filter 'catalina.*.log' -ErrorAction SilentlyContinue) {
            $start = if ($Offsets.ContainsKey($log.FullName)) { $Offsets[$log.FullName] } else { 0 }
            # The size in the folder listing is not updated while Tomcat holds the file open; the open handle has the real size.
            $fs = [System.IO.File]::Open($log.FullName, 'Open', 'Read', 'ReadWrite')
            try {
                if ($fs.Length -le $start) { continue }
                $fs.Seek($start, 'Begin') | Out-Null
                (New-Object System.IO.StreamReader($fs)).ReadToEnd()
            }
            finally { $fs.Dispose() }
        }
        $text = $text -join "`n"
        if ($text -match $bad) { Write-Log "Tomcat reports $App failed to start (see $Base\logs\catalina.*.log)"; & $showCause $text; return $false }
        if ($text -match $ok) { Write-Log "Tomcat reports $App deployed"; return $true }
        # Tomcat deploys every app before it logs 'Server startup'; with no failure line by then, the app is up.
        if ($text -match 'Server startup in \[') {
            if (Test-Path (Join-Path $Base "webapps\$App")) { Write-Log "Tomcat started and $App is unpacked with no startup error"; return $true }
            Write-Log "Tomcat started but $App was not unpacked in $Base\webapps"; return $false
        }
        if ($Service -and (Get-Service -Name $Service -ErrorAction SilentlyContinue).Status -eq 'Stopped') {
            Write-Log "$Service stopped during startup: Tomcat shut down while starting $App"; & $showCause $text; return $false
        }
        Start-Sleep -Seconds 5
    }
    Write-Log "No deployment result for $App in the Tomcat log within $TimeoutSec seconds"
    & $showCause $text
    return $false
}

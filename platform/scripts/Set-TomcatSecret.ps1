#Requires -Version 5.1
<#
Sets the passwords for the ${TC_...} placeholders in the Tomcat services of a cluster on this host, typed at a hidden prompt.
Values are stored in the service's own Environment (registry; Administrators, SYSTEM and the service account only). The
JMX authentication password is also written to an ACL-restricted file during Configure; see SECURITY.md for the JMX TLS
password visibility risk. The same can be done by hand in regedit (guide 6.4). Run elevated on every host of the cluster, then restart
Tomcat with the platform (Restart or Configure); no reboot is needed.

  -Level is optional: without it, every cluster of this host is handled, one after another. Examples (web-test is a
  cluster name, TC_JDBC_ORDERS_PASSWORD a password name: use your own):
  .\scripts\Set-TomcatSecret.ps1                                       list the names every cluster of this host needs and whether each is set
  .\scripts\Set-TomcatSecret.ps1 -SetMissing                           ask for every name not set yet, and for the service account password
                                                                       when the service logon must be set (that password is not stored)
  .\scripts\Set-TomcatSecret.ps1 -Level web-test -Name TC_JDBC_ORDERS_PASSWORD           set or change one password
  .\scripts\Set-TomcatSecret.ps1 -Level web-test -Name TC_JDBC_ORDERS_PASSWORD -Remove   delete one password
  .\scripts\Set-TomcatSecret.ps1 -MoveFromSystem                       one time: move the TC_ system environment variables into the
                                                                       services, then delete them
#>
[CmdletBinding()]
param(
    # Default: every cluster whose level.psd1 lists this host, one after another.
    [string]$Level,
    [ValidatePattern('(?-i)^TC_[A-Z0-9_]+$')]
    [string]$Name,
    [switch]$Remove,
    [switch]$SetMissing,
    [switch]$MoveFromSystem,
    # Default: HostRoot in servers\master\settings.psd1.
    [string]$TomcatRoot
)

$ErrorActionPreference = 'Stop'
$principal = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { throw 'Run this script from an elevated PowerShell (Run as Administrator).' }
function Write-Log { param([string]$Message) Write-Host $Message }
. (Join-Path $PSScriptRoot 'TomcatHost.ps1')
if (-not $TomcatRoot) { $TomcatRoot = Get-PlatformPath HostRoot }

if (-not $Level) {
    $mine = @(Get-HostLevels -LevelsDir (Join-Path $PSScriptRoot '..\servers\levels'))
    if (-not $mine.Count) { throw "$env:COMPUTERNAME is in no cluster: no servers\levels\*\level.psd1 lists it in Servers." }
    if ($mine.Count -eq 1) { $Level = $mine[0]; Write-Host "Cluster $Level (the cluster of $env:COMPUTERNAME)" -ForegroundColor Cyan }
    else {
        $each = @{} + $PSBoundParameters
        foreach ($l in $mine) {
            Write-Host "`n--- Cluster $l ---" -ForegroundColor Cyan
            $each['Level'] = $l
            & $PSCommandPath @each
        }
        exit 0
    }
}

$levelDir = Join-Path $PSScriptRoot "..\servers\levels\$Level"
if (-not (Test-Path (Join-Path $levelDir 'level.psd1'))) { throw "Unknown level '$Level': no servers\levels\$Level\level.psd1." }
$levelCfg = Import-PowerShellDataFile -Path (Join-Path $levelDir 'level.psd1')
if ($levelCfg.Servers -notcontains $env:COMPUTERNAME) { Write-Warning "$env:COMPUTERNAME is not a server of $Level; check the cluster name." }
$serviceAccount = Get-ServiceAccount -LevelCfg $levelCfg
$services = @($levelCfg.Instances | ForEach-Object { $_.Service })
$notInstalled = @($services | Where-Object { -not (Get-Service -Name $_ -ErrorAction SilentlyContinue) })
if ($notInstalled) { throw "$($notInstalled -join ', ') not installed on $env:COMPUTERNAME. Run .\scripts\New-TomcatInstance.ps1 once: it registers the services and stops, then set the passwords." }

function Read-Secret {
    param([string]$Prompt)
    $plain = foreach ($p in $Prompt, 'Type it again') {
        $b = [Runtime.InteropServices.Marshal]::SecureStringToBSTR((Read-Host $p -AsSecureString))
        try { [Runtime.InteropServices.Marshal]::PtrToStringBSTR($b) } finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($b) }
    }
    if (-not $plain[0]) { throw "Empty value for $Prompt; nothing changed." }
    if ($plain[0] -cne $plain[1]) { throw "The two values for $Prompt differ; nothing changed." }
    $plain[0]
}

# The same value in every Tomcat service of the cluster on this host; only Administrators, SYSTEM and the service account can read it.
function Save-Secret {
    param([string]$SecretName, [string]$Value, [string]$Result)
    foreach ($svc in $services) {
        Set-ServiceSecret -Service $svc -Name $SecretName -Value $Value
        Protect-RegistryKey -Path "HKLM:\SYSTEM\CurrentControlSet\Services\$svc" -ReadOnly $serviceAccount
    }
    Write-ChangeRecord -TomcatRoot $TomcatRoot -Level $Level -Action 'secret' -Result $Result -Detail $SecretName
    Write-Host "$SecretName $($Result.ToLower()) in $($services -join ', ')$(if ($Value) { " ($($Value.Length) characters)" })."
}

if ($MoveFromSystem) {
    foreach ($n in @(([Environment]::GetEnvironmentVariables('Machine')).Keys | Where-Object { $_ -match '^TC_[A-Z0-9_]+$' })) {
        if ($n -ne 'TC_SERVICE_ACCOUNT_PASSWORD') { Save-Secret -SecretName $n -Value ([Environment]::GetEnvironmentVariable($n, 'Machine')) -Result 'MOVED' }
        [Environment]::SetEnvironmentVariable($n, $null, 'Machine')
        Write-Host "$n deleted from the system environment variables."
    }
}

if ($Name -and $Remove) { Save-Secret -SecretName $Name -Value '' -Result 'REMOVED' }
elseif ($Name) { Save-Secret -SecretName $Name -Value (Read-Secret $Name) -Result 'SET' }

$needed = Get-RequiredSecrets -LevelDir $levelDir -LevelCfg $levelCfg
function Get-UnsetIn { param([string]$SecretName) @($services | Where-Object { -not (Get-ServiceSecret -Service $_ -Name $SecretName) }) }
if ($SetMissing) {
    foreach ($n in @($needed | Where-Object { (Get-UnsetIn $_).Count })) { Save-Secret -SecretName $n -Value (Read-Secret $n) -Result 'SET' }
    # The service logon is set once with the account password, which is not stored anywhere.
    # Built-in, virtual (NT SERVICE\...) and group managed service accounts (DOMAIN\name$) have no password.
    $wrongLogon = @(Get-CimInstance -ClassName Win32_Service | Where-Object { $services -contains $_.Name -and (Get-AccountSid $_.StartName) -ne (Get-AccountSid $serviceAccount) })
    if ($wrongLogon) {
        $noPassword = $serviceAccount -match '^(NT AUTHORITY|NT SERVICE)\\' -or $serviceAccount -eq 'LocalSystem' -or $serviceAccount.EndsWith('$')
        $accountPassword = if ($noPassword) { '' } else { Read-Secret "Password of $serviceAccount (sets the logon of $(($wrongLogon | ForEach-Object Name) -join ', '); not stored)" }
        # Windows accepts any password when the logon is set and only the start fails: check it against the domain first.
        if ($accountPassword -and (Test-AccountPassword -Account $serviceAccount -Password (ConvertTo-SecureString -String $accountPassword -AsPlainText -Force)) -eq $false) {
            $accountPassword = $null
            throw "The domain rejects this password for $serviceAccount (wrong password, or the account is locked or disabled). The service logon was not changed; run -SetMissing again."
        }
        if (Grant-ServiceLogonRight -Account $serviceAccount) {
            Write-ChangeRecord -TomcatRoot $TomcatRoot -Level $Level -Action 'secret' -Result 'SET' -Detail "Log on as a service granted to $serviceAccount"
            Write-Host "'Log on as a service' granted to $serviceAccount on $env:COMPUTERNAME (if a domain GPO sets this right, add the account there too)."
        }
        foreach ($s in $wrongLogon) {
            $r = Invoke-CimMethod -InputObject $s -MethodName Change -Arguments @{ StartName = $serviceAccount; StartPassword = $accountPassword }
            if ($r.ReturnValue -ne 0) { throw "Setting the logon of $($s.Name) failed with code $($r.ReturnValue) (1069: wrong password or no 'Log on as a service' right)." }
            Write-Host "Logon of $($s.Name) set to $serviceAccount."
        }
        $accountPassword = $null
    }
}

$needed | ForEach-Object { [pscustomobject]@{ Name = $_; SetInAllServices = -not (Get-UnsetIn $_).Count } } | Format-Table -AutoSize
if ($Name -or $SetMissing -or $MoveFromSystem) { Write-Host 'Restart Tomcat with the platform (Restart or Configure) to use the new values.' }

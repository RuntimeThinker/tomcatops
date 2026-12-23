#Requires -Version 5.1
<#
Checks the configuration of this platform folder (servers\) without touching any server: every .psd1 and XML file opens,
no CHANGE_ME is left, cluster folders match their Level, no misspelled settings, every region has one manager, the web tier
settings match the Frontend, and no two instances on the same host share a port, a service name or an instance folder.
Invoke-Cluster.ps1 runs the same checks before every run and refuses to start when one fails.

  .\scripts\Test-PlatformConfig.ps1                  check this platform folder
  .\scripts\Test-PlatformConfig.ps1 -Path C:\Users\me\Downloads\platform
                                                     check another copy, for example before copying it to the manager
Exit code 0 when the configuration is valid, 1 otherwise.
#>
[CmdletBinding()]
param(
    [string]$Path = (Join-Path $PSScriptRoot '..')
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TomcatHost.ps1')
. (Join-Path $PSScriptRoot 'PlatformConfig.ps1')
function Write-Log { param([string]$Message) Write-Host $Message }

$servers = Join-Path (Resolve-Path $Path).Path 'servers'
if (-not (Test-Path $servers)) { throw "No servers folder under $Path." }
$problems = New-Object System.Collections.Generic.List[string]
try { Assert-NoPlaceholder -Path @((Get-ChildItem -Path $servers -Recurse -Filter *.psd1).FullName) }
catch { $problems.Add($_.Exception.Message) }
foreach ($p in (Test-PlatformConfig -ServersDir $servers)) { $problems.Add($p) }

$levels = @(Get-ChildItem -Path (Join-Path $servers 'levels') -Directory -ErrorAction SilentlyContinue | ForEach-Object Name)
Write-Host "Configuration: $servers"
Write-Host "Clusters: $(if ($levels) { $levels -join ', ' } else { 'none' })"
$bar = '=' * 90
if ($problems.Count) {
    Write-Host $bar -ForegroundColor Yellow
    Write-Host "RESULT: PROBLEMS - $($problems.Count) problem(s) in the configuration" -ForegroundColor Yellow
    foreach ($p in $problems) { Write-Host "  - $p" -ForegroundColor Yellow }
    Write-Host 'Next:   fix the files above and run the check again; nothing was changed.' -ForegroundColor Yellow
    Write-Host $bar -ForegroundColor Yellow
    exit 1
}
Write-Host $bar -ForegroundColor Green
Write-Host 'RESULT: OK - configuration is valid' -ForegroundColor Green
Write-Host $bar -ForegroundColor Green
exit 0

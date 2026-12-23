#Requires -Version 5.1
<#
Restarts the running Tomcat instances on the local host without changing the configuration:
drain at the web tier, restart, health check, re-enable. To apply configuration changes, use Update-TomcatConfig.ps1.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string]$Level,

    # Default: HostRoot in servers\master\settings.psd1.
    [string]$TomcatRoot,
    [int]$HealthTimeoutSec = 120,
    [int]$DrainTimeoutSec = 300,
    [string]$ChangeRef,
    [switch]$NonInteractive
)

& (Join-Path $PSScriptRoot 'Update-TomcatConfig.ps1') @PSBoundParameters -RestartOnly
exit $LASTEXITCODE

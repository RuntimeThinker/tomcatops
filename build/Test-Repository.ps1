#Requires -Version 5.1
<#
.SYNOPSIS
    Runs every repository check locally. Exit code 0 when all pass.
.DESCRIPTION
    1. Every PowerShell script parses (Windows PowerShell 5.1 parser).
    2. Every .psd1 data file loads, and every XML file and template is well-formed.
    3. PSScriptAnalyzer finds nothing (settings: PSScriptAnalyzerSettings.psd1).
    4. Repository hygiene: ASCII text only (signed scripts and data files must survive any code page), no key stores or
       packages, no password values in configuration files.
    5. Unit tests (Pester 5, folder tests).
.EXAMPLE
    .\build\Test-Repository.ps1
.EXAMPLE
    .\build\Test-Repository.ps1 -SkipAnalyzer -SkipTests
#>
[CmdletBinding()]
param(
    [switch]$SkipAnalyzer,
    [switch]$SkipTests
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$failed = New-Object System.Collections.Generic.List[string]
function Step { param([string]$Name) Write-Host "`n== $Name" -ForegroundColor Cyan }
function Fail { param([string]$Message) $failed.Add($Message); Write-Host "  FAIL $Message" -ForegroundColor Red }

$files = @(Get-ChildItem -Path $root -Recurse -File | Where-Object { $_.FullName -notmatch '\\\.git\\' })

Step 'PowerShell scripts parse'
foreach ($f in @($files | Where-Object Extension -in '.ps1', '.psm1')) {
    $errors = $null
    [System.Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref]$null, [ref]$errors) | Out-Null
    foreach ($e in @($errors)) { Fail "$($f.FullName.Substring($root.Length + 1)):$($e.Extent.StartLineNumber) $($e.Message)" }
}

Step 'Data files and XML'
foreach ($f in @($files | Where-Object Extension -eq '.psd1')) {
    try { $null = Import-PowerShellDataFile -Path $f.FullName } catch { Fail "$($f.FullName.Substring($root.Length + 1)): $($_.Exception.Message)" }
}
foreach ($f in @($files | Where-Object { $_.Extension -eq '.xml' -or $_.Name -like '*.xml.tpl' })) {
    # global-resources.xml is a fragment (several elements); wrap it as the installer does.
    $text = Get-Content -Raw -Path $f.FullName
    if ($f.Name -eq 'global-resources.xml') { $text = "<r>$text</r>" }
    try { [xml]$text | Out-Null } catch { Fail "$($f.FullName.Substring($root.Length + 1)): $($_.Exception.Message)" }
}

if (-not $SkipAnalyzer) {
    Step 'PSScriptAnalyzer'
    if (-not (Get-Module -ListAvailable -Name PSScriptAnalyzer)) { Fail 'PSScriptAnalyzer is not installed: Install-Module PSScriptAnalyzer -Scope CurrentUser' }
    else {
        $findings = @(Invoke-ScriptAnalyzer -Path (Join-Path $root 'platform\scripts') -Recurse -Settings (Join-Path $root 'PSScriptAnalyzerSettings.psd1'))
        $findings += @(Invoke-ScriptAnalyzer -Path (Join-Path $root 'build') -Recurse -Settings (Join-Path $root 'PSScriptAnalyzerSettings.psd1'))
        foreach ($r in $findings) { Fail "$($r.ScriptName):$($r.Line) $($r.RuleName): $($r.Message)" }
    }
}

Step 'Repository hygiene'
foreach ($f in @($files | Where-Object Extension -in '.p12', '.pfx', '.jks', '.key', '.zip', '.war', '.jar')) { Fail "$($f.FullName.Substring($root.Length + 1)): key stores, keys and packages are never committed" }
foreach ($f in @($files | Where-Object Extension -in '.ps1', '.psm1', '.psd1', '.md', '.xml', '.tpl', '.conf', '.cfg', '.properties', '.options', '.yml', '.yaml', '.txt')) {
    $bytes = [IO.File]::ReadAllBytes($f.FullName)
    $at = [Array]::FindIndex($bytes, [Predicate[byte]] { param($b) $b -gt 127 })
    if ($at -ge 0) { Fail "$($f.FullName.Substring($root.Length + 1)): non-ASCII byte at offset $at (use plain ASCII)" }
}
# Configuration files reference passwords as ${TC_...} only (platform\docs, section 6.4).
$config = @($files | Where-Object { $_.FullName -match '\\platform\\(servers|templates)\\' -and $_.Extension -in '.xml', '.psd1', '.tpl', '.properties' })
foreach ($m in @($config | Select-String -Pattern '(?i)\b\w*(password|secret)\s*=\s*"(?!\$\{TC_[A-Z0-9_]+\}")[^"]+"')) { Fail "$($m.Path.Substring($root.Length + 1)):$($m.LineNumber) password value in a configuration file (use `${TC_NAME})" }

if (-not $SkipTests) {
    Step 'Unit tests (Pester 5)'
    $pester = Get-Module -ListAvailable -Name Pester | Where-Object { $_.Version.Major -eq 5 } | Sort-Object Version -Descending | Select-Object -First 1
    if (-not $pester) { Fail 'Pester 5 is not installed: Install-Module Pester -MinimumVersion 5.5.0 -MaximumVersion 5.99.99 -Scope CurrentUser -SkipPublisherCheck' }
    else {
        Import-Module $pester.Path -Force
        $result = Invoke-Pester -Path (Join-Path $root 'tests') -Output Detailed -PassThru
        if ($result.FailedCount -gt 0) { Fail "$($result.FailedCount) unit test(s) failed" }
    }
}

Write-Host ''
if ($failed.Count) {
    Write-Host "RESULT: FAILED - $($failed.Count) problem(s)" -ForegroundColor Red
    exit 1
}
Write-Host 'RESULT: OK - every check passed' -ForegroundColor Green
exit 0

#Requires -Version 5.1
# Unit tests for the configuration model (platform\scripts\PlatformConfig.ps1) and the web tier helpers of TomcatHost.ps1.
# They need no Tomcat, no server and no rights. Run with Pester 5:  Invoke-Pester -Path .\tests

BeforeAll {
    $scripts = Join-Path $PSScriptRoot '..\platform\scripts'
    function Write-Log { param($Message, $Level) }
    . (Join-Path $scripts 'TomcatHost.ps1')
    . (Join-Path $scripts 'PlatformConfig.ps1')

    # A small valid site: one manager, one region, one cluster of two hosts behind nginx.
    function New-Answers {
        [ordered]@{
            HostRoot = 'D:\tomcat'; ManagerRoot = 'D:\tomcat-manager'
            Regions  = @{ test = @{ ChangeControl = $false } }
            Managers = @{ 'MGR01' = @('test') }
            Levels   = @(
                [ordered]@{
                    Name = 'web-test'; Region = 'test'; ServiceAccount = 'CORP\svc-tomcat'; Frontend = 'Nginx'
                    Servers = @('HOST01', 'HOST02'); HttpAllowedFrom = @('192.0.2.10')
                    Instances = @(@{ Name = 'app'; Port = 18080; JmxPort = 18180 })
                }
            )
        }
    }
    function Get-Problems { param($Answers) @(Test-Site (ConvertTo-Site $Answers)) }
}

Describe 'Test-Site' {
    It 'accepts a valid configuration' {
        Get-Problems (New-Answers) | Should -BeNullOrEmpty
    }

    It 'accepts the example answers shipped in templates' {
        $example = Import-PowerShellDataFile (Join-Path $PSScriptRoot '..\platform\templates\site-answers.example.psd1')
        Get-Problems $example | Should -BeNullOrEmpty
    }

    It 'rejects an unknown Frontend' {
        $a = New-Answers; $a.Levels[0].Frontend = 'Nginxx'
        (Get-Problems $a) -join "`n" | Should -Match "Frontend 'Nginxx' must be one of"
    }

    It 'requires the nginx addresses for Frontend Nginx' {
        $a = New-Answers; $a.Levels[0].Remove('HttpAllowedFrom')
        (Get-Problems $a) -join "`n" | Should -Match 'Nginx needs HttpAllowedFrom or HttpsAllowedFrom'
    }

    It 'requires StatusUrls and a route per host for a two-host ModJk cluster' {
        $a = New-Answers
        $a.Levels[0].Frontend = 'ModJk'; $a.Levels[0].AjpAllowedFrom = @('192.0.2.10'); $a.Levels[0].Instances[0].AjpPort = 18090
        $p = (Get-Problems $a) -join "`n"
        $p | Should -Match 'mod_jk needs StatusUrls'
        $p | Should -Match 'Routes has no route for HOST01'
    }

    It 'rejects GracefulStopSeconds outside 0-3600' {
        $a = New-Answers; $a.Levels[0].GracefulStopSeconds = 5000
        (Get-Problems $a) -join "`n" | Should -Match 'GracefulStopSeconds must be 0-3600'
    }

    It 'finds a port used by two clusters on the same host' {
        $a = New-Answers
        $a.Levels += [ordered]@{
            Name = 'jobs-test'; Region = 'test'; ServiceAccount = 'CORP\svc-tomcat'; Frontend = 'None'; Servers = @('HOST02')
            Instances = @(@{ Name = 'jobs'; Service = 'Tomcat11-Jobs'; Port = 18080; JmxPort = 18181 })
        }
        (Get-Problems $a) -join "`n" | Should -Match 'Host HOST02: port 18080 is used by'
    }

    It 'requires each region to have exactly one manager' {
        $a = New-Answers; $a.Managers['MGR02'] = @('test')
        (Get-Problems $a) -join "`n" | Should -Match "Region 'test' is owned by both"
    }

    It 'requires an HTTPS certificate port on every instance when remote JMX is allowed' {
        $a = New-Answers
        $a.ManagerAccess = @{ JmxAllowedFrom = @('192.0.2.60') }
        (Get-Problems $a) -join "`n" | Should -Match 'remote JMX requires HttpsPort'
    }

    It 'rejects invalid remote JMX addresses' {
        $a = New-Answers
        $a.ManagerAccess = @{ JmxAllowedFrom = @('jmx.internal') }
        (Get-Problems $a) -join "`n" | Should -Match "ManagerAccess.JmxAllowedFrom 'jmx.internal'"
    }
}

Describe 'Web tier helpers' {
    It 'maps <Name> to <Type>' -ForEach @(
        @{ Name = 'ModJk'; Type = 'ModJk' }, @{ Name = 'IHS'; Type = 'ModJk' }, @{ Name = 'ApacheProxy'; Type = 'ApacheProxy' }
        @{ Name = 'HealthCheck'; Type = 'HealthCheck' }, @{ Name = 'LoadBalancer'; Type = 'HealthCheck' }, @{ Name = 'Nginx'; Type = 'Nginx' }
        @{ Name = 'None'; Type = 'None' }, @{ Name = ''; Type = 'None' }
    ) {
        Get-FrontendType -LevelCfg @{ Frontend = $Name } | Should -Be $Type
    }

    It 'defaults GracefulStopSeconds to 30, and to 0 where the drain already waits' {
        Get-GracefulStopSeconds -LevelCfg @{ Frontend = 'Nginx' } | Should -Be 30
        Get-GracefulStopSeconds -LevelCfg @{ Frontend = 'None' } | Should -Be 30
        Get-GracefulStopSeconds -LevelCfg @{ Frontend = 'ModJk' } | Should -Be 0
        Get-GracefulStopSeconds -LevelCfg @{ Frontend = 'ApacheProxy' } | Should -Be 0
        Get-GracefulStopSeconds -LevelCfg @{ Frontend = 'ModJk'; GracefulStopSeconds = 45 } | Should -Be 45
    }

    It 'reads the old mod_jk setting names' {
        $cfg = @{ JkRoutes = @{ HOST01 = 'web01' }; JkStatusUrls = @('http://192.0.2.10:8090/jkstatus') }
        Get-LevelRoute -LevelCfg $cfg -HostName 'HOST01' | Should -Be 'web01'
        Get-LevelStatusUrls -LevelCfg $cfg | Should -Be 'http://192.0.2.10:8090/jkstatus'
        Get-InstanceBalancer -Instance @{ JkWorker = 'lb_app' } | Should -Be 'lb_app'
    }
}

Describe 'ConvertTo-Literal' {
    It 'writes data that PowerShell reads back unchanged' {
        $value = [ordered]@{ Name = "it's"; Port = 18080; On = $true; List = @('a', 'b'); Map = @{ z = 1; a = 2 } }
        $text = ConvertTo-Literal $value
        $text | Should -Be "@{ Name = 'it''s'; Port = 18080; On = `$true; List = @('a', 'b'); Map = @{ a = 2; z = 1 } }"
        $file = Join-Path $TestDrive 'value.psd1'
        Set-Content -Path $file -Value $text
        (Import-PowerShellDataFile $file).Name | Should -Be "it's"
    }
}

Describe 'Security guards' {
    It 'accepts the expected SHA-256 and rejects a mismatch' {
        $file = Join-Path $TestDrive 'artifact.zip'
        Set-Content -Path $file -Value 'verified artifact'
        $sha256 = (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash
        { Assert-FileSha256 -Path $file -ExpectedSha256 $sha256 -Description 'Test archive' } | Should -Not -Throw
        { Assert-FileSha256 -Path $file -ExpectedSha256 ('0' * 64) -Description 'Test archive' } | Should -Throw '*SHA-256 mismatch*'
        { Assert-FileSha256 -Path $file -ExpectedSha256 'not-a-hash' -Description 'Test archive' } | Should -Throw '*64 hexadecimal characters*'
    }

    It 'accepts a single-root zip and rejects path traversal' {
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $safePath = Join-Path $TestDrive 'safe.zip'
        $safe = [IO.Compression.ZipFile]::Open($safePath, [IO.Compression.ZipArchiveMode]::Create)
        try { $null = $safe.CreateEntry('tomcat/bin/service.bat') }
        finally { $safe.Dispose() }
        $safe = [IO.Compression.ZipFile]::OpenRead($safePath)
        try { Get-SafeZipRoot -Archive $safe -Destination (Join-Path $TestDrive 'out') -Description 'Test' | Should -Be 'tomcat' }
        finally { $safe.Dispose() }

        $unsafePath = Join-Path $TestDrive 'unsafe.zip'
        $unsafe = [IO.Compression.ZipFile]::Open($unsafePath, [IO.Compression.ZipArchiveMode]::Create)
        try { $null = $unsafe.CreateEntry('tomcat/../../outside.txt') }
        finally { $unsafe.Dispose() }
        $unsafe = [IO.Compression.ZipFile]::OpenRead($unsafePath)
        try { { Get-SafeZipRoot -Archive $unsafe -Destination (Join-Path $TestDrive 'out') -Description 'Test' } | Should -Throw '*unsafe entry path*' }
        finally { $unsafe.Dispose() }
    }

    It 'requires TLS for remote JMX' {
        { Assert-JmxTlsConfiguration -AllowedAddresses @('192.0.2.60') -TlsEnabled $false } | Should -Throw '*enable JmxSsl*'
        { Assert-JmxTlsConfiguration -AllowedAddresses @('192.0.2.60') -TlsEnabled $true } | Should -Not -Throw
        { Assert-JmxTlsConfiguration -AllowedAddresses @() -TlsEnabled $false } | Should -Not -Throw
    }

    It 'rejects privileged or unverifiable service-account membership' {
        { Assert-ServiceAccountUnprivileged -Account 'CONTOSO\svc-tomcat' -Membership @('Administrators') } | Should -Throw '*privileged membership*'
        { Assert-ServiceAccountUnprivileged -Account 'CONTOSO\svc-tomcat' -Membership @('UNKNOWN: group lookup failed') } | Should -Throw '*Cannot verify*'
        { Assert-ServiceAccountUnprivileged -Account 'CONTOSO\svc-tomcat' -Membership @() } | Should -Not -Throw
    }
}

Describe 'Test-PlatformFiles' {
    BeforeEach {
        $servers = Join-Path $TestDrive 'servers'
        Remove-Item $servers -Recurse -Force -ErrorAction SilentlyContinue
        Copy-Item (Join-Path $PSScriptRoot '..\platform\servers\master') (Join-Path $servers 'master') -Recurse
        $level = Join-Path $servers 'levels\example'
        Copy-Item (Join-Path $PSScriptRoot '..\platform\templates\level') $level -Recurse
    }

    It 'accepts the level template' {
        Test-PlatformFiles -ServersDir $servers | Should -BeNullOrEmpty
    }

    It 'reports a misspelled setting' {
        $f = Join-Path $level 'level.psd1'
        (Get-Content -Raw $f).Replace("Frontend       = 'None'", "Frontned       = 'None'") | Set-Content $f
        (Test-PlatformFiles -ServersDir $servers) -join "`n" | Should -Match "unknown setting 'Frontned'"
    }

    It 'reports a folder that does not match Level' {
        Rename-Item $level 'other'
        (Test-PlatformFiles -ServersDir $servers) -join "`n" | Should -Match "Level is 'example' but the folder is 'other'"
    }

    It 'rejects remote JMX when manager TLS is disabled' {
        $managerAccess = Join-Path $servers 'master\manager-access.psd1'
        Set-Content -Path $managerAccess -Value "@{ JmxAllowedFrom = @('192.0.2.60'); JmxSsl = `$false }"

        (Test-PlatformFiles -ServersDir $servers) -join "`n" | Should -Match 'remote JMX requires JmxSsl = \$true'
    }

    It 'accepts remote JMX when manager TLS is enabled' {
        $managerAccess = Join-Path $servers 'master\manager-access.psd1'
        Set-Content -Path $managerAccess -Value "@{ JmxAllowedFrom = @('192.0.2.60'); JmxSsl = `$true }"

        Test-PlatformFiles -ServersDir $servers | Should -BeNullOrEmpty
    }
}

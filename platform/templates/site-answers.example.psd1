# Example answers for Initialize-Platform.ps1 (neutral sample values; replace them with yours).
#   .\scripts\Initialize-Platform.ps1 -AnswerFile .\templates\site-answers.example.psd1
# Keys left out take the defaults shown in the comments. Instance defaults: Service = Tomcat11-<Name>, ShutdownPort = -1,
# MaxThreads = 200, HealthPath = /ping/index.html, Balancer = <cluster>_<instance> (ModJk and ApacheProxy only).
@{
    HostRoot        = 'D:\tomcat'            # Tomcat root on every Tomcat host
    ManagerRoot     = 'D:\tomcat-manager'    # root on the deployment managers
    ReadAccessGroup = ''                     # optional DOMAIN\group with read-only access to both roots

    # ChangeControl = $true: -ChangeRef required, typed confirmation, strict certificate and cookie checks.
    Regions = @{
        staging    = @{ ChangeControl = $false }
        production = @{ ChangeControl = $true }
    }

    # Computer name of each deployment manager and the regions it owns (each region exactly one manager).
    Managers = @{
        'STG-MGR01' = @('staging')
        'PRD-MGR01' = @('production')
    }

    Notify = @{
        Enabled    = $true
        SmtpServer = 'smtp.example.com'
        Port       = 25
        From       = 'Tomcat Manager <tomcat-manager@example.com>'
        To         = @('platform-team@example.com')
    }

    ManagerAccess = @{
        AllowedAddresses = @('192.0.2.50/32')   # monitoring server: Tomcat Manager app and HTTP ports
        JmxAllowedFrom   = @('192.0.2.60')      # APM server: JMX ports; initialization enables JMX TLS (requires HttpsPort on every instance)
    }

    Levels = @(
        # Staging: one instance, no web tier in front.
        @{
            Name = 'web-stg'; Region = 'staging'; ServiceAccount = 'CORP\svc-tomcat-stg'; Frontend = 'None'
            Servers = @('STG-WEB01', 'STG-WEB02')
            Instances = @(
                @{ Name = 'app'; Port = 18080; HttpsPort = 18480; JmxPort = 18180 }
            )
        }
        # Production behind IHS or Apache httpd with mod_jk: each host is drained before a change.
        # Other front ends: Frontend = 'ApacheProxy' (StatusUrls = balancer-manager), 'HealthCheck' (load balancer on /ping/lb.html, DrainSeconds), 'Nginx' (nginx open source, DrainSeconds).
        @{
            Name = 'web-prod'; Region = 'production'; ServiceAccount = 'CORP\svc-tomcat'; Frontend = 'ModJk'
            Servers = @('PRD-WEB01', 'PRD-WEB02')
            SelfSignedCertificate = $true
            AjpAllowedFrom = @('192.0.2.10', '192.0.2.11')
            StatusUrls     = @('http://192.0.2.10:8090/jkstatus', 'http://192.0.2.11:8090/jkstatus')
            Routes         = @{ 'PRD-WEB01' = 'web01'; 'PRD-WEB02' = 'web02' }
            Instances = @(
                @{ Name = 'critical'; Port = 18081; HttpsPort = 18481; AjpPort = 18091; JmxPort = 18181 }
                @{ Name = 'standard'; Port = 18082; HttpsPort = 18482; AjpPort = 18092; JmxPort = 18182; MaxThreads = 100 }
            )
        }
        # Production scheduled jobs: active-passive, apps never start on the standby host.
        @{
            Name = 'jobs-prod'; Region = 'production'; ServiceAccount = 'CORP\svc-tomcat'; Frontend = 'None'
            Servers = @('PRD-JOB01', 'PRD-JOB02'); Ha = 'active-passive'; Standby = 'PRD-JOB02'
            SelfSignedCertificate = $true
            Instances = @(
                @{ Name = 'jobs'; Port = 18084; HttpsPort = 18484; JmxPort = 18184; MaxThreads = 50 }
            )
        }
    )
}

# One cluster (level): hosts that run the same Tomcat instances with the same configuration.
# Reference for every key the scripts read. Initialize-Platform.ps1 writes level.psd1 files from its answers (-AddCluster for a
# configured platform); to add a cluster by hand, copy this folder to servers\levels\<cluster>, keep Level equal to the folder name,
# and replace every CHANGE_ME (the scripts refuse to run until then). Test-PlatformConfig.ps1 checks the result.
# Commented keys are optional. MaxThreads is a ceiling; heap and threads come from host sizing (servers/master/sizing.psd1).
@{
    Level          = 'example'
    Region         = 'staging'                    # a region from servers\master\regions.psd1, owned by a manager in managers.psd1
    ServiceAccount = 'CHANGE_ME\svc-tomcat'       # DOMAIN\account, DOMAIN\gmsa$, or NT AUTHORITY\LocalService (guide section 1)
    Ha             = 'none'                       # none, or active-passive (then set Standby)
    Servers        = @('CHANGE_ME-HOST01', 'CHANGE_ME-HOST02')   # computer names, exactly as $env:COMPUTERNAME on each host

    # How a host is taken out of the web tier before a change and put back after it (web-tier\README.md):
    #   None         no web tier, or nothing to do (a single host is never drained)
    #   ModJk        IHS, Apache httpd or IIS (isapi_redirect) with mod_jk: through jkstatus           (IHS is accepted as a synonym)
    #   ApacheProxy  Apache httpd mod_proxy_balancer: through balancer-manager
    #   HealthCheck  any load balancer that checks /ping/lb.html (HAProxy, F5, Kemp, nginx Plus, IIS ARR, cloud): the page is taken
    #                offline and the platform waits DrainSeconds                                       (LoadBalancer is accepted as a synonym)
    #   Nginx        nginx open source: Tomcat closes its ports on stop and finishes open requests (GracefulStopSeconds),
    #                nginx retries the other hosts (web-tier\nginx.conf); after the start the platform waits DrainSeconds
    Frontend       = 'None'
    HttpsAllowedFrom = @()                        # addresses allowed on the HTTPS ports (load balancer); empty: the host itself only
    # HttpAllowedFrom = @('192.0.2.10')           # addresses allowed on the HTTP ports besides monitoring (mod_proxy over http://, load balancer)
    # AjpAllowedFrom  = @('192.0.2.10', '192.0.2.11')   # web servers allowed on the AJP ports (mod_jk, mod_proxy over ajp://)
    # StatusUrls      = @('http://192.0.2.10:8090/jkstatus')   # ModJk: jkstatus of every web server; ApacheProxy: their balancer-manager
    # Routes          = @{ 'CHANGE_ME-HOST01' = 'node01'; 'CHANGE_ME-HOST02' = 'node02' }
    #                   ModJk/ApacheProxy: route of each host. Tomcat's jvmRoute and the balancer member route are <route>_<instance>
    # DrainSeconds    = 30                        # HealthCheck: time the load balancer needs to notice (check interval x failures + margin)
    #                                             # Nginx: wait after the start, at least fail_timeout of the upstream (default 15)
    # GracefulStopSeconds = 30                    # on stop Tomcat closes its ports and waits this long for open requests to finish
    #                                             # (default 30; 0 for ModJk and ApacheProxy, whose drain already waits)
    # AjpAddresses    = @{ 'CHANGE_ME-HOST01' = '192.0.2.21' }   # only for a host with several IPv4 addresses

    # SelfSignedCertificate = $true               # needed on a ChangeControl region when HTTPS uses each host's self-signed certificate (guide 6.3)
    # NotifyTo      = @('app-team@example.com')    # extra e-mail recipients for this cluster
    # SecureCookies = $false                       # only for a test cluster reached over plain HTTP
    # Standby       = 'CHANGE_ME-HOST02'           # active-passive only: apps are never started on this host

    # One entry per Tomcat instance on every host. Ports must be unique on the host; ShutdownPort -1 turns the shutdown port off.
    # ModJk and ApacheProxy: add Balancer (the mod_jk lb worker / balancer:// name of this instance); AJP needs AjpPort.
    # HealthPath is checked by the platform after every start (/ping/index.html is created by the installer, with /ping/lb.html
    # for load balancers).
    Instances = @(
        @{ Name = 'app'; Service = 'Tomcat11-App'; Port = 18080; HttpsPort = 18480; JmxPort = 18180; ShutdownPort = -1; MaxThreads = 200; HealthPath = '/ping/index.html' }
    )
}

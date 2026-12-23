# Client addresses allowed to open the Tomcat Manager app, as CIDR ranges (RemoteCIDRValve).
# Localhost is always included. Add monitoring hosts here, then apply with Configure or Update-TomcatConfig.ps1 (guide section 6).
# The non-local addresses are also the only remote clients allowed on the HTTP port (Windows Firewall rule per instance).
@{
    AllowedAddresses = @(
        '127.0.0.0/8'
        '::1/128'
        # '192.0.2.50/32'    # monitoring server
    )
    # APM servers allowed on the JMX ports (IPv4 or CIDR). Remote access requires JMX TLS and an HTTPS certificate on every instance.
    JmxAllowedFrom = @(
        # '192.0.2.60'       # APM server
    )
    # Set true when JmxAllowedFrom is non-empty; clients must trust the instance certificate and support TLS for the RMI registry.
    JmxSsl = $false
}

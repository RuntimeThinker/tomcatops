@{
    # Install locations (full local paths). Scripts use these unless -TomcatRoot (or another path parameter) is given.
    # HostRoot: on every Tomcat host - Tomcat versions (current), instances, logs, backups; the platform mirror is HostRoot\platform.
    # ManagerRoot: on each deployment manager - the master (ManagerRoot\platform), logs, master-backups, artifacts.
    # Changing them for an existing platform means moving the folders and re-registering the services (guide section 2).
    HostRoot               = 'D:\tomcat'
    ManagerRoot            = 'D:\tomcat-manager'
    # No passwords here. Each host keeps its own, set with Set-TomcatSecret.ps1 (guide 6.4).
    SelfSignedCertYears    = 50          # validity of the self-signed HTTPS certificate each host creates for itself
    # AD group of the platform admins (DOMAIN\name): read-only on HostRoot and ManagerRoot, so File Explorer opens them
    # without the UAC prompt. Certificates and jmxremote.password stay excluded. Empty: Administrators only.
    ReadAccessGroup        = ''
}

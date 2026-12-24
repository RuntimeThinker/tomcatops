# Security policy

## Supported versions

No GitHub release has been published, so there is no supported released version yet. The current release candidate is intended to become v0.1.0. After the first release, only the latest release will be supported; upgrade to that release before reporting a vulnerability.

## Reporting a vulnerability

**Do not open a public issue, pull request or discussion for a security problem.**

GitHub private vulnerability reporting is not enabled or verified for this repository. Before inviting vulnerability reports, the repository owner must enable it in repository settings and verify that **Security** > **Report a vulnerability** is available. Until then, do not invite security reports; never use a public issue, pull request or discussion.

When enabled, report privately from the repository's **Security** tab using **Report a vulnerability**. Include:

- the affected script and version (release or commit);
- what an attacker can do, and the conditions (network position, rights needed);
- steps to reproduce, with anonymised configuration (no passwords, host names or addresses of your organisation).

What happens next:

| When | What |
|---|---|
| Within 5 working days | Acknowledgement of the report |
| Within 30 days | Assessment, and a fix or a mitigation plan agreed with you |
| At release | A security advisory crediting you (unless you prefer otherwise) and an entry in `CHANGELOG.md` |

## Scope

In scope: the scripts in `platform/scripts`, the templates in `platform/servers/master` and `platform/templates`, and the examples in `web-tier`, for example:

- a password or secret written to a file, log, report or command line;
- an access control the scripts set (folders, registry keys, firewall rules, Tomcat Manager, JMX) that is weaker than the guide describes;
- a way for a non-administrator on a host or a manager to change what the platform deploys or runs.

Out of scope: vulnerabilities in Apache Tomcat, the JDK, web servers or connectors themselves (report them to their publishers; patch them with `Patch` / `Patch-Java.ps1`), and weaknesses of a particular site's own configuration.

## Security design

The security baseline the scripts apply, and the controls checked by `Invoke-Cluster.ps1 -Action SecurityReport`, are described in the administrator guide ([platform/docs/tomcat-platform-guide.md](platform/docs/tomcat-platform-guide.md), sections 1 and 6). Known limitations, such as passwords stored in the Tomcat service registry key rather than a vault, are reported as `WARN` by the security report.

## Known limitation: JMX TLS password visibility

`New-TomcatInstance.ps1` places the JMX TLS keystore password (`TC_KEYSTORE_PASSWORD`) and, when a custom truststore is configured, its password (`TC_TRUSTSTORE_PASSWORD`) in the Procrun JVM options as Java system properties. Java's Runtime MXBean exposes JVM input arguments and system properties over JMX, so an authenticated JMX client, including a read-only monitoring user, may be able to retrieve these values. This is a known, unfixed credential-exposure risk; it remains on the security backlog.

Until this is corrected, enable remote JMX only on a trusted management network. Restrict both the JMX and RMI registry ports with Windows Firewall and network ACLs to approved monitoring hosts; use a dedicated management VLAN where available, and retain TLS and JMX authentication. VLAN isolation and firewall restrictions are compensating controls only: they do not remove the passwords from JVM properties or prevent an authenticated JMX client from reading them.

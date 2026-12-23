# TomcatOps

## Purpose

TomcatOps is a central control point for all Tomcat 11 servers in a region. Each region has one manager server (listed in `servers\master\managers.psd1`; one manager may own several regions). Every change to Tomcat is started from the manager. Nobody changes the Tomcat servers by hand.

It replaces manual, server-by-server work with one standard, repeatable and recorded process.

## What it does

| Task | What happens |
|---|---|
| Install and configure | Builds Tomcat on each server from one approved master configuration, so every server in a cluster is identical |
| Deploy an application | Copies the new version to each server in turn, checks it started, and moves to the next server |
| Restart | Restarts servers one at a time |
| Patch Tomcat or Java | Upgrades one server at a time, with the previous version kept for rollback |
| Roll back | Puts back the previous application, configuration, Tomcat or Java version |
| Status check | Compares every server with the master and reports any difference or unapproved change |

During any change, the server being worked on is first taken out of the web tier (mod_jk web servers; a load balancer takes it out by its own health check). Users are served by the other servers, so there is no outage. It is put back only after it passes a health check.

## Architecture

```mermaid
flowchart LR
    Admin([Administrator]) --> Mgr

    subgraph Mgr[Deployment Manager - one per region]
        Master[Master configuration<br/>and application releases]
        Records[Logs, change history,<br/>master backups]
    end

    Mgr -- "one server at a time" --> Clusters
    Mgr -. "drain / enable" .-> Web[Web tier<br/>IHS / Apache httpd / load balancer]
    Mgr -. "result e-mail" .-> Team([Support team])

    subgraph Clusters[Tomcat clusters, one or more per region]
        T1[Tomcat server 1<br/>local backups]
        T2[Tomcat server 2<br/>local backups]
    end

    Web --> T1
    Web --> T2
```

## Benefits

### Backup and rollback
- Before every change, each server automatically backs up its current configuration and application.
- If a server fails its health check after a change, the previous state is restored automatically and the change stops before it reaches the other servers.
- Any earlier application, configuration, Tomcat or Java version can be restored with one command.
- The master configuration on the manager is also backed up before every change.

### Auditing
- Every change is recorded with date and time, user, server, action, result and change reference.
- Every run produces a log on the manager and on each server.
- An e-mail is sent after every change with the result.
- The status check detects changes made outside the manager and reports them.

### Compliance and security (SOC / PCI DSS)
- **Host-local credential storage.** Repository configuration holds password names rather than values. Most values are kept in the Windows registry settings of each Tomcat service, readable only by administrators and the Tomcat service account. The JMX authentication password also has an ACL-restricted password file. JMX TLS keystore and optional truststore passwords are present in Procrun JVM options and are exposed to authenticated JMX clients through JVM runtime properties; see [SECURITY.md](../../SECURITY.md). A password vault can supply values in the service environment.
- **Change control.** On regions under change control (for example production) a change reference number is required for every change. Only one change can run at a time.
- **Hardened by default.** Encrypted connections (TLS 1.2 / 1.3), firewall rules that allow only the approved servers, locked-down folder permissions, and Tomcat's default sample applications removed.
- **Restricted administration.** The Tomcat Manager page is accessible only from approved addresses and requires a password.

### Consistency and reduced risk
- All servers in a cluster run the same approved configuration. There are no one-off differences.
- Changes are rolled out one server at a time, so a problem affects only one server and is rolled back automatically.
- A new application version can first be deployed to a single server (canary) before all servers.
- The same documented steps are used for every change, so the process does not depend on one person.

## In short

The Deployment Manager gives one controlled, recorded and reversible way to install, change, patch and deploy Tomcat. Changes cause no outage, are rolled back automatically if they fail, are fully traceable for audit, and meet the security baseline.

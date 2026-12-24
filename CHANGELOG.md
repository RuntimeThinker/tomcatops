# Changelog

All notable changes to this project are documented in this file. The format is based on
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the project uses [Semantic Versioning](https://semver.org).

## [Unreleased]

> This is the candidate content for the intended v0.1.0 release. The `v0.1.0` tag is not published on GitHub, and no GitHub release exists; this is not a published release record.

### Added

- Deployment manager `Invoke-Cluster.ps1` with the actions `Status`, `Sync`, `Configure`, `Restart`, `Deploy`, `AppRollback`, `Patch`, `Rollback`, `SetSecret`, `SecurityReport` and `Decommission`; one host at a time, with backup, drain, health check and automatic restore.
- Step-by-step build guide `platform/docs/getting-started.md`: from empty servers to a deployed test application, with the expected result of every step.
- First-time setup `Initialize-Platform.ps1` (interactive or `-AnswerFile`), run in `<ManagerRoot>\platform` so the configured folder is the master in place (ManagerRoot is offered by default), `-InstallManager` for a second manager, and `-AddCluster` to add clusters to an existing configuration.
- Configuration check `Test-PlatformConfig.ps1`; every manager run checks the whole configuration first and stops (`BLOCKED`) on a problem.
- Change runs (`Sync`, `Configure`, `Restart`, `Patch`, `Rollback`, `Deploy`, `AppRollback`) skip a host that is unreachable or has no Tomcat installed yet instead of blocking the whole cluster: the skipped hosts are listed before the confirmation, the run ends with `PROBLEMS` and prints the command that finishes them. A cluster with no available host is still `BLOCKED`.
- `Invoke-Cluster.ps1 -Action Install`: installs Tomcat from the manager on every host of a cluster that does not have it yet (or was stopped after the installer's first run), one host at a time: Sync, verify trusted SHA-256 values, copy the Tomcat zip (`-ArtifactPath`) and optional JDK zip (`-JdkZip`), register the services, set the passwords (copied from an installed host of the cluster, otherwise asked once) and the service logon, build, start, health check and enable at the web tier. Installed hosts are left alone. Getting-started step 8 now uses it; the by-hand installation on a host remains for hosts the manager cannot reach.
- Every command in the documentation and in the scripts' messages can be pasted as is: values to fill in are `$name = ''   # REQUIRED: ...` lines at the top of each block, and a block run with an empty value stops before doing anything.
- `-Level all` works for every action except removing a whole cluster: SetSecret sets a password only in the clusters that use it, Deploy and AppRollback find the app's cluster themselves. `Deploy-App.ps1` and `Patch-Java.ps1` default to the host's cluster.
- Pre-flight checks learned from the first field installation: Install checks the service account password against the domain before any change; the installer refuses a port that is taken (by binding it, so a port held without a listener is found too), warns when the heap cannot be committed (Windows error 1455), when another firewall rule opens the Tomcat ports, and when the JDK is not a long-term-support release. It blocks privileged or unverifiable service-account membership.
- A failed start reports the real reason: the Windows Service Control Manager event (wrong password, timeout, crash) or the last error lines of the instance's commons-daemon, stdout, stderr and catalina logs and any `hs_err_pid` file. A restart waits until the old JVM has exited, so the new one can commit its heap.
- Security report: service account membership of Domain/Enterprise/Schema Admins or the local Administrators group (nested groups included), firewall rules that open the Tomcat ports (now FAIL), and non-LTS JDKs (FAIL).
- Security report: a live test from the manager connects to every Tomcat port the manager is not allowed to reach; a port that answers is a FAIL (finds a firewall that is reported on but not enforced). Firewall state is read from the effective policy (local settings merged with domain GPOs).
- A failed start reads only what the current start attempt logged (earlier failures in the same day's logs are ignored), and when the JVM exits without a reason it names the process holding one of the instance's ports.
- `-Action Undeploy` removes an application from its cluster host by host (drain, undeclare, delete, restart, health check; the WAR is kept as a release; the app is put back if the instance is unhealthy without it). `Deploy-App.ps1 -Remove` does the same on one host.
- The configuration check (run before every manager action) refuses a password written in clear in `global-resources.xml` or `jvm.options`, so it is never copied to a host or a backup, and reports the line and position of an XML error. Password values in the change record (logs, hosts, e-mail) are masked.
- A failed run caused by a password name that is not set yet prints the SetSecret command that sets it on every host.
- Service recovery: two automatic restarts a day, then none, so a service that cannot start does not restart hundreds of times or lock its service account.
- Web tier drain plug-ins selected with `Frontend` in `level.psd1`: `ModJk` (IHS, Apache httpd, IIS isapi_redirect), `ApacheProxy` (mod_proxy_balancer), `HealthCheck` (any load balancer checking `/ping/lb.html`, such as IIS ARR, F5, HAProxy, nginx Plus), `Nginx` (nginx open source) and `None`.
- Graceful stop for every instance: Tomcat closes its ports first and lets open requests finish (`GracefulStopSeconds`).
- Decommission of a cluster or of single hosts (`Remove-TomcatInstance.ps1`), keeping the logs.
- Several clusters per host: heap and threads shared across all instances on the host; host folders readable by every cluster's service account; one log archive task per host.
- "Log on as a service" granted to the service account when missing, and a warning (installer, security report, failed start) when a domain GPO would remove it.
- Trust store built from the JDK's `cacerts` plus `trusted-certs` files; a site's own `truststore.p12` remains possible.
- Security report (HTML and CSV) of every control on every host, with the PCI DSS v4 requirement it supports.
- Repository checks (`build/Test-Repository.ps1`) and Pester unit tests.
- `New-TomcatInstance.ps1` and `Set-TomcatSecret.ps1` need no `-Level` on a host: they handle every cluster that lists the host, one after another.
- `New-TomcatInstance.ps1 -TomcatZip`: on a new host the installer extracts the Tomcat Windows zip and creates the `current` junction itself.
- `New-TomcatInstance.ps1 -JdkZip`: a JDK zip kept in `<HostRoot>\java` for the services; no JDK install or machine `JAVA_HOME` needed. A JDK older than 17 in `JAVA_HOME` is skipped instead of stopping the install.
- Status reports the JDK only for installed services, and no longer counts host installs as local drift.
- The manager runs only from `<ManagerRoot>\platform`, and refuses a ManagerRoot that holds anything besides the platform's and the release's own files (it limits that folder to Administrators).
- The installer refuses a HostRoot that a Windows service outside the platform runs from (for example a Tomcat installed by hand in the same folder).

### Changed

- Tomcat and optional JDK installation archives must match SHA-256 values verified on the manager and again on each host; ZIP paths are checked before extraction.
- Remote JMX now requires TLS on both the JMX connection and RMI registry. Initial setup enables TLS automatically when APM addresses are provided; every instance must have an HTTPS certificate port.
- Installer configuration fails closed when the service account is privileged or its group membership cannot be verified.
- Generic configuration names, with the old ones still accepted: `Routes` (was `JkRoutes`), `StatusUrls` (was `JkStatusUrls`), `Balancer` (was `JkWorker`), `Frontend = 'ModJk'` (was `IHS`), `Frontend = 'HealthCheck'` (was `LoadBalancer`).
- No binary trust store is shipped in `servers/master` any more. Upgrade note: a site that used the shipped `truststore.p12` keeps its own copy in its configuration, or removes it to use the JDK's `cacerts`.

### Security

- Known limitation: authenticated JMX clients may be able to read TLS keystore and optional truststore passwords from JVM properties. Until corrected, restrict both JMX and RMI registry ports with Windows Firewall and network ACLs to approved monitoring hosts, use a trusted management VLAN where available, and retain TLS and JMX authentication. These are compensating controls only; they do not prevent an authenticated JMX client from reading the passwords. See [SECURITY.md](SECURITY.md).
- Manager configuration preflight now blocks remote JMX unless `JmxSsl = $true` is set in `manager-access.psd1`; host-side checks remain in place.
- Windows PowerShell 5.1 parser, Pester, PSScriptAnalyzer, Windows installation, deployment and rollback integration validation has not been executed for this release candidate.
- GitHub private vulnerability reporting is not enabled or verified, and no private Code of Conduct contact route is configured. Do not invite security or conduct reports until the respective private routes are operational.

### Fixed

- A cluster's install no longer removes other clusters' service accounts from the shared host folder.
- Heap sizing no longer over-commits a host that runs several clusters.
- Tomcat starts on small hosts where the thread cap is below the default spare threads.
- Deploy and AppRollback remove the previous release's compiled JSPs.
- The health check page comes back online reliably after a start (Tomcat resource cache).
- The installer's first run on a new host ends with `RESULT: STEP 1 OF 3 DONE` and the next commands instead of a password error, and its last run with the start and health-check commands.
- A failed manager or installer run reports its error once, in the `RESULT` block, instead of a second raw PowerShell error.
- Running `Initialize-Platform.ps1` on a configured platform ends with `RESULT: BLOCKED` and the options, instead of a PowerShell error.
- Documentation: alternative commands are no longer in one code block (pasting the README setup block ran the setup twice); the host build commands read HostRoot from the configuration instead of a typed path, and are safe to run twice.

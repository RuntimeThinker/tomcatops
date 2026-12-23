# TomcatOps: administrator guide

How to set up and run the platform: Tomcat 11 on Windows Server, managed from a deployment manager that applies every change to a cluster one server at a time, with backup, drain, health check and automatic restore.

> **Paths.** This guide uses the defaults `D:\tomcat` (HostRoot, on every Tomcat host) and `D:\tomcat-manager` (ManagerRoot, on each manager) as examples. Always use the roots of **your** configuration (`servers\master\settings.psd1`), and never a folder that an existing Tomcat installation on the server already uses. Commands run in an elevated Windows PowerShell 5.1.

| I want to... | Section |
|---|---|
| Build my first environment, step by step | [getting-started.md](getting-started.md) |
| Set up the platform for the first time | 3, then 4 and 5 |
| Add or remove a cluster or a host | 3.3, 3.4, 4 |
| Check the configuration before applying it | 3.5 |
| Deploy, or roll back, an application | 7 |
| Change configuration (resources, JVM options, ports) | 6.1, 6.2 |
| Trust a certificate, use a CA-issued HTTPS certificate | 6.3 |
| Set or change a password | 6.4 |
| Restart, patch Tomcat or the JDK | 8 |
| Check the platform, security report, logs | 9 |
| Put a web server or load balancer in front (IHS, Apache httpd, IIS, nginx, HAProxy, F5, ...) | [web-tier/README.md](../../web-tier/README.md) |
| Solve a problem | 11 |
| Upgrade to a new release | 12 |

**Contents**

1. [Concepts and prerequisites](#1-concepts-and-prerequisites)
2. [Folder layout](#2-folder-layout)
3. [First-time setup](#3-first-time-setup)
4. [Build a Tomcat host](#4-build-a-tomcat-host)
5. [Set up a deployment manager](#5-set-up-a-deployment-manager)
6. [Configuration, certificates, passwords](#6-configuration-certificates-passwords)
7. [Deploy and roll back applications](#7-deploy-and-roll-back-applications)
8. [Restart and patching](#8-restart-and-patching)
9. [Monitoring and logs](#9-monitoring-and-logs)
10. [Rules](#10-rules)
11. [Troubleshooting](#11-troubleshooting)
12. [Upgrade to a new release](#12-upgrade-to-a-new-release)

## 1. Concepts and prerequisites

| Term | Meaning |
|---|---|
| Region | An environment with its own rules, for example `staging` or `production`. `servers\master\regions.psd1` says which regions are under change control |
| Deployment manager | The Windows server that runs every change for its regions (`Invoke-Cluster.ps1`). `servers\master\managers.psd1` lists each manager and its regions |
| Cluster (level) | Hosts that run the same Tomcat instances with the same configuration: `servers\levels\<cluster>\level.psd1` |
| Instance | One Tomcat (CATALINA_BASE) and its Windows service on each host of a cluster, for example `app`. A host can run several |
| Master | The manager's copy of the `platform` folder. It is the truth: every Configure applies the whole master to the cluster |
| Front end | How a host is taken out of the web tier before a change (`Frontend` in `level.psd1`): `ModJk` (IHS, Apache httpd, IIS with mod_jk), `ApacheProxy` (mod_proxy_balancer), `HealthCheck` (any load balancer checking `/ping/lb.html`, such as IIS ARR, F5, HAProxy, nginx Plus), `Nginx` (nginx open source), or `None`. On every stop Tomcat also closes its ports first and lets open requests finish (`GracefulStopSeconds`). See [web-tier/README.md](../../web-tier/README.md) |

**Change control.** On a region with `ChangeControl = $true`, every change needs `-ChangeRef <approved change number>`, and the operator types the cluster name to confirm. Only one change runs at a time per manager and per host.

**What every server needs**

| Item | Requirement |
|---|---|
| OS | Windows Server 2019 or later, Windows PowerShell 5.1 |
| Java | JDK 17 or later (Tomcat 11 minimum): a JDK zip given to the installer (`-JdkZip`, kept in `<HostRoot>\java`, nothing installed), or an installed JDK with `JAVA_HOME` set machine-wide |
| Tomcat | The Windows zip (`apache-tomcat-<version>-windows-x64.zip`: only it has `bin\service.bat`) |
| Service account | The account the Tomcat services of a cluster log on as (`ServiceAccount` in `level.psd1`): a domain account (no admin rights), a group managed service account (`DOMAIN\name$`), or a built-in account such as `NT AUTHORITY\LocalService`. The last two need no password. The installer grants "Log on as a service" when it is missing; where a domain GPO sets that right, the account (or a group holding it) must be in the GPO, or the right disappears at the next policy refresh and Tomcat no longer starts (error 1069): the installer warns and the security report fails that check. Clusters sharing a host may use different accounts |
| Admin account | The account that runs the manager: local Administrator on every host of the manager's regions, and on no other host. A domain group added by Group Policy is easiest |
| Network | Manager to each host: TCP 5985 (WinRM, Kerberos) and 445 (file copy to the admin share of the HostRoot drive). Hosts and managers to the SMTP relay, if e-mail is on |

**Security baseline (applied by the scripts).** TLS 1.2/1.3 with strong ciphers only; Windows Firewall rules per instance that allow only the listed addresses; HostRoot readable only by Administrators, SYSTEM and the service account (which can write only to `logs`, `temp`, `work`, `webapps`); no sample apps; Tomcat Manager limited by address, one user, lockout. Credential files and registry settings are host-local and ACL-restricted, but JMX TLS passwords have a known JVM-property visibility risk; see [SECURITY.md](../../SECURITY.md). `Test-TomcatSecurity.ps1` reports every control (9.2).

## 2. Folder layout

**Repository**

| Folder | Content |
|---|---|
| `platform/` | The only deployed folder: copied to each manager (`<ManagerRoot>\platform`) and mirrored by the manager to every host (`<HostRoot>\platform`) |
| `platform/scripts/` | `Invoke-Cluster.ps1` (manager), `Initialize-Platform.ps1` (setup, add clusters), `Test-PlatformConfig.ps1` (configuration check), `Remove-TomcatInstance.ps1` (decommission), the host scripts, and `TomcatHost.ps1` / `PlatformConfig.ps1` (shared functions) |
| `platform/servers/master/` | Settings and templates shared by every cluster |
| `platform/servers/levels/<cluster>/` | One folder per cluster |
| `platform/templates/` | Level template and example setup answers |
| `platform/docs/` | This guide and the design document |
| `web-tier/` | Web server and load balancer examples (mod_jk, mod_proxy_balancer, health-check load balancers, nginx), applied by hand |
| `tests/`, `build/`, `.github/` | Unit tests, repository checks and CI, for contributors ([CONTRIBUTING.md](../../CONTRIBUTING.md)) |

**`servers\master`**

| File | Content |
|---|---|
| `settings.psd1` | `HostRoot`, `ManagerRoot`, self-signed certificate validity, optional read-only admin group |
| `regions.psd1` | Regions and their `ChangeControl` rule |
| `managers.psd1` | Managers and the regions each may change |
| `notify.psd1` | E-mail notification (6.5) |
| `manager-access.psd1` | Addresses allowed to the Tomcat Manager app and HTTP ports, and to JMX |
| `sizing.psd1` | Host sizing rules: OS reserve, heap share, threads per vCPU, optional `MaxHeapMb` / `MinHeapMb`. The share is divided by all platform instances on the host, of every cluster |
| `server.xml.tpl`, `web.xml`, `context.xml`, `logging.properties`, `jvm.options` | Tomcat configuration applied to every instance |
| `truststore.p12` | Optional: the site's own trust store, used instead of the JDK's `cacerts` (password `TC_TRUSTSTORE_PASSWORD`) |
| `trusted-certs\` | Private CA and service certificates added to the trust store (6.3) |
| `lib\` | Jars copied to every instance, for example JDBC drivers |

A file (or the `lib` folder) in a cluster folder replaces the master one for that cluster only. `settings.psd1` roots are read from the master only.

**On each host (HostRoot)**

| Folder | Content |
|---|---|
| `versions\apache-tomcat-<version>` | Tomcat installations; `current` is a junction to the active one |
| `<instance>\` | CATALINA_BASE of each instance: `conf`, `lib`, `logs`, `webapps`, `temp`, `work` |
| `platform\` | Mirror of the manager's master (overwritten by the manager) |
| `backups\`, `app-releases\` | Configuration backups and previous WARs, for automatic restore and rollback |
| `logs\` | Script logs, `change-history.csv`, reports |

**On each manager (ManagerRoot)**: `platform\` (the master), `logs\` (run logs, `cluster-history.csv`, Status CSVs), `master-backups\` (copy of the master before every change run), `artifacts\` (WARs and Tomcat zips to deploy).

## 3. First-time setup

### 3.1 Create the configuration

On the manager, copy the release's `platform` folder into your ManagerRoot (for example `D:\tomcat-manager\platform`) and run the setup there: the configuration is written in place, and that folder is the master from then on (step-by-step: [getting-started.md](getting-started.md)). In an elevated PowerShell:

```powershell
$managerRoot = ''   # REQUIRED: your ManagerRoot, for example D:\tomcat-manager
if (-not $managerRoot) { throw 'Fill in the REQUIRED values at the top of this block first.' }
cd "$managerRoot\platform"
Get-ChildItem -Recurse -File | Unblock-File
.\scripts\Initialize-Platform.ps1
```

The script asks for the install roots, regions, managers, e-mail, monitoring addresses, and every cluster (region, service account, hosts, front end, instances and ports). It saves the answers to `site-answers.psd1` next to the `platform` folder before anything is written, checks them, and writes `servers\master\*.psd1` and one `servers\levels\<cluster>` folder per cluster. It stops with a list of problems instead, for example two instances on the same host with the same port, a region without a manager, or web tier settings missing for the chosen front end.

To set up from a prepared file instead (repeatable, for example on a new location): copy `templates\site-answers.example.psd1` (or the `site-answers.psd1` of an earlier run), edit it, and run the setup with it **instead of** the interactive run above:

```powershell
$answers = ''   # REQUIRED: your answers file, for example ..\site-answers.psd1
if (-not $answers) { throw 'Fill in the REQUIRED values at the top of this block first.' }
.\scripts\Initialize-Platform.ps1 -AnswerFile $answers
```

The setup runs once per platform: it refuses to overwrite a configured platform (`RESULT: BLOCKED`, nothing written). Use `-AddCluster` to add clusters (3.3); `-Force` replaces the whole configuration after copying the current `servers` folder to `servers-backup-<time>` next to `platform`.

Execution policy `AllSigned`: sign the scripts first (5.2).

### 3.2 Complete the configuration

1. Review each `servers\levels\<cluster>\level.psd1`. Every key is explained in `templates\level\level.psd1`.
2. JDBC and JMS resources: `global-resources.xml` of each cluster (6.2), driver jars in `servers\master\lib`.
3. Certificates of private CAs or self-signed services your apps call over HTTPS: `servers\master\trusted-certs` (6.3).
4. If `notify.psd1` is off, fill it in later (6.5).

The scripts refuse to run while a `.psd1` file still holds `CHANGE_ME`, and the installer refuses a `global-resources.xml` with `CHANGE_ME` outside comments.

### 3.3 Add a cluster or a host

- **Cluster**, on the manager's master, from `<ManagerRoot>\platform`, in one of two ways:

  ```powershell
  .\scripts\Initialize-Platform.ps1 -AddCluster
  ```

  asks only the cluster questions; or, from a file that holds only `Levels = @( ... )`:

  ```powershell
  $answers = ''   # REQUIRED: the file with Levels = @( ... ) only, for example ..\new-cluster.psd1
  if (-not $answers) { throw 'Fill in the REQUIRED values at the top of this block first.' }
  .\scripts\Initialize-Platform.ps1 -AddCluster -AnswerFile $answers
  ```

  The new cluster is checked together with the existing ones (a port, service or instance folder already used on a shared host is refused) and only its folder is written; nothing else changes. Its region must be owned by this manager. Then install its hosts from the manager (4: `-Action Install`), then Status. On a host that already runs Tomcat, the installer reuses the JDK of the Tomcat services already there when `JAVA_HOME` is not set. The heap of every instance on a shared host is its share of the host: after adding a cluster, run Configure on the clusters already there so their heaps shrink to make room (install the new cluster after that). A cluster can have its own `sizing.psd1`, `jvm.options` or `lib` in its folder.
- **Host**: add it to `Servers` (and `Routes` for `ModJk` / `ApacheProxy`) in the cluster's `level.psd1` on the master, run `Test-PlatformConfig.ps1`, then build it (4) and add it to the web tier.

### 3.4 Remove a cluster or a host

The whole cluster (the one command that names a cluster: removing it is never done by `all`):

```powershell
$cluster = ''   # REQUIRED: the cluster to remove, for example web-old
$change  = ''   # REQUIRED on change-controlled regions: the approved change number; leave empty elsewhere
if (-not $cluster) { throw 'Fill in the REQUIRED values at the top of this block first.' }
.\scripts\Invoke-Cluster.ps1 -Level $cluster -Action Decommission -ChangeRef $change
```

One host (it is removed from every cluster it is in):

```powershell
$oneHost = ''   # REQUIRED: the host to remove, for example PRD-WEB03
$change  = ''   # REQUIRED on change-controlled regions: the approved change number; leave empty elsewhere
if (-not $oneHost) { throw 'Fill in the REQUIRED values at the top of this block first.' }
.\scripts\Invoke-Cluster.ps1 -Level all -Action Decommission -OnlyHosts $oneHost -ChangeRef $change
```

Decommission needs every host it removes to be reachable (it is never skipped like the other actions).

Always asks you to type the cluster name, or `all` (even outside change control). On each host, one at a time: drain at the web tier, stop and delete the services, their firewall rules and instance folders; each instance's logs are kept in `<HostRoot>\logs\removed`. A host that belongs to no other cluster is cleared: Tomcat versions, the platform mirror, certificates, backups and the log archive task (only `logs` stays). For the whole cluster, its folder then leaves the master (kept in `<ManagerRoot>\master-backups\removed`); for one host, remove it from `Servers` and `Routes` in `level.psd1`, then Sync. In both cases remove the members from the web server or load balancer configuration.

### 3.5 Check the configuration

```powershell
.\scripts\Test-PlatformConfig.ps1
```

checks this platform folder. To check another copy:

```powershell
$copy = ''   # REQUIRED: the other platform folder, for example C:\Users\me\Downloads\platform
if (-not $copy) { throw 'Fill in the REQUIRED values at the top of this block first.' }
.\scripts\Test-PlatformConfig.ps1 -Path $copy
```

Changes nothing and needs no rights. It checks that every file opens, no `CHANGE_ME` is left, each cluster folder matches its `Level`, no setting is misspelled, every region has exactly one manager, the web tier settings match each `Frontend`, and no two instances on one host share a port, a service name or an instance folder. `Invoke-Cluster.ps1` runs the same checks first and does not start (BLOCKED, with the list) when one fails.

## 4. Build a Tomcat host

**From the manager (recommended).** The host needs WinRM and the admin share reachable from the manager (5.3), its name in `Servers` of its cluster (3.3), and an unused HostRoot (item 2 below). Download the Tomcat Windows zip (item 3) and, unless the hosts have a JDK 17+ in `JAVA_HOME`, a JDK zip for Windows x64, onto the manager. Then, in `<ManagerRoot>\platform`:

```powershell
$tomcatZip = ''   # REQUIRED: the Tomcat Windows zip on this manager, for example D:\tomcat-manager\artifacts\apache-tomcat-11.0.30-windows-x64.zip
$tomcatSha256 = '' # REQUIRED: SHA-256 from the authenticated publisher checksum or approved artifact manifest
$jdkZip    = ''   # OPTIONAL: a JDK 17+ zip for Windows x64 on this manager; empty = the JDK installed on the hosts
$jdkSha256 = ''   # REQUIRED when $jdkZip is filled in: verified publisher SHA-256 or approved artifact manifest value
$change    = ''   # REQUIRED on change-controlled regions: the approved change number; leave empty elsewhere
if (-not $tomcatZip -or -not $tomcatSha256 -or ($jdkZip -and -not $jdkSha256)) { throw 'Fill in the REQUIRED values at the top of this block first.' }
.\scripts\Invoke-Cluster.ps1 -Level all -Action Install -ArtifactPath $tomcatZip -ExpectedSha256 $tomcatSha256 -JdkZip $jdkZip -ExpectedJdkSha256 $jdkSha256 -ChangeRef $change
```

Install acts only on the hosts that are not built yet (never installed, or stopped after the installer's first run) or built but not running (an Install that stopped at the start); running hosts are left alone, so it is also the way to add a host later (`-OnlyHosts` limits it to some hosts). Before any change it checks the service account password against the domain (a wrong one is asked again), refuses privileged or unverifiable service-account membership, and warns when a domain GPO sets "Log on as a service" without the account. Unreachable hosts are skipped. On each host, one at a time: Sync, copy the zips, run the installer (Tomcat into `versions`, JDK into `java`, services registered), set the passwords and the service logon, run the installer again (build), then Configure: start (not on a standby), health check, enable at the web tier. The passwords are copied from an installed host of the cluster, so all hosts share the same values; for the first host of a cluster they are asked once at hidden prompts. A domain service account's password is asked on each run and never stored. A new host has no applications: the result lists the cluster's apps; run Deploy for each (hosts that already have the WAR are skipped). Then add the host to the web tier if it is not there yet.

**By hand, on the host** (when the manager cannot reach it), elevated, unless stated otherwise:

1. **JDK.** Tomcat 11 needs Java 17 or later. Either copy a JDK zip for Windows x64 to the host and give it to the installer in step 6 (`-JdkZip`: kept in `<HostRoot>\java`, nothing installed, the machine `JAVA_HOME` untouched). Obtain and verify its SHA-256 from the publisher's authenticated release metadata or your approved artifact manifest, then pass the same value to the manager and host installer. Or install a JDK and set `JAVA_HOME` machine-wide:

   ```powershell
   $jdkFolder = ''   # REQUIRED: the installed JDK folder (the one that contains bin\java.exe), for example C:\Program Files\Eclipse Adoptium\jdk-21.0.5.11-hotspot
   if (-not $jdkFolder) { throw 'Fill in the REQUIRED values at the top of this block first.' }
   [Environment]::SetEnvironmentVariable('JAVA_HOME', $jdkFolder, 'Machine')
   ```

   To move to a newer JDK later: extract it next to the old one and run `Patch-Java.ps1` (section 8).
2. **HostRoot.** Every command below uses the HostRoot of your configuration (`settings.psd1`), never a typed path. Use a folder that holds nothing else: on a server that already runs Tomcat outside the platform, choose a different HostRoot (for example `E:\tomcat`) so the platform never touches the existing installation.

   ```powershell
   $platform = ''   # REQUIRED: a copy of the configured platform folder this host can read, for example \\APP-MGR01\D$\tomcat-manager\platform
   if (-not $platform) { throw 'Fill in the REQUIRED values at the top of this block first.' }
   $root = (Import-PowerShellDataFile "$platform\servers\master\settings.psd1").HostRoot
   $root
   Get-ChildItem $root -ErrorAction SilentlyContinue      # empty, or only platform folders (versions, current, platform, logs, ...)
   ```

3. **Tomcat.** Download the Windows zip (`apache-tomcat-11.0.x-windows-x64.zip`: only it has `bin\service.bat`) and its `.sha512` file from https://tomcat.apache.org, and check it:

   ```powershell
   $zip = ''   # REQUIRED: the downloaded Tomcat zip (its .sha512 file next to it), for example C:\install\apache-tomcat-11.0.30-windows-x64.zip
   if (-not $zip) { throw 'Fill in the REQUIRED values at the top of this block first.' }
   ((Get-Content "$zip.sha512") -split '\s+')[0] -eq (Get-FileHash $zip -Algorithm SHA512).Hash      # True
   ```

   Nothing else to do here: the installer extracts it in step 6 (`-TomcatZip`) into `<HostRoot>\versions` and points `<HostRoot>\current` at it.
   The installer also requires the archive's SHA-256. Use the SHA-256 from your approved artifact manifest, or calculate it locally only after this upstream SHA-512 check succeeds and preserve the verified archive unchanged.
4. **Remote management.** `Enable-PSRemoting -Force`; allow TCP 5985 and 445 from the manager only (5.3).

5. **Platform folder.** From the manager, in `<ManagerRoot>\platform`:

   ```powershell
   $newHost = ''   # REQUIRED: the new host, for example PRD-WEB03
   if (-not $newHost) { throw 'Fill in the REQUIRED values at the top of this block first.' }
   .\scripts\Invoke-Cluster.ps1 -Level all -Action Sync -OnlyHosts $newHost
   ```

   Without a manager, copy the configured `platform` folder to `<HostRoot>\platform` (keep only this host's region in `servers\levels`).

6. **Instances and services**, on the host, in three runs. Run them one at a time and read each result. The scripts handle every cluster that lists this host in its `Servers`:

   ```powershell
   $tomcatZip = ''   # REQUIRED: the Tomcat zip on this host, for example C:\install\apache-tomcat-11.0.30-windows-x64.zip
   $tomcatSha256 = '' # REQUIRED: same publisher-verified SHA-256 used on the manager
   $jdkZip    = ''   # OPTIONAL: a JDK zip on this host, for example C:\install\OpenJDK21U-jdk_x64_windows_hotspot_21.0.5_11.zip; empty = the installed JDK
   $jdkSha256 = ''   # REQUIRED when $jdkZip is filled in: same verified SHA-256 used on the manager
   if (-not $root -or -not $tomcatZip -or -not $tomcatSha256 -or ($jdkZip -and -not $jdkSha256)) { throw 'Fill in the REQUIRED values at the top of this block first (and run step 2 for $root).' }
   cd "$root\platform"
   Get-ChildItem -Recurse -File | Unblock-File
   .\scripts\New-TomcatInstance.ps1 -TomcatZip $tomcatZip -ExpectedSha256 $tomcatSha256 -JdkZip $jdkZip -ExpectedJdkSha256 $jdkSha256
   ```

   The first run puts Tomcat in place from the zip (only when `<HostRoot>\current` does not exist yet), registers the services and stops at the password check. Then set the passwords; this also asks the service account password for the logon (not stored) and grants the account "Log on as a service" if it is missing:

   ```powershell
   .\scripts\Set-TomcatSecret.ps1 -SetMissing
   ```

   The second run builds everything:

   ```powershell
   .\scripts\New-TomcatInstance.ps1
   ```

   Leave out `-JdkZip` when the host has an installed JDK 17+ in `JAVA_HOME`. The installer log is in `<HostRoot>\platform\scripts\logs\installer\`.

7. **Start and check.**

   ```powershell
   $inst = Get-ChildItem "$root\platform\servers\levels\*\level.psd1" | ForEach-Object { Import-PowerShellDataFile $_.FullName } | Where-Object { $_.Servers -contains $env:COMPUTERNAME } | ForEach-Object { $_.Instances }
   $inst | ForEach-Object { Start-Service -Name $_.Service }      # active-passive: on the active host only
   $inst | ForEach-Object { (Invoke-WebRequest -UseBasicParsing "http://localhost:$($_.Port)$($_.HealthPath)").StatusCode }   # 200
   ```

   If a service does not start, read the end of its Tomcat log:

   ```powershell
   $instance = ''   # REQUIRED: the instance name, for example app
   if (-not $root -or -not $instance) { throw 'Fill in the REQUIRED values at the top of this block first (and run step 2 for $root).' }
   Get-Content "$root\$instance\logs\catalina.*.log" -Tail 50
   ```

8. **Front end.** Add the host to the web servers or load balancer only after the checks pass ([web-tier/README.md](../../web-tier/README.md)).

## 5. Set up a deployment manager

### 5.1 Install the master

1. If you ran the setup in `<ManagerRoot>\platform` on the manager (3.1), that folder is already the master: nothing to do. Otherwise (a second manager, or a configuration made elsewhere), copy the configured `platform` folder to the manager and run there, from that folder: `.\scripts\Initialize-Platform.ps1 -InstallManager`. It copies the folder to `<ManagerRoot>\platform` with only the clusters of this manager's regions (each manager mirrors its master to its hosts, so hosts never receive another region's configuration), unblocks the files and checks the result. `-Force` replaces an installed master (the old one is kept as `platform-backup-<time>`).
2. After every later copy into the master from a share or download, unblock the files again, in `<ManagerRoot>\platform`: `Get-ChildItem -Recurse -File | Unblock-File`.
3. Run every manager command from `D:\tomcat-manager\platform`, elevated. The first run restricts `D:\tomcat-manager` to Administrators and SYSTEM (plus `ReadAccessGroup`, read-only).

To update scripts and docs later from a new copy of the repository, never overwrite the configuration:

```powershell
$newCopy = ''   # REQUIRED: the extracted new release, the folder that contains 'platform', for example C:\Users\me\Downloads\tomcatops-next-release
$master  = ''   # REQUIRED: your master, for example D:\tomcat-manager\platform
if (-not $newCopy -or -not $master) { throw 'Fill in the REQUIRED values at the top of this block first.' }
robocopy "$newCopy\platform" $master /MIR /XD servers logs
```

Changes to files in `servers\master` that come with a new release (for example `server.xml.tpl`) are copied by hand after review (section 12).

### 5.2 Execution policy and signing

`Get-ExecutionPolicy -List` on the manager and each host. If `MachinePolicy` or `UserPolicy` is `AllSigned`, sign the scripts on the manager with a code-signing certificate trusted by every server, and again after every edit:

```powershell
$timestampUrl = ''   # REQUIRED: the timestamp server of your certificate authority, for example http://timestamp.digicert.com
if (-not $timestampUrl) { throw 'Fill in the REQUIRED values at the top of this block first.' }
$cert = Get-ChildItem Cert:\CurrentUser\My -CodeSigningCert | Select-Object -First 1
Get-ChildItem D:\tomcat-manager\platform\scripts\*.ps1 | Set-AuthenticodeSignature -Certificate $cert -TimestampServer $timestampUrl
```

The `.psd1` files are data and need no signature. Keep line endings unchanged (`.gitattributes` does this in git), or signatures break.

### 5.3 Check access to every host

```powershell
$oneHost = ''   # REQUIRED: the Tomcat host to check, for example PRD-WEB01
if (-not $oneHost) { throw 'Fill in the REQUIRED values at the top of this block first.' }
$root = (Import-PowerShellDataFile .\servers\master\settings.psd1).HostRoot
Test-WSMan $oneHost
Test-NetConnection $oneHost -Port 5985
Test-Path "\\$oneHost\$($root.Substring(0, 1))`$\"
Invoke-Command $oneHost { $env:COMPUTERNAME; whoami }
```

| Symptom | Fix |
|---|---|
| Name does not resolve | Use the name DNS knows in `level.psd1` |
| `Test-NetConnection` to port 5985 fails | `Enable-PSRemoting -Force` on the host; host and network firewall for 5985 from the manager |
| Access denied | The admin account is not a local Administrator on the host |
| `cannot process the request ... remote shell` | Group Policy "Allow Remote Shell Access" is disabled for the host |

### 5.4 First run and scheduled jobs

```powershell
.\scripts\Invoke-Cluster.ps1 -Level all -Action Status
.\scripts\Invoke-Cluster.ps1 -Level all -Action Sync
```

Drift on the first Status is normal; it clears after Sync. Then schedule Status (exit code 1 on any problem) and the weekly security report under the admin account:

```powershell
$cred = Get-Credential -Message 'Admin account (DOMAIN\name)'
$ps   = 'D:\tomcat-manager\platform\scripts\Invoke-Cluster.ps1'
$status = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -File `"$ps`" -Level all -Action Status -Force"
Register-ScheduledTask -TaskName 'Tomcat-Cluster-Status' -Action $status -Trigger (New-ScheduledTaskTrigger -Once -At (Get-Date) -RepetitionInterval (New-TimeSpan -Minutes 30)) -User $cred.UserName -Password $cred.GetNetworkCredential().Password -RunLevel Highest
$report = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -File `"$ps`" -Level all -Action SecurityReport -Force"
Register-ScheduledTask -TaskName 'Tomcat-Security-Report' -Action $report -Trigger (New-ScheduledTaskTrigger -Weekly -DaysOfWeek Sunday -At 07:00) -User $cred.UserName -Password $cred.GetNetworkCredential().Password -RunLevel Highest
```

## 6. Configuration, certificates, passwords

### 6.1 Change procedure

Edit only the master on the manager. Every Configure applies the whole master: whatever was deleted from it is removed from the hosts. In `D:\tomcat-manager\platform`:

1. Set the values once, in the window you use for the steps below:

   ```powershell
   $oneHost = ''   # REQUIRED: the host to change first, for example PRD-WEB01
   $change  = ''   # REQUIRED on change-controlled regions: the approved change number; leave empty elsewhere
   if (-not $oneHost) { throw 'Fill in the REQUIRED values at the top of this block first.' }
   ```

2. Check that every host is healthy, with no problems:

   ```powershell
   .\scripts\Invoke-Cluster.ps1 -Level all -Action Status
   ```

3. Edit the file, then check it:

   ```powershell
   $file = ''   # REQUIRED: the file you edited, for example .\servers\levels\web-prod\level.psd1
   if (-not $file) { throw 'Fill in the REQUIRED values at the top of this block first.' }
   if ($file -like '*.psd1') { Import-PowerShellDataFile $file | Out-Null } elseif ($file -like '*.xml') { [xml](Get-Content -Raw $file) | Out-Null }
   .\scripts\Test-PlatformConfig.ps1
   ```

4. Apply it to one host first:

   ```powershell
   .\scripts\Invoke-Cluster.ps1 -Level all -Action Configure -OnlyHosts $oneHost -ChangeRef $change
   ```

5. Then to all hosts (the host of step 4 is rebuilt again, with no change):

   ```powershell
   .\scripts\Invoke-Cluster.ps1 -Level all -Action Configure -ChangeRef $change
   ```

6. Check again: drift 0, every host healthy:

   ```powershell
   .\scripts\Invoke-Cluster.ps1 -Level all -Action Status
   ```

`-Level all` means every cluster of this manager. To limit a step to one cluster, put its name instead of `all`, for example `-Level web-prod`.

Before you confirm, read the `Changes this run applies` list: every master file that differs from the hosts, with the changed lines. If it shows more than your change, cancel. On each host Configure syncs, drains, stops, backs up, rebuilds the configuration, starts, checks health and re-enables; if the build or health check fails, the previous configuration is restored and the run stops. Every change is recorded on the manager (`logs\change-log.csv`) and on the host (`logs\changes\`).

### 6.2 Resources (JDBC, JMS)

In `servers\levels\<cluster>\global-resources.xml` (examples in the file). Passwords are written as names only: `password="${TC_JDBC_<POOL>_PASSWORD}"`; set the value (6.4) before Configure. Driver jars go in `servers\master\lib` (or the cluster's own `lib`).

### 6.3 Certificates

- **Trust store.** Every instance trusts the public CAs of its JDK (`lib\security\cacerts`, kept current by Java patches; or the site's own `truststore.p12` in the master or cluster folder, password `TC_TRUSTSTORE_PASSWORD`) plus every `.cer`, `.crt`, `.pem` or `.der` in `servers\master\trusted-certs` and the cluster's `trusted-certs`. To trust a private CA or a self-signed service, add its certificate there and Configure. A run that would remove a trusted certificate is blocked; if the removal is intended, run again with `-RemoveTrust` and the file name without extension (the BLOCKED message prints the exact command, for example `-RemoveTrust old-root-ca`).
- **HTTPS certificate.** Instances with `HttpsPort` use, in order: `servers\levels\<cluster>\keystore-<host>.p12`, then `keystore.p12` in the cluster or master folder (CA-issued, with private key, password `TC_KEYSTORE_PASSWORD`); otherwise a self-signed certificate created on the host. On a ChangeControl region a self-signed certificate needs `SelfSignedCertificate = $true` in `level.psd1`. Keystores are never committed (`.gitignore`).
- **JMX over TLS.** Any non-empty `JmxAllowedFrom` requires `JmxSsl = $true`; `Initialize-Platform.ps1` enables it automatically when APM addresses are provided. Every instance in the level must have `HttpsPort`, because JMX uses that instance certificate. APM clients must trust the certificate and support TLS for both the JMX connection and RMI registry.

### 6.4 Passwords

Repository configuration holds password names such as `${TC_JDBC_ORDERS_PASSWORD}`, not their values. Values are set in each host's Tomcat service environment, readable only by Administrators, SYSTEM and the service account. The JMX authentication password also has an ACL-restricted password file; the JMX TLS keystore and optional truststore passwords are present in Procrun JVM options and can be read by authenticated JMX clients through JVM runtime properties. See [SECURITY.md](../../SECURITY.md) for the known risk and compensating network restrictions.

| Name | Value | Applied by |
|---|---|---|
| `TC_JDBC_<POOL>_PASSWORD` | Database password, one per pool in `global-resources.xml` | Restart or Configure |
| `TC_KEYSTORE_PASSWORD` | Password of the HTTPS keystore (instances with `HttpsPort`) | Configure |
| `TC_AJP_SECRET` | AJP secret, same value as in the web server configuration (instances with `AjpPort`) | Restart or Configure |
| `TC_MANAGER_PASSWORD` | Tomcat Manager app user `admin` | Restart or Configure |
| `TC_TRUSTSTORE_PASSWORD` | Password of the trust store the platform builds; asked only when there are `trusted-certs` files or a site `truststore.p12` (then it is that file's password) | Configure |
| `TC_JMX_PASSWORD` | JMX user `admin` (no spaces) | Configure |

```powershell
$name    = ''   # REQUIRED: the password name, for example TC_JDBC_ORDERS_PASSWORD
$change  = ''   # REQUIRED on change-controlled regions: the approved change number; leave empty elsewhere
if (-not $name) { throw 'Fill in the REQUIRED values at the top of this block first.' }
.\scripts\Invoke-Cluster.ps1 -Level all -Action SetSecret -Name $name -ChangeRef $change
```

sets one password from the manager (hidden prompt; values are not printed to logs) on every host of the clusters that use that name: a database password reaches only the cluster whose `global-resources.xml` names it, `TC_MANAGER_PASSWORD` every cluster. Hosts without Tomcat yet are left out (Install copies the passwords to them), unreachable hosts are skipped. The result prints the Restart or Configure command that applies it. On one host, in `<HostRoot>\platform`, `Set-TomcatSecret.ps1` does the same locally, for every cluster of the host:

| Command | Does |
|---|---|
| `.\scripts\Set-TomcatSecret.ps1` | Lists the names the clusters need and whether each is set (values never shown) |
| `.\scripts\Set-TomcatSecret.ps1 -SetMissing` | Asks for every name not set yet (and the service account password for the logon) |
| `.\scripts\Set-TomcatSecret.ps1 -Name TC_JDBC_ORDERS_PASSWORD` | Sets or changes one password (use your password name) |

Then Restart or Configure, as in the table. The values are not encrypted at rest; a password vault integration would close that (the security report shows it as WARN).

### 6.5 E-mail notification

`servers\master\notify.psd1`: SMTP relay (no authentication), sender, recipients, `Enabled`. A cluster adds its own team with `NotifyTo = @('team@example.com')` in `level.psd1`. Manager runs send one mail per run; local runs on a host send one per host. A mail failure never stops a change.

## 7. Deploy and roll back applications

The app name is the WAR name without `.war`, and its URL path: `order.war` is served at `/order`. Each deploy restarts the app's instance, one host at a time; with a `Frontend` other than `None` that instance is drained first (on every stop Tomcat also lets open requests finish), and every compiled JSP of the previous release is removed. Tomcat starts only declared apps (`conf\apps.list`); never copy a WAR into `webapps` by hand.

### 7.1 Deploy

In `<ManagerRoot>\platform` on the manager:

```powershell
$app     = ''   # REQUIRED: the application name = the WAR name without .war (served at /<name>), for example order
$source  = ''   # REQUIRED: the new WAR, for example \\build-server\releases\order-1.4.0.war
$change  = ''   # REQUIRED on change-controlled regions: the approved change number; leave empty elsewhere
if (-not $app -or -not $source) { throw 'Fill in the REQUIRED values at the top of this block first.' }
$artifacts = Join-Path (Split-Path (Get-Location).Path) 'artifacts'
New-Item -ItemType Directory -Force -Path $artifacts | Out-Null
Copy-Item $source $artifacts -Force
$war = Join-Path $artifacts (Split-Path $source -Leaf)
.\scripts\Invoke-Cluster.ps1 -Level all -Action Deploy -App $app -ArtifactPath $war -ExpectedSha256 (Get-FileHash -Algorithm SHA256 $war).Hash -ChangeRef $change
```
The manager finds the cluster(s) of the app: where it is declared (`apps.psd1`) or already deployed. A new app on a manager with one cluster goes to that cluster; with several clusters, the first deploy of a new app is BLOCKED with the command to run, naming the cluster (`-Level` and the cluster name instead of `all`).

The manager copies the WAR to every host and pre-checks every host, then deploys host by host and stops at the first failure. On each host: keep the current WAR as a release (newest 5 kept in `app-releases`), drain, stop, put the new WAR in place, start, wait for Tomcat to report the app started, check health, re-enable. A failure puts the previous WAR back. A host that already runs exactly this WAR (same SHA256) is skipped; `-Redeploy` deploys anyway.

- First deploy on a cluster with several instances: add `-Instance` and the instance name, for example `-Instance app`.
- Active-passive clusters: the standby only receives the WAR (no restart); the active host restarts. Deploy outside job windows.
- Canary: add `-OnlyHosts` and the host, for example `-OnlyHosts PRD-WEB01`; Status shows a note until the rest of the cluster gets the same WAR (run Deploy again without `-OnlyHosts`), or a problem after `-CanaryMaxDays` (default 7).

### 7.2 Roll back

```powershell
$app     = ''   # REQUIRED: the application to roll back, for example order
$change  = ''   # REQUIRED on change-controlled regions: the approved change number; leave empty elsewhere
if (-not $app) { throw 'Fill in the REQUIRED values at the top of this block first.' }
.\scripts\Invoke-Cluster.ps1 -Level all -Action AppRollback -App $app -ChangeRef $change
```

Only the cluster(s) that run the app are rolled back. Add `-OnlyHosts` and a host name (for example `-OnlyHosts PRD-WEB01`) to roll back one host only. Each run goes one release further back, up to the 5 kept.

### 7.2a Remove an application

```powershell
$app     = ''   # REQUIRED: the application to remove, for example order
$change  = ''   # REQUIRED on change-controlled regions: the approved change number; leave empty elsewhere
if (-not $app) { throw 'Fill in the REQUIRED values at the top of this block first.' }
.\scripts\Invoke-Cluster.ps1 -Level all -Action Undeploy -App $app -ChangeRef $change
```

On each host of the app's cluster, one at a time: drain, stop, undeclare the app, delete its WAR, unpacked folder and compiled JSPs, start, health check, re-enable. The last WAR stays in `app-releases` on each host (for example `D:\tomcat\app-releases\order`), so the app can be deployed again from there. If the instance does not come back healthy without the app, the app is put back. If the app is listed in the cluster's `apps.psd1`, remove it there too (the result reminds you). Running it again when the app is already gone changes nothing (`RESULT: OK`). Never delete a WAR from `webapps` by hand: Status reports it.

### 7.3 Per-app settings (`apps.psd1`)

Optional, in the cluster folder: `@{ Name = 'order'; Instance = 'app'; HealthPath = '/order/actuator/health' }` gives an app its own health URL, or fixes its instance. Without it, the instance `HealthPath` is checked after Tomcat reports the app started.

### 7.4 Without the manager

Copy the WAR to the host, then on the host, in `<HostRoot>\platform` (add `-Rollback` instead of `-WarPath` to roll back). Log: `D:\tomcat\logs\deploy-*.log`.

```powershell
$app     = ''   # REQUIRED: the application name = the WAR name without .war, for example order
$war     = ''   # REQUIRED: the WAR on this host, for example C:\install\order.war
if (-not $app -or -not $war) { throw 'Fill in the REQUIRED values at the top of this block first.' }
.\scripts\Deploy-App.ps1 -App $app -WarPath $war
```

The cluster is the one of this host (on a host in several clusters: the one that runs the app; for a new app there, add `-Level` and the cluster name).

## 8. Restart and patching

Set the change number once, in `<ManagerRoot>\platform` on the manager. Every command below acts on all clusters of this manager (`-Level all`), host by host; to limit one to a cluster, put its name instead of `all`, for example `-Level web-prod`.

```powershell
$change  = ''   # REQUIRED on change-controlled regions: the approved change number; leave empty elsewhere
```

**Restart** every instance, host by host, with drain and health check:

```powershell
.\scripts\Invoke-Cluster.ps1 -Level all -Action Restart -ChangeRef $change
```

**Patch Tomcat.** The manager copies and checks the zip on every host, pre-checks every host, then patches host by host:

```powershell
$version = ''   # REQUIRED: the new Tomcat version, for example 11.0.31
$source  = ''   # REQUIRED: the Tomcat Windows zip, for example \\repository\software\apache-tomcat-11.0.31-windows-x64.zip
if (-not $version -or -not $source) { throw 'Fill in the REQUIRED values at the top of this block first.' }
$artifacts = Join-Path (Split-Path (Get-Location).Path) 'artifacts'
New-Item -ItemType Directory -Force -Path $artifacts | Out-Null
Copy-Item $source $artifacts -Force
$zip = Join-Path $artifacts (Split-Path $source -Leaf)
.\scripts\Invoke-Cluster.ps1 -Level all -Action Patch -Version $version -ArtifactPath $zip -ExpectedSha256 (Get-FileHash -Algorithm SHA256 $zip).Hash -ChangeRef $change
```

**Roll back** to the previous Tomcat version, only if needed:

```powershell
$previous = ''   # REQUIRED: the version to go back to, as shown by Status before the patch, for example 11.0.30
if (-not $previous) { throw 'Fill in the REQUIRED values at the top of this block first.' }
.\scripts\Invoke-Cluster.ps1 -Level all -Action Rollback -Version $previous -ChangeRef $change
```

The patch extracts the new version into `versions`, drains, stops, switches the `current` junction, starts, checks health and re-enables; on failure it switches back. Report: `D:\tomcat\logs\reports\patch-*.txt`, history `patch-history.csv`.

**JDK.** If the JDK is updated in place by Windows patching, reboot hosts one at a time and check the `Java` column of Status. For a JDK in a new folder, on each host, in `<HostRoot>\platform`:

```powershell
$javaHome  = ''   # REQUIRED: the new JDK folder (the one that contains bin\java.exe), for example D:\tomcat\java\jdk-21.0.6+7
$change    = ''   # REQUIRED on change-controlled regions: the approved change number; leave empty elsewhere
if (-not $javaHome) { throw 'Fill in the REQUIRED values at the top of this block first.' }
.\scripts\Patch-Java.ps1 -JavaHome $javaHome -ChangeRef $change -PreCheckOnly
.\scripts\Patch-Java.ps1 -JavaHome $javaHome -ChangeRef $change
```

The cluster is the one of this host (a host in several clusters asks for `-Level` and the cluster name). Add `-Rollback` to go back. It moves every service and the machine `JAVA_HOME` with drain, health check and automatic restore; `-Rollback` returns the services to the previous JDK and `JAVA_HOME` to its value before the switch.

**Manual Tomcat rollback** (only if a script cannot): stop the services, point `D:\tomcat\current` back at the previous folder in `versions`, start the services, check health.

## 9. Monitoring and logs

### 9.1 Status

`Invoke-Cluster.ps1 -Level all -Action Status` (read-only): reachability, configuration drift against the master, Tomcat and Java versions, service health and ports, apps and canaries, changes made on a host outside the manager, stuck runs. Exit code 1 on any problem; the result also goes to `D:\tomcat-manager\logs\status-*.csv`.

### 9.2 Security report

`Invoke-Cluster.ps1 -Level all -Action SecurityReport` runs `Test-TomcatSecurity.ps1` on every host: one row per control (PASS, WARN, FAIL, INFO) with the PCI DSS v4 requirement it supports, as HTML and CSV in `D:\tomcat-manager\logs`, e-mailed. On one host: `.\scripts\Test-TomcatSecurity.ps1 -Email`.

### 9.3 Logs

| Where | What |
|---|---|
| Manager `logs\cluster-<action>-<run>.log` | Every manager run; ends with a `RESULT:` block (SUCCESS, OK, BLOCKED, CANCELLED, PROBLEMS, FAILED) and the next step |
| Manager `logs\cluster-history.csv`, `change-log.csv` | One row per host and run; one row per changed file |
| Host `logs\change-history.csv` | Every change on the host, by the manager or local |
| Host `logs\config-*.log`, `deploy-*.log`, `patch-*.log`, `restart-*.log` | Per operation |
| Host `<instance>\logs` | Tomcat logs, access logs, GC log |

Logs older than 7 days are zipped by the scheduled task `Tomcat-Archive-Logs` that the installer registers on every host (`Archive-TomcatLogs.ps1`, one task for all clusters on the host). `Test-TomcatLoad.ps1` runs a load test against one instance; it refuses a ChangeControl region unless `-AllowProduction` is given.

## 10. Rules

- Do not cancel a running Deploy or Configure: a failed host restores itself only when the run finishes.
- Run `Invoke-Cluster.ps1` only on the manager, from its master copy, elevated.
- Every run ends with a `RESULT:` block and the next step; read it before the next command.
- Back up the manager's `servers` folder (for example to a private git repository) after every change: it is your configuration. The manager also copies the master to `master-backups` before every change run.

## 11. Troubleshooting

| Symptom | Cause and fix |
|---|---|
| `RESULT: BLOCKED` with a list of configuration problems | `Test-PlatformConfig.ps1` found them (3.5). Fix each line; nothing was changed |
| `BLOCKED: <host>: ... health ...` before a change | A host is unhealthy. Fix it, or run with `-OnlyHosts` on the healthy hosts, or `-AllowUnhealthy` |
| `SKIPPED: <host> ...: unreachable` or `Tomcat not installed yet`, then `RESULT: PROBLEMS` | The change ran on the other hosts only. Make the host reachable or install it (4), then run the command printed after `Then finish them with:` |
| A service does not start; error 1069 or `Likely cause: ... Log on as a service` | The service account lacks the right on the host. Where a domain GPO sets "Log on as a service", add the account (or a group holding it) to that GPO; Configure grants it locally otherwise |
| A service does not start, no error in `catalina.*.log` | Not enough memory (`sizing.psd1`: `MaxHeapMb`, `OsReserveMb`); see `<instance>\logs\*stderr*.log` |
| `Failed to commit memory (1455)` or `Failed to allocate initial Java heap` | The heap does not fit in RAM + paging file beside everything else on the host. Set `MaxHeapMb` in `sizing.psd1` (for example 2048 or 4096) and run Configure, or enlarge the paging file. The installer warns about this before building |
| `Windows says (event 7038) ... user name or password is incorrect` | The service account password set on the service is wrong. Run Install again (it checks the password against the domain) or set it in services.msc (Log On tab), then Restart. Too many retries can lock the account |
| `... JMX port 18180 is in use ... by httpd` (or any port) | Another program holds the port, even without listening. Choose another port for the instance in `level.psd1`, then Install or Configure |
| Security report: `No other firewall rule opens the Tomcat ports` FAIL | A program or "all ports" rule (often from a GPO or an installer) lets the network reach Tomcat; the platform's allow-lists have no effect. Have the server team disable it or limit it |
| `Java NN is not a long-term-support release` | Move every host of the cluster to the same Java 21 (or 25) build with `Patch-Java.ps1` (8) |
| `TC_... not set` or `does not open` | Set the password (6.4), then run again |
| Status: `config drift` | The host differs from the master: Sync, or Configure when the change is intended |
| Status: `JDK version mismatch` | A host runs another JDK: `Patch-Java.ps1` on that host (8) |
| Requests fail during a change | The drain is not working: check `Frontend` and the web tier settings, and that every `StatusUrls` entry answers from each Tomcat host ([web-tier/README.md](../../web-tier/README.md), checklist) |
| The drain page or health check is unreachable | Network firewall between the Tomcat hosts and the web servers; `HttpAllowedFrom` / `AjpAllowedFrom` |

Every run writes a log with the full detail (9.3). When you report a problem, include the `RESULT` block and the lines before it, without passwords, host names or addresses.

## 12. Upgrade to a new release

1. Read `CHANGELOG.md` from your version to the new one: new settings, changed defaults, upgrade notes.
2. On a test manager first: copy the scripts and docs without touching your configuration (the `robocopy` block in 5.1), and sign them if your policy is `AllSigned` (5.2).
3. Compare the release's `servers\master` files with yours (for example `server.xml.tpl`) and copy the changes you want by hand.
4. `.\scripts\Test-PlatformConfig.ps1`, then `Status`, then `Configure` one host (`-OnlyHosts`), then the rest of the cluster (6.1).
5. Repeat on each manager.

# Getting started: build your first environment, step by step

This walkthrough builds a working environment from nothing: one deployment manager and one or more Tomcat hosts, with one cluster and a test application. Follow the steps in order; each one says **where** to run it, **what** to run, **what you should see**, and **what to do if you do not**. Nothing is left implied.

For a first test, the manager and the Tomcat host can be the same server. Allow about 45 minutes.

**How to run the commands**

- Open **Windows PowerShell 5.1 as Administrator** (Start menu, right-click *Windows PowerShell*, *Run as administrator*). Not PowerShell 7, not the ISE.
- Run **one code block at a time**, and read the result before the next block. Never paste several blocks at once.
- Every block that needs your values starts with lines like `$tomcatZip = ''   # REQUIRED: ...`. Type your value between the quotes (from the worksheet in step 0), then run the whole block. A block run with an empty REQUIRED value stops with `Fill in the REQUIRED values at the top of this block first.` and changes nothing. Never type a value with `<` `>` around it.

---

## Step 0. Plan: fill in this worksheet

Write your values down before you start; every later step uses them.

| Item | Example | Your value |
|---|---|---|
| Deployment manager computer name | `APP-MGR01` | |
| Tomcat host computer name(s) | `APP-WEB01` (can be the manager itself for a test) | |
| HostRoot: Tomcat folder on every host | `D:\tomcat` | |
| ManagerRoot: folder on the manager; the package goes in here and **everything is run from `<ManagerRoot>\platform`** | `D:\tomcat-manager` | |
| Region (environment) name | `test` | |
| Cluster name | `web-test` | |
| Instance name and HTTP port | `app`, `18080` | |
| Service account the Tomcat service runs as | `NT AUTHORITY\LocalService` for a test; a domain account or gMSA later | |

Rules for the values:

- **HostRoot and ManagerRoot can be any folders you choose** (for example `E:\tomcat` and `E:\tomcat-manager123`), with three rules: a full path on a local drive (not a drive root like `E:\`, not a network share); **new, empty folders used only by the platform** (the manager limits ManagerRoot to Administrators, and refuses a folder that holds anything other than the release's own files); and different from each other, not inside each other. On a server that already has Tomcat (or anything else) in a folder, choose another folder: the platform must never share a folder with an existing installation. The installer refuses a HostRoot that another Windows service runs from.
- Names (region, cluster, instance): lower-case letters, digits and `-`.
- The setup offers the ports below for each instance. They must be free on every host:

  | Port | Default | Purpose |
  |---|---|---|
  | HTTP | 18080 | Applications, health check |
  | HTTPS | HTTP + 400 (18480) | Optional; enter 0 for none |
  | JMX | HTTP + 100 (18180) | Monitoring (password protected) |
  | AJP | HTTP + 10 (18090) | Only with a mod_jk web server |

---

## Step 1. Check every server

**Where:** on the manager and on every Tomcat host.

```powershell
$PSVersionTable.PSVersion.ToString()
([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole('Administrators')
Get-ExecutionPolicy -List
```

**Expected:** `5.1.x`; `True`; and no `AllSigned` for `MachinePolicy` or `UserPolicy`.
**If not:** use Windows PowerShell 5.1 (`powershell.exe`); open it with *Run as administrator*; if a policy is `AllSigned`, you will sign the scripts in step 3 (keep going).

**On every Tomcat host**, check that your ports are free (replace with your ports). This opens each port for a moment, which also finds a port held by an outgoing connection, not only by a listener:

```powershell
foreach ($port in 18080, 18480, 18180) {
    try { $l = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Any, $port); $l.Start(); $l.Stop(); "$port free" }
    catch { "$port IN USE: $(@(Get-NetTCPConnection -LocalPort $port -ErrorAction SilentlyContinue | ForEach-Object { "$((Get-Process -Id $_.OwningProcess).Name) ($($_.State))" } | Select-Object -Unique) -join ', ')" }
}
```

**Expected:** `free` for every port. **If not:** a port is in use; choose other ports in step 4. (The installer checks this again and stops with the same message.)

---

## Step 2. Get a JDK for the Tomcat hosts

Tomcat 11 needs Java 17 or later on every Tomcat host. Choose one way:

- **Recommended: a JDK zip, nothing to install.** Download a JDK 17 or later as a **zip for Windows x64** (for example Eclipse Temurin 21 from https://adoptium.net: *Other platforms and versions*, Windows, x64, JDK, `.zip`; or your organisation's approved JDK zip). In step 8 the manager copies it to every host: it is extracted into `<HostRoot>\java` and used only by the Tomcat services. The server's own `JAVA_HOME` and other Java installations are not touched.
- For a JDK zip, also obtain its SHA-256 from the publisher's authenticated release metadata or your approved artifact manifest. Verify the archive against that value before using it in step 8.
- **Or a JDK already installed on the host**, with `JAVA_HOME` set machine-wide to it. Check it on each host:

  ```powershell
  & "$env:JAVA_HOME\bin\java.exe" -version
  ```

  **Expected:** `version "17..."` or later. If `JAVA_HOME` is empty, wrong, or an older Java, use the zip instead.

---
## Step 3. Put the platform on the manager

**Where:** on the manager.

There is one folder to work in: `<ManagerRoot>\platform`. You put the package there once; the setup writes your configuration into it, and every later command runs from it. The download location does not matter.

1. No GitHub release is published yet. To try the unreleased v0.1.0 candidate, clone its branch with `git clone --branch release/v0.1.0 https://github.com/RuntimeThinker/tomcatops.git` and use the resulting folder. This candidate has not completed Windows validation and is not a supported production release. For a future published release, download its `Source code (zip)` from the [GitHub Releases page](https://github.com/RuntimeThinker/tomcatops/releases). The repository contains a folder named `platform`.
2. Copy that `platform` folder into your ManagerRoot (copying the whole extracted release there is fine too: the repository's other files may stay next to `platform`), unblock it (Windows marks downloaded files and would refuse to run them) and check it:

```powershell
$managerRoot = ''   # REQUIRED: your ManagerRoot (worksheet), for example D:\tomcat-manager
$release     = ''   # REQUIRED: the cloned repository folder containing 'platform', for example C:\src\tomcatops
if (-not $managerRoot -or -not $release) { throw 'Fill in the REQUIRED values at the top of this block first.' }
New-Item -ItemType Directory -Force -Path $managerRoot | Out-Null
Copy-Item "$release\platform" $managerRoot -Recurse
Get-ChildItem "$managerRoot\platform" -Recurse -File | Unblock-File
Test-Path "$managerRoot\platform\scripts\Initialize-Platform.ps1"
```

**Expected:** `True`. You can delete the downloaded release now.

**Only if step 1 showed `AllSigned`:** sign the scripts in `<ManagerRoot>\platform\scripts` with your code-signing certificate (guide section 5.2) before step 4.

**Tomcat.** From https://tomcat.apache.org/download-11.cgi download the **Windows zip** (`apache-tomcat-11.0.x-windows-x64.zip`: not the installer, not the plain zip) and its **sha512** file. Keep it on the manager: step 8 copies it to every host. Check it now:

```powershell
$zip = ''   # REQUIRED: the downloaded Tomcat zip (its .sha512 file next to it), for example C:\Users\me\Downloads\apache-tomcat-11.0.30-windows-x64.zip
if (-not $zip) { throw 'Fill in the REQUIRED values at the top of this block first.' }
((Get-Content "$zip.sha512") -split '\s+')[0] -eq (Get-FileHash $zip -Algorithm SHA512).Hash
```

**Expected:** `True`. **If not:** download both files again. After this publisher checksum check, obtain the zip's SHA-256 for step 8 from your approved artifact manifest (or calculate it locally only after this check succeeds and preserve this verified artifact unchanged).

---

## Step 4. Create your configuration

**Where:** on the manager, in `<ManagerRoot>\platform`.

```powershell
$managerRoot = ''   # REQUIRED: your ManagerRoot, for example D:\tomcat-manager
if (-not $managerRoot) { throw 'Fill in the REQUIRED values at the top of this block first.' }
cd "$managerRoot\platform"
.\scripts\Initialize-Platform.ps1
```
The setup asks its questions in six groups. Use your worksheet; press Enter to accept a value in `[brackets]`.

| Question | Answer for a first test |
|---|---|
| 1. Tomcat root on every Tomcat host | Your HostRoot |
| Root on the deployment manager(s) | Enter: it offers the folder you are in (your ManagerRoot) |
| AD group with read-only access | Enter (none) |
| 2. Region names | Your region, for example `test` |
| Is it under change control | `n` for a test region (`y` for production: every change then needs a change number) |
| 3. Computer name of the manager | Your manager name (Enter accepts this computer) |
| 4. Send e-mail notifications | `n` (you can add it later, guide 6.5) |
| 5. Monitoring addresses, APM addresses | Enter, Enter (none) |
| 6. Cluster name | Your cluster name |
| Service account | `NT AUTHORITY\LocalService` for a test |
| Tomcat host computer names | Your host name(s), comma-separated |
| Front end | `None` for a first test (see [web-tier/README.md](../../web-tier/README.md) to add a web server later) |
| Instance names | `app` |
| HTTP, HTTPS, JMX ports, max threads | Enter to accept, or your free ports from step 1 (HTTPS `0` for none) |
| Next cluster name | Enter to finish |
| Write this configuration? | `yes` |

Providing APM addresses enables JMX over TLS. Each instance must have an HTTPS port so it has a certificate, and APM clients must trust that certificate and support TLS for the RMI registry.

**Expected:** `RESULT: SUCCESS - configuration written`, with "This folder is already the master ... nothing to copy". Your answers are also saved in `<ManagerRoot>\site-answers.psd1`.

**If you see `RESULT: BLOCKED`:** the list says what is wrong (for example a port used twice). Open `site-answers.psd1`, correct it, and run the setup with your file:

```powershell
.\scripts\Initialize-Platform.ps1 -AnswerFile ..\site-answers.psd1
```

**If you see "This platform is already configured":** the configuration was already written by an earlier run; continue with the next block. Run the setup only once.

Check the configuration:

```powershell
.\scripts\Test-PlatformConfig.ps1
```

**Expected:** `RESULT: OK - configuration is valid`.

---

## Step 5. Second manager only

Skip this step if you have one manager (the usual case): `<ManagerRoot>\platform` is already your **master**, and every manager command runs there.

If step 4 listed a second manager (for example one for production), copy the configured `<ManagerRoot>\platform` folder to that server (any folder), and run there, from that folder:

```powershell
.\scripts\Initialize-Platform.ps1 -InstallManager
```

It installs the folder as that server's `<ManagerRoot>\platform`, keeping only the clusters of its regions. **Expected:** `RESULT: SUCCESS - master installed at <ManagerRoot>\platform`.

---
## Step 6. Allow the manager to reach every host

**Where:** on every Tomcat host first, then on the manager.

On every Tomcat host (if it is also the manager, run it there too):

```powershell
Enable-PSRemoting -Force
```

On the manager, in `<ManagerRoot>\platform`, check every host of your configuration:

```powershell
$root = (Import-PowerShellDataFile .\servers\master\settings.psd1).HostRoot
foreach ($h in @(Get-ChildItem .\servers\levels\*\level.psd1 | ForEach-Object { (Import-PowerShellDataFile $_.FullName).Servers } | Select-Object -Unique)) {
    [pscustomobject]@{ Host = $h; WinRM = [bool](Test-WSMan $h -ErrorAction SilentlyContinue); Share = (Test-Path "\\$h\$($root.Substring(0, 1))`$\"); Remote = (Invoke-Command -ComputerName $h -ScriptBlock { $env:COMPUTERNAME } -ErrorAction SilentlyContinue) }
}
```

**Expected:** one line per host with `WinRM` and `Share` `True` and `Remote` showing the host name.
**If not:** see guide section 5.3 (WinRM TCP 5985 and SMB TCP 445 must be open from the manager; your account must be an administrator on the host).

---

## Step 7. Copy the platform to the hosts (Sync)

**Where:** on the manager, in `<ManagerRoot>\platform`:

```powershell
.\scripts\Invoke-Cluster.ps1 -Level all -Action Sync
```

Type `yes` when asked.

**Expected:** `RESULT: SUCCESS - Sync on <clusters> completed on all hosts`. Every host now has `<HostRoot>\platform`.

**About `-Level` on the manager.** Every manager command says which clusters it acts on: `-Level all` (every cluster of this manager, used in this guide), or a cluster name to limit it, for example `-Level web-test` (or several: `-Level web-test,jobs-test`). Deploy finds the cluster of an app by itself, and a password goes only to the clusters that use it. The one exception is removing a cluster (step 12), which always names it.

---

## Step 8. Install Tomcat on every host, from the manager

**Where:** on the manager, in `<ManagerRoot>\platform`. One command installs every host of the cluster that does not have Tomcat yet; you do not log on to the hosts. Hosts that are already installed are left alone, so the same command is safe to run again (for example after adding a host).

For each host, one at a time, the manager:

1. copies the platform folder (Sync), the Tomcat zip of step 3 and the JDK zip of step 2 to the host;
2. puts Tomcat and the JDK in place and registers the Windows service;
3. sets the passwords in the service and the service logon;
4. builds the configuration, starts Tomcat, checks its health and, with a web server in front, enables the host there.

The zips stay on the manager. If you use an installed JDK instead (step 2), leave `$jdkZip` empty.

```powershell
$tomcatZip = ''   # REQUIRED: the Tomcat Windows zip of step 3 on this manager, for example C:\Users\me\Downloads\apache-tomcat-11.0.30-windows-x64.zip
$tomcatSha256 = '' # REQUIRED: SHA-256 of the publisher-verified zip or from an approved artifact manifest
$jdkZip    = ''   # OPTIONAL: the JDK zip of step 2 on this manager, for example C:\Users\me\Downloads\OpenJDK21U-jdk_x64_windows_hotspot_21.0.5_11.zip; empty = the JDK installed on the hosts
$jdkSha256 = ''   # REQUIRED when $jdkZip is filled in: verified publisher SHA-256 or approved artifact manifest value
$change    = ''   # REQUIRED on change-controlled regions: the approved change number; leave empty elsewhere
if (-not $tomcatZip -or -not $tomcatSha256 -or ($jdkZip -and -not $jdkSha256)) { throw 'Fill in the REQUIRED values at the top of this block first.' }
.\scripts\Invoke-Cluster.ps1 -Level all -Action Install -ArtifactPath $tomcatZip -ExpectedSha256 $tomcatSha256 -JdkZip $jdkZip -ExpectedJdkSha256 $jdkSha256 -ChangeRef $change
```

`-Level all` installs every cluster of this manager at once, which is what a first build needs; hosts that are already installed are never touched. To install one cluster only, replace `all` with its name, for example `-Level web-test`.

Before you confirm, the manager lists the hosts it will install and where the passwords come from. Type `yes` (on a change-controlled region: `all`, or the cluster name).

**Passwords.** If a host of the cluster is already installed, the manager copies the passwords from it, so every host has the same values (the AJP secret must match the web servers). For the first host of a cluster there is nothing to copy: the manager asks each password once, hidden and typed twice, and sets the same value on every host. Choose new, strong values and keep them in your password manager. Credential values are kept in protected host-local settings; the JMX authentication password also uses an ACL-restricted file. See [SECURITY.md](../../SECURITY.md) for the known JMX TLS password visibility risk.

| Name asked | What it is |
|---|---|
| `TC_MANAGER_PASSWORD` | Password of the Tomcat Manager web app user `admin` |
| `TC_JMX_PASSWORD` | Password of the monitoring (JMX) user `admin`; no spaces |
| `TC_KEYSTORE_PASSWORD` | Only with an HTTPS port: password of the HTTPS certificate store |
| `TC_AJP_SECRET` | Only with an AJP port: the secret shared with the web server |
| `TC_JDBC_..._PASSWORD` | Only if `global-resources.xml` has database pools |
| Password of the service account | Only for a domain account (not `NT AUTHORITY\...` or a gMSA ending in `$`): its Windows password, to set the service logon; asked on every Install run, never stored |

**Expected:** `RESULT: SUCCESS - Install on <your clusters> completed on all hosts` (for example `Install on web-test completed on all hosts`), with the next steps (the applications to deploy on the new hosts, if the cluster already has some).
**If a host is unreachable:** it is listed as `SKIPPED`, the others are installed, and the result shows the command that finishes it.
**If a service does not start:** the `Next:` line quotes the reason Windows gives, for example `The user name or password is incorrect` (the service account password: Install checks it against the domain before any change, so this is rare). A `WARNING` before the confirmation that a domain GPO sets "Log on as a service" without your account means the right the installer grants can be removed at the next policy refresh; if the service later stops starting, have the account added to that GPO.
**If you see `RESULT: FAILED`:** the `Next:` line has the host's reason, for example `No JDK 17 or later found` (give `$jdkZip`). Fix it and run the same block again: running hosts are skipped, and a host that was built but did not start is finished. The full installer log is on the host, in `<HostRoot>\platform\scripts\logs\installer\`.

---

## Step 9. Only without a manager: install one host by hand

Skip this step if step 8 succeeded. It is the same installation, typed on the host itself (for example when the manager cannot reach it yet). **It installs only the computer you type it on.**

On the host, in `<HostRoot>\platform` (step 7, or a copy of the configured `platform` folder), with the zips copied to the host:

```powershell
$hostRoot  = ''   # REQUIRED: your HostRoot (worksheet), for example D:\tomcat
$tomcatZip = ''   # REQUIRED: the Tomcat zip on this host, for example C:\install\apache-tomcat-11.0.30-windows-x64.zip
$tomcatSha256 = '' # REQUIRED: same publisher-verified SHA-256 used in step 8
$jdkZip    = ''   # OPTIONAL: the JDK zip on this host; empty = the installed JDK
$jdkSha256 = ''   # REQUIRED when $jdkZip is filled in: same verified SHA-256 used in step 8
if (-not $hostRoot -or -not $tomcatZip -or -not $tomcatSha256 -or ($jdkZip -and -not $jdkSha256)) { throw 'Fill in the REQUIRED values at the top of this block first.' }
cd "$hostRoot\platform"
.\scripts\New-TomcatInstance.ps1 -TomcatZip $tomcatZip -ExpectedSha256 $tomcatSha256 -JdkZip $jdkZip -ExpectedJdkSha256 $jdkSha256
```

**Expected:** `RESULT: STEP 1 OF 3 DONE`. Then set the passwords (asked twice each, hidden; use the same values as the cluster's other hosts) and build:

```powershell
.\scripts\Set-TomcatSecret.ps1 -SetMissing
.\scripts\New-TomcatInstance.ps1
```

**Expected:** `RESULT: SUCCESS - <cluster> installed on <host> (...; not started)`. Start it with the `Start-Service` command printed in the result, then check it from the manager (step 10).

**If a service does not start**, read the end of its log (guide section 11):

```powershell
$hostRoot = ''      # REQUIRED: your HostRoot, for example D:\tomcat
$instance = 'app'   # the instance name (step 4)
if (-not $hostRoot) { throw 'Fill in the REQUIRED values at the top of this block first.' }
Get-Content "$hostRoot\$instance\logs\catalina.*.log" -Tail 50
```

---
## Step 10. Check the whole environment from the manager

**Where:** on the manager, in `<ManagerRoot>\platform`.

```powershell
.\scripts\Invoke-Cluster.ps1 -Level all -Action Status
```

**Expected:** one line per host with the service `Running/200`, and `RESULT: OK`.
**If `PROBLEMS`:** the line says what (for example `config drift`: run Sync again).

---

## Step 11. Deploy a test application

**Where:** on the manager, in `<ManagerRoot>\platform`.

Create a one-page test application:

```powershell
$mroot = Split-Path (Get-Location).Path
New-Item -ItemType Directory -Force "$mroot\artifacts" | Out-Null
$war = "$mroot\artifacts\hello.war"
Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem
$zip = [IO.Compression.ZipFile]::Open($war, 'Create')
$entry = $zip.CreateEntry('index.jsp'); $w = New-Object IO.StreamWriter($entry.Open())
$w.Write('<%@ page contentType="text/plain" %>Hello from <%= java.net.InetAddress.getLocalHost().getHostName() %>'); $w.Close()
$zip.Dispose()
```

Deploy it:

```powershell
.\scripts\Invoke-Cluster.ps1 -Level all -Action Deploy -App hello -ArtifactPath "$(Split-Path (Get-Location).Path)\artifacts\hello.war"
```

With several clusters, the first deploy of a new app asks which cluster it goes to (the result shows the command, with the cluster name instead of `all`).

Type `yes` when asked. **Expected:** `RESULT: SUCCESS - Deploy hello on <cluster> completed on all hosts`.

**If a host has no Tomcat yet or is unreachable:** it is listed as `SKIPPED` before you type `yes`, the deploy runs on the other hosts, and the run ends with `RESULT: PROBLEMS` and the command that finishes the skipped host once it is installed (step 8). If no host of the cluster is available, the run is `BLOCKED` and nothing changes.

Open it from any host: `http://<host>:18080/hello/` shows `Hello from <host>`. (From another computer, its address must be allowed: `ManagerAccess.AllowedAddresses` in step 4, or a web server in front.)

**Your environment works.** From here on, use the [administrator guide](tomcat-platform-guide.md) for daily operations: deploy your real applications (7), change the configuration (6), restart and patch (8), add a web server or load balancer ([web-tier/README.md](../../web-tier/README.md)), and schedule Status and the security report (5.4).

---

## Step 12 (optional). Remove the test environment

**Where:** on the manager, in `<ManagerRoot>\platform`.

```powershell
$cluster = ''   # REQUIRED: the cluster to remove, for example web-test
if (-not $cluster) { throw 'Fill in the REQUIRED values at the top of this block first.' }
.\scripts\Invoke-Cluster.ps1 -Level $cluster -Action Decommission
```

Type the cluster name when asked. **Expected:** `RESULT: SUCCESS - Decommission on <cluster> completed on all hosts`. The services, firewall rules and Tomcat folders are removed from the hosts (only `<HostRoot>\logs` stays), and the cluster folder leaves the master. Then delete `<ManagerRoot>` if you no longer need it.

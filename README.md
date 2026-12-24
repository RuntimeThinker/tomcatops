# TomcatOps

**Simplifying Tomcat Operations.**

[![License: Apache 2.0](https://img.shields.io/badge/license-Apache%202.0-blue.svg)](LICENSE)
![Platform: Windows Server](https://img.shields.io/badge/platform-Windows%20Server%202019%2B-0078D6.svg)
![PowerShell 5.1](https://img.shields.io/badge/PowerShell-5.1-5391FE.svg)
![Apache Tomcat 11](https://img.shields.io/badge/Apache%20Tomcat-11-F8DC75.svg)

TomcatOps is an open-source, PowerShell-based platform for managing Apache Tomcat deployments, clusters, application patching, configuration updates, traffic draining, backup and rollback across Windows environments.

Written in Windows PowerShell 5.1, TomcatOps installs, configures, deploys, patches, restarts and decommissions Tomcat 11 clusters one server at a time, with web-tier draining, health checks and automatic rollback. It requires no agent or extra software on the servers. Site-specific configuration is created by guided setup and kept out of this repository.

## Architecture

The Windows deployment manager validates the master configuration, synchronizes platform files and artifacts to configured hosts over SMB/UNC, and runs host-side PowerShell operations over WinRM. Hosts are processed one at a time. When a cluster configures a `Frontend`, host-side operations use its corresponding drain and re-enable mechanism; the web tier is optional.

```mermaid
flowchart LR
    operator([Administrator / operations engineer])

    subgraph manager["Windows deployment manager"]
        master["Master configuration<br/>regions, clusters and app settings"]
        control["PowerShell management layer<br/>preflight validation and host-by-host orchestration"]
        artifacts["Local release artifacts<br/>WAR, Tomcat and JDK archives"]
        managerRecord["Manager logs, cluster history<br/>and master backups"]
        master -->|configuration input| control
        control --> managerRecord
    end

    subgraph hosts["Configured Windows Server hosts"]
        platformFiles["Synced platform files<br/>and staged artifacts"]
        hostScripts["Host-side PowerShell operations<br/>including local health checks"]
        tomcat["Tomcat instance(s)<br/>Windows services"]
        recovery["Per-host recovery data<br/>configuration backups, app releases and versions"]
        hostRecord["Host logs and<br/>change history"]
        platformFiles --> hostScripts
        hostScripts -->|configure, deploy, patch, restart, rollback| tomcat
        tomcat -->|health-check response| hostScripts
        hostScripts -->|save prior state| recovery
        recovery -.->|restore / rollback where supported| hostScripts
        hostScripts --> hostRecord
    end

    clients([Application clients])
    web["Optional web tier<br/>configured per cluster Frontend"]

    operator -->|Invoke-Cluster.ps1| control
    master -->|SMB / UNC master sync| platformFiles
    artifacts -->|SMB / UNC artifact copies| platformFiles
    control -->|WinRM / PowerShell remoting| hostScripts
    hostScripts -->|run result via WinRM| control
    hostScripts -.->|Frontend-aware traffic coordination| web
    clients -->|application traffic, when configured| web
    web -->|HTTP / HTTPS / AJP, as configured| tomcat
```

`Frontend` selects the optional web-tier behavior. `ModJk` and `ApacheProxy` use configured status endpoints; `HealthCheck` takes `/ping/lb.html` offline for the load balancer to detect; open-source nginx has no drain API and relies on graceful Tomcat stop and nginx retry. With `Frontend = 'None'`, web-tier draining is skipped. Health-check endpoints and traffic-drain behavior depend on the selected mode and configuration.

## Contents

- [Why](#why)
- [Architecture](#architecture)
- [Features](#features)
- [Supported environments](#supported-environments)
- [How it works](#how-it-works)
- [Quick start](#quick-start)
- [Everyday use](#everyday-use)
- [Documentation](#documentation)
- [Repository layout](#repository-layout)
- [Project status](#project-status)
- [Contributing](#contributing)
- [Support](SUPPORT.md)
- [Security](#security)
- [License](#license)

## Why

Running Tomcat on many Windows servers by hand is slow and error-prone. Every change touches each server, users see errors while a server restarts, and one mistake can leave a cluster half changed. TomcatOps turns each of these jobs into one command that is checked first, applied server by server without dropping user requests, verified, recorded and undone automatically when something fails.

## Features

- **One command per change** across a cluster: `Configure`, `Restart`, `Deploy`, `AppRollback`, `Patch`, `Rollback`, `SetSecret`, `Decommission`, plus read-only `Status` and `SecurityReport`.
- **No dropped requests.** Each server is taken out of the web tier, its open requests finish, it is changed and health-checked, and it is put back before the next server. On every stop Tomcat also closes its ports first and lets open requests finish.
- **Works with your web tier**: IHS, Apache httpd or IIS with mod_jk; Apache mod_proxy_balancer; nginx; any load balancer with a health check (IIS ARR, F5, HAProxy, nginx Plus, Kemp, cloud).
- **Safe by default.** The configuration is checked before every run; each host is backed up and restored automatically when a change or health check fails; change-controlled environments require a change number and a typed confirmation.
- **Guided setup** for a new site (`Initialize-Platform.ps1`, interactive or from an answers file), and `-AddCluster` to grow later. Several clusters can share a server.
- **Secure baseline**: TLS 1.2/1.3 only, per-instance firewall rules, locked-down folders and registry keys, and an HTML/CSV security report with PCI DSS v4 references. Host-local credential storage and the known JMX TLS password exposure are documented in [SECURITY.md](SECURITY.md).
- **Operations ready**: canary deploys, release history with rollback, Tomcat and JDK patching with rollback, log archiving, e-mail notification, an audit trail of every change, and a `RESULT` with the next step at the end of every run.

## Supported environments

| Component | Supported |
|---|---|
| Operating system | Windows Server 2019 or later (target; v0.1.0 Windows validation pending) |
| PowerShell | Windows PowerShell 5.1 (built into Windows Server) |
| Apache Tomcat | 11.0.x, Windows zip distribution |
| Java | JDK 17 or later |
| Service account | Domain account, group managed service account (gMSA) or built-in account |

| Web tier (`Frontend` in `level.psd1`) | Drain method | Lab-tested |
|---|---|---|
| `ModJk`: IHS, Apache httpd, IIS with mod_jk / isapi_redirect | jkstatus | Apache httpd 2.4 (one and two web servers), IIS 10 |
| `ApacheProxy`: Apache httpd mod_proxy_balancer | balancer-manager | Apache httpd 2.4 |
| `HealthCheck`: load balancer checking `/ping/lb.html` | Health page taken offline | IIS ARR 3.0, Apache mod_proxy_hcheck |
| `Nginx`: nginx open source | Graceful stop and nginx retry | nginx 1.30 |
| `None` | Graceful stop only | Yes |

F5, Kemp, HAProxy, nginx Plus and cloud load balancers use the `HealthCheck` mode; they are documented but not lab-tested yet ([help wanted](CONTRIBUTING.md#ways-to-contribute)).

## How it works

- A **deployment manager** (a Windows server) holds the **master**: the platform scripts and your configuration. It owns one or more **regions** (for example `staging`, `production`).
- A **cluster** is a set of hosts running the same Tomcat **instances** with the same configuration, described in one `level.psd1`.
- For every change the manager mirrors the master to the host, runs the host script there, and goes to the next host only when the change succeeded and the host is healthy and back in the web tier.

## Quick start

**Prerequisites:** Windows Server hosts with a JDK 17+ and the Tomcat 11 Windows zip; a manager server with WinRM (TCP 5985) and SMB (TCP 445) access to the hosts; an account that is a local administrator on the hosts. Details: [guide, section 1](platform/docs/tomcat-platform-guide.md#1-concepts-and-prerequisites).

1. **Get the platform files.** No GitHub release is published yet. To inspect the unreleased v0.1.0 candidate, clone the `release/v0.1.0` branch with `git clone --branch release/v0.1.0 https://github.com/RuntimeThinker/tomcatops.git`. This candidate has not completed Windows validation and is not a supported production release. Copy its `platform` folder into the folder you want as the manager root, for example `D:\tomcat-manager`, and unblock it. Everything is run from `D:\tomcat-manager\platform` from now on:

   ```powershell
   $release = ''   # REQUIRED: the cloned repository folder, the one that contains 'platform', for example C:\src\tomcatops
   if (-not $release) { throw 'Fill in the REQUIRED values at the top of this block first.' }
   Copy-Item "$release\platform" 'D:\tomcat-manager' -Recurse
   cd 'D:\tomcat-manager\platform'
   Get-ChildItem -Recurse -File | Unblock-File
   ```
2. **Create your configuration** with the guided setup. It asks for your regions, managers, clusters, hosts, web tier and ports, checks the answers and writes your configuration into this `platform` folder. Run it **once**, in one of two ways:

   - **Interactive** (recommended the first time). Your answers are also saved to `site-answers.psd1`, next to the `platform` folder, for reuse:

     ```powershell
     .\scripts\Initialize-Platform.ps1
     ```

   - **From an answers file** (repeatable, for example for a new location). Copy `templates\site-answers.example.psd1`, edit it, then:

     ```powershell
     $answers = ''   # REQUIRED: your answers file, a copy of templates\site-answers.example.psd1, for example D:\tomcat-manager\site-answers.psd1
     if (-not $answers) { throw 'Fill in the REQUIRED values at the top of this block first.' }
     .\scripts\Initialize-Platform.ps1 -AnswerFile $answers
     ```

   The setup never overwrites an existing configuration. Later, use `-AddCluster` to add clusters, or `-Force` to replace everything (a backup is taken first). Check the configuration at any time:

   ```powershell
   .\scripts\Test-PlatformConfig.ps1
   ```

3. **Build each Tomcat host**: follow [Getting started](platform/docs/getting-started.md), a numbered walkthrough from empty servers to a deployed test application, with the expected result of every step.

4. **Check everything**:

   ```powershell
   .\scripts\Invoke-Cluster.ps1 -Level all -Action Status
   ```

   When every host is OK, deploy your first application:

   ```powershell
   .\scripts\Invoke-Cluster.ps1 -Level all -Action Deploy -App order -ArtifactPath D:\tomcat-manager\artifacts\order-1.0.0.war
   ```

   With several clusters, the first deploy of a new app shows the command to run with its cluster name instead of `all`.

Your configuration (`platform\servers`) is your site's data: keep it in your own private repository or backup, never in a public one.

## Everyday use

All commands run on the manager, from `<ManagerRoot>\platform`, in an elevated Windows PowerShell. Run one command at a time and read its `RESULT` before the next. `-ChangeRef` is required only in regions under change control. The values below (`web-prod`, `PRD-WEB01`, `CHG...`, paths) are examples: replace them with yours. `-Level all` acts on every cluster of this manager (a cluster name limits it). The [administrator guide](platform/docs/tomcat-platform-guide.md) has each command as a block with `$name = ''   # REQUIRED: ...` lines to fill in.

| Task | Command |
|---|---|
| Health of every cluster (read-only; exit code 1 on any problem) | `.\scripts\Invoke-Cluster.ps1 -Level all -Action Status` |
| Apply a configuration change, one host first | `.\scripts\Invoke-Cluster.ps1 -Level all -Action Configure -OnlyHosts PRD-WEB01 -ChangeRef CHG0012345` |
| ... then every host | `.\scripts\Invoke-Cluster.ps1 -Level all -Action Configure -ChangeRef CHG0012345` |
| Deploy an application (add `-OnlyHosts PRD-WEB01` for a canary) | `.\scripts\Invoke-Cluster.ps1 -Level all -Action Deploy -App order -ArtifactPath D:\tomcat-manager\artifacts\order-1.4.0.war -ChangeRef CHG0012346` |
| Roll an application back | `.\scripts\Invoke-Cluster.ps1 -Level all -Action AppRollback -App order -ChangeRef CHG0012347` |
| Remove an application | `.\scripts\Invoke-Cluster.ps1 -Level all -Action Undeploy -App order -ChangeRef CHG0012353` |
| Rolling restart | `.\scripts\Invoke-Cluster.ps1 -Level all -Action Restart -ChangeRef CHG0012348` |
| Patch Tomcat (`Rollback` to undo) | `.\scripts\Invoke-Cluster.ps1 -Level all -Action Patch -Version 11.0.30 -ArtifactPath $zip -ExpectedSha256 (Get-FileHash -Algorithm SHA256 $zip).Hash -ChangeRef CHG0012349`, after `$zip = 'D:\tomcat-manager\artifacts\apache-tomcat-11.0.30-windows-x64.zip'` |
| Set a password on every host of the clusters that use it (typed once; stored in protected host-local settings) | `.\scripts\Invoke-Cluster.ps1 -Level all -Action SetSecret -Name TC_JDBC_ORDERS_PASSWORD -ChangeRef CHG0012350` |
| Security report of every host | `.\scripts\Invoke-Cluster.ps1 -Level all -Action SecurityReport` |
| Install Tomcat on the hosts that do not have it (new cluster or new host; installed hosts are left alone) | `.\scripts\Invoke-Cluster.ps1 -Level all -Action Install -ArtifactPath $tomcatZip -ExpectedSha256 $tomcatSha256 -JdkZip $jdkZip -ExpectedJdkSha256 $jdkSha256 -ChangeRef CHG0012352` |
| Add a cluster | `.\scripts\Initialize-Platform.ps1 -AddCluster` |
| Remove a cluster (add `-OnlyHosts PRD-WEB03` for one host) | `.\scripts\Invoke-Cluster.ps1 -Level web-old -Action Decommission -ChangeRef CHG0012351` |

Every run ends with a `RESULT:` block (`SUCCESS`, `FAILED`, `BLOCKED`, `CANCELLED`, `OK` or `PROBLEMS`) and the next step. A host that is unreachable or has no Tomcat installed yet is skipped (listed before you confirm); the others are changed and the run ends with `PROBLEMS` and the command that finishes the skipped host.

## Documentation

| Document | For |
|---|---|
| [Getting started](platform/docs/getting-started.md) | **Start here.** Step-by-step build of a first environment, from empty servers to a deployed test application |
| [Administrator guide](platform/docs/tomcat-platform-guide.md) | Setup, every operation, configuration, passwords, certificates, monitoring, troubleshooting, upgrades |
| [Web tier guide](web-tier/README.md) | Putting IHS, Apache httpd, IIS, nginx or a load balancer in front, and how each is drained |
| [Level reference](platform/templates/level/level.psd1) | Every setting of a cluster, with comments |
| [Design document](platform/docs/lld-tomcat-deployment-manager.md) | How the manager works inside |
| [Changelog](CHANGELOG.md) | What changed in each release, and upgrade notes |
| [Support](SUPPORT.md) | Where to ask usage questions and report issues |

## Repository layout

| Path | Content |
|---|---|
| `platform/` | The only folder that is deployed: copied to each manager and mirrored by the manager to its hosts |
| `platform/scripts/` | `Invoke-Cluster.ps1` (manager), `Initialize-Platform.ps1` (setup), `Test-PlatformConfig.ps1` (configuration check), the host scripts and shared functions |
| `platform/servers/master/` | Settings and Tomcat templates shared by every cluster (generic defaults; your setup writes your values) |
| `platform/servers/levels/` | One folder per cluster, created by the setup |
| `platform/templates/` | Reference `level.psd1` and example setup answers |
| `platform/docs/` | Administrator guide and design document |
| `web-tier/` | Example web server and load balancer configuration |
| `tests/`, `build/` | Unit tests and repository checks |

## Project status

The `v0.1.0` tag is not published on GitHub, and no GitHub release exists. This tree describes the unreleased v0.1.0 candidate, not a supported release. Windows PowerShell 5.1 parser checks, Pester, PSScriptAnalyzer, Windows installation, deployment and rollback integration tests were not executed for this release review. Earlier project documentation describes lab coverage on Windows Server 2025, but it was not independently verified here and does not establish compatibility across every Windows environment or security certification. Several load balancers listed above have not yet been lab-tested.

GitHub private vulnerability reporting is not enabled or verified, and the project has no configured private Code of Conduct contact route. Do not send security or conduct reports until their respective private routes are configured, monitored and verified. Never submit them publicly.

Install requires SHA-256 values for the Tomcat archive and, when supplied, the JDK archive. Obtain these from authenticated publisher checksums or an approved artifact manifest; see the [administrator guide](platform/docs/tomcat-platform-guide.md#4-build-a-tomcat-host).

Planned next: more load balancers lab-tested, per-service virtual accounts, password vault integration, and a plug-in for custom drain scripts. Ideas and help are welcome: see [CONTRIBUTING.md](CONTRIBUTING.md).

## Contributing

Contributions are welcome: bug reports, documentation, tests on other web tiers and load balancers, and code. Read [CONTRIBUTING.md](CONTRIBUTING.md) for the development setup, the coding rules and how changes are tested and reviewed. Everyone taking part follows the [Code of Conduct](CODE_OF_CONDUCT.md).

## Security

Private vulnerability reporting is not yet enabled or verified. The repository owner must enable and verify the route described in [SECURITY.md](SECURITY.md) before inviting reports. Never report a vulnerability in a public issue.

## License

TomcatOps project code is licensed under the [Apache License, Version 2.0](LICENSE), except where a file-specific notice
or third-party attribution states otherwise. [CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md) is adapted under CC BY 4.0; see
its attribution section. See [NOTICE](NOTICE) for other attributions.

Apache Tomcat, Apache httpd and Apache are trademarks of The Apache Software Foundation. This project is not affiliated with or endorsed by The Apache Software Foundation.

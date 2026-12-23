# Contributing to TomcatOps

Thank you for helping. This project is used to change production servers, so every contribution is held to one rule: **a run must never leave a server worse than it found it**. The sections below explain how to set up, what the code expects, and how a change is reviewed.

By taking part you agree to follow the [Code of Conduct](CODE_OF_CONDUCT.md). Security problems must be reported privately: see [SECURITY.md](SECURITY.md), including the prerequisite to enable and verify the private reporting route.
For usage questions and non-security issues, see [SUPPORT.md](SUPPORT.md).

## Ways to contribute

- **Report a bug** or **propose a feature** with the issue templates. Anonymise everything: no host names, addresses, accounts or passwords of your organisation.
- **Improve the documentation**: the guide, the web tier README, the templates.
- **Test on your web tier or load balancer** and report the result: F5, Kemp, HAProxy, nginx Plus and cloud load balancers are documented but not lab-tested yet.
- **Send a pull request** for an open issue. For a larger change, open an issue first so the design can be agreed before you write code.

## Ground rules

1. **Generic only.** No organisation data in the repository: examples use `HOST01`, `PRD-WEB01`, `192.0.2.x` (documentation range), `CORP\svc-tomcat`, `example.com`. Everything site-specific is written by `Initialize-Platform.ps1` into `platform/servers` and stays in the site's own private repository.
2. **No secrets in files.** Configuration refers to passwords as `${TC_NAME}`; values live in the Tomcat service environment on each host. Never log a password, never pass one on a command line.
3. **Windows PowerShell 5.1.** The scripts run on Windows Server with Windows PowerShell 5.1: no PowerShell 7-only syntax (`&&`, `||`, `??`, `?.`, ternary `a ? b : c`, `ForEach-Object -Parallel`).
4. **ASCII text.** Scripts and data files must survive any code page and code signing: plain ASCII only (`build/Test-Repository.ps1` checks it).
5. **Backward compatible configuration.** An existing `level.psd1` must keep working. When a setting is renamed, keep reading the old name (see `JkRoutes` / `Routes`) and describe the change in `CHANGELOG.md`.

## Development setup

You need Windows with Windows PowerShell 5.1 and git.

```powershell
$repository = ''   # REQUIRED: the URL of this repository (Code button on GitHub)
if (-not $repository) { throw 'Fill in the REQUIRED values at the top of this block first.' }
git clone $repository
cd (Split-Path $repository -Leaf).Replace('.git', '')
Install-Module PSScriptAnalyzer -Scope CurrentUser
Install-Module Pester -MinimumVersion 5.5.0 -MaximumVersion 5.99.99 -Scope CurrentUser -SkipPublisherCheck
.\build\Test-Repository.ps1          # repository parser, analyzer, hygiene and Pester checks
```

If your machine enforces the `AllSigned` execution policy, run the checks in a development VM or sign the scripts with your code-signing certificate first (guide section 5.2). Do not change a machine policy to get around it.

Do **not** run `Initialize-Platform.ps1` in your clone of this repository: it writes site data into `platform/servers`. Use a separate copy for trying the setup.

## Project structure

| Path | What it is |
|---|---|
| `platform/scripts/Invoke-Cluster.ps1` | The deployment manager: one action across the hosts of one or more clusters |
| `platform/scripts/TomcatHost.ps1` | Shared functions dot-sourced by every script: logging, locks, secrets, ACL helpers, web tier drain plug-ins |
| `platform/scripts/PlatformConfig.ps1` | Configuration model and validation (`ConvertTo-Site`, `Test-Site`, `Test-PlatformConfig`) |
| `platform/scripts/*.ps1` (others) | Host scripts run by the manager on one host: install, configure, deploy, patch, restart, remove, security report |
| `platform/servers/master/` | Settings and templates shared by every cluster (generic defaults) |
| `platform/templates/` | Reference `level.psd1` with every key, example setup answers |
| `platform/docs/` | Administrator guide and design document |
| `web-tier/` | Example web server and load balancer configuration |
| `tests/` | Pester unit tests |
| `build/Test-Repository.ps1` | Every repository check (parse, data files, analyzer, hygiene, unit tests) |

## Coding conventions

- Start every script with `#Requires -Version 5.1`, a comment-based help block and `$ErrorActionPreference = 'Stop'`.
- **Check first, then change.** Validate everything a run needs (files, XML, passwords, ports, accounts) before the first change, so a bad input cannot leave a host half-configured.
- **Restore on failure.** A change that fails its health check puts the previous state back (see `Backup-InstanceConfig` / `Restore-InstanceConfig`).
- **Idempotent.** Running the same action twice must give the same result and change nothing the second time (no needless ACL or file rewrites).
- **Explain the result.** Log with `Write-Log`; every manager run ends with a `RESULT:` block (`SUCCESS`, `FAILED`, `BLOCKED`, `CANCELLED`, `OK`, `PROBLEMS`) and the next step for the operator.
- Compare Windows accounts by SID (`Get-AccountSid`), never by name.
- Full cmdlet and parameter names, no aliases. Comments explain *why*, not *what*.
- Keep functions in `TomcatHost.ps1` when more than one script needs them.

### Adding a `level.psd1` setting

1. Add the key to `$optionalLevelKeys` (or `$instanceKeys`) in `PlatformConfig.ps1`, and a rule in `Test-Site` for its valid values.
2. Read it with a default, so existing files without it keep working.
3. Document it in `platform/templates/level/level.psd1` and in the guide; add a setup question in `Initialize-Platform.ps1` only if most sites need to choose it.
4. Add a unit test in `tests/` for the new rule.
5. Add an entry under *Unreleased* in `CHANGELOG.md`.

### Adding a web tier front end

1. Name it in `$frontends` (`PlatformConfig.ps1`) and map it in `Get-FrontendType` (`TomcatHost.ps1`).
2. Implement `drain` and `enable` in a `Set-<Name>State` function called from `Set-HostWebTierState`: drain must return only when the host no longer receives new requests and its open requests are finished (or the timeout passed, with a warning).
3. Add its required settings to `Test-Site`, an example file to `web-tier/`, and a section to `web-tier/README.md`.
4. Test it on at least two hosts under traffic (below) and record the result in the pull request.

## Testing

| Level | When | How |
|---|---|---|
| Repository checks | Before every pull request | `.\build\Test-Repository.ps1` |
| Unit tests | Configuration model, helpers | Pester 5 tests in `tests/`; no server needed |
| Lab test | Any change to host or manager behaviour | Two test hosts, at least two instances each, a web tier, and continuous traffic during the change (below) |

A lab test for a drain, deploy or patch change: install a cluster on two hosts, deploy a small test WAR, send a request every 100 ms (some POST) plus a few requests that take several seconds, and run the action. Expected: every request answers, the run ends with `RESULT: SUCCESS`, and `Status` is clean afterwards. Include the request counts and the `RESULT` lines in the pull request. Remove the lab afterwards (`Decommission`).

## Commits and pull requests

- One topic per pull request; small is better.
- Commit messages follow [Conventional Commits](https://www.conventionalcommits.org): `feat: add Nginx front end`, `fix: keep other clusters' accounts on HostRoot`, `docs: ...`, `test: ...`, `ci: ...`.
- Fill in the pull request template and include the output of the repository checks. There is no configured CI workflow in this release tree.
- A maintainer reviews the change against the ground rules, the conventions and the test evidence. Changes to drain, deploy, patch, restore or access control need a lab test.

## Releases

The project uses [Semantic Versioning](https://semver.org): a new required setting or a removed behaviour is a major version, a new feature or setting with a default is a minor version, a fix is a patch version.

1. Move the *Unreleased* entries of `CHANGELOG.md` under the new version and date.
2. Tag the commit `vX.Y.Z` and publish a GitHub release with the changelog entries.
3. Sites with `AllSigned` sign the released scripts with their own code-signing certificate before copying them to their managers (guide 5.2).

# Web tier: taking a host out before a change

Every change the platform makes to a host (Configure, Restart, Patch, Deploy, Decommission) first takes that host out of the web tier, waits until its open requests are finished, changes it, checks its health, and puts it back before the next host. Set how in each cluster's `level.psd1` with `Frontend`:

| Frontend | Web tier | How the host is drained | Settings in level.psd1 |
|---|---|---|---|
| `ModJk` (or `IHS`) | IHS, Apache httpd or IIS (isapi_redirect) with mod_jk | jkstatus: members Disabled, wait for Busy 0, Stopped; Active after | `AjpAllowedFrom`, `StatusUrls` (jkstatus), `Routes`, instance `AjpPort` and `Balancer` |
| `ApacheProxy` | Apache httpd mod_proxy_balancer (ajp:// or http://) | balancer-manager: members Drain, wait for Busy 0, Disabled; active after | `AjpAllowedFrom` or `HttpAllowedFrom`, `StatusUrls` (balancer-manager), `Routes`, instance `Balancer` (and `AjpPort` for ajp://) |
| `HealthCheck` (or `LoadBalancer`) | Any load balancer with an active health check: IIS ARR, HAProxy, F5, Kemp, nginx Plus, cloud | `/ping/lb.html` taken offline, wait `DrainSeconds`; back online after the start, wait `DrainSeconds` | `HttpAllowedFrom` or `HttpsAllowedFrom`, `DrainSeconds`; health check on `/ping/lb.html` |
| `Nginx` | nginx open source (no API, no active health check) | Tomcat closes its ports on stop and finishes open requests (`GracefulStopSeconds`); nginx sends new requests to the other hosts; after the start, wait `DrainSeconds` | `HttpAllowedFrom` or `HttpsAllowedFrom`, `DrainSeconds` (at least the upstream `fail_timeout`) |
| `None` | None, or a web tier that needs nothing | Not drained; Tomcat still closes its ports and finishes open requests on stop (`GracefulStopSeconds`) | - |

A cluster with one host is never drained: there is no other host to take the traffic.

**Graceful stop (every Frontend).** Each instance is installed with `bindOnInit="false"` on its connectors and `gracefulStopAwaitMillis` on its Service: when Tomcat stops it closes its ports first and waits up to `GracefulStopSeconds` (`level.psd1`) for the open requests to finish. Default 30 s; 0 for `ModJk` and `ApacheProxy`, whose drain already waits for Busy 0 (pooled idle connections from the web server would otherwise hold every stop for the full time).

Tested on a two-host lab (Tomcat 11.0.29/11.0.30, 2 instances per host) during rolling restarts, deploys, patch and rollback, with a request every 100 ms (every fifth a POST) and three slow requests (3 s or 10 s) always open:

| Web tier | Frontend | Result |
|---|---|---|
| Apache httpd 2.4.72 + mod_jk 1.2.50, one and two web servers | `ModJk` | no failed request; both jkstatus pages drained |
| IIS 10 + isapi_redirect 1.2.50 | `ModJk` | no failed request |
| Apache httpd mod_proxy_balancer | `ApacheProxy` | no failed request |
| IIS 10 + ARR 3.0 health check; Apache mod_proxy_hcheck | `HealthCheck` | no failed request; ARR took the host out within 1 s |
| nginx 1.30 open source | `Nginx` | no failed or repeated request; without graceful stop: a failed POST, and cut GETs that nginx silently ran again on the other host |
| Apache mod_proxy, no drain | `None` | failed and cut-off requests |

## Files in this folder

Applied by hand on the web servers (the platform never copies them). They use the sample values of `platform\templates\site-answers.example.psd1` (cluster `web-prod`, hosts `PRD-WEB01`/`PRD-WEB02`, routes `web01`/`web02`, instances `critical`/`standard`).

| File | Frontend | Purpose |
|---|---|---|
| `workers-tomcat.properties` | ModJk | Members (one per host and instance), one balancer per instance, a status worker |
| `jk-mounts.conf` | ModJk | Application paths to balancers |
| `jkstatus.conf` | ModJk | Internal-only listener for the drain page |
| `jk-module.conf` | ModJk | Loads mod_jk, only on a web server that does not load it yet |
| `apache-proxy-balancer.conf` | ApacheProxy | Balancers, app paths and the balancer-manager listener |
| `haproxy-healthcheck.cfg` | HealthCheck | Example backend with the health check on `/ping/lb.html` (not lab-tested: HAProxy has no Windows build) |
| `nginx.conf` | Nginx | Upstream and proxy settings for nginx open source |

## Common rules

- **Names.** Each host has a route in `Routes` (for example `web01`). The member of instance `critical` on that host is `web01_critical`: the mod_jk worker name, the mod_proxy `route=`, and Tomcat's `jvmRoute` (set by the installer), so sticky sessions work and the drain finds the member. Each instance has a `Balancer`: the mod_jk lb worker or the `balancer://` name.
- **AJP.** The installer binds the AJP connector to the host's own address (`AjpAddresses` for hosts with several), requires the secret `TC_AJP_SECRET` (`Set-TomcatSecret.ps1`; the same value in the web server configuration, one secret per cluster), and lets only `AjpAllowedFrom` through the Windows Firewall.
- **HTTP.** The HTTP port is open to monitoring (`manager-access.psd1`) plus `HttpAllowedFrom` (mod_proxy over http://, a load balancer checking over http).
- **Drain page access.** jkstatus and balancer-manager change the load balancer: listen on an internal address, and allow only the web server itself, every Tomcat host of the cluster (each drains itself during a change) and the deployment manager. Never monitoring or APM.
- **Status URLs.** Every URL in `StatusUrls` must be reachable from every Tomcat host of the cluster without a certificate-name error (Windows PowerShell 5.1 refuses an HTTPS URL whose name is not on the certificate): use a name on the certificate, or a plain internal HTTP listener. Do not end a jkstatus URL with a slash; the scripts call `<url>?cmd=...`.
- **Runtime state.** Drain states live in the web server's memory: a web server restart puts every member back to active.
- **Decommission.** `Invoke-Cluster.ps1 -Action Decommission` drains and removes the instances; remove their members from the web server configuration afterwards.

## ModJk: IHS, Apache httpd, IIS

1. If mod_jk is not loaded yet: copy `jk-module.conf` and include it in the main part of `httpd.conf`.
2. Append `workers-tomcat.properties` to the worker file with your hosts, AJP ports, routes, balancer names and the real secret.
3. Copy `jk-mounts.conf` and include it in every VirtualHost that serves the apps (one pair of `JkMount` lines per app).
4. Copy `jkstatus.conf`, set the listener address and the `Require ip` list, include it at the end of `httpd.conf`.
5. `apachectl -t` (Syntax OK), then a graceful restart.

IIS with the Tomcat ISAPI redirector (`isapi_redirect.dll`, tested with 1.2.50) uses the same `workers.properties` and a status worker: map `/jkstatus=jkstatus` in `uriworkermap.properties` and put that URL in `StatusUrls`. Limit it with IIS IP Address Restrictions (or the network firewall) to the Tomcat hosts and the manager.

Manual drain if the scripts cannot reach jkstatus: on every web server open `<url>?cmd=show&w=<balancer>`, set the host's members to Disabled, wait for Busy 0, set Stopped; after the change set Active. To keep a member out across web server restarts: `worker.<member>.activation=D`.

## ApacheProxy: Apache httpd mod_proxy_balancer

1. Copy the balancers from `apache-proxy-balancer.conf`: one `BalancerMember` per host with `route=<route>_<instance>` (and `secret=` for ajp://).
2. `ProxyPass` one line per app in the VirtualHost that serves it.
3. The balancer-manager listener on an internal address, with `Require ip` as above; its URL goes in `StatusUrls`.
4. `httpd -t`, then a graceful restart.

The drain posts to balancer-manager with the page's nonce (and the page itself as Referer, which balancer-manager requires). Manual drain: open balancer-manager, select the member, set Drain Mode on, wait for Busy 0, set Disabled; after the change clear both.

## HealthCheck: any load balancer

1. Health check: `GET /ping/lb.html` on each Tomcat instance, expect 200 (the installer creates the page on every instance). Use a short interval: the balancer must take the member out within `DrainSeconds`.
2. `DrainSeconds` = check interval x failures before down, plus the longest normal request. The platform waits that long after taking the page offline (before stopping) and after putting it back (before the next host).
3. Allow the balancer's addresses on the port it checks: `HttpAllowedFrom` (http) or `HttpsAllowedFrom` (https).

`/ping/index.html` is the platform's own health check and always stays online. If a change fails, the page stays offline (`lb.html.drained` in `webapps\ping`) so the load balancer keeps the host out; the next successful run, or renaming the file back, puts it online.

**IIS ARR.** Server farm with one server per host and HTTP port, health test URL `http://<farm name>/ping/lb.html`, interval 2 s, response match `OK`, and a URL Rewrite rule to `http://<farm name>/{R:0}`. Name the farm like a host name (letters, digits, hyphens): ARR sends the farm name as the Host header of its health test, and Tomcat answers 400 to a host name with `_`, so every server would be marked unhealthy.

nginx Plus: an active `health_check uri=/ping/lb.html;` with `HealthCheck`. nginx open source: `Nginx` below.

## Nginx: nginx open source

nginx open source has neither an API to take a member out nor an active health check, so the drain is done by Tomcat (graceful stop, above) and nginx's own retry. See `nginx.conf`:

1. One `server` per host in the `upstream`, with `max_fails=1 fail_timeout=10s`. No `keepalive` in the upstream (idle pooled connections would hold every Tomcat stop for `GracefulStopSeconds`).
2. `proxy_next_upstream error timeout http_502;` and a short `proxy_connect_timeout` (2 s): a request to a stopping host is sent to the other one; requests not yet sent are retried whatever their method.
3. `DrainSeconds` at least `fail_timeout` (default 15): after a start the platform waits that long before the next host stops, so nginx uses the restarted host again.
4. `HttpAllowedFrom` (or `HttpsAllowedFrom`) = the nginx servers.

Keep `GracefulStopSeconds` above the longest request. With it at 0, a request still running when Tomcat stops is cut: nginx then runs a GET again on the other host (the request runs twice) and returns 502 for a POST.

## Checklist per cluster

- [ ] Web server syntax OK; members, balancers and routes as above; AJP secret equal to `TC_AJP_SECRET`
- [ ] Network firewall: AJP or HTTP ports from the web servers to the Tomcat hosts; the drain page port from the Tomcat hosts and the manager to the web servers
- [ ] `level.psd1` settings for the Frontend; `.\scripts\Test-PlatformConfig.ps1` OK; Configure run
- [ ] From each Tomcat host: the drain page answers (`Invoke-WebRequest -UseBasicParsing` with each `StatusUrls` entry of `level.psd1`)
- [ ] `Invoke-Cluster.ps1 -Level all -Action Restart` while browsing the app: each host goes out and comes back, no error
- [ ] App paths per app; failover with one Tomcat host stopped

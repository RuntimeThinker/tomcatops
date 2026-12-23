# Clusters (levels)

One folder per cluster, named after the cluster (for example `web-prod`). Each holds:

- `level.psd1`: hosts, region, service account, front end, instances and ports (required)
- `apps.psd1`: optional per-app settings (instance, health path)
- `global-resources.xml`: JDBC and JMS resources shared by every host of the cluster

Create them with `scripts\Initialize-Platform.ps1` (first-time setup) or by copying `templates\level`. See the guide, section 3.

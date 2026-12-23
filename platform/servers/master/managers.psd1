# Deployment managers and the regions each may change. A manager refuses levels from any other region.
# Key: the manager's computer name, exactly as $env:COMPUTERNAME on that server.
# Value: regions from regions.psd1. One manager may own every region, or split them
# (for example one manager for staging, another for production and dr).
@{
    'CHANGE_ME-MANAGER01' = @('staging', 'production', 'dr')
}

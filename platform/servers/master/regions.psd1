# Rules of each region. Every level.psd1 names its Region; that region must be listed here.
# Region names are free: use your own (for example dev, uat, prod, dr). managers.psd1 says which manager owns which region.
#
# ChangeControl = $true (production-like):
#   - every change needs -ChangeRef <approved change number>
#   - the manager asks the operator to type the cluster name(s) to confirm, not just yes
#   - HTTPS with a self-signed certificate is allowed only with SelfSignedCertificate = $true in level.psd1
#   - the security report fails a session cookie without Secure and warns on a self-signed certificate
# ChangeControl = $false (test-like): none of the above.
@{
    'staging'    = @{ ChangeControl = $false }
    'production' = @{ ChangeControl = $true }
    'dr'         = @{ ChangeControl = $true }
}

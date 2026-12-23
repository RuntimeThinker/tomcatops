# E-mail notification for every change on the Tomcat platform (install, config update, restart, deploy,
# rollback, Tomcat and JDK patch, sync). Local runs send one mail per host; manager runs one mail per run.
# A cluster can add its own team with NotifyTo = @('team@...') in its level.psd1.
# Off until filled in: set SmtpServer, From and To, then Enabled = $true. A mail failure never stops a change.
@{
    Enabled    = $false
    SmtpServer = ''                    # SMTP relay that accepts mail from the managers and every Tomcat host, for example smtp.example.com
    Port       = 25                    # relay without authentication
    From       = ''                    # for example 'Tomcat Manager <tomcat-manager@example.com>'
    To         = @(
        # 'platform-team@example.com'
    )
}

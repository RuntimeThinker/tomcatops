# PSScriptAnalyzer settings for this repository (used by CI and by contributors: see CONTRIBUTING.md).
#   Invoke-ScriptAnalyzer -Path .\platform\scripts -Recurse -Settings .\PSScriptAnalyzerSettings.psd1
# Every rule runs except the ones below, each excluded on purpose.
@{
    Severity     = @('Error', 'Warning')
    ExcludeRules = @(
        # The scripts are interactive console tools: coloured operator output and prompts are intended.
        'PSAvoidUsingWriteHost',
        # Function names follow the operator's wording (Get-HostServiceAccounts, Get-RequiredSecrets).
        'PSUseSingularNouns',
        # Internal helpers are not cmdlets; -WhatIf is offered where an operator needs it (Invoke-Cluster, Archive-TomcatLogs).
        'PSUseShouldProcessForStateChangingFunctions',
        # Remote and runspace script blocks receive their values through -ArgumentList / param(), not $using:.
        'PSUseUsingScopeModifierInNewRunspaces',
        # Script parameters used only inside the script's functions are reported as unused (false positive).
        'PSReviewUnusedParameter',
        # The PKCS#12 export password comes from the Tomcat service environment (TC_KEYSTORE_PASSWORD), never from a file.
        'PSAvoidUsingConvertToSecureStringWithPlainText'
    )
}

@{
    Severity     = @('Error', 'Warning')
    # Interactive console tool: Write-Host and plain-text prompts are intended.
    ExcludeRules = @(
        'PSAvoidUsingWriteHost',
        'PSAvoidUsingPlainTextForPassword',
        'PSAvoidUsingConvertToSecureStringWithPlainText',
        'PSUseShouldProcessForStateChangingFunctions',
        'PSUseSingularNouns',
        'PSUseApprovedVerbs',
        'PSAvoidGlobalVars',
        'PSUseDeclaredVarsMoreThanAssignments',
        'PSAvoidUsingEmptyCatchBlock',
        'PSUseBOMForUnicodeEncodedFile',
        'PSReviewUnusedParameter'
    )
}

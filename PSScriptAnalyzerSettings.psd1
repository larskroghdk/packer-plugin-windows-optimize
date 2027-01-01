@{
    Severity     = @('Error', 'Warning', 'Information')
    ExcludeRules = @(
        # The guest functions that change state run unattended and only change what the plugin has already cleared.
        'PSUseShouldProcessForStateChangingFunctions'
    )
    # PSUseCorrectCasing is left out because it makes the analyzer crash now and then. VS Code corrects casing on save.
    Rules        = @{
        PSPlaceOpenBrace                          = @{
            Enable             = $true
            OnSameLine         = $true
            NewLineAfter       = $true
            IgnoreOneLineBlock = $true
        }
        PSPlaceCloseBrace                         = @{
            Enable             = $true
            NewLineAfter       = $true
            IgnoreOneLineBlock = $true
            NoEmptyLineBefore  = $false
        }
        PSUseConsistentIndentation                = @{
            Enable              = $true
            Kind                = 'space'
            IndentationSize     = 4
            PipelineIndentation = 'IncreaseIndentationForFirstPipeline'
        }
        PSUseConsistentWhitespace                 = @{
            Enable                                  = $true
            CheckInnerBrace                         = $true
            CheckOpenBrace                          = $true
            CheckOpenParen                          = $true
            CheckOperator                           = $true
            CheckPipe                               = $true
            CheckPipeForRedundantWhitespace         = $true
            CheckSeparator                          = $true
            CheckParameter                          = $true
            IgnoreAssignmentOperatorInsideHashTable = $true
        }
        PSAlignAssignmentStatement                = @{
            Enable         = $true
            CheckHashtable = $true
        }
        PSAvoidSemicolonsAsLineTerminators        = @{ Enable = $true }
        PSAvoidExclaimOperator                    = @{ Enable = $true }
        PSAvoidUsingDoubleQuotesForConstantString = @{ Enable = $true }
        PSAvoidUsingPositionalParameters          = @{
            Enable           = $true
            # Test helpers that pass their arguments on to git or a script.
            CommandAllowList = @('Invoke-Git', 'Invoke-Script')
        }
    }
}

#Requires -Version 7.6
# SPDX-License-Identifier: Apache-2.0

. (Join-Path $PSScriptRoot '..\Support\TestBootstrap.ps1')

BeforeAll {
  . (Join-Path $PSScriptRoot '..\Support\TestFixture.ps1')
  $Script:PluginsRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..\Plugins'))
  $Script:RepoRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..\..\..'))

  Import-Module (Join-Path $Script:RepoRoot 'Core\Libraries\PluginStore.psm1') -Global -ErrorAction Stop
  $Plan = Get-DumplingsPluginLoadPlan -Path (Join-Path $Script:RepoRoot 'Preset.yaml') -PatchPath @(
    (Join-Path $Script:RepoRoot 'Presets\parsers.yaml'),
    (Join-Path $Script:RepoRoot 'Presets\gpl-parsers.yaml')
  )
  $Script:LoadedPlan = . Import-DumplingsPluginLoadPlan -Plan $Plan -AllowLazy $false -PassThru
}

AfterAll {
  if ($Script:LoadedPlan -and $Script:LoadedPlan.Runtime) { $Script:LoadedPlan.Runtime.Dispose() }
}

Describe 'Advanced Installer multi-language ProductCode resolution' {
  It 'parses multi-LCID GeneralOptions ProductCode maps and resolves locales safely' {
    $AiModule = Get-Module -All AdvancedInstaller | Select-Object -First 1
    $AiModule | Should -Not -BeNullOrEmpty

    $Info = & $AiModule {
      Get-AdvancedInstallerLocalizedProductCodeInfo -GeneralOptions ([pscustomobject]@{
          ProductCode     = '1031:{E1877CD7-C18F-42CA-BB09-5F71A84BAD9E} 1033:{2EC8D12C-9845-473A-A6D9-DF75172E5885} 1036:{1000DCFE-589D-4318-A7B2-12EC8114E181} 9999:{11111111-2222-3333-4444-555555555555}'
          DefaultProdCode = '{2EC8D12C-9845-473A-A6D9-DF75172E5885}'
        })
    }
    $Info.IsConsistent | Should -BeTrue
    $Info.HasLocalizedProductCodes | Should -BeTrue
    $Info.HasMultipleProductCodes | Should -BeTrue
    $Info.DefaultProductCode | Should -Be '{2EC8D12C-9845-473A-A6D9-DF75172E5885}'
    $Info.LocalizedProductCodes['1031'] | Should -Be '{E1877CD7-C18F-42CA-BB09-5F71A84BAD9E}'

    (& $AiModule { param($i) Resolve-AdvancedInstallerLocaleProductCode -LocalizationInfo $i -Locale 'de-DE' } $Info).Entry.ProductCode | Should -Be '{E1877CD7-C18F-42CA-BB09-5F71A84BAD9E}'
    (& $AiModule { param($i) Resolve-AdvancedInstallerLocaleProductCode -LocalizationInfo $i -Locale '1036' } $Info).Entry.ProductCode | Should -Be '{1000DCFE-589D-4318-A7B2-12EC8114E181}'
    (& $AiModule { param($i) Resolve-AdvancedInstallerLocaleProductCode -LocalizationInfo $i -Locale '9999' } $Info).Entry.ProductCode | Should -Be '{11111111-2222-3333-4444-555555555555}'
    (& $AiModule { param($i) Resolve-AdvancedInstallerLocaleProductCode -LocalizationInfo $i -Locale 'de' } $Info).Entry.Lcid | Should -Be 1031
    (& $AiModule { param($i) Resolve-AdvancedInstallerLocaleProductCode -LocalizationInfo $i -Locale 'ja-JP' } $Info).Matched | Should -BeFalse

    # Neutral tag must not guess between zh-CN (2052) and zh-TW (1028)
    $ZhInfo = & $AiModule {
      Get-AdvancedInstallerLocalizedProductCodeInfo -GeneralOptions ([pscustomobject]@{
          ProductCode     = '2052:{AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA} 1028:{BBBBBBBB-BBBB-BBBB-BBBB-BBBBBBBBBBBB}'
          DefaultProdCode = '{AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA}'
        })
    }
    $ZhNeutral = & $AiModule { param($i) Resolve-AdvancedInstallerLocaleProductCode -LocalizationInfo $i -Locale 'zh' } $ZhInfo
    $ZhNeutral.Matched | Should -BeFalse
    $ZhNeutral.Reason | Should -Be 'AmbiguousNeutralLocale'

    # Bare GUID stays non-localized; conflicting LCID or malformed token marks inconsistent
    $Bare = & $AiModule {
      Get-AdvancedInstallerLocalizedProductCodeInfo -GeneralOptions ([pscustomobject]@{
          ProductCode = '{2EC8D12C-9845-473A-A6D9-DF75172E5885}'
        })
    }
    $Bare.IsConsistent | Should -BeTrue
    $Bare.HasLocalizedProductCodes | Should -BeFalse
    $Bare.HasMultipleProductCodes | Should -BeFalse
    $Bare.DefaultProductCode | Should -Be '{2EC8D12C-9845-473A-A6D9-DF75172E5885}'

    $Broken = & $AiModule {
      Get-AdvancedInstallerLocalizedProductCodeInfo -GeneralOptions ([pscustomobject]@{
          ProductCode     = '1031:{E1877CD7-C18F-42CA-BB09-5F71A84BAD9E} 1031:{2EC8D12C-9845-473A-A6D9-DF75172E5885}'
          DefaultProdCode = '{99999999-9999-9999-9999-999999999999}'
        })
    }
    $Broken.IsConsistent | Should -BeFalse
    $Broken.ParseWarnings.Count | Should -BeGreaterOrEqual 2
  }

  It 'extracts real multi-language ProductCodes from Setup.DVLS.Console and guards unresolved updates' {
    if (-not $IsWindows) { Set-ItResult -Skipped -Because 'MSI DTF extraction requires Windows.'; return }
    $Fixture = Resolve-DumplingsTestFixturePath -RelativePath 'Installers\AdvancedInstaller\Devolutions.DVLS.Console\2026.1.15.0\Setup.DVLS.Console.2026.1.15.0.exe'
    if (-not (Test-Path -LiteralPath $Fixture -PathType Leaf)) {
      $Found = Get-ChildItem (Resolve-DumplingsTestFixturePath -RelativePath 'Installers\AdvancedInstaller') -Recurse -File -Filter 'Setup.DVLS.Console.2026.1.15.0.exe' -ErrorAction SilentlyContinue | Select-Object -First 1
      if ($Found) { $Fixture = $Found.FullName }
    }
    if (-not (Test-Path -LiteralPath $Fixture -PathType Leaf)) {
      Set-ItResult -Skipped -Because 'Setup.DVLS.Console.2026.1.15.0.exe fixture is not cached.'
      return
    }

    $Outer = Get-AdvancedInstallerInfo -Path $Fixture
    $Outer.HasMultipleProductCodes | Should -BeTrue
    $Outer.LocalizedProductCodes['1031'] | Should -Be '{E1877CD7-C18F-42CA-BB09-5F71A84BAD9E}'
    @($Outer.Diagnostics | Where-Object { $_.Kind -eq 'Ambiguous' }) | Should -HaveCount 0

    $Unselected = Get-AdvancedInstallerMsiInfo -Installer $Outer
    $Unselected.UnresolvedFields | Should -Contain 'ProductCode'
    $Unselected.UnresolvedFields | Should -Contain 'AppsAndFeaturesEntries.ProductCode'
    @($Unselected.Diagnostics | Where-Object Id -EQ 'AdvancedInstaller.Localization.MultipleProductCodes') | Should -HaveCount 1

    $De = Get-AdvancedInstallerMsiInfo -Installer $Outer -Locale 'de-DE'
    $De.ProductCode | Should -Be '{E1877CD7-C18F-42CA-BB09-5F71A84BAD9E}'
    $De.AppsAndFeaturesProductCode | Should -Be '{E1877CD7-C18F-42CA-BB09-5F71A84BAD9E}'
    $De.SelectedLcid | Should -Be 1031
    $De.SelectedLocale | Should -Be 'de-DE'
    $De.UnresolvedFields | Should -Not -Contain 'ProductCode'
    @($De.Diagnostics | Where-Object { $_.Kind -eq 'Ambiguous' }) | Should -HaveCount 0

    $Missing = Get-AdvancedInstallerMsiInfo -Installer $Outer -Locale 'ja-JP'
    $Missing.UnresolvedFields | Should -Contain 'ProductCode'
    @($Missing.Diagnostics | Where-Object Id -EQ 'AdvancedInstaller.Localization.LocaleNotFound') | Should -HaveCount 1

    # WinGetAnalysis must not emit ProductCode in ManifestFields when multi-language ProductCode is unresolved
    $WinGetAnalysisMod = Get-Module -All WinGetAnalysis | Select-Object -First 1
    $AiSuggestion = & $WinGetAnalysisMod {
      param($O, $M)
      Get-WinGetParserResultSuggestion -Result ([pscustomobject]@{
          Family        = 'Advanced Installer'
          InstallerType = 'exe'
          Metadata      = $O
          MsiInfo       = $M
        })
    } $Outer $Unselected
    $AiSuggestion.ManifestFields.PSObject.Properties['ProductCode'] | Should -BeNullOrEmpty
    @($AiSuggestion.SuggestedNextSteps | Where-Object { $_ -like '*/exelang*' }) | Should -Not -BeNullOrEmpty
  }

  It 'parses /exelang strictly and protects multi-ARP entries sharing one UpgradeCode' {
    $UpdModule = Get-Module -All WinGetManifestUpdate | Select-Object -First 1
    $UpdModule | Should -Not -BeNullOrEmpty

    (& $UpdModule { Get-AdvancedInstallerCommandLineLanguageId -CommandLine '/exenoui /exelang 1031 /qn' }).Lcid | Should -Be '1031'
    (& $UpdModule { Get-AdvancedInstallerCommandLineLanguageId -CommandLine '/exelang:1031 /qn' }).Found | Should -BeFalse
    (& $UpdModule { Get-AdvancedInstallerCommandLineLanguageId -CommandLine '/exelang=1031 /qn' }).Found | Should -BeFalse
    (& $UpdModule { Get-AdvancedInstallerCommandLineLanguageId -CommandLine 'PROP="/exelang 1031" /qn' }).Found | Should -BeFalse
    (& $UpdModule { Get-AdvancedInstallerCommandLineLanguageId -CommandLine '/exelang 1031 /exelang 1033' }).Conflict | Should -BeTrue

    # Acceptance test #1: two ARP entries sharing the same UpgradeCode must not both be overwritten
    $SharedUpgrade = '{F036F415-628F-4FE1-A550-13AE231667EF}'
    $InstallerAmbiguous = [ordered]@{
      InstallerType          = 'exe'
      AppsAndFeaturesEntries = @(
        [ordered]@{ DisplayName = 'App EN'; ProductCode = '{2EC8D12C-9845-473A-A6D9-DF75172E5885}'; UpgradeCode = $SharedUpgrade }
        [ordered]@{ DisplayName = 'App DE'; ProductCode = '{E1877CD7-C18F-42CA-BB09-5F71A84BAD9E}'; UpgradeCode = $SharedUpgrade }
      )
    }
    $Diags = [Collections.Generic.List[object]]::new()
    & $UpdModule {
      param($Inst, $DiagCol, $Upg)
      Set-WinGetInstallerManifestMetadata -Installer $Inst -OldInstaller ([ordered]@{}) -InstallerEntry ([ordered]@{}) -Metadata ([ordered]@{
          DisplayName = 'App DE'
          ProductCode = '{E1877CD7-C18F-42CA-BB09-5F71A84BAD9E}'
          UpgradeCode = $Upg
        }) -ParserName 'Advanced Installer' -DiagnosticCollection $DiagCol -ConfirmedFamily
    } $InstallerAmbiguous $Diags $SharedUpgrade
    $InstallerAmbiguous.AppsAndFeaturesEntries[0].ProductCode | Should -Be '{2EC8D12C-9845-473A-A6D9-DF75172E5885}'
    $InstallerAmbiguous.AppsAndFeaturesEntries[0].DisplayName | Should -Be 'App EN'
    $InstallerAmbiguous.AppsAndFeaturesEntries[1].ProductCode | Should -Be '{E1877CD7-C18F-42CA-BB09-5F71A84BAD9E}'
    @($Diags | Where-Object { $_.Id -like '*AppsAndFeaturesEntries.MultipleMatches' }) | Should -HaveCount 1

    # When OldInstaller.ProductCode uniquely narrows the ARP entry, only that entry updates
    $InstallerNarrowed = [ordered]@{
      InstallerType          = 'exe'
      AppsAndFeaturesEntries = @(
        [ordered]@{ DisplayName = 'App EN'; ProductCode = '{2EC8D12C-9845-473A-A6D9-DF75172E5885}'; UpgradeCode = $SharedUpgrade }
        [ordered]@{ DisplayName = 'App DE'; ProductCode = '{00000000-0000-0000-0000-000000000001}'; UpgradeCode = $SharedUpgrade }
      )
    }
    $Diags2 = [Collections.Generic.List[object]]::new()
    & $UpdModule {
      param($Inst, $DiagCol, $Upg)
      Set-WinGetInstallerManifestMetadata -Installer $Inst -OldInstaller ([ordered]@{ ProductCode = '{00000000-0000-0000-0000-000000000001}' }) -InstallerEntry ([ordered]@{}) -Metadata ([ordered]@{
          ProductCode = '{E1877CD7-C18F-42CA-BB09-5F71A84BAD9E}'
          UpgradeCode = $Upg
        }) -ParserName 'Advanced Installer' -DiagnosticCollection $DiagCol -ConfirmedFamily
    } $InstallerNarrowed $Diags2 $SharedUpgrade
    $InstallerNarrowed.AppsAndFeaturesEntries[0].ProductCode | Should -Be '{2EC8D12C-9845-473A-A6D9-DF75172E5885}'
    $InstallerNarrowed.AppsAndFeaturesEntries[1].ProductCode | Should -Be '{E1877CD7-C18F-42CA-BB09-5F71A84BAD9E}'
  }
}

Describe 'Inno Setup explicit -Scope, IsAdminInstallMode, and variant isolation' {
  It 'evaluates IsAdminInstallMode statically only when deterministic scope is supplied' {
    $InnoScriptMod = Get-Module -All InnoScript | Select-Object -First 1
    $InnoScriptMod | Should -Not -BeNullOrEmpty

    $Results = & $InnoScriptMod {
      Import-InnoPascalScriptDependency
      $StrType = [IFPSLib.Types.PrimitiveType]::Create[string]()
      $ExtFunc = [IFPSLib.Emit.ExternalFunction]::new()
      $ExtFunc.Name = 'ISADMININSTALLMODE'
      $ExtFunc.Declaration = [IFPSLib.Emit.FDecl.Internal]::new()
      # Match real IFPSLib deserialization, which assigns UnknownType.Instance to external return types.
      $ExtFunc.ReturnArgument = [IFPSLib.Types.UnknownType]::Instance

      $Fn = [IFPSLib.Emit.ScriptFunction]::new()
      $Fn.Name = 'GetScopedDir'
      $Fn.ReturnArgument = $StrType
      $RetVar = $Fn.CreateReturnVariable()
      $FlagVar = [IFPSLib.Emit.LocalVariable]::Create(0)

      $RetInstr = [IFPSLib.Emit.Instruction]::Create([IFPSLib.Emit.OpCodes]::Ret)
      $MachineAssign = [IFPSLib.Emit.Instruction]::Create(
        [IFPSLib.Emit.OpCodes]::Assign,
        [IFPSLib.Emit.Operand]::Create($RetVar),
        [IFPSLib.Emit.Operand]::Create('{commonpf}\ScopedApp')
      )
      $CallMethod = [IFPSLib.Emit.Instruction].GetMethod('Create', [type[]]@([IFPSLib.Emit.OpCode], [IFPSLib.IFunction]))
      $CallInstr = $CallMethod.Invoke($null, [object[]]@([IFPSLib.Emit.OpCodes]::Call, $ExtFunc))
      $Fn.Instructions.Add([IFPSLib.Emit.Instruction]::Create([IFPSLib.Emit.OpCodes]::PushVar, [IFPSLib.Emit.Operand]::Create($FlagVar)))
      $Fn.Instructions.Add($CallInstr)
      $Fn.Instructions.Add([IFPSLib.Emit.Instruction]::Create([IFPSLib.Emit.OpCodes]::JumpNZ, $MachineAssign, [IFPSLib.Emit.Operand]::Create($FlagVar)))
      $Fn.Instructions.Add([IFPSLib.Emit.Instruction]::Create([IFPSLib.Emit.OpCodes]::Assign, [IFPSLib.Emit.Operand]::Create($RetVar), [IFPSLib.Emit.Operand]::Create('{userpf}\ScopedApp')))
      $Fn.Instructions.Add([IFPSLib.Emit.Instruction]::Create([IFPSLib.Emit.OpCodes]::Jump, $RetInstr))
      $Fn.Instructions.Add($MachineAssign)
      $Fn.Instructions.Add($RetInstr)

      [pscustomobject]@{
        None    = Get-InnoPascalScriptStaticReturnInfo -Function $Fn
        User    = Get-InnoPascalScriptStaticReturnInfo -Function $Fn -Scope 'user'
        Machine = Get-InnoPascalScriptStaticReturnInfo -Function $Fn -Scope 'machine'
      }
    }

    $Results.None.IsResolved | Should -BeFalse
    $Results.User.IsResolved | Should -BeTrue
    $Results.User.Value | Should -Be '{userpf}\ScopedApp'
    $Results.Machine.IsResolved | Should -BeTrue
    $Results.Machine.Value | Should -Be '{commonpf}\ScopedApp'
  }

  It 'resolves user and machine scopes on a real dual-scope Inno fixture and rejects unsupported scopes on single-scope Inno' {
    $DualFixture = Get-ChildItem (Resolve-DumplingsTestFixturePath -RelativePath 'Installers\Inno') -Recurse -File -Filter 'WinSCP-6.5.6-Setup.exe' -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $DualFixture) {
      Set-ItResult -Skipped -Because 'WinSCP-6.5.6-Setup.exe fixture is not cached.'
      return
    }
    $UserInfo = Get-InnoInfo -Path $DualFixture.FullName -Scope user
    $MachineInfo = Get-InnoInfo -Path $DualFixture.FullName -Scope machine

    $UserInfo.Scope | Should -Be 'user'
    $UserInfo.RequestedScope | Should -Be 'user'
    $UserInfo.EffectiveScope | Should -Be 'user'
    $UserInfo.DefaultInstallLocation | Should -Match '^%LocalAppData%\\Programs\\'
    $MachineInfo.Scope | Should -Be 'machine'
    $MachineInfo.RequestedScope | Should -Be 'machine'
    $MachineInfo.EffectiveScope | Should -Be 'machine'
    $MachineInfo.DefaultInstallLocation | Should -Match '^%ProgramFiles(?:\(x86\))?%\\'
    $MachineInfo.InstallLocations.user | Should -Be $UserInfo.DefaultInstallLocation
    $MachineInfo.InstallLocations.machine | Should -Be $MachineInfo.DefaultInstallLocation

    $SingleFixture = Get-ChildItem (Resolve-DumplingsTestFixturePath -RelativePath 'Installers\Inno') -Recurse -File -Filter 'BankLinkBooks.exe' -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($SingleFixture) {
      $BadScope = Get-InnoInfo -Path $SingleFixture.FullName -Scope user
      @($BadScope.Diagnostics | Where-Object Id -EQ 'Inno.Scope.UnsupportedRequestedScope') | Should -HaveCount 1
      $BadScope.UnresolvedFields | Should -Contain 'Scope'
      $BadScope.UnresolvedFields | Should -Contain 'DefaultInstallLocation'
      $BadScope.UnresolvedFields | Should -Contain 'ProductCode'
    }
  }

  It 'keeps scope-divergent DefaultInstallLocation and ProductCode isolated per variant in WinGetAnalysis' {
    $WinGetAnalysisMod = Get-Module -All WinGetAnalysis | Select-Object -First 1
    $WinGetAnalysisMod | Should -Not -BeNullOrEmpty

    # Acceptance test #2: machine location resolved, user location unresolved, AppId/ProductCode varies by scope
    $FakeMeta = [pscustomobject]@{
      InstallerType      = 'inno'
      ProductCode        = 'ScopedAppMachine_is1'
      DefaultInstallLocation = '%ProgramFiles%\ScopedApp'
      Scope              = 'machine'
      DefaultScope       = 'machine'
      SupportedScopes    = @('user', 'machine')
      SupportsDualScope  = $true
      UserScopeSwitch    = '/CURRENTUSER'
      MachineScopeSwitch = '/ALLUSERS'
      RequestedScope     = $null
      InstallLocations   = [pscustomobject]@{ user = $null; machine = '%ProgramFiles%\ScopedApp' }
      ScopeProductCodes  = [pscustomobject]@{ user = 'ScopedAppUser_is1'; machine = 'ScopedAppMachine_is1' }
      SupportedArchitectures = @('x64')
    }
    $FakeResult = [pscustomobject]@{
      Family        = 'Inno Setup'
      InstallerType = 'inno'
      Metadata      = $FakeMeta
      ProductCode   = 'ScopedAppMachine_is1'
    }

    $Suggestion = & $WinGetAnalysisMod {
      param($Res)
      Get-WinGetParserResultSuggestion -Result $Res
    } $FakeResult

    $Suggestion.ManifestFields.PSObject.Properties['ProductCode'] | Should -BeNullOrEmpty
    $Suggestion.ManifestFields.PSObject.Properties['InstallationMetadata'] | Should -BeNullOrEmpty

    $UserVariant = $Suggestion.ManifestVariants | Where-Object Name -EQ 'user' | Select-Object -First 1
    $MachineVariant = $Suggestion.ManifestVariants | Where-Object Name -EQ 'machine' | Select-Object -First 1
    $UserVariant | Should -Not -BeNullOrEmpty
    $MachineVariant | Should -Not -BeNullOrEmpty
    $UserVariant.ManifestFields.ProductCode | Should -Be 'ScopedAppUser_is1'
    $UserVariant.ManifestFields.PSObject.Properties['InstallationMetadata'] | Should -BeNullOrEmpty
    $MachineVariant.ManifestFields.ProductCode | Should -Be 'ScopedAppMachine_is1'
    $MachineVariant.ManifestFields.InstallationMetadata.DefaultInstallLocation | Should -Be '%ProgramFiles%\ScopedApp'

    # Explicit -Scope user must not copy user results onto a machine variant
    $FakeMetaScoped = $FakeMeta.PSObject.Copy()
    $FakeMetaScoped.RequestedScope = 'user'
    $FakeMetaScoped.Scope = 'user'
    $FakeMetaScoped.ProductCode = 'ScopedAppUser_is1'
    $FakeMetaScoped.DefaultInstallLocation = '%LocalAppData%\Programs\ScopedApp'
    $FakeResultScoped = [pscustomobject]@{
      Family        = 'Inno Setup'
      InstallerType = 'inno'
      Metadata      = $FakeMetaScoped
      ProductCode   = 'ScopedAppUser_is1'
    }
    $ScopedSuggestion = & $WinGetAnalysisMod {
      param($Res)
      Get-WinGetParserResultSuggestion -Result $Res
    } $FakeResultScoped
    @($ScopedSuggestion.ManifestVariants.Name) | Should -Be @('user')
  }
}

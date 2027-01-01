. (Join-Path $PSScriptRoot '..\Support\TestBootstrap.ps1')
. (Join-Path $PSScriptRoot '..\Support\WinGetManifestTestSetup.ps1')

Describe 'WinGet known installer manifest updates' -Tag Unit {
  InModuleScope WinGetManifestUpdate {
    BeforeAll {
      $ModuleRoot = (Get-Module WinGetManifestUpdate).ModuleBase
      Import-Module (Join-Path $ModuleRoot '../../../Installer.Toolkit/Libraries/Infrastructure/InstallerFamilyRegistry.psm1') -Scope Local -ErrorAction Stop
    }

    BeforeEach {
      $Script:InstallerPath = Join-Path $TestDrive 'installer.exe'
      [IO.File]::WriteAllBytes($Script:InstallerPath, [byte[]](1, 2, 3, 4))
      $Script:InstallerUrl = 'https://example.test/installer.exe'
      $Script:InstallerFiles = [ordered]@{ $Script:InstallerUrl = $Script:InstallerPath }
      $Script:LogMessages = [System.Collections.Generic.List[object]]::new()
      $Script:Logger = { param($Message, $Level) $Script:LogMessages.Add([pscustomobject]@{ Message = $Message; Level = $Level }) }
      Mock Get-WinGetInstallerReleaseDate { return $null }
    }

    It 'uses the preset-selected MSI family rather than the native reader' {
      Mock Get-EnabledInstallerFamilyRegistry { [pscustomobject]@{ ByName = @{ msi = $true } } }
      Mock Invoke-InstallerFamilyOperation {
        [pscustomobject]@{
          Applicability = 'match'; DiagnosticKind = $null
          Result = [pscustomobject]@{ InstallerType = 'wix'; ProductCode = '{11111111-1111-1111-1111-111111111111}'; Diagnostics = @() }
        }
      }
      Mock Get-MsiInstallerInfo { throw 'The native backend must not run when a family is selected.' }
      $Result = Get-WinGetKnownInstallerManifestInfo -Path $Script:InstallerPath -InstallerType wix
      $Result.InputObject[0].ProductCode | Should -BeExactly '{11111111-1111-1111-1111-111111111111}'
      Should -Invoke Invoke-InstallerFamilyOperation -Exactly 1 -ParameterFilter { $Family -ceq 'msi' -and $Operation -ceq 'Inspect' }
      Should -Invoke Get-MsiInstallerInfo -Exactly 0
    }

    It 'updates the hash without extracting or analyzing when installer analysis is skipped' {
      Mock Get-WinGetKnownInstallerManifestInfo { throw 'The declared parser must not run' }
      Mock Get-WinGetInstallerAnalysis { throw 'The generic analyzer must not run' }
      Mock Expand-TempArchive { throw 'Nested payload extraction must not run' }
      $ArchiveUrl = 'https://example.test/package.zip'
      $Installer = [ordered]@{
        Architecture         = 'x64'
        InstallerType        = 'zip'
        NestedInstallerType  = 'nullsoft'
        NestedInstallerFiles = @([ordered]@{ RelativeFilePath = 'payload\setup.exe' })
        InstallerUrl         = $ArchiveUrl
        ProductCode          = 'Existing.Product'
      }

      $Result = Update-WinGetInstallerManifestInstallerMetadata -Installer $Installer -OldInstaller ($Installer | Copy-Object) -InstallerEntry ([ordered]@{}) -InstallerFiles ([ordered]@{ $ArchiveUrl = $Script:InstallerPath }) -SkipInstallerAnalysis -Logger $Script:Logger

      $Result.InstallerSha256 | Should -Be (Get-FileHash -LiteralPath $Script:InstallerPath -Algorithm SHA256).Hash
      $Result.ProductCode | Should -Be 'Existing.Product'
      Should -Invoke Get-WinGetKnownInstallerManifestInfo -Exactly 0
      Should -Invoke Get-WinGetInstallerAnalysis -Exactly 0
      Should -Invoke Expand-TempArchive -Exactly 0
    }

    It 'Excludes non-authoritative parser fields from manifest metadata' {
      $Metadata = ConvertTo-WinGetInstallerManifestMetadata -InputObject @([pscustomobject]@{
          PackageName          = 'Parser package name'
          Scope                = 'machine'
          Protocols            = @('parser-protocol')
          FileExtensions       = @('parserext')
          Dependencies         = [ordered]@{ PackageDependencies = @([ordered]@{ PackageIdentifier = 'Parser.Dependency' }) }
          ElevationRequirement = 'elevationRequired'
        }) -InstallerType 'exe' -OldInstaller ([ordered]@{})

      $Metadata.Contains('DisplayName') | Should -BeFalse
      foreach ($Field in @('Scope', 'ElevationRequirement', 'Protocols', 'FileExtensions', 'Dependencies')) {
        $Metadata.Contains($Field) | Should -BeFalse
      }
    }

    It 'Preserves an existing elevation requirement despite parser evidence' {
      $Installer = [ordered]@{
        Architecture         = 'x64'
        InstallerType        = 'wix'
        ProductCode          = '{OLD-PRODUCT}'
        ElevationRequirement = 'elevatesSelf'
      }
      $Metadata = [ordered]@{
        ProductCode          = '{NEW-PRODUCT}'
        ElevationRequirement = 'elevationRequired'
        ArpProfile           = New-InstallerArpProfile -State Present -IdentityMode Single -Entries @((New-InstallerArpEntry -ProductCode '{NEW-PRODUCT}' -InstallerType 'wix'))
      }

      Set-WinGetInstallerManifestMetadata -Installer $Installer -OldInstaller ($Installer | Copy-Object) -InstallerEntry ([ordered]@{}) -Metadata $Metadata -ParserName 'Windows Installer' -DiagnosticCollection ([Collections.Generic.List[object]]::new())

      $Installer.ProductCode | Should -Be '{NEW-PRODUCT}'
      $Installer.ElevationRequirement | Should -Be 'elevatesSelf'
    }

    It 'Preserves different elevation requirements on scope-specific entries' {
      $Installers = @(
        [ordered]@{
          Architecture         = 'x64'
          InstallerType        = 'exe'
          Scope                = 'user'
          ElevationRequirement = 'elevationProhibited'
          ProductCode          = 'User.Product'
        },
        [ordered]@{
          Architecture         = 'x64'
          InstallerType        = 'exe'
          Scope                = 'machine'
          ElevationRequirement = 'elevationRequired'
          ProductCode          = 'Machine.Product'
        }
      )

      foreach ($Installer in $Installers) {
        $Metadata = [ordered]@{
          ProductCode          = "Updated.$($Installer.Scope).Product"
          ElevationRequirement = 'elevatesSelf'
          ArpProfile           = New-InstallerArpProfile -State Present -IdentityMode Single -Entries @((New-InstallerArpEntry -ProductCode "Updated.$($Installer.Scope).Product" -InstallerType 'exe'))
        }
        Set-WinGetInstallerManifestMetadata -Installer $Installer -OldInstaller ($Installer | Copy-Object) -InstallerEntry ([ordered]@{}) -Metadata $Metadata -ParserName 'Generic EXE' -DiagnosticCollection ([Collections.Generic.List[object]]::new())
      }

      $Installers[0].ProductCode | Should -Be 'Updated.user.Product'
      $Installers[0].ElevationRequirement | Should -Be 'elevationProhibited'
      $Installers[1].ProductCode | Should -Be 'Updated.machine.Product'
      $Installers[1].ElevationRequirement | Should -Be 'elevationRequired'
    }

    It 'Does not add an elevation requirement that was not authored' {
      $Installer = [ordered]@{
        Architecture  = 'x64'
        InstallerType = 'wix'
        ProductCode   = '{OLD-PRODUCT}'
      }
      $Metadata = [ordered]@{
        ProductCode          = '{NEW-PRODUCT}'
        ElevationRequirement = 'elevationRequired'
        ArpProfile           = New-InstallerArpProfile -State Present -IdentityMode Single -Entries @((New-InstallerArpEntry -ProductCode '{NEW-PRODUCT}' -InstallerType 'wix'))
      }

      Set-WinGetInstallerManifestMetadata -Installer $Installer -OldInstaller ($Installer | Copy-Object) -InstallerEntry ([ordered]@{}) -Metadata $Metadata -ParserName 'Windows Installer' -DiagnosticCollection ([Collections.Generic.List[object]]::new())

      $Installer.ProductCode | Should -Be '{NEW-PRODUCT}'
      $Installer.Contains('ElevationRequirement') | Should -BeFalse
    }

    It 'Updates NSIS ProductCode and AppsAndFeaturesEntries from one parser result' {
      Mock Get-WinGetInstallerAnalysis { throw 'The analyzer should not run after a successful declared parser' }
      Mock Get-NSISInfo {
        param($Path, $Architecture)
        $Architecture | Should -Be 'x64'
        [pscustomobject]@{
          ProductCode                = 'New.NSIS.Product'
          DisplayName                = 'New NSIS Name'
          DisplayVersion             = '2.0.0'
          Publisher                  = 'New NSIS Publisher'
          WritesAppsAndFeaturesEntry = $true
          ArpProfile                 = New-InstallerArpProfile -State Present -IdentityMode Single -Entries @(
            New-InstallerArpEntry -ProductCode 'New.NSIS.Product' -DisplayName 'New NSIS Name' -DisplayVersion '2.0.0' -Publisher 'New NSIS Publisher' -InstallerType 'nullsoft'
          )
        }
      }
      $Installer = [ordered]@{
        Architecture           = 'x64'
        InstallerType          = 'nullsoft'
        InstallerUrl           = $Script:InstallerUrl
        ProductCode            = 'Old.NSIS.Product'
        AppsAndFeaturesEntries = @([ordered]@{
            DisplayName    = 'Old NSIS Name'
            DisplayVersion = '1.0.0'
            Publisher      = 'Old NSIS Publisher'
            ProductCode    = 'Old.NSIS.Product'
          })
      }
      $OldInstaller = $Installer | Copy-Object

      $Result = Update-WinGetInstallerManifestInstallerMetadata -Installer $Installer -OldInstaller $OldInstaller -InstallerEntry ([ordered]@{}) -InstallerFiles $Script:InstallerFiles -Logger $Script:Logger

      $Result.ProductCode | Should -Be 'New.NSIS.Product'
      $Result.AppsAndFeaturesEntries[0].DisplayName | Should -Be 'New NSIS Name'
      $Result.AppsAndFeaturesEntries[0].DisplayVersion | Should -Be '2.0.0'
      $Result.AppsAndFeaturesEntries[0].Publisher | Should -Be 'New NSIS Publisher'
      $Result.AppsAndFeaturesEntries[0].Contains('ProductCode') | Should -BeFalse
      Should -Invoke Get-NSISInfo -Exactly 1
      Should -Invoke Get-NSISInfo -Exactly 1 -ParameterFilter { $Architecture -eq 'x64' -and $FileSystemComplete }
      Should -Invoke Get-WinGetInstallerAnalysis -Exactly 0
    }

    It 'Warns about an electron-builder architecture mismatch without changing the entry architecture' {
      Mock Get-NSISInfo {
        [pscustomobject]@{
          InstallerType              = 'nullsoft'
          ProductCode                = 'ElectronBuilder.Product'
          WritesAppsAndFeaturesEntry = $true
          ArpProfile                 = New-InstallerArpProfile -State Present -IdentityMode Single -Entries @((New-InstallerArpEntry -ProductCode 'ElectronBuilder.Product' -InstallerType 'nullsoft'))
          Diagnostics                = @(
            New-InstallerDiagnostic -Id 'NSIS.ElectronBuilder.ArchitectureMismatch' -Source NSIS -Message 'The electron-builder installer packages x64, not the requested x86 architecture.' -Kind Mismatch -Areas Metadata, Installability -AffectedFields Architecture
          )
        }
      }
      $Installer = [ordered]@{
        Architecture  = 'x86'
        InstallerType = 'nullsoft'
        InstallerUrl  = $Script:InstallerUrl
        ProductCode   = 'Old.Product'
      }

      $Result = Update-WinGetInstallerManifestInstallerMetadata -Installer $Installer -OldInstaller ($Installer | Copy-Object) -InstallerEntry ([ordered]@{}) -InstallerFiles $Script:InstallerFiles -Logger $Script:Logger

      $Result.Architecture | Should -Be 'x86'
      $Result.ProductCode | Should -Be 'ElectronBuilder.Product'
      @($Script:LogMessages | Where-Object { $_.Message -match 'NSIS.ElectronBuilder.ArchitectureMismatch' -and $_.Level -eq 'Warning' }) | Should -HaveCount 1
      Should -Invoke Get-NSISInfo -Exactly 1 -ParameterFilter { $Architecture -eq 'x86' }
    }

    It 'Uses each installer entry architecture when one NSIS URL exposes different ProductCodes' {
      Mock Get-WinGetInstallerAnalysis { throw 'The analyzer should not run after a successful declared parser' }
      Mock Get-NSISInfo {
        param($Path, $Architecture)
        $Code = $Architecture -eq 'x64' ? 'BitComet_x64' : 'BitComet'
        [pscustomobject]@{
          InstallerType              = 'Nullsoft'
          ProductCode                = $Code
          DisplayName                = 'BitComet 2.21'
          DisplayVersion             = '2.21'
          Publisher                  = 'CometNetwork'
          WritesAppsAndFeaturesEntry = $true
          ArpProfile                 = New-InstallerArpProfile -State Present -IdentityMode Single -Entries @(
            New-InstallerArpEntry -ProductCode $Code -DisplayName 'BitComet 2.21' -DisplayVersion '2.21' -Publisher 'CometNetwork' -InstallerType 'nullsoft'
          )
          Diagnostics                = @()
        }
      }

      $Results = foreach ($Architecture in @('x86', 'x64')) {
        $Installer = [ordered]@{
          Architecture  = $Architecture
          InstallerType = 'nullsoft'
          InstallerUrl  = $Script:InstallerUrl
          ProductCode   = 'Old.ProductCode'
        }
        Update-WinGetInstallerManifestInstallerMetadata -Installer $Installer -OldInstaller ($Installer | Copy-Object) -InstallerEntry ([ordered]@{}) -InstallerFiles $Script:InstallerFiles -Logger $Script:Logger
      }

      $Results[0].ProductCode | Should -Be 'BitComet'
      $Results[1].ProductCode | Should -Be 'BitComet_x64'
      Should -Invoke Get-NSISInfo -Exactly 1 -ParameterFilter { $Architecture -eq 'x86' }
      Should -Invoke Get-NSISInfo -Exactly 1 -ParameterFilter { $Architecture -eq 'x64' }
    }

    It 'Uses each installer entry scope when one NSIS URL exposes different ProductCodes' {
      Mock Get-WinGetInstallerAnalysis { throw 'The analyzer should not run after a successful declared parser' }
      Mock Get-NSISInfo {
        param($Path, $Architecture, $Scope)
        $Code = $Scope -eq 'user' ? 'DBeaver (current user)' : 'DBeaver'
        $Name = $Scope -eq 'user' ? 'DBeaver 26.1.3 (current user)' : 'DBeaver 26.1.3'
        [pscustomobject]@{
          InstallerType              = 'Nullsoft'
          ProductCode                = $Code
          DisplayName                = $Name
          DisplayVersion             = '26.1.3'
          Publisher                  = 'DBeaver Corp'
          Scope                      = $Scope
          WritesAppsAndFeaturesEntry = $true
          ArpProfile                 = New-InstallerArpProfile -State Present -IdentityMode Single -Entries @(
            New-InstallerArpEntry -ProductCode $Code -DisplayName $Name -DisplayVersion '26.1.3' -Publisher 'DBeaver Corp' -InstallerType 'nullsoft'
          )
          Diagnostics                = @()
        }
      }

      $Results = foreach ($Scope in @('user', 'machine')) {
        $Installer = [ordered]@{
          Architecture  = 'x64'
          InstallerType = 'nullsoft'
          Scope         = $Scope
          InstallerUrl  = $Script:InstallerUrl
          ProductCode   = 'Old.ProductCode'
        }
        Update-WinGetInstallerManifestInstallerMetadata -Installer $Installer -OldInstaller ($Installer | Copy-Object) -InstallerEntry ([ordered]@{}) -InstallerFiles $Script:InstallerFiles -Logger $Script:Logger
      }

      $Results[0].ProductCode | Should -Be 'DBeaver (current user)'
      $Results[1].ProductCode | Should -Be 'DBeaver'
      Should -Invoke Get-NSISInfo -Exactly 1 -ParameterFilter { $Scope -eq 'user' }
      Should -Invoke Get-NSISInfo -Exactly 1 -ParameterFilter { $Scope -eq 'machine' }
    }

    It 'Passes authored NSIS custom switches through the virtual silent command line' {
      Mock Get-WinGetInstallerAnalysis { throw 'The analyzer should not run after a successful declared parser' }
      Mock Get-NSISInfo {
        param($Path, $Architecture, $Scope, $CommandLine)
        [pscustomobject]@{
          InstallerType              = 'Nullsoft'
          ProductCode                = 'MultiCommander x64'
          DisplayName                = 'MultiCommander (x64)'
          DisplayVersion             = '16.2.0.3205'
          Publisher                  = 'Mathias Svensson'
          Scope                      = $Scope
          WritesAppsAndFeaturesEntry = $true
          ArpProfile                 = New-InstallerArpProfile -State Present -IdentityMode Single -Entries @(
            New-InstallerArpEntry -ProductCode 'MultiCommander x64' -DisplayName 'MultiCommander (x64)' -DisplayVersion '16.2.0.3205' -Publisher 'Mathias Svensson' -InstallerType 'nullsoft'
          )
          Diagnostics                = @()
        }
      }
      $Installer = [ordered]@{
        Architecture      = 'x64'
        InstallerType     = 'nullsoft'
        Scope             = 'user'
        InstallerSwitches = [ordered]@{ Custom = '/InstallMode=User' }
        InstallerUrl      = $Script:InstallerUrl
        ProductCode       = 'MultiCommander x64'
      }

      $Result = Update-WinGetInstallerManifestInstallerMetadata -Installer $Installer -OldInstaller ($Installer | Copy-Object) -InstallerEntry ([ordered]@{}) -InstallerFiles $Script:InstallerFiles -Logger $Script:Logger

      $Result.ProductCode | Should -Be 'MultiCommander x64'
      Should -Invoke Get-NSISInfo -Exactly 1 -ParameterFilter {
        $Scope -eq 'user' -and $CommandLine -match '^".+" /S /InstallMode=User$'
      }
    }

    It 'Does not reuse same-URL NSIS metadata across different scopes' {
      Mock Get-WinGetInstallerAnalysis { throw 'The analyzer should not run after a successful declared parser' }
      Mock Get-NSISInfo {
        param($Path, $Architecture, $Scope)
        $Code = $Scope -eq 'user' ? 'DBeaver (current user)' : 'DBeaver'
        $Name = $Scope -eq 'user' ? 'DBeaver 26.1.3 (current user)' : 'DBeaver 26.1.3'
        [pscustomobject]@{
          InstallerType              = 'Nullsoft'
          ProductCode                = $Code
          DisplayName                = $Name
          DisplayVersion             = '26.1.3'
          Publisher                  = 'DBeaver Corp'
          WritesAppsAndFeaturesEntry = $true
          ArpProfile                 = New-InstallerArpProfile -State Present -IdentityMode Single -Entries @(
            New-InstallerArpEntry -ProductCode $Code -DisplayName $Name -DisplayVersion '26.1.3' -Publisher 'DBeaver Corp' -InstallerType 'nullsoft'
          )
          Diagnostics                = @()
        }
      }
      $OldInstallers = @(
        [ordered]@{ Architecture = 'x64'; InstallerType = 'nullsoft'; Scope = 'user'; InstallerUrl = 'https://example.test/old.exe'; ProductCode = 'Old.User' },
        [ordered]@{ Architecture = 'x64'; InstallerType = 'nullsoft'; Scope = 'machine'; InstallerUrl = 'https://example.test/old.exe'; ProductCode = 'Old.Machine' }
      )
      $InstallerEntries = @(
        [ordered]@{ Architecture = 'x64'; Scope = 'user'; InstallerUrl = $Script:InstallerUrl },
        [ordered]@{ Architecture = 'x64'; Scope = 'machine'; InstallerUrl = $Script:InstallerUrl }
      )

      $Results = Update-WinGetInstallerManifestInstallers -OldInstallers $OldInstallers -InstallerEntries $InstallerEntries -InstallerFiles $Script:InstallerFiles -Logger $Script:Logger

      $Results[0].ProductCode | Should -Be 'DBeaver (current user)'
      $Results[1].ProductCode | Should -Be 'DBeaver'
      Should -Invoke Get-NSISInfo -Exactly 1 -ParameterFilter { $Scope -eq 'user' }
      Should -Invoke Get-NSISInfo -Exactly 1 -ParameterFilter { $Scope -eq 'machine' }
    }

    It 'Updates source-derived Inno ProductCode and directory metadata' {
      Mock Get-InnoInfo {
        [pscustomobject]@{
          ProductCode                = '{A2CA08B5-C756-463E-B13D-F051F4F11F0B}_is1'
          DisplayName                = 'Kiro'
          DisplayVersion             = '3.0.0'
          Publisher                  = 'Amazon Web Services'
          DefaultInstallLocation     = '%LocalAppData%\Programs\Kiro'
          WritesAppsAndFeaturesEntry = $true
          ArpProfile                 = New-InstallerArpProfile -State Present -IdentityMode Single -Entries @(
            New-InstallerArpEntry -ProductCode '{A2CA08B5-C756-463E-B13D-F051F4F11F0B}_is1' -DisplayName 'Kiro' -DisplayVersion '3.0.0' -Publisher 'Amazon Web Services' -InstallerType 'inno'
          )
        }
      }
      $Installer = [ordered]@{
        Architecture           = 'x86'
        InstallerType          = 'inno'
        InstallerUrl           = $Script:InstallerUrl
        ProductCode            = '{{A2CA08B5-C756-463E-B13D-F051F4F11F0B}_is1'
        InstallationMetadata   = [ordered]@{
          DefaultInstallLocation = '{userpf}\Kiro'
        }
        AppsAndFeaturesEntries = @([ordered]@{
            DisplayName    = 'Old Inno Name'
            DisplayVersion = '2.0.0'
            Publisher      = 'Old Inno Publisher'
            ProductCode    = '{{A2CA08B5-C756-463E-B13D-F051F4F11F0B}_is1'
          })
      }
      $OldInstaller = $Installer | Copy-Object

      $Result = Update-WinGetInstallerManifestInstallerMetadata -Installer $Installer -OldInstaller $OldInstaller -InstallerEntry ([ordered]@{}) -InstallerFiles $Script:InstallerFiles -Logger $Script:Logger

      $Result.ProductCode | Should -Be '{A2CA08B5-C756-463E-B13D-F051F4F11F0B}_is1'
      $Result.InstallationMetadata.DefaultInstallLocation | Should -Be '%LocalAppData%\Programs\Kiro'
      $Result.AppsAndFeaturesEntries[0].DisplayName | Should -Be 'Kiro'
      $Result.AppsAndFeaturesEntries[0].DisplayVersion | Should -Be '3.0.0'
      $Result.AppsAndFeaturesEntries[0].Publisher | Should -Be 'Amazon Web Services'
      $Result.AppsAndFeaturesEntries[0].Contains('ProductCode') | Should -BeFalse
      Should -Invoke Get-InnoInfo -Exactly 1
    }

    It 'Preserves existing Inno fields when their values use runtime constants' {
      Mock Get-InnoInfo {
        [pscustomobject]@{
          ProductCode                = $null
          DisplayName                = $null
          DisplayVersion             = $null
          Publisher                  = $null
          DefaultInstallLocation     = $null
          UnresolvedFields           = @('ProductCode', 'DisplayName', 'DisplayVersion', 'Publisher', 'DefaultInstallLocation')
          WritesAppsAndFeaturesEntry = $true
          ArpProfile                 = New-InstallerArpProfile -State Present -IdentityMode Unknown -UnresolvedFields @('ProductCode', 'DisplayName', 'DisplayVersion', 'Publisher')
        }
      }
      $Installer = [ordered]@{
        Architecture           = 'x64'
        InstallerType          = 'inno'
        InstallerUrl           = $Script:InstallerUrl
        ProductCode            = 'Existing.Product_is1'
        InstallationMetadata   = [ordered]@{ DefaultInstallLocation = '%LocalAppData%\Existing' }
        AppsAndFeaturesEntries = @([ordered]@{
            DisplayName    = 'Existing Name'
            DisplayVersion = '1.0.0'
            Publisher      = 'Existing Publisher'
            ProductCode    = 'Existing.Product_is1'
          })
      }
      $OldInstaller = $Installer | Copy-Object

      $Result = Update-WinGetInstallerManifestInstallerMetadata -Installer $Installer -OldInstaller $OldInstaller -InstallerEntry ([ordered]@{}) -InstallerFiles $Script:InstallerFiles -Logger $Script:Logger

      $Result.ProductCode | Should -Be 'Existing.Product_is1'
      $Result.InstallationMetadata.DefaultInstallLocation | Should -Be '%LocalAppData%\Existing'
      $Result.AppsAndFeaturesEntries[0].DisplayName | Should -Be 'Existing Name'
      $Result.AppsAndFeaturesEntries[0].DisplayVersion | Should -Be '1.0.0'
      $Result.AppsAndFeaturesEntries[0].Publisher | Should -Be 'Existing Publisher'
      $Result.AppsAndFeaturesEntries[0].ProductCode | Should -Be 'Existing.Product_is1'
      $Script:LogMessages.Where({ $_.Level -eq 'Warning' }) | Should -BeNullOrEmpty
    }

    It 'Preserves existing ARP metadata with a warning when the outer Inno installer cannot own it' {
      Mock Get-InnoInfo {
        [pscustomobject]@{
          ProductCode                = 'Outer.Inno.Product'
          DisplayName                = 'Outer Inno Name'
          DisplayVersion             = '4.0.0'
          Publisher                  = 'Outer Inno Publisher'
          WritesAppsAndFeaturesEntry = $false
          ArpProfile                 = New-InstallerArpProfile -State None -IdentityMode Unknown -OwnerKind Unknown
        }
      }
      $Installer = [ordered]@{
        Architecture           = 'x64'
        InstallerType          = 'inno'
        InstallerUrl           = $Script:InstallerUrl
        ProductCode            = 'Nested.Product'
        AppsAndFeaturesEntries = @([ordered]@{
            DisplayName    = 'Nested Product'
            DisplayVersion = '1.0.0'
            ProductCode    = 'Nested.Product'
            InstallerType  = 'exe'
          })
      }
      $OldInstaller = $Installer | Copy-Object

      $Result = Update-WinGetInstallerManifestInstallerMetadata -Installer $Installer -OldInstaller $OldInstaller -InstallerEntry ([ordered]@{}) -InstallerFiles $Script:InstallerFiles -Logger $Script:Logger

      $Result.ProductCode | Should -Be 'Nested.Product'
      $Result.AppsAndFeaturesEntries[0].ProductCode | Should -Be 'Nested.Product'
      ($Script:LogMessages.Message -join "`n") | Should -Match 'Inno Setup reports that the outer installer does not write a visible Apps & Features entry'
      Should -Invoke Get-InnoInfo -Exactly 1
    }

    It 'Preserves existing ARP metadata for a source-backed NSIS nested-payload wrapper' {
      Mock Get-NSISInfo {
        [pscustomobject]@{
          InstallerType                 = 'Nullsoft'
          WritesAppsAndFeaturesEntry    = $false
          DelegatesAppsAndFeaturesEntry = $true
          ExtractedFiles                = @('$PLUGINSDIR\setup.exe')
          ArpProfile                    = New-InstallerArpProfile -State None -IdentityMode Unknown -OwnerKind NestedPayload
          Diagnostics                   = @(
            New-InstallerDiagnostic -Id 'NSIS.NestedPayload.ArpOwner' -Source NSIS -Message 'Nested installer owns ARP registration' -Kind Risk -Areas Metadata, Installability -AffectedFields ProductCode, AppsAndFeaturesEntries
          )
        }
      }
      $Installer = [ordered]@{
        Architecture           = 'x64'
        InstallerType          = 'nullsoft'
        InstallerUrl           = $Script:InstallerUrl
        ProductCode            = 'Nested.Product'
        AppsAndFeaturesEntries = @([ordered]@{ DisplayVersion = '1.0.0'; InstallerType = 'exe' })
      }

      $Result = Update-WinGetInstallerManifestInstallerMetadata -Installer $Installer -OldInstaller ($Installer | Copy-Object) -InstallerEntry ([ordered]@{}) -InstallerFiles $Script:InstallerFiles -Logger $Script:Logger

      $Result.ProductCode | Should -Be 'Nested.Product'
      $Result.AppsAndFeaturesEntries[0].DisplayVersion | Should -Be '1.0.0'
      $Script:LogMessages.Message | Should -Contain '[NSIS.NestedPayload.ArpOwner] NSIS: Nested installer owns ARP registration'
      ($Script:LogMessages.Message -join "`n") | Should -Match 'NSIS reports that the outer installer does not write a visible Apps & Features entry'
    }

    It 'Validates NSIS even when the task explicitly supplies matching fields' {
      Mock Get-NSISInfo {
        [pscustomobject]@{
          InstallerType              = 'Nullsoft'
          ProductCode                = 'Parsed.Product'
          DisplayName                = 'Parsed Product'
          DisplayVersion             = '2.0.0'
          Publisher                  = 'Parsed Publisher'
          WritesAppsAndFeaturesEntry = $true
          ArpProfile                 = New-InstallerArpProfile -State Present -IdentityMode Single -Entries @(
            New-InstallerArpEntry -ProductCode 'Parsed.Product' -DisplayName 'Parsed Product' -DisplayVersion '2.0.0' -Publisher 'Parsed Publisher' -InstallerType 'nullsoft'
          )
        }
      }
      $Installer = [ordered]@{
        Architecture  = 'x64'
        InstallerType = 'nullsoft'
        InstallerUrl  = $Script:InstallerUrl
        ProductCode   = 'Old.NSIS.Product'
      }

      $Result = Update-WinGetInstallerManifestInstallerMetadata -Installer $Installer -OldInstaller ($Installer | Copy-Object) -InstallerEntry ([ordered]@{
          ProductCode            = 'Task.Product'
          AppsAndFeaturesEntries = @([ordered]@{ DisplayName = 'Task Product' })
        }) -InstallerFiles $Script:InstallerFiles -Logger $Script:Logger

      $Result.ProductCode | Should -Be 'Old.NSIS.Product'
      Should -Invoke Get-NSISInfo -Exactly 1
    }

    It 'Updates MSI fields from one aggregate parser result' {
      Mock Get-MsiInstallerInfo {
        [pscustomobject]@{
          ProductCode                  = '{NEW-PRODUCT}'
          DisplayName                  = 'New MSI Product'
          DisplayVersion               = '2.0.0'
          Publisher                    = 'New MSI Publisher'
          UpgradeCode                  = '{UPGRADE}'
          AllUsers                     = '1'
          InstallerBuilder             = 'Advanced Installer'
          AppsAndFeaturesProductCode   = '{NEW-PRODUCT}.msq'
          AppsAndFeaturesInstallerType = 'exe'
          Protocols                    = @('new-protocol')
          FileExtensions               = @('newext')
          Dependencies                 = [ordered]@{ PackageDependencies = @([ordered]@{ PackageIdentifier = 'New.Dependency' }) }
          ArpProfile                   = New-InstallerArpProfile -State Present -IdentityMode Single -Entries @(
            New-InstallerArpEntry -ProductCode '{NEW-PRODUCT}.msq' -NativeProductCode '{NEW-PRODUCT}' -UpgradeCode '{UPGRADE}' -DisplayName 'New MSI Product' -DisplayVersion '2.0.0' -Publisher 'New MSI Publisher' -InstallerType 'exe'
          )
        }
      }
      $Installer = [ordered]@{
        Architecture           = 'x64'
        InstallerType          = 'msi'
        InstallerUrl           = $Script:InstallerUrl
        ProductCode            = '{OLD-PRODUCT}.msq'
        Protocols              = @('old-protocol')
        FileExtensions         = @('oldext')
        Dependencies           = [ordered]@{ PackageDependencies = @([ordered]@{ PackageIdentifier = 'Old.Dependency' }) }
        AppsAndFeaturesEntries = @([ordered]@{
            DisplayName    = 'Old MSI Product'
            DisplayVersion = '1.0.0'
            Publisher      = 'Old MSI Publisher'
            ProductCode    = '{OLD-PRODUCT}.msq'
            UpgradeCode    = '{UPGRADE}'
            InstallerType  = 'msi'
          })
      }

      $Result = Update-WinGetInstallerManifestInstallerMetadata -Installer $Installer -OldInstaller ($Installer | Copy-Object) -InstallerEntry ([ordered]@{}) -InstallerFiles $Script:InstallerFiles -Logger $Script:Logger

      $Result.ProductCode | Should -Be '{NEW-PRODUCT}.msq'
      $Result.Protocols | Should -Be @('old-protocol')
      $Result.FileExtensions | Should -Be @('oldext')
      $Result.Dependencies.PackageDependencies[0].PackageIdentifier | Should -Be 'Old.Dependency'
      $Result.AppsAndFeaturesEntries[0].DisplayName | Should -Be 'New MSI Product'
      $Result.AppsAndFeaturesEntries[0].Publisher | Should -Be 'New MSI Publisher'
      $Result.AppsAndFeaturesEntries[0].InstallerType | Should -Be 'exe'
      Should -Invoke Get-MsiInstallerInfo -Exactly 1
    }

    It 'Updates retained MSI metadata when the task only supplies the installer URL' {
      Mock Get-WinGetManifestSchema {
        [ordered]@{
          definitions = [ordered]@{
            Installer = [ordered]@{ properties = [ordered]@{ InstallerUrl = [ordered]@{} } }
          }
          properties  = [ordered]@{
            Installers = [ordered]@{
              items = [ordered]@{ properties = [ordered]@{ InstallerUrl = [ordered]@{} } }
            }
          }
        }
      }
      Mock Test-YamlObject { $true }
      Mock Get-MsiInstallerInfo {
        [pscustomobject]@{
          ProductCode                  = '{NEW-PRODUCT}'
          DisplayName                  = 'New MSI Product'
          DisplayVersion               = '2.0.0'
          Publisher                    = 'New MSI Publisher'
          UpgradeCode                  = '{NEW-UPGRADE}'
          AllUsers                     = '1'
          InstallerBuilder             = 'MSI'
          AppsAndFeaturesInstallerType = 'msi'
          ArpProfile                   = New-InstallerArpProfile -State Present -IdentityMode Single -Entries @(
            New-InstallerArpEntry -ProductCode '{NEW-PRODUCT}' -UpgradeCode '{NEW-UPGRADE}' -DisplayName 'New MSI Product' -DisplayVersion '2.0.0' -Publisher 'New MSI Publisher' -InstallerType 'msi'
          )
        }
      }
      $OldInstaller = [ordered]@{
        Architecture           = 'x64'
        InstallerType          = 'msi'
        InstallerUrl           = 'https://example.test/old-installer.msi'
        InstallerSha256        = 'OLD-HASH'
        ProductCode            = '{OLD-PRODUCT}'
        AppsAndFeaturesEntries = @([ordered]@{
            DisplayName    = 'Old MSI Product'
            DisplayVersion = '1.0.0'
            Publisher      = 'Old MSI Publisher'
            ProductCode    = '{OLD-PRODUCT}'
            UpgradeCode    = '{OLD-UPGRADE}'
            InstallerType  = 'msi'
          })
      }
      $InstallerEntry = [ordered]@{
        Architecture = 'x64'
        InstallerUrl = $Script:InstallerUrl
      }

      $Result = Update-WinGetInstallerManifestInstallers -OldInstallers @($OldInstaller) -InstallerEntries @($InstallerEntry) -InstallerFiles $Script:InstallerFiles -Logger $Script:Logger

      $Result.ProductCode | Should -Be '{NEW-PRODUCT}'
      $Result.AppsAndFeaturesEntries[0].DisplayName | Should -Be 'New MSI Product'
      $Result.AppsAndFeaturesEntries[0].DisplayVersion | Should -Be '2.0.0'
      $Result.AppsAndFeaturesEntries[0].Publisher | Should -Be 'New MSI Publisher'
      $Result.AppsAndFeaturesEntries[0].Contains('ProductCode') | Should -BeFalse
      $Result.AppsAndFeaturesEntries[0].UpgradeCode | Should -Be '{NEW-UPGRADE}'
      Should -Invoke Get-MsiInstallerInfo -Exactly 1
    }

    It 'Removes a redundant same-family msi AppsAndFeaturesEntries InstallerType on a WiX installer while preserving cross-family overrides' {
      Mock Get-MsiInstallerInfo {
        [pscustomobject]@{
          ProductCode                  = '{NEW-WIX-PRODUCT}'
          DisplayName                  = 'WiX Product'
          DisplayVersion               = '2.0.0'
          Publisher                    = 'WiX Publisher'
          UpgradeCode                  = '{WIX-UPGRADE}'
          AllUsers                     = '1'
          InstallerBuilder             = 'WiX'
          AppsAndFeaturesProductCode   = '{NEW-WIX-PRODUCT}'
          AppsAndFeaturesInstallerType = 'wix'
          ArpProfile                   = New-InstallerArpProfile -State Present -IdentityMode Single -Entries @(
            New-InstallerArpEntry -ProductCode '{NEW-WIX-PRODUCT}' -UpgradeCode '{WIX-UPGRADE}' -DisplayName 'WiX Product' -DisplayVersion '2.0.0' -Publisher 'WiX Publisher' -InstallerType 'wix'
          )
        }
      }
      $SameFamilyInstaller = [ordered]@{
        Architecture           = 'x64'
        InstallerType          = 'wix'
        InstallerUrl           = $Script:InstallerUrl
        ProductCode            = '{OLD-WIX-PRODUCT}'
        AppsAndFeaturesEntries = @([ordered]@{ UpgradeCode = '{WIX-UPGRADE}'; InstallerType = 'msi' })
      }
      $SameFamilyResult = Update-WinGetInstallerManifestInstallerMetadata -Installer $SameFamilyInstaller -OldInstaller ($SameFamilyInstaller | Copy-Object) -InstallerEntry ([ordered]@{}) -InstallerFiles $Script:InstallerFiles -Logger $Script:Logger
      $SameFamilyResult.AppsAndFeaturesEntries[0].Contains('InstallerType') | Should -BeFalse

      $CrossFamilyInstaller = [ordered]@{
        Architecture           = 'x64'
        InstallerType          = 'wix'
        InstallerUrl           = $Script:InstallerUrl
        ProductCode            = '{OLD-WIX-PRODUCT}'
        AppsAndFeaturesEntries = @([ordered]@{ UpgradeCode = '{WIX-UPGRADE}'; InstallerType = 'exe' })
      }
      $CrossFamilyResult = Update-WinGetInstallerManifestInstallerMetadata -Installer $CrossFamilyInstaller -OldInstaller ($CrossFamilyInstaller | Copy-Object) -InstallerEntry ([ordered]@{}) -InstallerFiles $Script:InstallerFiles -Logger $Script:Logger
      $CrossFamilyResult.AppsAndFeaturesEntries[0].InstallerType | Should -Be 'exe'
    }

    It 'Uses NestedInstallerType when deciding whether to materialize an AppsAndFeaturesEntries type' {
      Mock Expand-TempArchive {
        $Root = (New-Item -Path (Join-Path $TestDrive 'nested-extraction') -ItemType Directory -Force).FullName
        $NestedFile = Join-Path $Root 'nested.msi'
        [IO.File]::WriteAllBytes($NestedFile, [byte[]](1, 2, 3, 4))
        [pscustomobject]@{
          RootPath       = $Root
          ExtractedPaths = [ordered]@{ 'nested.msi' = $NestedFile }
          Files          = @([IO.FileInfo]::new($NestedFile))
          MissingPaths   = @()
          ExpandedBytes  = 4L
          EntryCount     = 1
        }
      }
      Mock Get-MsiInstallerInfo {
        [pscustomobject]@{
          ProductCode                  = '{NEW-NESTED-WIX-PRODUCT}'
          DisplayName                  = 'Nested WiX Product'
          DisplayVersion               = '2.0.0'
          Publisher                    = 'WiX Publisher'
          UpgradeCode                  = '{NESTED-WIX-UPGRADE}'
          AllUsers                     = '1'
          InstallerBuilder             = 'WiX'
          AppsAndFeaturesProductCode   = '{NEW-NESTED-WIX-PRODUCT}'
          AppsAndFeaturesInstallerType = 'wix'
          ArpProfile                   = New-InstallerArpProfile -State Present -IdentityMode Single -Entries @(
            New-InstallerArpEntry -ProductCode '{NEW-NESTED-WIX-PRODUCT}' -UpgradeCode '{NESTED-WIX-UPGRADE}' -DisplayName 'Nested WiX Product' -DisplayVersion '2.0.0' -Publisher 'WiX Publisher' -InstallerType 'wix'
          )
        }
      }
      $Installer = [ordered]@{
        Architecture           = 'x86'
        InstallerType          = 'zip'
        NestedInstallerType    = 'wix'
        NestedInstallerFiles   = @([ordered]@{ RelativeFilePath = 'nested.msi' })
        InstallerUrl           = $Script:InstallerUrl
        ProductCode            = '{OLD-NESTED-WIX-PRODUCT}'
        AppsAndFeaturesEntries = @([ordered]@{ UpgradeCode = '{NESTED-WIX-UPGRADE}' })
      }

      $Result = Update-WinGetInstallerManifestInstallerMetadata -Installer $Installer -OldInstaller ($Installer | Copy-Object) -InstallerEntry ([ordered]@{}) -InstallerFiles $Script:InstallerFiles -Logger $Script:Logger

      $Result.AppsAndFeaturesEntries[0].Contains('InstallerType') | Should -BeFalse
    }

    It 'Preserves DefaultInstallLocation when a known installer parser cannot derive it' {
      Mock Get-MsiInstallerInfo {
        [pscustomobject]@{
          ProductCode                  = '{DRAW-PRODUCT}'
          DisplayName                  = 'draw.io'
          DisplayVersion               = '30.3.6'
          Publisher                    = 'JGraph'
          UpgradeCode                  = '{DRAW-UPGRADE}'
          AllUsers                     = '1'
          InstallerBuilder             = 'WiX'
          AppsAndFeaturesProductCode   = '{DRAW-PRODUCT}'
          AppsAndFeaturesInstallerType = 'wix'
          ArpProfile                   = New-InstallerArpProfile -State Present -IdentityMode Single -Entries @(
            New-InstallerArpEntry -ProductCode '{DRAW-PRODUCT}' -UpgradeCode '{DRAW-UPGRADE}' -DisplayName 'draw.io' -DisplayVersion '30.3.6' -Publisher 'JGraph' -InstallerType 'wix'
          )
        }
      }
      $Installer = [ordered]@{
        Architecture         = 'x64'
        InstallerType        = 'wix'
        InstallerUrl         = $Script:InstallerUrl
        ProductCode          = '{DRAW-PRODUCT}'
        InstallationMetadata = [ordered]@{ DefaultInstallLocation = '%ProgramFiles%/draw.io' }
      }

      $Result = Update-WinGetInstallerManifestInstallerMetadata -Installer $Installer -OldInstaller ($Installer | Copy-Object) -InstallerEntry ([ordered]@{}) -InstallerFiles $Script:InstallerFiles -Logger $Script:Logger

      $Result.InstallationMetadata.DefaultInstallLocation | Should -Be '%ProgramFiles%/draw.io'
      $Script:LogMessages.Message | Should -Not -Contain "Windows Installer did not return a value for existing installer field 'InstallationMetadata.DefaultInstallLocation'"
    }

    It 'Preserves inherited AppX identity fields on WiX entries without parser warnings' {
      $Installer = [ordered]@{
        Architecture      = 'x64'
        InstallerType     = 'wix'
        ProductCode       = '{OLD-WIX-PRODUCT}'
        PackageFamilyName = 'MicrosoftCorporationII.WindowsSubsystemForLinux_8wekyb3d8bbwe'
        MinimumOSVersion  = '10.0.19041.0'
        Platform          = @('Windows.Desktop')
      }
      $Metadata = [ordered]@{
        ProductCode = '{NEW-WIX-PRODUCT}'
        ArpProfile  = New-InstallerArpProfile -State Present -IdentityMode Single -Entries @((New-InstallerArpEntry -ProductCode '{NEW-WIX-PRODUCT}' -InstallerType 'wix'))
      }

      Set-WinGetInstallerManifestMetadata -Installer $Installer -OldInstaller ($Installer | Copy-Object) -InstallerEntry ([ordered]@{}) -Metadata $Metadata -ParserName 'Windows Installer' -DiagnosticCollection ([Collections.Generic.List[object]]::new())

      $Installer.ProductCode | Should -Be '{NEW-WIX-PRODUCT}'
      $Installer.PackageFamilyName | Should -Be 'MicrosoftCorporationII.WindowsSubsystemForLinux_8wekyb3d8bbwe'
      $Installer.MinimumOSVersion | Should -Be '10.0.19041.0'
      $Installer.Platform | Should -Be @('Windows.Desktop')
      $Messages = @($Script:LogMessages | ForEach-Object Message)
      $Messages | Should -Not -Contain "Windows Installer did not return a value for existing installer field 'PackageFamilyName'"
      $Messages | Should -Not -Contain "Windows Installer did not return a value for existing installer field 'MinimumOSVersion'"
      $Messages | Should -Not -Contain "Windows Installer did not return a value for existing installer field 'Platform'"
    }

    It 'Materializes an EXE ARP type for a Velopack MSI custom uninstall key' {
      Mock Get-MsiInstallerInfo {
        [pscustomobject]@{
          ProductCode                   = '{NEW-TOWER-MSI}'
          DisplayName                   = 'Tower'
          DisplayVersion                = '13.1.576.0'
          Publisher                     = 'saas.group'
          UpgradeCode                   = '{TOWER-UPGRADE}'
          AllUsers                      = '2'
          InstallerBuilder              = 'WiX'
          AppsAndFeaturesProductCode    = 'MSI:Tower'
          AppsAndFeaturesInstallerType  = 'exe'
          HasCustomAppsAndFeaturesEntry = $true
          HidesMsiAppsAndFeaturesEntry  = $true
          ArpProfile                    = New-InstallerArpProfile -State Present -IdentityMode Single -Entries @(
            New-InstallerArpEntry -ProductCode 'MSI:Tower' -NativeProductCode '{NEW-TOWER-MSI}' -UpgradeCode '{TOWER-UPGRADE}' -DisplayName 'Tower' -DisplayVersion '13.1.576.0' -Publisher 'saas.group' -InstallerType 'exe'
          )
        }
      }
      $Installer = [ordered]@{
        Architecture           = 'x64'
        InstallerType          = 'wix'
        InstallerUrl           = $Script:InstallerUrl
        ProductCode            = '{OLD-TOWER-MSI}'
        AppsAndFeaturesEntries = @([ordered]@{
            DisplayName = 'Tower Deployment Tool'
            ProductCode = '{OLD-TOWER-MSI}'
            UpgradeCode = '{TOWER-UPGRADE}'
          })
      }

      $Result = Update-WinGetInstallerManifestInstallerMetadata -Installer $Installer -OldInstaller ($Installer | Copy-Object) -InstallerEntry ([ordered]@{}) -InstallerFiles $Script:InstallerFiles -Logger $Script:Logger

      $Result.ProductCode | Should -Be 'MSI:Tower'
      $Result.AppsAndFeaturesEntries[0].Contains('ProductCode') | Should -BeFalse
      $Result.AppsAndFeaturesEntries[0].InstallerType | Should -Be 'exe'
      $Result.AppsAndFeaturesEntries[0].Contains('UpgradeCode') | Should -BeFalse
    }

    It 'Unifies custom EXE ARP ProductCode and materializes EXE InstallerType for hidden-MSI packages through update and optimization' {
      Mock Get-MsiInstallerInfo {
        $Script:SplitMockCall++
        $NativeCode = if ($Script:SplitMockCall -eq 1) { '{92D2A0A3-ECCE-4911-A777-DA6C50E7721A}' } else { '{42AB54B2-8ADC-4D4B-941A-C57B1AC5AEA6}' }
        [pscustomobject]@{
          ProductCode                   = $NativeCode
          DisplayName                   = 'observIQ Distro for OpenTelemetry Collector'
          DisplayVersion                = '1.116.0'
          Publisher                     = 'observIQ, Inc.'
          UpgradeCode                   = '{D67CCA1A-6708-4096-8BDE-5069739FB861}'
          AllUsers                      = '1'
          InstallerBuilder              = 'WiX'
          AppsAndFeaturesProductCode    = 'observIQ Distro for OpenTelemetry Collector'
          AppsAndFeaturesInstallerType  = 'exe'
          HasCustomAppsAndFeaturesEntry = $true
          HidesMsiAppsAndFeaturesEntry  = $true
          ArpProfile                    = New-InstallerArpProfile -State Present -IdentityMode Single -Entries @(
            New-InstallerArpEntry -ProductCode 'observIQ Distro for OpenTelemetry Collector' -NativeProductCode $NativeCode -UpgradeCode '{D67CCA1A-6708-4096-8BDE-5069739FB861}' -DisplayName 'observIQ Distro for OpenTelemetry Collector' -DisplayVersion '1.116.0' -Publisher 'observIQ, Inc.' -InstallerType 'exe'
          )
        }
      }
      $Script:SplitMockCall = 0

      $X64Installer = [ordered]@{
        Architecture           = 'x64'
        InstallerType          = 'wix'
        Scope                  = 'machine'
        InstallerUrl           = $Script:InstallerUrl
        InstallerSha256        = 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'
        ProductCode            = '{11111111-1111-4111-8111-111111111111}'
        AppsAndFeaturesEntries = @([ordered]@{
            ProductCode   = 'observIQ Distro for OpenTelemetry Collector'
            UpgradeCode   = '{D67CCA1A-6708-4096-8BDE-5069739FB861}'
            InstallerType = 'exe'
          })
      }
      $Arm64Installer = [ordered]@{
        Architecture           = 'arm64'
        InstallerType          = 'wix'
        Scope                  = 'machine'
        InstallerUrl           = $Script:InstallerUrl
        InstallerSha256        = 'BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB'
        ProductCode            = '{22222222-2222-4222-8222-222222222222}'
        AppsAndFeaturesEntries = @([ordered]@{
            ProductCode   = 'observIQ Distro for OpenTelemetry Collector'
            UpgradeCode   = '{D67CCA1A-6708-4096-8BDE-5069739FB861}'
            InstallerType = 'exe'
          })
      }

      $UpdatedX64 = Update-WinGetInstallerManifestInstallerMetadata -Installer $X64Installer -OldInstaller ($X64Installer | Copy-Object) -InstallerEntry ([ordered]@{}) -InstallerFiles $Script:InstallerFiles -Logger $Script:Logger
      $UpdatedArm64 = Update-WinGetInstallerManifestInstallerMetadata -Installer $Arm64Installer -OldInstaller ($Arm64Installer | Copy-Object) -InstallerEntry ([ordered]@{}) -InstallerFiles $Script:InstallerFiles -Logger $Script:Logger

      $UpdatedX64.ProductCode | Should -Be 'observIQ Distro for OpenTelemetry Collector'
      $UpdatedX64.AppsAndFeaturesEntries[0].Contains('ProductCode') | Should -BeFalse
      $UpdatedX64.AppsAndFeaturesEntries[0].Contains('UpgradeCode') | Should -BeFalse
      $UpdatedX64.AppsAndFeaturesEntries[0].InstallerType | Should -Be 'exe'

      $UpdatedArm64.ProductCode | Should -Be 'observIQ Distro for OpenTelemetry Collector'
      $UpdatedArm64.AppsAndFeaturesEntries[0].Contains('ProductCode') | Should -BeFalse
      $UpdatedArm64.AppsAndFeaturesEntries[0].Contains('UpgradeCode') | Should -BeFalse
      $UpdatedArm64.AppsAndFeaturesEntries[0].InstallerType | Should -Be 'exe'

      $Model = New-WinGetManifestModel -PackageIdentifier 'observIQ.BindplaneOTelCollector' -PackageVersion 'v1.116.0' -ManifestVersion '1.28.0' -InstallerDefaults ([ordered]@{}) -Installers @($UpdatedX64, $UpdatedArm64) -DefaultLocalization ([ordered]@{
          PackageLocale = 'en-US'
          Publisher     = 'observIQ, Inc.'
          PackageName   = 'observIQ Distro for OpenTelemetry Collector'
        })
      $Optimized = Optimize-WinGetManifest -Manifest $Model
      $Serialized = (ConvertTo-WinGetManifestDocumentSet -Manifest $Optimized).Installer

      $Serialized.ProductCode | Should -Be 'observIQ Distro for OpenTelemetry Collector'
      $Serialized.AppsAndFeaturesEntries.Count | Should -Be 1
      $Serialized.AppsAndFeaturesEntries[0].Contains('ProductCode') | Should -BeFalse
      $Serialized.AppsAndFeaturesEntries[0].Contains('UpgradeCode') | Should -BeFalse
      $Serialized.AppsAndFeaturesEntries[0].InstallerType | Should -Be 'exe'
      $Serialized.Installers[0].Contains('ProductCode') | Should -BeFalse
      $Serialized.Installers[1].Contains('ProductCode') | Should -BeFalse
    }

    It 'Collapses legacy multi-entry AppsAndFeaturesEntries into a canonical single rebuilt entry' {
      Mock Get-MsiInstallerInfo {
        [pscustomobject]@{
          ProductCode                   = '{33333333-3333-4333-8333-333333333333}'
          DisplayName                   = 'Primary App'
          DisplayVersion                = '2.0.0'
          Publisher                     = 'Vendor'
          UpgradeCode                   = '{44444444-4444-4444-8444-444444444444}'
          AllUsers                      = '1'
          InstallerBuilder              = 'WiX'
          AppsAndFeaturesProductCode    = 'Primary Custom Key'
          AppsAndFeaturesInstallerType  = 'exe'
          HasCustomAppsAndFeaturesEntry = $true
          HidesMsiAppsAndFeaturesEntry  = $true
          ArpProfile                    = New-InstallerArpProfile -State Present -IdentityMode Single -Entries @(
            New-InstallerArpEntry -ProductCode 'Primary Custom Key' -NativeProductCode '{33333333-3333-4333-8333-333333333333}' -UpgradeCode '{44444444-4444-4444-8444-444444444444}' -DisplayName 'Primary App' -DisplayVersion '2.0.0' -Publisher 'Vendor' -InstallerType 'exe'
          )
        }
      }

      # Historical fields on row 2 (UpgradeCode + ProductCode) trigger preservation/update and collapse cleanly to one canonical entry.
      $LegacyMulti = [ordered]@{
        Architecture           = 'x64'
        InstallerType          = 'wix'
        InstallerUrl           = $Script:InstallerUrl
        AppsAndFeaturesEntries = @(
          [ordered]@{
            DisplayName = 'Bundled Runtime'
          }
          [ordered]@{
            ProductCode   = 'Old Primary Custom Key'
            UpgradeCode   = '{44444444-4444-4444-8444-444444444444}'
            InstallerType = 'exe'
          }
        )
      }
      $Collapsed = Update-WinGetInstallerManifestInstallerMetadata -Installer $LegacyMulti -OldInstaller ($LegacyMulti | Copy-Object) -InstallerEntry ([ordered]@{}) -InstallerFiles $Script:InstallerFiles -Logger $Script:Logger
      $Collapsed.ProductCode | Should -Be 'Primary Custom Key'
      $Collapsed.AppsAndFeaturesEntries.Count | Should -Be 1
      $Collapsed.AppsAndFeaturesEntries[0].Contains('ProductCode') | Should -BeFalse
      $Collapsed.AppsAndFeaturesEntries[0].DisplayName | Should -Be 'Primary App'
      $Collapsed.AppsAndFeaturesEntries[0].Contains('UpgradeCode') | Should -BeFalse
      $Collapsed.AppsAndFeaturesEntries[0].InstallerType | Should -Be 'exe'
    }

    It 'Materializes AppsAndFeaturesEntries for cross-family ARP without adding UpgradeCode or DisplayVersion, and respects ProductCode presence' {
      Mock Get-MsiInstallerInfo {
        [pscustomobject]@{
          ProductCode                   = '{92D2A0A3-ECCE-4911-A777-DA6C50E7721A}'
          DisplayName                   = 'observIQ Distro for OpenTelemetry Collector'
          DisplayVersion                = '1.116.0'
          Publisher                     = 'observIQ, Inc.'
          UpgradeCode                   = '{D67CCA1A-6708-4096-8BDE-5069739FB861}'
          AllUsers                      = '1'
          InstallerBuilder              = 'WiX'
          WritesAppsAndFeaturesEntry    = $true
          AppsAndFeaturesProductCode    = 'observIQ Distro for OpenTelemetry Collector'
          AppsAndFeaturesInstallerType  = 'exe'
          HasCustomAppsAndFeaturesEntry = $true
          HidesMsiAppsAndFeaturesEntry  = $true
          ArpProfile                    = New-InstallerArpProfile -State Present -IdentityMode Single -Entries @(
            New-InstallerArpEntry -ProductCode 'observIQ Distro for OpenTelemetry Collector' -NativeProductCode '{92D2A0A3-ECCE-4911-A777-DA6C50E7721A}' -UpgradeCode '{D67CCA1A-6708-4096-8BDE-5069739FB861}' -DisplayName 'observIQ Distro for OpenTelemetry Collector' -DisplayVersion '1.116.0' -Publisher 'observIQ, Inc.' -InstallerType 'exe'
          )
        }
      }

      # Baseline has only ProductCode and no AFE -> update ProductCode to visible custom key and materialize AFE[0].InstallerType=exe without UpgradeCode/DisplayVersion.
      $NoAfeInstaller = [ordered]@{
        Architecture  = 'x64'
        InstallerType = 'wix'
        InstallerUrl  = $Script:InstallerUrl
        ProductCode   = '{11111111-1111-4111-8111-111111111111}'
      }
      $NoAfeResult = Update-WinGetInstallerManifestInstallerMetadata -Installer $NoAfeInstaller -OldInstaller ($NoAfeInstaller | Copy-Object) -InstallerEntry ([ordered]@{}) -InstallerFiles $Script:InstallerFiles -Logger $Script:Logger
      $NoAfeResult.ProductCode | Should -Be 'observIQ Distro for OpenTelemetry Collector'
      $NoAfeResult.Contains('AppsAndFeaturesEntries') | Should -BeTrue
      $NoAfeResult.AppsAndFeaturesEntries.Count | Should -Be 1
      $NoAfeResult.AppsAndFeaturesEntries[0].Contains('ProductCode') | Should -BeFalse
      $NoAfeResult.AppsAndFeaturesEntries[0].InstallerType | Should -Be 'exe'
      $NoAfeResult.AppsAndFeaturesEntries[0].Contains('UpgradeCode') | Should -BeFalse
      $NoAfeResult.AppsAndFeaturesEntries[0].Contains('DisplayVersion') | Should -BeFalse

      # Baseline has NO ProductCode anywhere -> do not add ProductCode, still materialize AFE[0].InstallerType=exe.
      $NoCodeInstaller = [ordered]@{
        Architecture  = 'x64'
        InstallerType = 'wix'
        InstallerUrl  = $Script:InstallerUrl
      }
      $NoCodeResult = Update-WinGetInstallerManifestInstallerMetadata -Installer $NoCodeInstaller -OldInstaller ($NoCodeInstaller | Copy-Object) -InstallerEntry ([ordered]@{}) -InstallerFiles $Script:InstallerFiles -Logger $Script:Logger
      $NoCodeResult.Contains('ProductCode') | Should -BeFalse
      $NoCodeResult.AppsAndFeaturesEntries.Count | Should -Be 1
      $NoCodeResult.AppsAndFeaturesEntries[0].Contains('ProductCode') | Should -BeFalse
      $NoCodeResult.AppsAndFeaturesEntries[0].InstallerType | Should -Be 'exe'

      # Baseline has ProductCode + AFE with UpgradeCode and InstallerType=exe -> hoist custom key, strip UpgradeCode (WinGet ARPHelper does not scan UpgradeCode for exe ARP), keep InstallerType=exe.
      $WithUpgradeInstaller = [ordered]@{
        Architecture           = 'x64'
        InstallerType          = 'wix'
        InstallerUrl           = $Script:InstallerUrl
        ProductCode            = '{11111111-1111-4111-8111-111111111111}'
        AppsAndFeaturesEntries = @([ordered]@{
            UpgradeCode   = '{D67CCA1A-6708-4096-8BDE-5069739FB861}'
            InstallerType = 'exe'
          })
      }
      $WithUpgradeResult = Update-WinGetInstallerManifestInstallerMetadata -Installer $WithUpgradeInstaller -OldInstaller ($WithUpgradeInstaller | Copy-Object) -InstallerEntry ([ordered]@{}) -InstallerFiles $Script:InstallerFiles -Logger $Script:Logger
      $WithUpgradeResult.ProductCode | Should -Be 'observIQ Distro for OpenTelemetry Collector'
      $WithUpgradeResult.AppsAndFeaturesEntries[0].Contains('ProductCode') | Should -BeFalse
      $WithUpgradeResult.AppsAndFeaturesEntries[0].Contains('UpgradeCode') | Should -BeFalse
      $WithUpgradeResult.AppsAndFeaturesEntries[0].InstallerType | Should -Be 'exe'

      # Same-family MSI/WiX difference must NOT materialize an AppsAndFeaturesEntries entry when none existed.
      Mock Get-MsiInstallerInfo {
        [pscustomobject]@{
          ProductCode                  = '{92D2A0A3-ECCE-4911-A777-DA6C50E7721A}'
          DisplayName                  = 'Plain MSI'
          DisplayVersion               = '1.0.0'
          Publisher                    = 'Vendor'
          UpgradeCode                  = '{D67CCA1A-6708-4096-8BDE-5069739FB861}'
          AllUsers                     = '1'
          InstallerBuilder             = 'WiX'
          WritesAppsAndFeaturesEntry   = $true
          AppsAndFeaturesProductCode   = '{92D2A0A3-ECCE-4911-A777-DA6C50E7721A}'
          AppsAndFeaturesInstallerType = 'wix'
          ArpProfile                   = New-InstallerArpProfile -State Present -IdentityMode Single -Entries @(
            New-InstallerArpEntry -ProductCode '{92D2A0A3-ECCE-4911-A777-DA6C50E7721A}' -UpgradeCode '{D67CCA1A-6708-4096-8BDE-5069739FB861}' -DisplayName 'Plain MSI' -DisplayVersion '1.0.0' -Publisher 'Vendor' -InstallerType 'wix'
          )
        }
      }
      $SameFamilyInstaller = [ordered]@{
        Architecture  = 'x64'
        InstallerType = 'msi'
        InstallerUrl  = $Script:InstallerUrl
        ProductCode   = '{11111111-1111-4111-8111-111111111111}'
      }
      $SameFamilyResult = Update-WinGetInstallerManifestInstallerMetadata -Installer $SameFamilyInstaller -OldInstaller ($SameFamilyInstaller | Copy-Object) -InstallerEntry ([ordered]@{}) -InstallerFiles $Script:InstallerFiles -Logger $Script:Logger
      $SameFamilyResult.ProductCode | Should -Be '{92D2A0A3-ECCE-4911-A777-DA6C50E7721A}'
      $SameFamilyResult.Contains('AppsAndFeaturesEntries') | Should -BeFalse

      # Existing-entry same-family MSI/WiX difference must NOT overwrite an authored exe type or add redundant msi type on wix.
      Mock Get-MsiInstallerInfo {
        [pscustomobject]@{
          ProductCode                  = '{92D2A0A3-ECCE-4911-A777-DA6C50E7721A}'
          DisplayName                  = 'WiX Wrapper'
          DisplayVersion               = '1.0.0'
          Publisher                    = 'Vendor'
          UpgradeCode                  = '{D67CCA1A-6708-4096-8BDE-5069739FB861}'
          AllUsers                     = '1'
          InstallerBuilder             = 'MSI'
          WritesAppsAndFeaturesEntry   = $true
          AppsAndFeaturesProductCode   = '{92D2A0A3-ECCE-4911-A777-DA6C50E7721A}'
          AppsAndFeaturesInstallerType = 'msi'
          ArpProfile                   = New-InstallerArpProfile -State Present -IdentityMode Single -Entries @(
            New-InstallerArpEntry -ProductCode '{92D2A0A3-ECCE-4911-A777-DA6C50E7721A}' -UpgradeCode '{D67CCA1A-6708-4096-8BDE-5069739FB861}' -DisplayName 'WiX Wrapper' -DisplayVersion '1.0.0' -Publisher 'Vendor' -InstallerType 'msi'
          )
        }
      }
      $AuthoredExeOnWix = [ordered]@{
        Architecture           = 'x64'
        InstallerType          = 'wix'
        InstallerUrl           = $Script:InstallerUrl
        ProductCode            = '{11111111-1111-4111-8111-111111111111}'
        AppsAndFeaturesEntries = @([ordered]@{ UpgradeCode = '{D67CCA1A-6708-4096-8BDE-5069739FB861}'; InstallerType = 'exe' })
      }
      $AuthoredExeOnWixResult = Update-WinGetInstallerManifestInstallerMetadata -Installer $AuthoredExeOnWix -OldInstaller ($AuthoredExeOnWix | Copy-Object) -InstallerEntry ([ordered]@{}) -InstallerFiles $Script:InstallerFiles -Logger $Script:Logger
      $AuthoredExeOnWixResult.AppsAndFeaturesEntries[0].InstallerType | Should -Be 'exe'

      $NoTypeOnWix = [ordered]@{
        Architecture           = 'x64'
        InstallerType          = 'wix'
        InstallerUrl           = $Script:InstallerUrl
        ProductCode            = '{11111111-1111-4111-8111-111111111111}'
        AppsAndFeaturesEntries = @([ordered]@{ UpgradeCode = '{D67CCA1A-6708-4096-8BDE-5069739FB861}' })
      }
      $NoTypeOnWixResult = Update-WinGetInstallerManifestInstallerMetadata -Installer $NoTypeOnWix -OldInstaller ($NoTypeOnWix | Copy-Object) -InstallerEntry ([ordered]@{}) -InstallerFiles $Script:InstallerFiles -Logger $Script:Logger
      $NoTypeOnWixResult.AppsAndFeaturesEntries[0].Contains('InstallerType') | Should -BeFalse
    }

    It 'Materializes AppsAndFeaturesEntries DisplayName and Publisher only when normalized values differ from all authored localizations' {
      $BaseModel = New-WinGetManifestModel -PackageIdentifier 'Acme.Studio' -PackageVersion '1.0.0' -ManifestVersion '1.28.0' -InstallerDefaults ([ordered]@{}) -Installers @(
        [ordered]@{
          Architecture    = 'x64'
          InstallerType   = 'wix'
          InstallerUrl    = $Script:InstallerUrl
          InstallerSha256 = 'A' * 64
          ProductCode     = '{11111111-1111-4111-8111-111111111111}'
        }
      ) -DefaultLocalization ([ordered]@{
          PackageLocale    = 'en-US'
          Publisher        = 'Acme'
          PackageName      = 'Acme Studio'
          License          = 'MIT'
          ShortDescription = 'Acme Studio'
        }) -Localizations @(
        [ordered]@{
          PackageLocale = 'zh-CN'
          PackageName   = 'Acme 工作室'
        }
      )

      # Case 1: DisplayName & Publisher differ after WinGet normalization -> materialize both into new AFE without UpgradeCode/DisplayVersion.
      Mock Get-MsiInstallerInfo {
        [pscustomobject]@{
          ProductCode                  = '{22222222-2222-4222-8222-222222222222}'
          DisplayName                  = 'Acme Studio Desktop Edition'
          DisplayVersion               = '2.0.0.0'
          Publisher                    = 'Acme Labs Holdings'
          UpgradeCode                  = '{33333333-3333-4333-8333-333333333333}'
          AllUsers                     = '1'
          InstallerBuilder             = 'WiX'
          WritesAppsAndFeaturesEntry   = $true
          AppsAndFeaturesProductCode   = '{22222222-2222-4222-8222-222222222222}'
          AppsAndFeaturesInstallerType = 'wix'
          ArpProfile                   = New-InstallerArpProfile -State Present -IdentityMode Single -Entries @(
            New-InstallerArpEntry -ProductCode '{22222222-2222-4222-8222-222222222222}' -UpgradeCode '{33333333-3333-4333-8333-333333333333}' -DisplayName 'Acme Studio Desktop Edition' -DisplayVersion '2.0.0.0' -Publisher 'Acme Labs Holdings' -InstallerType 'wix'
          )
        }
      }
      $DiffResult = Update-WinGetManifest -Manifest $BaseModel -PackageVersion '2.0.0' -InstallerEntries @(
        [ordered]@{ Architecture = 'x64'; InstallerType = 'wix'; InstallerUrl = $Script:InstallerUrl }
      ) -InstallerFiles $Script:InstallerFiles -Logger $Script:Logger
      $DiffInstaller = $DiffResult.Installers[0]
      $DiffInstaller.ProductCode | Should -Be '{22222222-2222-4222-8222-222222222222}'
      $DiffInstaller.Contains('AppsAndFeaturesEntries') | Should -BeTrue
      $DiffInstaller.AppsAndFeaturesEntries[0].DisplayName | Should -Be 'Acme Studio Desktop Edition'
      $DiffInstaller.AppsAndFeaturesEntries[0].Publisher | Should -Be 'Acme Labs Holdings'
      $DiffInstaller.AppsAndFeaturesEntries[0].Contains('UpgradeCode') | Should -BeFalse
      $DiffInstaller.AppsAndFeaturesEntries[0].Contains('DisplayVersion') | Should -BeFalse
      $DiffInstaller.AppsAndFeaturesEntries[0].Contains('InstallerType') | Should -BeFalse

      # Case 2: DisplayName matches an additional locale (or normalizes away version suffix) and Publisher matches -> no AFE materialized.
      Mock Get-MsiInstallerInfo {
        [pscustomobject]@{
          ProductCode                  = '{22222222-2222-4222-8222-222222222222}'
          DisplayName                  = 'Acme Studio 2.0.0'
          DisplayVersion               = '2.0.0.0'
          Publisher                    = 'Acme'
          UpgradeCode                  = '{33333333-3333-4333-8333-333333333333}'
          AllUsers                     = '1'
          InstallerBuilder             = 'WiX'
          WritesAppsAndFeaturesEntry   = $true
          AppsAndFeaturesProductCode   = '{22222222-2222-4222-8222-222222222222}'
          AppsAndFeaturesInstallerType = 'wix'
          ArpProfile                   = New-InstallerArpProfile -State Present -IdentityMode Single -Entries @(
            New-InstallerArpEntry -ProductCode '{22222222-2222-4222-8222-222222222222}' -UpgradeCode '{33333333-3333-4333-8333-333333333333}' -DisplayName 'Acme Studio 2.0.0' -DisplayVersion '2.0.0.0' -Publisher 'Acme' -InstallerType 'wix'
          )
        }
      }
      $MatchResult = Update-WinGetManifest -Manifest $BaseModel -PackageVersion '2.0.0' -InstallerEntries @(
        [ordered]@{ Architecture = 'x64'; InstallerType = 'wix'; InstallerUrl = $Script:InstallerUrl }
      ) -InstallerFiles $Script:InstallerFiles -Logger $Script:Logger
      $MatchResult.Installers[0].Contains('AppsAndFeaturesEntries') | Should -BeFalse

      # Case 3: LocaleEntries updates PackageName to match new DisplayName in the same Update-WinGetManifest call -> no redundant AFE.DisplayName materialized.
      Mock Get-MsiInstallerInfo {
        [pscustomobject]@{
          ProductCode                  = '{22222222-2222-4222-8222-222222222222}'
          DisplayName                  = 'Acme Studio Next'
          DisplayVersion               = '2.0.0.0'
          Publisher                    = 'Acme'
          UpgradeCode                  = '{33333333-3333-4333-8333-333333333333}'
          AllUsers                     = '1'
          InstallerBuilder             = 'WiX'
          WritesAppsAndFeaturesEntry   = $true
          AppsAndFeaturesProductCode   = '{22222222-2222-4222-8222-222222222222}'
          AppsAndFeaturesInstallerType = 'wix'
          ArpProfile                   = New-InstallerArpProfile -State Present -IdentityMode Single -Entries @(
            New-InstallerArpEntry -ProductCode '{22222222-2222-4222-8222-222222222222}' -UpgradeCode '{33333333-3333-4333-8333-333333333333}' -DisplayName 'Acme Studio Next' -DisplayVersion '2.0.0.0' -Publisher 'Acme' -InstallerType 'wix'
          )
        }
      }
      $UpdatedLocaleResult = Update-WinGetManifest -Manifest $BaseModel -PackageVersion '2.0.0' -InstallerEntries @(
        [ordered]@{ Architecture = 'x64'; InstallerType = 'wix'; InstallerUrl = $Script:InstallerUrl }
      ) -LocaleEntries @(
        [ordered]@{ Locale = 'en-US'; Key = 'PackageName'; Value = 'Acme Studio Next' }
      ) -InstallerFiles $Script:InstallerFiles -Logger $Script:Logger
      $UpdatedLocaleResult.Installers[0].Contains('AppsAndFeaturesEntries') | Should -BeFalse

      # Case 4: WritesAppsAndFeaturesEntry=$false -> do not materialize AFE even when DisplayName/Publisher differ.
      Mock Get-MsiInstallerInfo {
        [pscustomobject]@{
          ProductCode                  = '{22222222-2222-4222-8222-222222222222}'
          DisplayName                  = 'Hidden Outer Stub'
          DisplayVersion               = '2.0.0'
          Publisher                    = 'Hidden Stub Vendor'
          AllUsers                     = '1'
          InstallerBuilder             = 'WiX'
          WritesAppsAndFeaturesEntry   = $false
          AppsAndFeaturesInstallerType = 'exe'
          ArpProfile                   = New-InstallerArpProfile -State Hidden -IdentityMode Unknown -OwnerKind Unknown
        }
      }
      $NoWriteInstaller = [ordered]@{
        Architecture  = 'x64'
        InstallerType = 'wix'
        InstallerUrl  = $Script:InstallerUrl
      }
      $NoWriteModel = New-WinGetManifestModel -PackageIdentifier 'Acme.Studio' -PackageVersion '1.0.0' -ManifestVersion '1.28.0' -InstallerDefaults ([ordered]@{}) -Installers @($NoWriteInstaller) -DefaultLocalization ([ordered]@{
          PackageLocale    = 'en-US'
          Publisher        = 'Acme'
          PackageName      = 'Acme Studio'
          License          = 'MIT'
          ShortDescription = 'Acme Studio'
        })
      $NoWriteResult = Update-WinGetManifest -Manifest $NoWriteModel -PackageVersion '2.0.0' -InstallerEntries @(
        [ordered]@{ Architecture = 'x64'; InstallerType = 'wix'; InstallerUrl = $Script:InstallerUrl }
      ) -InstallerFiles $Script:InstallerFiles -Logger $Script:Logger
      $NoWriteResult.Installers[0].Contains('AppsAndFeaturesEntries') | Should -BeFalse

      # Case 5: Stateful LocaleEntries scriptblock runs exactly once and ARP DisplayName is evaluated against the final validated locale value.
      Mock Get-MsiInstallerInfo {
        [pscustomobject]@{
          ProductCode                  = '{22222222-2222-4222-8222-222222222222}'
          DisplayName                  = 'Acme Studio FirstCall'
          DisplayVersion               = '2.0.0.0'
          Publisher                    = 'Acme'
          AllUsers                     = '1'
          InstallerBuilder             = 'WiX'
          WritesAppsAndFeaturesEntry   = $true
          AppsAndFeaturesProductCode   = '{22222222-2222-4222-8222-222222222222}'
          AppsAndFeaturesInstallerType = 'wix'
          ArpProfile                   = New-InstallerArpProfile -State Present -IdentityMode Single -Entries @(
            New-InstallerArpEntry -ProductCode '{22222222-2222-4222-8222-222222222222}' -DisplayName 'Acme Studio FirstCall' -DisplayVersion '2.0.0.0' -Publisher 'Acme' -InstallerType 'wix'
          )
        }
      }
      $CallbackState = @{ Count = 0 }
      $StatefulResult = Update-WinGetManifest -Manifest $BaseModel -PackageVersion '2.0.0' -InstallerEntries @(
        [ordered]@{ Architecture = 'x64'; InstallerType = 'wix'; InstallerUrl = $Script:InstallerUrl }
      ) -LocaleEntries @(
        [ordered]@{
          Locale = 'en-US'
          Key    = 'PackageName'
          Value  = {
            $CallbackState.Count++
            if ($CallbackState.Count -eq 1) { 'Acme Studio Final' } else { 'Acme Studio FirstCall' }
          }
        }
      ) -InstallerFiles $Script:InstallerFiles -Logger $Script:Logger
      $CallbackState.Count | Should -Be 1
      $StatefulResult.DefaultLocalization.PackageName | Should -Be 'Acme Studio Final'
      $StatefulResult.Installers[0].Contains('AppsAndFeaturesEntries') | Should -BeTrue
      $StatefulResult.Installers[0].AppsAndFeaturesEntries[0].DisplayName | Should -Be 'Acme Studio FirstCall'
    }

    It 'Accepts and updates a manifest-declared WiX installer built by another MSI tool' {
      Mock Get-MsiInstallerInfo {
        [pscustomobject]@{
          ProductCode      = '{PRODUCT}'
          DisplayName      = 'MSI Product'
          DisplayVersion   = '1.0.0'
          AllUsers         = '1'
          InstallerBuilder = 'InstallShield'
          ArpProfile       = New-InstallerArpProfile -State Present -IdentityMode Single -Entries @(
            New-InstallerArpEntry -ProductCode '{PRODUCT}' -DisplayName 'MSI Product' -DisplayVersion '1.0.0' -InstallerType 'msi'
          )
        }
      }
      $Installer = [ordered]@{
        Architecture  = 'x64'
        InstallerType = 'wix'
        InstallerUrl  = $Script:InstallerUrl
        ProductCode   = '{OLD-PRODUCT}'
      }

      $Result = Update-WinGetInstallerManifestInstallerMetadata -Installer $Installer -OldInstaller ($Installer | Copy-Object) -InstallerEntry ([ordered]@{}) -InstallerFiles $Script:InstallerFiles -Logger $Script:Logger

      # The MSI/WiX builder mismatch is intentionally not validated
      $Result.ProductCode | Should -Be '{PRODUCT}'
    }

    It 'Warns and preserves fields when a manifest-declared NSIS installer cannot be parsed' {
      Mock Get-NSISInfo { throw 'The NSIS installer header could not be located at a valid aligned archive start' }
      Mock Get-WinGetInstallerAnalysis { $null }
      $Installer = [ordered]@{
        Architecture  = 'x64'
        InstallerType = 'nullsoft'
        InstallerUrl  = $Script:InstallerUrl
        ProductCode   = 'Old.NSIS.Product'
      }

      $Result = Update-WinGetInstallerManifestInstallerMetadata -Installer $Installer -OldInstaller ($Installer | Copy-Object) -InstallerEntry ([ordered]@{}) -InstallerFiles $Script:InstallerFiles -Logger $Script:Logger

      $Result.ProductCode | Should -Be 'Old.NSIS.Product'
      ($Script:LogMessages.Message -join "`n") | Should -Match "Failed to parse metadata from the manifest-declared 'nullsoft' installer: The NSIS installer header could not be located"
      $Script:LogMessages.Where({ $_.Level -eq 'Warning' }).Message | Should -Match 'nullsoft.ParserIncomplete'
    }

    It 'Treats a failed NSIS metadata parse as recoverable when structural evidence matches NSIS' {
      Mock Get-NSISInfo { throw 'Unsupported NSIS command layout' }
      Mock Get-WinGetInstallerAnalysis {
        [pscustomobject]@{
          DetectedFileType = [pscustomobject]@{ Type = 'PE' }
          DetectedFamilies = @([pscustomobject]@{
              Family                  = 'NSIS/Nullsoft'
              Confidence              = 'high'
              ValidationStatus        = 'ConfirmedParser'
              MatchedMarkers          = @('DEADBEEF + NullsoftInst')
              SuggestedManifestFields = [pscustomobject]@{ InstallerType = 'nullsoft' }
            })
        }
      }
      $Installer = [ordered]@{
        Architecture  = 'x64'
        InstallerType = 'nullsoft'
        InstallerUrl  = $Script:InstallerUrl
        ProductCode   = 'Existing.NSIS.Product'
      }

      $Result = Update-WinGetInstallerManifestInstallerMetadata -Installer $Installer -OldInstaller ($Installer | Copy-Object) -InstallerEntry ([ordered]@{}) -InstallerFiles $Script:InstallerFiles -Logger $Script:Logger

      $Result.ProductCode | Should -Be 'Existing.NSIS.Product'
      ($Script:LogMessages.Message -join "`n") | Should -Match "Failed to parse metadata from the manifest-declared 'nullsoft' installer: Unsupported NSIS command layout Structural evidence matches the declared family"
      $Script:LogMessages.Where({ $_.Level -eq 'Warning' }).Message | Should -Match 'nullsoft.ParserIncomplete'
    }

    It 'Does not treat a low-confidence CreateInstall candidate as an NSIS mismatch' {
      Mock Get-NSISInfo { throw 'Unsupported NSIS command layout' }
      Mock Get-WinGetInstallerAnalysis {
        [pscustomobject]@{
          DetectedFileType   = [pscustomobject]@{ Type = 'PE' }
          DetectedFamilies   = @()
          RoutingHints       = @([pscustomobject]@{
              Family                  = 'CreateInstall'
              Confidence              = 'low'
              MatchedMarkers          = @('.ciq')
              SuggestedManifestFields = [pscustomobject]@{ InstallerType = 'exe' }
            })
          RejectedCandidates = @([pscustomobject]@{
              Family           = 'CreateInstall'
              Confidence       = 'low'
              EvidenceKind     = 'Heuristic'
              ValidationStatus = 'RejectedByParser'
              IsOuterContainer = $false
            })
        }
      }
      $Installer = [ordered]@{
        Architecture  = 'x64'
        InstallerType = 'nullsoft'
        InstallerUrl  = $Script:InstallerUrl
        ProductCode   = 'Existing.NSIS.Product'
      }

      $Result = Update-WinGetInstallerManifestInstallerMetadata -Installer $Installer -OldInstaller ($Installer | Copy-Object) -InstallerEntry ([ordered]@{}) -InstallerFiles $Script:InstallerFiles -Logger $Script:Logger

      $Result.ProductCode | Should -Be 'Existing.NSIS.Product'
      ($Script:LogMessages.Message -join "`n") | Should -Match "Failed to parse metadata from the manifest-declared 'nullsoft' installer: Unsupported NSIS command layout No high-confidence structural evidence"
    }

    It 'Throws when the declared parser positively identifies a different family' {
      Mock Get-InnoInfo {
        [pscustomobject]@{
          InstallerType              = 'Nullsoft'
          WritesAppsAndFeaturesEntry = $true
        }
      }
      $Installer = [ordered]@{
        Architecture  = 'x64'
        InstallerType = 'inno'
        InstallerUrl  = $Script:InstallerUrl
      }

      { Update-WinGetInstallerManifestInstallerMetadata -Installer $Installer -OldInstaller ($Installer | Copy-Object) -InstallerEntry ([ordered]@{}) -InstallerFiles $Script:InstallerFiles -Logger $Script:Logger } |
        Should -Throw "*The manifest-declared 'inno' installer was detected as 'Nullsoft'*"
    }

    It 'Preserves fields when a manifest-declared MSIX installer cannot be parsed and its format is indeterminate' {
      Mock Get-MSIXInfo { throw 'The package is not a valid MSIX package' }
      Mock Get-WinGetInstallerAnalysis { $null }
      $Installer = [ordered]@{
        Architecture  = 'x64'
        InstallerType = 'msix'
        InstallerUrl  = $Script:InstallerUrl
      }

      $Result = Update-WinGetInstallerManifestInstallerMetadata -Installer $Installer -OldInstaller ($Installer | Copy-Object) -InstallerEntry ([ordered]@{}) -InstallerFiles $Script:InstallerFiles -Logger $Script:Logger

      $Result.InstallerType | Should -Be 'msix'
      ($Script:LogMessages.Message -join "`n") | Should -Match "Failed to parse metadata from the manifest-declared 'msix' installer: The package is not a valid MSIX package"
    }

    It 'Throws when an HTML response is supplied for a manifest-declared Inno installer' {
      InModuleScope WinGetManifestUpdate {
        $Evidence = Get-WinGetDeclaredInstallerFormatEvidence -InstallerType inno -Analysis ([pscustomobject]@{
            DetectedFileType = [pscustomobject]@{ Type = 'HTMLDocument' }
            DetectedFamilies = @()
          })

        $Evidence.Status | Should -BeExactly 'NotMatched'
        $Evidence.DetectedInstallerType | Should -BeExactly 'HTML document'
        $Evidence.Evidence | Should -BeLike '*HTML response instead of an installer*'
      }
    }

    It 'Returns a uniform result shape with diagnostics for every known family' {
      Mock Get-MsiInstallerInfo { [pscustomobject]@{ ProductCode = '{P}'; InstallerBuilder = 'WiX'; Diagnostics = @() } }
      Mock Get-BurnInfo { [pscustomobject]@{ InstallerType = 'Burn'; ProductCode = '{B}'; Diagnostics = @() } }
      Mock Get-NSISInfo { [pscustomobject]@{ InstallerType = 'Nullsoft'; ProductCode = 'N'; DisplayName = 'N'; DisplayVersion = '1.0'; Diagnostics = @() } }
      Mock Get-InnoInfo { [pscustomobject]@{ InstallerType = 'Inno'; ProductCode = 'I'; Diagnostics = @() } }
      Mock Get-MSIXInfo { [pscustomobject]@{ InstallerType = 'msix'; Version = '1.0.0.0'; Diagnostics = @() } }

      foreach ($Case in @(
          @{ Type = 'msi'; Parser = 'Windows Installer' },
          @{ Type = 'wix'; Parser = 'Windows Installer' },
          @{ Type = 'burn'; Parser = 'Burn' },
          @{ Type = 'nullsoft'; Parser = 'NSIS' },
          @{ Type = 'inno'; Parser = 'Inno Setup' },
          @{ Type = 'msix'; Parser = 'MSIX/AppX' }
        )) {
        $Info = Get-WinGetKnownInstallerManifestInfo -Path $Script:InstallerPath -InstallerType $Case.Type
        $Info.ParserName | Should -Be $Case.Parser
        @($Info.InputObject).Count | Should -Be 1
        $Info.PSObject.Properties.Name | Should -Contain 'Diagnostics'
        $Info.Diagnostics | Should -Be @()
      }
    }

    It 'Forwards Inno parser diagnostics like NSIS diagnostics' {
      Mock Get-InnoInfo {
        [pscustomobject]@{
          InstallerType              = 'Inno'
          ProductCode                = 'Inno.Product'
          DisplayName                = 'Inno Product'
          DisplayVersion             = '1.0.0'
          Publisher                  = 'Inno Publisher'
          WritesAppsAndFeaturesEntry = $true
          ArpProfile                 = New-InstallerArpProfile -State Present -IdentityMode Single -Entries @(
            New-InstallerArpEntry -ProductCode 'Inno.Product' -DisplayName 'Inno Product' -DisplayVersion '1.0.0' -Publisher 'Inno Publisher' -InstallerType 'inno'
          )
          Diagnostics                = @(
            New-InstallerDiagnostic -Id 'Inno.Parser.Caveat' -Source Inno -Message 'Inno parser caveat' -Kind Incomplete -Areas Metadata -AffectedFields ProductCode
          )
        }
      }
      $Installer = [ordered]@{
        Architecture  = 'x64'
        InstallerType = 'inno'
        InstallerUrl  = $Script:InstallerUrl
        ProductCode   = 'Old.Inno.Product'
      }

      $Result = Update-WinGetInstallerManifestInstallerMetadata -Installer $Installer -OldInstaller ($Installer | Copy-Object) -InstallerEntry ([ordered]@{}) -InstallerFiles $Script:InstallerFiles -Logger $Script:Logger

      $Result.ProductCode | Should -Be 'Inno.Product'
      $Script:LogMessages.Message | Should -Contain '[Inno.Parser.Caveat] Inno: Inno parser caveat'
      Should -Invoke Get-InnoInfo -Exactly 1 -ParameterFilter { $Architecture -eq 'x64' }
    }

    It 'Omits unsupported Inno diagnostic target architectures: <Architecture>' -ForEach @(
      @{ Architecture = 'neutral' }
      @{ Architecture = 'arm' }
    ) {
      Mock Get-InnoInfo { [pscustomobject]@{ InstallerType = 'Inno'; Diagnostics = @() } }

      $Result = Get-WinGetKnownInstallerManifestInfo -Path $Script:InstallerPath -InstallerType inno -Architecture $Architecture

      $Result.ParserName | Should -Be 'Inno Setup'
      Should -Invoke Get-InnoInfo -Exactly 1 -ParameterFilter { -not $PesterBoundParameters.ContainsKey('Architecture') }
    }

    It 'Logs identical parser diagnostics once per scope-specific installer entry' {
      Mock Get-NSISInfo {
        [pscustomobject]@{
          InstallerType              = 'Nullsoft'
          ProductCode                = $null
          WritesAppsAndFeaturesEntry = $false
          ArpProfile                 = New-InstallerArpProfile -State None -IdentityMode Unknown -OwnerKind NestedPayload
          Diagnostics                = @(
            New-InstallerDiagnostic -Id 'NSIS.NestedPayload.Warning' -Source NSIS -Message 'Nested payload warning' -Kind Incomplete -Areas Metadata -AffectedFields ProductCode
          )
        }
      }
      $OldInstallers = @(
        [ordered]@{
          Architecture  = 'x64'
          InstallerType = 'nullsoft'
          InstallerUrl  = $Script:InstallerUrl
          Scope         = 'user'
          ProductCode   = 'Existing.Product'
        }
        [ordered]@{
          Architecture  = 'x64'
          InstallerType = 'nullsoft'
          InstallerUrl  = $Script:InstallerUrl
          Scope         = 'machine'
          ProductCode   = 'Existing.Product'
        }
      )
      $InstallerEntries = @([ordered]@{
          Architecture = 'x64'
          InstallerUrl = $Script:InstallerUrl
        })

      $Result = @(Update-WinGetInstallerManifestInstallers -OldInstallers $OldInstallers -InstallerEntries $InstallerEntries -InstallerFiles $Script:InstallerFiles -Logger $Script:Logger)

      $Result.Count | Should -Be 2
      foreach ($Index in 1, 2) {
        @($Script:LogMessages.Where({ $_.Message -ceq "[Installer #$Index/2] [NSIS.NestedPayload.Warning] NSIS: Nested payload warning" })).Count | Should -Be 1
      }
      @($Script:LogMessages.Where({ $_.Message -like '*NSIS reports that the outer installer does not write a visible Apps & Features entry*' })).Count | Should -Be 2
      @($Script:LogMessages.Where({ $_.Level -ceq 'Verbose' -and $_.Message -match '^\[Installer #\d/2\] Updating installer #' })).Count | Should -Be 2
      Should -Invoke Get-NSISInfo -Exactly 2
    }

    It 'Throws on a cross-major-type mismatch between script installer families' {
      Mock Get-WinGetInstallerAnalysis {
        [pscustomobject]@{ DetectedFamilies = @([pscustomobject]@{ Family = 'NSIS/Nullsoft'; Confidence = 'high'; SuggestedManifestFields = [pscustomobject]@{ InstallerType = 'nullsoft' } }) }
      }
      $Installer = [ordered]@{
        Architecture  = 'x64'
        InstallerType = 'inno'
        InstallerUrl  = $Script:InstallerUrl
        ProductCode   = 'Old.Inno.Product'
      }

      { Update-WinGetInstallerManifestInstallerMetadata -Installer $Installer -OldInstaller ($Installer | Copy-Object) -InstallerEntry ([ordered]@{}) -InstallerFiles $Script:InstallerFiles -Logger $Script:Logger } |
        Should -Throw "*The manifest-declared 'inno' installer was detected as 'nullsoft'*"
    }

    It 'Throws when a manifest-declared MSI installer is detected as an EXE family' {
      Mock Get-WinGetInstallerAnalysis {
        [pscustomobject]@{
          DetectedFileType = [pscustomobject]@{ Type = 'PE' }
          DetectedFamilies = @([pscustomobject]@{ Family = '7z SFX'; Confidence = 'medium'; SuggestedManifestFields = [pscustomobject]@{ InstallerType = 'exe' } })
        }
      }
      $Installer = [ordered]@{
        Architecture  = 'x64'
        InstallerType = 'msi'
        InstallerUrl  = $Script:InstallerUrl
        ProductCode   = '{OLD-PRODUCT}'
      }

      { Update-WinGetInstallerManifestInstallerMetadata -Installer $Installer -OldInstaller ($Installer | Copy-Object) -InstallerEntry ([ordered]@{}) -InstallerFiles $Script:InstallerFiles -Logger $Script:Logger } |
        Should -Throw "*The manifest-declared 'msi' installer was detected as 'exe'*"
    }

    It 'Rebuilds UpgradeCode when parser resolves it, and preserves conflicting legacy UpgradeCodes when parser omits UpgradeCode' {
      Mock Get-MsiInstallerInfo {
        [pscustomobject]@{
          ProductCode                  = '{NEW-PRODUCT}'
          DisplayName                  = 'WiX Product'
          DisplayVersion               = '2.0.0'
          AllUsers                     = '1'
          UpgradeCode                  = '{RESOLVED-UPGRADE}'
          InstallerBuilder             = 'WiX'
          AppsAndFeaturesInstallerType = 'wix'
          ArpProfile                   = New-InstallerArpProfile -State Present -IdentityMode Single -Entries @(
            New-InstallerArpEntry -ProductCode '{NEW-PRODUCT}' -UpgradeCode '{RESOLVED-UPGRADE}' -DisplayName 'WiX Product' -DisplayVersion '2.0.0' -InstallerType 'wix'
          )
        }
      }
      $Installer = [ordered]@{
        Architecture           = 'x64'
        InstallerType          = 'wix'
        InstallerUrl           = $Script:InstallerUrl
        ProductCode            = '{OLD-PRODUCT}'
        AppsAndFeaturesEntries = @(
          [ordered]@{ UpgradeCode = '{OTHER-UPGRADE}' }
          [ordered]@{ UpgradeCode = '{THIRD-UPGRADE}' }
        )
      }
      $OldSha256 = '0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF'

      $Result = Update-WinGetInstallerManifestInstallerMetadata -Installer $Installer -OldInstaller ($Installer | Copy-Object) -InstallerEntry ([ordered]@{}) -InstallerFiles $Script:InstallerFiles -Logger $Script:Logger

      $Result.ProductCode | Should -Be '{NEW-PRODUCT}'
      $Result.AppsAndFeaturesEntries.Count | Should -Be 1
      $Result.AppsAndFeaturesEntries[0].UpgradeCode | Should -Be '{RESOLVED-UPGRADE}'
      $Result.InstallerSha256 | Should -Not -BeNullOrEmpty
      $Result.InstallerSha256 | Should -Not -Be $OldSha256

      # When parser omits UpgradeCode and legacy manifest had multiple distinct UpgradeCodes -> atomic Preserve with diagnostic.
      Mock Get-MsiInstallerInfo {
        [pscustomobject]@{
          ProductCode                  = '{NEW-PRODUCT}'
          DisplayName                  = 'WiX Product'
          DisplayVersion               = '2.0.0'
          AllUsers                     = '1'
          InstallerBuilder             = 'WiX'
          AppsAndFeaturesInstallerType = 'wix'
          ArpProfile                   = New-InstallerArpProfile -State Present -IdentityMode Single -Entries @(
            New-InstallerArpEntry -ProductCode '{NEW-PRODUCT}' -DisplayName 'WiX Product' -DisplayVersion '2.0.0' -InstallerType 'wix'
          )
        }
      }
      $AmbiguousInstaller = [ordered]@{
        Architecture           = 'x64'
        InstallerType          = 'wix'
        InstallerUrl           = $Script:InstallerUrl
        ProductCode            = '{OLD-PRODUCT}'
        AppsAndFeaturesEntries = @(
          [ordered]@{ UpgradeCode = '{OTHER-UPGRADE}' }
          [ordered]@{ UpgradeCode = '{THIRD-UPGRADE}' }
        )
      }
      $AmbiguousResult = Update-WinGetInstallerManifestInstallerMetadata -Installer $AmbiguousInstaller -OldInstaller ($AmbiguousInstaller | Copy-Object) -InstallerEntry ([ordered]@{}) -InstallerFiles $Script:InstallerFiles -Logger $Script:Logger
      $AmbiguousResult.ProductCode | Should -Be '{OLD-PRODUCT}'
      $AmbiguousResult.AppsAndFeaturesEntries.Count | Should -Be 2
      ($Script:LogMessages.Message -join "`n") | Should -Match 'WinGetArpPipeline\.UpgradeCode\.AmbiguousPreservation'
    }

    It 'Throws on a cross-major-type mismatch between Burn and WiX' {
      Mock Get-WinGetInstallerAnalysis {
        [pscustomobject]@{ DetectedFamilies = @([pscustomobject]@{ Family = 'MSI'; Confidence = 'high'; SuggestedManifestFields = [pscustomobject]@{ InstallerType = 'wix' } }) }
      }
      $Installer = [ordered]@{
        Architecture  = 'x64'
        InstallerType = 'burn'
        InstallerUrl  = $Script:InstallerUrl
        ProductCode   = '{OLD-BUNDLE}'
      }

      { Update-WinGetInstallerManifestInstallerMetadata -Installer $Installer -OldInstaller ($Installer | Copy-Object) -InstallerEntry ([ordered]@{}) -InstallerFiles $Script:InstallerFiles -Logger $Script:Logger } |
        Should -Throw "*The manifest-declared 'burn' installer was detected as 'wix'*"
    }

    It 'Parses a plain MSI while keeping the compatible declared WiX type' {
      Mock Get-MsiInstallerInfo {
        [pscustomobject]@{
          InstallerType                = 'msi'
          ProductCode                  = '{NEW-PRODUCT}'
          DisplayName                  = 'MSI Product'
          DisplayVersion               = '2.0.0'
          AllUsers                     = '1'
          InstallerBuilder             = 'Advanced Installer'
          AppsAndFeaturesInstallerType = 'msi'
          ArpProfile                   = New-InstallerArpProfile -State Present -IdentityMode Single -Entries @(
            New-InstallerArpEntry -ProductCode '{NEW-PRODUCT}' -DisplayName 'MSI Product' -DisplayVersion '2.0.0' -InstallerType 'msi'
          )
        }
      }
      $Installer = [ordered]@{
        Architecture  = 'x64'
        InstallerType = 'wix'
        InstallerUrl  = $Script:InstallerUrl
        ProductCode   = '{OLD-PRODUCT}'
      }

      $Result = Update-WinGetInstallerManifestInstallerMetadata -Installer $Installer -OldInstaller ($Installer | Copy-Object) -InstallerEntry ([ordered]@{}) -InstallerFiles $Script:InstallerFiles -Logger $Script:Logger

      $Result.InstallerType | Should -Be 'wix'
      $Result.ProductCode | Should -Be '{NEW-PRODUCT}'
      ($Script:LogMessages.Message -join "`n") | Should -Match "The Windows Installer parser identified 'msi' while the manifest declares 'wix'; the declared type is retained"
    }

    It 'Throws when a manifest-declared MSIX installer is detected as another type' {
      Mock Get-WinGetInstallerAnalysis {
        [pscustomobject]@{ DetectedFamilies = @([pscustomobject]@{ Family = 'MSI'; Confidence = 'high'; SuggestedManifestFields = [pscustomobject]@{ InstallerType = 'msi' } }) }
      }
      $Installer = [ordered]@{
        Architecture  = 'x64'
        InstallerType = 'msix'
        InstallerUrl  = $Script:InstallerUrl
      }

      { Update-WinGetInstallerManifestInstallerMetadata -Installer $Installer -OldInstaller ($Installer | Copy-Object) -InstallerEntry ([ordered]@{}) -InstallerFiles $Script:InstallerFiles -Logger $Script:Logger } |
        Should -Throw "*The manifest-declared 'msix' installer was detected as 'msi'*"
    }

    It 'Preserves an authored cross-family AppsAndFeaturesEntries InstallerType while dropping same-family duplicates' {
      Mock Get-MsiInstallerInfo {
        [pscustomobject]@{
          ProductCode                   = '{PRODUCT}'
          DisplayName                   = 'Inconclusive WiX Product'
          DisplayVersion                = '1.0.0'
          AllUsers                      = '1'
          InstallerBuilder              = 'Unknown'
          AppsAndFeaturesInstallerType  = 'msi'
          HasCustomAppsAndFeaturesEntry = $false
          ArpProfile                    = New-InstallerArpProfile -State Present -IdentityMode Single -Entries @(
            New-InstallerArpEntry -ProductCode '{PRODUCT}' -DisplayName 'Inconclusive WiX Product' -DisplayVersion '1.0.0' -InstallerType 'msi'
          )
        }
      }
      $SameFamily = [ordered]@{
        Architecture           = 'x64'
        InstallerType          = 'wix'
        InstallerUrl           = $Script:InstallerUrl
        ProductCode            = '{OLD-PRODUCT}'
        AppsAndFeaturesEntries = @([ordered]@{ InstallerType = 'msi' })
      }
      $SameFamilyRes = Update-WinGetInstallerManifestInstallerMetadata -Installer $SameFamily -OldInstaller ($SameFamily | Copy-Object) -InstallerEntry ([ordered]@{}) -InstallerFiles $Script:InstallerFiles -Logger $Script:Logger
      $SameFamilyRes.ProductCode | Should -Be '{PRODUCT}'
      $SameFamilyRes.Contains('AppsAndFeaturesEntries') | Should -BeFalse

      $CrossFamily = [ordered]@{
        Architecture           = 'x64'
        InstallerType          = 'wix'
        InstallerUrl           = $Script:InstallerUrl
        ProductCode            = '{OLD-PRODUCT}'
        AppsAndFeaturesEntries = @([ordered]@{ InstallerType = 'exe' })
      }
      $CrossFamilyRes = Update-WinGetInstallerManifestInstallerMetadata -Installer $CrossFamily -OldInstaller ($CrossFamily | Copy-Object) -InstallerEntry ([ordered]@{}) -InstallerFiles $Script:InstallerFiles -Logger $Script:Logger
      $CrossFamilyRes.ProductCode | Should -Be '{PRODUCT}'
      $CrossFamilyRes.AppsAndFeaturesEntries[0].InstallerType | Should -Be 'exe'
    }

    It 'Removes only an AppsAndFeaturesEntries InstallerType that restates the effective type' {
      Mock Get-MsiInstallerInfo {
        [pscustomobject]@{
          ProductCode                   = '{PRODUCT}'
          DisplayName                   = 'WiX Product'
          DisplayVersion                = '1.0.0'
          AllUsers                      = '1'
          UpgradeCode                   = '{OLD-UPGRADE}'
          InstallerBuilder              = 'WiX'
          AppsAndFeaturesInstallerType  = 'wix'
          HasCustomAppsAndFeaturesEntry = $false
          ArpProfile                    = New-InstallerArpProfile -State Present -IdentityMode Single -Entries @(
            New-InstallerArpEntry -ProductCode '{PRODUCT}' -UpgradeCode '{OLD-UPGRADE}' -DisplayName 'WiX Product' -DisplayVersion '1.0.0' -InstallerType 'wix'
          )
        }
      }
      $RestatingInstaller = [ordered]@{
        Architecture           = 'x64'
        InstallerType          = 'wix'
        InstallerUrl           = $Script:InstallerUrl
        ProductCode            = '{OLD-PRODUCT}'
        AppsAndFeaturesEntries = @([ordered]@{ InstallerType = 'wix'; ProductCode = '{OLD-PRODUCT}'; UpgradeCode = '{OLD-UPGRADE}' })
      }
      $RestatingResult = Update-WinGetInstallerManifestInstallerMetadata -Installer $RestatingInstaller -OldInstaller ($RestatingInstaller | Copy-Object) -InstallerEntry ([ordered]@{}) -InstallerFiles $Script:InstallerFiles -Logger $Script:Logger
      $RestatingResult.AppsAndFeaturesEntries[0].Contains('InstallerType') | Should -BeFalse

      $OverrideInstaller = [ordered]@{
        Architecture           = 'x64'
        InstallerType          = 'wix'
        InstallerUrl           = $Script:InstallerUrl
        ProductCode            = '{OLD-PRODUCT}'
        AppsAndFeaturesEntries = @([ordered]@{ InstallerType = 'nullsoft'; ProductCode = '{OLD-PRODUCT}' })
      }
      $OverrideResult = Update-WinGetInstallerManifestInstallerMetadata -Installer $OverrideInstaller -OldInstaller ($OverrideInstaller | Copy-Object) -InstallerEntry ([ordered]@{}) -InstallerFiles $Script:InstallerFiles -Logger $Script:Logger
      # The authored EXE-style type of a bootstrap MSI is author intent and is preserved
      $OverrideResult.AppsAndFeaturesEntries[0].InstallerType | Should -Be 'nullsoft'
    }

    It 'Removes empty dictionaries and arrays from the installer entry' {
      $Installer = [ordered]@{
        Architecture           = 'x64'
        InstallerType          = 'exe'
        InstallerUrl           = $Script:InstallerUrl
        InstallerSha256        = 'TASK-HASH'
        Protocols              = @()
        InstallerSwitches      = [ordered]@{}
        Dependencies           = [ordered]@{ PackageDependencies = @() }
        AppsAndFeaturesEntries = @(
          [ordered]@{}
          [ordered]@{ UpgradeCode = '{MEANINGFUL-UPGRADE}' }
        )
      }

      $Result = Update-WinGetInstallerManifestInstallerMetadata -Installer $Installer -OldInstaller ($Installer | Copy-Object) -InstallerEntry ([ordered]@{}) -InstallerFiles $Script:InstallerFiles -Logger $Script:Logger

      $Result.Contains('Protocols') | Should -BeFalse
      $Result.Contains('InstallerSwitches') | Should -BeFalse
      $Result.Contains('Dependencies') | Should -BeFalse
      @($Result.AppsAndFeaturesEntries).Count | Should -Be 1
      $Result.AppsAndFeaturesEntries[0].UpgradeCode | Should -Be '{MEANINGFUL-UPGRADE}'
    }

    It 'Removes empty AppsAndFeaturesEntries items while preserving meaningful entries' {
      $Installer = [ordered]@{
        Architecture           = 'x64'
        InstallerType          = 'exe'
        InstallerUrl           = $Script:InstallerUrl
        InstallerSha256        = 'TASK-HASH'
        AppsAndFeaturesEntries = @(
          [ordered]@{}
          [ordered]@{ UpgradeCode = '{MEANINGFUL-UPGRADE}' }
        )
      }

      $Result = Update-WinGetInstallerManifestInstallerMetadata -Installer $Installer -OldInstaller ($Installer | Copy-Object) -InstallerEntry ([ordered]@{}) -InstallerFiles $Script:InstallerFiles -Logger $Script:Logger

      @($Result.AppsAndFeaturesEntries).Count | Should -Be 1
      $Result.AppsAndFeaturesEntries[0].UpgradeCode | Should -Be '{MEANINGFUL-UPGRADE}'
    }

    It 'parses Burn registrations that omit the optional PerMachine attribute' {
      Mock Get-BurnEngineInfo -ModuleName Burn { [pscustomobject]@{ BundleCode = [guid]::NewGuid() } }
      Mock Get-BurnManifest -ModuleName Burn {
        [xml]'<BurnManifest><Registration Code="{BUNDLE}"><Arp DisplayName="Servo" DisplayVersion="1.0" Publisher="Servo" /></Registration><RelatedBundle Code="{UPGRADE}" /></BurnManifest>'
      }
      Mock Get-BurnScopeInfo -ModuleName Burn { [pscustomobject]@{ DefaultScope = $null; SupportedScopes = @(); SupportsDualScope = $false } }
      $Installer = [ordered]@{
        Architecture  = 'x64'
        InstallerType = 'burn'
        InstallerUrl  = $Script:InstallerUrl
        ProductCode   = '{OLD-BUNDLE}'
      }

      $Result = Update-WinGetInstallerManifestInstallerMetadata -Installer $Installer -OldInstaller ($Installer | Copy-Object) -InstallerEntry ([ordered]@{}) -InstallerFiles $Script:InstallerFiles -Logger $Script:Logger

      $Result.ProductCode | Should -Be '{BUNDLE}'
    }

    It 'Preserves existing single ARP entry and InstallerType when parent AppsAndFeaturesEntries is unresolved' {
      $Installer = [ordered]@{
        Architecture           = 'x64'
        InstallerType          = 'exe'
        AppsAndFeaturesEntries = @([ordered]@{
            DisplayName    = 'Existing App'
            DisplayVersion = '1.0.0'
            InstallerType  = 'exe'
          })
      }
      $Metadata = ConvertTo-WinGetInstallerManifestMetadata -InputObject @(
        [pscustomobject]@{
          DisplayName                  = 'Guessed App'
          DisplayVersion               = '2.0.0'
          AppsAndFeaturesInstallerType = 'msi'
          UnresolvedFields             = @('AppsAndFeaturesEntries')
        }
      ) -InstallerType 'exe' -OldInstaller ($Installer | Copy-Object)

      Set-WinGetInstallerManifestMetadata -Installer $Installer -OldInstaller ($Installer | Copy-Object) -InstallerEntry ([ordered]@{}) -Metadata $Metadata -ParserName 'InstallBuilder' -DiagnosticCollection ([Collections.Generic.List[object]]::new())

      $Installer.AppsAndFeaturesEntries[0].DisplayName | Should -Be 'Existing App'
      $Installer.AppsAndFeaturesEntries[0].DisplayVersion | Should -Be '1.0.0'
      $Installer.AppsAndFeaturesEntries[0].InstallerType | Should -Be 'exe'
    }

    It 'Preserves package list fields when listed in UnresolvedFields' {
      $Installer = [ordered]@{
        Architecture           = 'x64'
        InstallerType          = 'msix'
        Platform               = @('Windows.Desktop')
        Capabilities           = @('internetClient')
        RestrictedCapabilities = @('runFullTrust')
      }
      $Metadata = [ordered]@{
        Platform               = @('Windows.Universal')
        Capabilities           = @('privateNetworkClientServer')
        RestrictedCapabilities = @('broadFileSystemAccess')
        UnresolvedFields       = @('Platform', 'Capabilities', 'RestrictedCapabilities')
      }

      Set-WinGetInstallerManifestMetadata -Installer $Installer -OldInstaller ($Installer | Copy-Object) -InstallerEntry ([ordered]@{}) -Metadata $Metadata -ParserName 'MSIX/AppX' -DiagnosticCollection ([Collections.Generic.List[object]]::new())

      $Installer.Platform | Should -Be @('Windows.Desktop')
      $Installer.Capabilities | Should -Be @('internetClient')
      $Installer.RestrictedCapabilities | Should -Be @('runFullTrust')
    }

    It 'Preserves lower-priority UnresolvedFields when higher-priority parser output has an empty UnresolvedFields array' {
      $MsiInfo = [pscustomobject]@{
        ProductCode      = '{NEW-MSI-CODE}'
        DisplayName      = 'Nested MSI App'
        UnresolvedFields = @()
        ArpProfile       = New-InstallerArpProfile -State Present -IdentityMode Single -Entries @(
          New-InstallerArpEntry -ProductCode '{NEW-MSI-CODE}' -DisplayName 'Nested MSI App' -InstallerType 'msi'
        )
      }
      $OuterResult = [pscustomobject]@{
        DefaultInstallLocation = '%ProgramFiles%\Guessed'
        UnresolvedFields       = @('DefaultInstallLocation')
      }
      $Installer = [ordered]@{
        Architecture           = 'x64'
        InstallerType          = 'exe'
        ProductCode            = '{OLD-MSI-CODE}'
        InstallationMetadata   = [ordered]@{ DefaultInstallLocation = '%ProgramFiles%\Authoritative' }
        AppsAndFeaturesEntries = @([ordered]@{
            DisplayName = 'Old App'
            ProductCode = '{OLD-MSI-CODE}'
          })
      }
      $Metadata = ConvertTo-WinGetInstallerManifestMetadata -InputObject @($MsiInfo, $OuterResult) -InstallerType 'exe' -OldInstaller ($Installer | Copy-Object)

      $Metadata.UnresolvedFields | Should -Contain 'DefaultInstallLocation'
      Set-WinGetInstallerManifestMetadata -Installer $Installer -OldInstaller ($Installer | Copy-Object) -InstallerEntry ([ordered]@{}) -Metadata $Metadata -ParserName 'dotNetInstaller' -DiagnosticCollection ([Collections.Generic.List[object]]::new())

      $Installer.ProductCode | Should -Be '{NEW-MSI-CODE}'
      $Installer.AppsAndFeaturesEntries[0].DisplayName | Should -Be 'Nested MSI App'
      $Installer.InstallationMetadata.DefaultInstallLocation | Should -Be '%ProgramFiles%\Authoritative'
    }

    It 'Lets authoritative nested MSI resolve its own ARP fields while keeping outer unresolved fields guarded' {
      $MsiInfo = [pscustomobject]@{
        ProductCode      = '{MSI-RESOLVED-CODE}'
        UpgradeCode      = '{MSI-UPGRADE}'
        UnresolvedFields = @()
        ArpProfile       = New-InstallerArpProfile -State Present -IdentityMode Single -Entries @(
          New-InstallerArpEntry -ProductCode '{MSI-RESOLVED-CODE}' -UpgradeCode '{MSI-UPGRADE}' -InstallerType 'msi'
        )
      }
      $OuterResult = [pscustomobject]@{
        DisplayName            = 'Outer Wrapper Guess'
        DefaultInstallLocation = '%ProgramFiles%\OuterGuess'
        UnresolvedFields       = @('ProductCode', 'AppsAndFeaturesEntries', 'DefaultInstallLocation')
      }
      $Installer = [ordered]@{
        Architecture           = 'x64'
        InstallerType          = 'exe'
        ProductCode            = '{OLD-CODE}'
        InstallationMetadata   = [ordered]@{ DefaultInstallLocation = '%ProgramFiles%\Existing' }
        AppsAndFeaturesEntries = @([ordered]@{
            DisplayName = 'Existing ARP Name'
            ProductCode = '{OLD-CODE}'
            UpgradeCode = '{MSI-UPGRADE}'
          })
      }
      $Metadata = ConvertTo-WinGetInstallerManifestMetadata -InputObject @($MsiInfo, $OuterResult) -InstallerType 'exe' -OldInstaller ($Installer | Copy-Object)

      $Metadata.UnresolvedFields | Should -Not -Contain 'ProductCode'
      $Metadata.UnresolvedFields | Should -Not -Contain 'AppsAndFeaturesEntries'
      $Metadata.UnresolvedFields | Should -Contain 'DisplayName'
      $Metadata.UnresolvedFields | Should -Contain 'DefaultInstallLocation'

      Set-WinGetInstallerManifestMetadata -Installer $Installer -OldInstaller ($Installer | Copy-Object) -InstallerEntry ([ordered]@{}) -Metadata $Metadata -ParserName 'dotNetInstaller' -DiagnosticCollection ([Collections.Generic.List[object]]::new())

      $Installer.ProductCode | Should -Be '{MSI-RESOLVED-CODE}'
      $Installer.AppsAndFeaturesEntries[0].Contains('ProductCode') | Should -BeFalse
      $Installer.AppsAndFeaturesEntries[0].DisplayName | Should -Be 'Existing ARP Name'
      $Installer.InstallationMetadata.DefaultInstallLocation | Should -Be '%ProgramFiles%\Existing'
    }

    It 'Ignores unresolved UpgradeCode when matching ARP entries and resolves qualified lower-priority paths from authoritative upstream output' {
      $MsiInfo = [pscustomobject]@{
        DisplayName            = 'Authoritative Name'
        DefaultInstallLocation = '%ProgramFiles%\AuthoritativeDir'
        UnresolvedFields       = @()
      }
      $OuterResult = [pscustomobject]@{
        UpgradeCode      = '{ENTRY-2-UPGRADE}'
        UnresolvedFields = @('UpgradeCode', 'InstallationMetadata.DefaultInstallLocation')
      }
      $Installer = [ordered]@{
        Architecture           = 'x64'
        InstallerType          = 'exe'
        InstallationMetadata   = [ordered]@{ DefaultInstallLocation = '%ProgramFiles%\OldDir' }
        AppsAndFeaturesEntries = @(
          [ordered]@{ DisplayName = 'Entry 1'; UpgradeCode = '{ENTRY-1-UPGRADE}' }
          [ordered]@{ DisplayName = 'Entry 2'; UpgradeCode = '{ENTRY-2-UPGRADE}' }
        )
      }
      $Metadata = ConvertTo-WinGetInstallerManifestMetadata -InputObject @($MsiInfo, $OuterResult) -InstallerType 'exe' -OldInstaller ($Installer | Copy-Object)

      $Metadata.UnresolvedFields | Should -Contain 'UpgradeCode'
      $Metadata.UnresolvedFields | Should -Not -Contain 'InstallationMetadata.DefaultInstallLocation'

      Set-WinGetInstallerManifestMetadata -Installer $Installer -OldInstaller ($Installer | Copy-Object) -InstallerEntry ([ordered]@{}) -Metadata $Metadata -ParserName 'dotNetInstaller' -DiagnosticCollection ([Collections.Generic.List[object]]::new())

      $Installer.InstallationMetadata.DefaultInstallLocation | Should -Be '%ProgramFiles%\AuthoritativeDir'
      $Installer.AppsAndFeaturesEntries[0].DisplayName | Should -Be 'Entry 1'
      $Installer.AppsAndFeaturesEntries[1].DisplayName | Should -Be 'Entry 2'
    }
  }
}

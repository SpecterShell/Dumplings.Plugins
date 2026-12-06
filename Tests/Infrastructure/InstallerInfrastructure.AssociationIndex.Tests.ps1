#Requires -Version 7.4
# SPDX-License-Identifier: MIT

BeforeAll {
  . (Join-Path $PSScriptRoot '../Support/TestBootstrap.ps1')
  $Infrastructure = Join-Path $Script:DumplingsPluginRoot 'Plugins/Installer.Toolkit/Libraries/Infrastructure'
  Import-Module (Join-Path $Infrastructure 'InstallerDiagnostics.psm1') -ErrorAction Stop
  Import-Module (Join-Path $Infrastructure 'InstallerEvidence.psm1') -ErrorAction Stop
}

Describe 'Registry association indexing' -Tag Unit {
  It 'keeps source order, key boundaries, hive ownership, and case-distinct ProgIDs' {
    $Rows = @(
      [pscustomobject]@{ Id = 'early-child'; Root = 0; Key = '.mIX\extra'; Name = 'UnrelatedToOpenWith' }
      [pscustomobject]@{ Id = 'same-prefix'; Root = 0; Key = '.mix2\shell\open\command'; Value = 'not .mix evidence' }
      [pscustomobject]@{ Id = 'first-name'; Root = 0; Key = '.Mix\OPENWITHPROGIDS'; Name = 'Example.Alt' }
      [pscustomobject]@{ Id = 'user-key'; Root = 1; Key = 'Software\Classes\.mix'; Value = 'User.Document' }
      [pscustomobject]@{ Id = 'second-name'; Root = 0; Key = '.mix\OpenWithProgids'; Name = 'example.alt' }
      [pscustomobject]@{ Id = 'base'; Root = 0; Key = '.mix'; Value = 'Example.Document' }
      [pscustomobject]@{ Id = 'named-default'; Root = 0; Key = '.mix\OpenWithProgids'; Name = '(Default)'; Value = 'ignore' }
      [pscustomobject]@{ Id = 'nested'; Root = 0; Key = '.mix\OpenWithProgids\child'; Name = 'Ignore.As.ProgId' }
      [pscustomobject]@{ Id = 'duplicate-name'; Root = 0; Key = '.mix\OpenWithProgids'; Name = 'Example.Alt' }
      [pscustomobject]@{ Id = 'orphan'; Root = 0; Key = '.orphan\shell\open\command'; Value = 'not a declaration' }
    )
    $Result = Get-InstallerRegistryAssociationInfo -RegistryWrite $Rows
    $Result.FileExtensions | Should -BeExactly @('mix')
    ($Result.FileExtensionAssociations.Root -join ',') | Should -BeExactly 'HKCR,HKCU'
    $Classes = $Result.FileExtensionAssociations[0]
    ($Classes.ProgIds -join ',') | Should -BeExactly 'Example.Document,Example.Alt,example.alt'
    ($Classes.Evidence.Id -join ',') | Should -BeExactly 'early-child,first-name,second-name,base,named-default,nested,duplicate-name'
    $Result.FileExtensionAssociations[1].Evidence.Id | Should -BeExactly 'user-key'
    ($Result.RegistryWrites.Id -join ',') | Should -BeExactly ($Rows.Id -join ',')
  }

  It 'retains invariant equality for OpenWith keys with ignorable characters' {
    $Key = '.memo\OpenWithPro' + [char]0x00AD + 'gids'
    $Rows = @(
      [pscustomobject]@{ Id = 'base'; Root = 0; Key = '.memo' }
      [pscustomobject]@{ Id = 'named'; Root = 0; Key = $Key; Name = 'Memo.Alternate' }
    )
    $Result = Get-InstallerRegistryAssociationInfo -RegistryWrite $Rows
    $Expected = if ($Key -ieq '.memo\OpenWithProgids') { 'Memo.Alternate' } else { '' }
    ($Result.FileExtensionAssociations[0].ProgIds -join ',') | Should -BeExactly $Expected
    ($Result.FileExtensionAssociations[0].Evidence.Id -join ',') | Should -BeExactly 'base,named'
  }

  It 'retains regex evidence matching in <Culture> when ordinal matching differs' -ForEach @(
    @{ Culture = 'en-US'; Stem = 'intr'; Special = 0x0130; Expected = 'base,special,ascii' }
    @{ Culture = 'tr-TR'; Stem = 'Itest'; Special = 0x0131; Expected = 'base,special' }
  ) {
    $OriginalCulture = [cultureinfo]::CurrentCulture
    try {
      [cultureinfo]::CurrentCulture = [cultureinfo]::GetCultureInfo($Culture)
      $Prefix = '.' + $Stem
      $Suffix = $Stem.Substring(1)
      $Other = '.' + [char]$Special + $Suffix
      $Lower = '.i' + $Suffix
      $Rows = @(
        [pscustomobject]@{ Id = 'base'; Root = 0; Key = $Prefix; Value = 'Document' }
        [pscustomobject]@{ Id = 'special'; Root = 0; Key = "$Other\shell" }
        [pscustomobject]@{ Id = 'ascii'; Root = 0; Key = "$Lower\shell" }
      )
      $Result = Get-InstallerRegistryAssociationInfo -RegistryWrite $Rows
      ($Result.FileExtensionAssociations[0].Evidence.Id -join ',') | Should -BeExactly $Expected
    } finally {
      [cultureinfo]::CurrentCulture = $OriginalCulture
    }
  }

  It 'retains the end-of-string regex behavior for a final newline' {
    $WithLineFeed = '.line' + [char]10
    $Rows = @(
      [pscustomobject]@{ Id = 'base'; Root = 0; Key = '.line'; Value = 'Document' }
      [pscustomobject]@{ Id = 'trailing-lf'; Root = 0; Key = $WithLineFeed; Value = 'Newline.Document' }
      [pscustomobject]@{ Id = 'internal-lf'; Root = 0; Key = "$WithLineFeed\shell" }
    )
    $Result = Get-InstallerRegistryAssociationInfo -RegistryWrite $Rows
    ($Result.FileExtensionAssociations[0].Evidence.Id -join ',') | Should -BeExactly 'base,trailing-lf'
    ($Result.FileExtensionAssociations[1].Evidence.Id -join ',') | Should -BeExactly 'trailing-lf,internal-lf'
  }
}

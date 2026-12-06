#Requires -Version 7.4
# SPDX-License-Identifier: MIT

BeforeAll {
  . (Join-Path $PSScriptRoot '../Support/TestBootstrap.ps1')
  Import-Module (Join-Path $Script:DumplingsPluginRoot 'Plugins/Installer.MSI/Libraries/Installers/MSIAnalysis.psm1') -ErrorAction Stop
}

Describe 'MSI association table projection' -Tag Unit {
  It 'Joins on the original extension cell, deduplicates table rows, and keeps registry evidence first' {
    $FirstExtension = [pscustomobject]@{ Extension = ' .Example '; ProgId = 'Example.Document'; Component = 'one' }
    $FirstProgId = [pscustomobject]@{ ProgId = 'example.document'; Description = 'First description'; Icon = 'First icon' }
    $FirstMime = [pscustomobject]@{ Extension = ' .EXAMPLE '; ContentType = 'application/first' }
    $FirstOpen = [pscustomobject]@{ Extension = ' .example '; Verb = 'OPEN'; Sequence = '2'; Command = 'Open early'; Argument = '%1' }
    $Snapshot = [pscustomobject]@{
      RegistryRows  = @([pscustomobject]@{ Root = '0'; Key = '.example'; Name = ''; Value = 'Registry.Document'; Type = 'string' })
      ExtensionRows = @(
        $FirstExtension
        [pscustomobject]@{ Extension = 'EXAMPLE'; ProgId = 'ignored'; Component = 'duplicate' }
        [pscustomobject]@{ Extension = 'bad/ext' }
      )
      ProgIdRows    = @($FirstProgId, [pscustomobject]@{ ProgId = 'EXAMPLE.DOCUMENT'; Description = 'Ignored' })
      MimeRows      = @(
        [pscustomobject]@{ Extension = 'example'; ContentType = 'application/wrong-key' }
        $FirstMime
        [pscustomobject]@{ Extension = ' .Example '; ContentType = 'application/duplicate' }
      )
      VerbRows      = @(
        [pscustomobject]@{ Extension = 'example'; Verb = 'open'; Sequence = '0'; Command = 'Wrong key' }
        [pscustomobject]@{ Extension = ' .Example '; Verb = 'Open'; Sequence = '10'; Command = 'Open late' }
        [pscustomobject]@{ Extension = ' .Example '; Verb = 'edit'; Sequence = '1'; Command = 'Edit' }
        $FirstOpen
      )
    }
    $Info = Get-MsiAssociationInfoFromStaticTableInfo -StaticTableInfo $Snapshot
    $Info.FileExtensions | Should -BeExactly @('example')
    $Info.FileExtensionAssociations.Root | Should -BeExactly @('HKCR', 'MSI')
    $Info.FileExtensionAssociations[0].DefaultProgId | Should -BeExactly 'Registry.Document'
    $Table = $Info.FileExtensionAssociations[1]
    $Table.Description | Should -BeExactly 'First description'
    $Table.DefaultIcon | Should -BeExactly 'First icon'
    $Table.Command | Should -BeExactly 'Open early'
    $Table.Arguments | Should -BeExactly '%1'
    $Table.MimeType | Should -BeExactly 'application/first'
    $Table.Component | Should -BeExactly 'one'
    $Table.Evidence.Tables | Should -BeExactly @('Extension', 'ProgId', 'Verb', 'MIME')
    foreach ($Pair in @{ ProgId = $FirstProgId; Verb = $FirstOpen; Mime = $FirstMime }.GetEnumerator()) {
      $Table.Evidence.($Pair.Key) | Should -HaveCount 1
      [object]::ReferenceEquals($Table.Evidence.($Pair.Key)[0], $Pair.Value) | Should -BeTrue
    }
    [object]::ReferenceEquals($Table.Evidence.Extension, $FirstExtension) | Should -BeTrue
    $Info.Diagnostics.Message | Should -Contain "Ignored non-literal MSI Extension table value 'bad/ext'."
  }

  It 'Falls back to the earliest non-open verb and retains empty evidence arrays' {
    $Snapshot = [pscustomobject]@{
      RegistryRows  = @()
      ExtensionRows = @([pscustomobject]@{ Extension = 'file'; ProgId = $null; Component = 'component' })
      ProgIdRows    = @([pscustomobject]@{ ProgId = $null; Description = 'Null key does not match an empty string' })
      MimeRows      = @()
      VerbRows      = @(
        [pscustomobject]@{ Extension = 'file'; Verb = 'later'; Sequence = '10'; Command = 'Late' }
        [pscustomobject]@{ Extension = 'FILE'; Verb = 'edit'; Sequence = '2'; Command = 'Early'; Argument = '' }
      )
    }
    $Table = (Get-MsiAssociationInfoFromStaticTableInfo -StaticTableInfo $Snapshot).FileExtensionAssociations[0]
    $Table.Command | Should -BeExactly 'Early'
    $Table.Evidence.Verb | Should -HaveCount 1
    ($Table.Evidence.ProgId -is [array]) | Should -BeTrue
    $Table.Evidence.ProgId | Should -HaveCount 0
    ($Table.Evidence.Mime -is [array]) | Should -BeTrue
    $Table.Evidence.Mime | Should -HaveCount 0
  }

  It 'Returns empty association arrays for an empty snapshot' {
    $Snapshot = [pscustomobject]@{ RegistryRows = @(); ExtensionRows = @(); ProgIdRows = @(); MimeRows = @(); VerbRows = @() }
    $Info = Get-MsiAssociationInfoFromStaticTableInfo -StaticTableInfo $Snapshot
    $Info.FileExtensions | Should -HaveCount 0
    $Info.FileExtensionAssociations | Should -HaveCount 0
    $Info.Diagnostics | Should -HaveCount 0
  }
}

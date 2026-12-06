# SPDX-License-Identifier: GPL-3.0-or-later

$script:InnoImportPath = @(Get-IndependentInstallerImportPath -LibraryRoot (Get-InstallerToolkitLibraryRoot) -ModuleName Inno -RequireAll)
$Script:InnoPluginLibraryRoot = Join-Path $PSScriptRoot 'Libraries'
$Script:InnoTypeTable = $null

function New-InnoFamilyPlugin {
  <#
  .SYNOPSIS
    Create the opt-in, in-process Inno Setup family descriptor.
  .PARAMETER Configuration
    Per-plugin configuration. This plugin does not accept any settings.
  .PARAMETER Services
    Host services. This plugin does not require any.
  #>
  [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'Callbacks implement the positional family contract.')]
  [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Creates only a descriptor.')]
  [OutputType([pscustomobject])]
  [CmdletBinding()]
  param(
    [Collections.IDictionary]$Configuration,
    [Collections.IDictionary]$Services
  )

  if ($Services.Count) { throw 'The Inno plugin takes no services.' }
  $AllowedKeys = @('MaximumDisassemblyCharacters', 'MaximumExpandedBytes', 'MaximumDecompressedBlockSize', 'MaximumEntryStringSize', 'MaximumFileEntryPathScan', 'MaximumCompiledCodeSize')
  foreach ($Key in $Configuration.Keys) {
    if ($Key -cnotin $AllowedKeys) { throw "Unknown Inno configuration key '$Key'." }
  }
  $Script:InnoTypeTable ??= [Management.Automation.Runspaces.TypeTable]::LoadDefaultTypeFiles()

  [pscustomobject]@{
    Id           = 'inno'
    Aliases      = [string[]]@('Inno Setup', 'InnoSetup')
    InvokeAction = {
      param([string]$Action, [hashtable]$Argument, [Management.Automation.Host.PSHost]$PromptHost)
      $Options = @{}
      $Command = switch ($Action) {
        'Probe' { 'Get-InnoProbe' }
        'GetFormatInfo' { 'Get-InnoFormatInfo' }
        'GetInfo' {
          if (![string]::IsNullOrWhiteSpace($Argument['Architecture'])) { $Options.Architecture = $Argument['Architecture'] }
          if ($Argument['IncludePascalScriptAnalysis']) { $Options.IncludePascalScriptAnalysis = $true }
          'Get-InnoInfo'
        }
        'GetPascalScriptInfo' { 'Get-InnoPascalScriptInfo' }
        'Expand' {
          foreach ($Key in 'Name', 'DestinationPath', 'CollisionAction', 'Language') {
            if (![string]::IsNullOrWhiteSpace($Argument[$Key])) { $Options[$Key] = $Argument[$Key] }
          }
          if ($Argument['DiskSourcePath']) { $Options.DiskSourcePath = $Argument['DiskSourcePath'] }
          if ($Argument['MaximumExpandedBytes'] -gt 0) { $Options.MaximumExpandedBytes = $Argument['MaximumExpandedBytes'] }
          'Expand-InnoInstaller'
        }
        default { throw "Unsupported Inno action '$Action'." }
      }
      if ($Action -in 'GetInfo', 'GetPascalScriptInfo') {
        if ($Argument['IncludeDisassembly']) { $Options.IncludeDisassembly = $true }
        if ($Argument['MaximumDisassemblyCharacters'] -gt 0) { $Options.MaximumDisassemblyCharacters = $Argument['MaximumDisassemblyCharacters'] }
      }
      $Result = Invoke-IndependentInstallerCommand -LibraryRoot $Script:InnoPluginLibraryRoot -ModuleName Inno -Command $Command -Path $Argument['Path'] -Options $Options -ImportPath $script:InnoImportPath -TypeTable $Script:InnoTypeTable -PromptHost $PromptHost
      if ($Action -eq 'Expand') { foreach ($File in $Result) { $File.FullName } } else { $Result }
    }
    Probe        = {
      param($Path, $Options)
      Invoke-IndependentInstallerCommand -LibraryRoot $Script:InnoPluginLibraryRoot -ModuleName Inno -Command Get-InnoProbe -Path $Path -ImportPath $script:InnoImportPath -TypeTable $Script:InnoTypeTable
    }
    Operations   = @{
      FormatInfo = { param($Path, $Options, $Probe) $Probe.Context }
      Inspect    = { param($Path, $Options, $Probe) Invoke-IndependentInstallerCommand -LibraryRoot $Script:InnoPluginLibraryRoot -ModuleName Inno -Command Get-InnoInfo -Path $Path -Options $Options -ImportPath $script:InnoImportPath -TypeTable $Script:InnoTypeTable }
      Script     = { param($Path, $Options, $Probe) Invoke-IndependentInstallerCommand -LibraryRoot $Script:InnoPluginLibraryRoot -ModuleName Inno -Command Get-InnoPascalScriptInfo -Path $Path -Options $Options -ImportPath $script:InnoImportPath -TypeTable $Script:InnoTypeTable }
      Expand     = { param($Path, $Options, $Probe) Invoke-IndependentInstallerCommand -LibraryRoot $Script:InnoPluginLibraryRoot -ModuleName Inno -Command Expand-InnoInstaller -Path $Path -Options $Options -ImportPath $script:InnoImportPath -TypeTable $Script:InnoTypeTable }
    }
  }
}

Export-ModuleMember -Function New-InnoFamilyPlugin

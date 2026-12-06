# SPDX-License-Identifier: GPL-2.0-or-later

$Script:AdvancedInstallerTypeTable = $null

function New-AdvancedInstallerFamilyPlugin {
  <#
  .SYNOPSIS
    Create the opt-in Advanced Installer family descriptor.
  .PARAMETER Configuration
    This plugin does not accept settings.
  .PARAMETER Services
    Requires the standard installer.msi capability from Installer.MSI (either the
    MSI service object providing GetInfo/GetPartialInfo/ResolveCondition, or a
    custom scriptblock for selected-MSI inspection).
  #>
  [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'Callbacks use the positional family contract.')]
  [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Creates only a descriptor.')]
  [OutputType([pscustomobject])]
  [CmdletBinding()]
  param(
    [Collections.IDictionary]$Configuration,
    [Collections.IDictionary]$Services
  )

  $AllowedKeys = @('MaximumConfigurationSize', 'MaximumReadBytes', 'MaximumMsiReadBytes')
  foreach ($Key in $Configuration.Keys) {
    if ($Key -cnotin $AllowedKeys) { throw "Unknown Advanced Installer configuration key '$Key'." }
  }
  $MsiCapability = $Services['installer.msi']
  if ($null -eq $MsiCapability) { throw 'The installer.msi service is required.' }

  $LibraryRoot = Join-Path $PSScriptRoot 'Libraries'
  $ImportPath = @(Get-IndependentInstallerImportPath -LibraryRoot (Get-InstallerToolkitLibraryRoot) -ModuleName AdvancedInstaller -RequireAll |
      Where-Object { [IO.Path]::GetFileName($_) -ne 'Archive.psm1' })
  $InvokeCommand = Get-Command -Name Invoke-IndependentInstallerCommand -ErrorAction Stop
  $Script:AdvancedInstallerTypeTable ??= [Management.Automation.Runspaces.TypeTable]::LoadDefaultTypeFiles()
  $TypeTable = $Script:AdvancedInstallerTypeTable
  $InvokeParser = {
    param($Command, $Path, $Options, [Management.Automation.Host.PSHost]$PromptHost)
    & $InvokeCommand -LibraryRoot $LibraryRoot -ModuleName AdvancedInstaller -Command $Command -Path $Path -Options $Options -ImportPath $ImportPath -TypeTable $TypeTable -PromptHost $PromptHost
  }.GetNewClosure()
  $ExpandPayload = {
    param($Path, $DestinationPath)
    & $InvokeParser Expand-AdvancedInstaller $Path @{ DestinationPath = $DestinationPath }
  }.GetNewClosure()
  $MsiHelperModulePath = Join-Path $LibraryRoot 'Installers/AdvancedInstaller.psm1'
  $ReadSelectedMsi = if ($MsiCapability -is [scriptblock]) {
    $MsiCapability
  } else {
    $MsiSvc = $MsiCapability
    $HelperPath = $MsiHelperModulePath
    {
      param($Installer, $ExpandPayload)
      $HelperCmd = Get-Command -Name Get-AdvancedInstallerMsiInfo -ErrorAction Ignore
      if (-not $HelperCmd) {
        $Mod = Import-Module -LiteralPath $HelperPath -Scope Local -PassThru -ErrorAction Stop
        $HelperCmd = $Mod.ExportedCommands['Get-AdvancedInstallerMsiInfo']
      }
      $Extra = @{}
      for ($i = 0; $i -lt $args.Count; $i += 2) {
        if ($i + 1 -lt $args.Count) { $Extra[([string]$args[$i]).TrimStart('-')] = $args[$i + 1] }
      }
      & $HelperCmd -Installer $Installer -ExpandPayload $ExpandPayload -MsiService $MsiSvc @Extra
    }.GetNewClosure()
  }
  $ReadPartialMsi = {
    param($Path, [Collections.IDictionary]$Options)
    $Options ??= @{}
    $File = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    if ($File -isnot [IO.FileInfo]) { throw 'Expected an Advanced Installer file.' }
    $Reader = $Options['ReadMsi']
    if ($null -ne $Reader -and $Reader -isnot [scriptblock]) { throw 'ReadMsi must be a scriptblock.' }
    $ArchiveStream = [IO.File]::OpenRead($File.FullName)
    $View = $null
    try {
      $Arguments = @{ BootstrapperPath = $File.FullName }
      if ($Options['Architecture']) { $Arguments.Architecture = $Options['Architecture'] }
      $Result = & $InvokeCommand -LibraryRoot $LibraryRoot -ModuleName AdvancedInstaller -Command Get-AdvancedInstallerMsiRange `
        -Stream $ArchiveStream -Options $Arguments -ImportPath $ImportPath -TypeTable $TypeTable
      $Result | Add-Member -NotePropertyName Info -NotePropertyValue $null
      if ($Result.Status -ne 'Supported' -or !$Reader) { return $Result }
      if ($Result.PrefixXorBytes) {
        $Bounded = [Dumplings.InstallerInfrastructure.BoundedReadStream]::new($ArchiveStream, $Result.Offset, $Result.Length, $true)
        try { $View = [Dumplings.AdvancedInstaller.PrefixXorStream]::new($Bounded, $Result.PrefixXorBytes) }
        catch { $Bounded.Dispose(); throw }
        $Result.Info = & $Reader -Stream $View -Offset 0L -Length $Result.Length
      } else {
        $Result.Info = & $Reader -Stream $ArchiveStream -Offset $Result.Offset -Length $Result.Length
      }
      $Result
    } finally {
      if ($View) { $View.Dispose() }
      $ArchiveStream.Dispose()
    }
  }.GetNewClosure()

  [pscustomobject]@{
    Id                = 'advanced-installer'
    Aliases           = [string[]]@('Advanced Installer', 'AdvancedInstaller')
    Probe             = {
      param($Path)
      & $InvokeParser Get-AdvancedInstallerFormatInfo $Path @{ AsProbe = $true }
    }.GetNewClosure()
    PartialInspection = @{
      Fields = @('Msi')
      Invoke = {
        param([IO.Stream]$Stream, [Collections.IDictionary]$Options)
        & $InvokeCommand -LibraryRoot $LibraryRoot -ModuleName AdvancedInstaller -Command Get-AdvancedInstallerPartialMsiInfo `
          -Stream $Stream -Options $Options -ImportPath $ImportPath -TypeTable $TypeTable
      }.GetNewClosure()
    }
    Operations        = @{
      Inspect        = { param($Path, $Options, $Probe) $Probe.Context.Installer }
      FormatInfo     = {
        param($Path)
        & $InvokeParser Get-AdvancedInstallerFormatInfo $Path @{}
      }.GetNewClosure()
      'Selected-Msi' = {
        param($Path, $Options, $Probe)
        $CallArgs = @{}
        if ($Options) {
          foreach ($Key in $Options.Keys) { $CallArgs[$Key] = $Options[$Key] }
        }
        & $ReadSelectedMsi -Installer $Probe.Context.Installer -ExpandPayload $ExpandPayload @CallArgs
      }.GetNewClosure()
      'Partial-Msi'  = { param($Path, $Options) & $ReadPartialMsi $Path $Options }.GetNewClosure()
      Expand         = {
        param($Path, $Options)
        & $InvokeParser Expand-AdvancedInstaller $Path $Options
      }.GetNewClosure()
    }
  }
}

Export-ModuleMember -Function New-AdvancedInstallerFamilyPlugin

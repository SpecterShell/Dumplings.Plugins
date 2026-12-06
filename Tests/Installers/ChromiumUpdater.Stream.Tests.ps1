#Requires -Version 7.4
# SPDX-License-Identifier: Apache-2.0

BeforeAll {
  $Root = (Resolve-Path -LiteralPath "$PSScriptRoot/../..").ProviderPath
  $Toolkit = Join-Path $Root 'Plugins/Installer.Toolkit/Libraries/Infrastructure'
  $ChromiumModule = Import-Module "$Root/Plugins/Installer.ChromiumSetup/Libraries/Installers/ChromiumUpdater.psm1" -DisableNameChecking -PassThru -ErrorAction Stop

  function Get-ChromiumTagFixture ([string]$NeedsAdmin) {
    $Bytes = [Text.Encoding]::UTF8.GetBytes("appguid={fixture}&appname=Outer%20tag&needsadmin=$NeedsAdmin")
    return , ([Text.Encoding]::ASCII.GetBytes('Gact2.0Omaha') + [byte[]](0, $Bytes.Length) + $Bytes)
  }

  $SignatureName = [char]5 + 'DigitalSignature'
  $StaticTableInfo = [pscustomobject]@{
    CustomActionRows = @(
      [pscustomobject]@{ Action = 'SetProductTagProperty'; Type = 51; Source = 'ProductTag'; Target = 'appguid={default}&needsadmin=true' }
      [pscustomobject]@{ Action = 'BuildInstallCommand'; Type = 51; Source = 'InstallCommand'; Target = '--install="[ProductTag]" --silent' }
      [pscustomobject]@{ Action = 'ExtractTagInfoFromInstaller'; Type = 1; Source = 'MsiInstallerCustomActionDll'; Target = 'ExtractTagInfoFromInstaller' }
      [pscustomobject]@{ Action = 'DoInstall'; Type = 3074; Source = 'NestedInstaller'; Target = '[InstallCommand]' }
    )
    SequenceRows     = @(
      [pscustomobject]@{ Table = 'InstallExecuteSequence'; Action = 'ExtractTagInfoFromInstaller'; Condition = 'NOT Installed'; Sequence = 100 }
      [pscustomobject]@{ Table = 'InstallExecuteSequence'; Action = 'DoInstall'; Condition = 'NOT Installed'; Sequence = 200 }
    )
  }
}

Describe 'Chromium enterprise MSI root stream callback' -Tag Unit {
  It 'exports its own functions without re-exporting Toolkit helpers' {
    $Ast = [Management.Automation.Language.Parser]::ParseFile($ChromiumModule.Path, [ref]$null, [ref]$null)
    $Declared = $Ast.EndBlock.Statements | Where-Object { $_ -is [Management.Automation.Language.FunctionDefinitionAst] } | Select-Object -ExpandProperty Name
    Compare-Object -ReferenceObject $Declared -DifferenceObject @($ChromiumModule.ExportedCommands.Keys) -CaseSensitive | Should -BeNullOrEmpty
    $ChromiumModule.ExportedVariables.Keys | Should -Contain 'ChromiumUpdaterTagMarker'
  }

  It 'reads only the outer logical stream and applies its tag to elevation evidence without DTF' {
    $ResultStream = [IO.MemoryStream]::new((Get-ChromiumTagFixture 'false'))
    $ResultStream.Position = 5
    $Names = [Collections.Generic.List[string]]::new()
    $ReadStream = { param($Name) $Names.Add($Name); $ResultStream }.GetNewClosure()
    $Info = Get-MsiChromiumEnterpriseInfoFromStaticTableInfo -StaticTableInfo $StaticTableInfo -ReadStream $ReadStream

    $Names | Should -HaveCount 1
    $Names[0] | Should -BeExactly $SignatureName
    $ResultStream.CanRead | Should -BeFalse
    $Info.OuterTag.ApplicationName | Should -BeExactly 'Outer tag'
    $Info.OuterTag.Offset | Should -Be 0
    $Info.ProductTagSource | Should -BeExactly 'OuterMsiTag'
    $Info.DefaultNeedsAdmin | Should -BeExactly 'true'
    $Info.EffectiveNeedsAdmin | Should -BeExactly 'false'
    $Info.SilentElevationBehavior | Should -BeExactly 'ProductTagDoesNotRequireElevation'
    $Info.RequiresPreElevationForSilent | Should -BeFalse
    $Info.Diagnostics.Id | Should -Contain 'ChromiumUpdater.Installability.ImmediateTagExtraction'
    if ($IsLinux) {
      ('Microsoft.Deployment.WindowsInstaller.Database' -as [type]) | Should -BeNullOrEmpty
      Get-Module PackageModule, MSI | Should -BeNullOrEmpty
    }
  }

  It 'retains default evidence when the outer stream is absent' {
    $Info = Get-MsiChromiumEnterpriseInfoFromStaticTableInfo -StaticTableInfo $StaticTableInfo -ReadStream { param($Name) $null }
    $Info.OuterTag.IsTagged | Should -BeFalse
    $Info.ProductTagSource | Should -BeExactly 'DefaultProductTag'
    $Info.RequiresPreElevationForSilent | Should -BeTrue
    $Info.Diagnostics.Id | Should -Not -Contain 'ChromiumUpdater.Metadata.OuterMsiTagIncomplete'
  }

  It 'recognizes valid empty tag framing without reporting a malformed tag' {
    $Bytes = [Text.Encoding]::ASCII.GetBytes('Gact2.0Omaha') + [byte[]](0, 0)
    $ResultStream = [IO.MemoryStream]::new($Bytes)
    $ReadStream = { param($Name) $ResultStream }.GetNewClosure()
    $Info = Get-MsiChromiumEnterpriseInfoFromStaticTableInfo -StaticTableInfo $StaticTableInfo -ReadStream $ReadStream
    $Info.OuterTag.MarkerFound | Should -BeTrue
    $Info.OuterTag.IsTagged | Should -BeFalse
    $Info.ProductTagSource | Should -BeExactly 'DefaultProductTag'
    $Info.Diagnostics.Id | Should -Not -Contain 'ChromiumUpdater.Metadata.OuterMsiTagIncomplete'
    $ResultStream.CanRead | Should -BeFalse
  }

  It 'reads and disposes a bounded sequential stream' {
    $Packed = [IO.MemoryStream]::new()
    $Encoder = [IO.Compression.DeflateStream]::new($Packed, [IO.Compression.CompressionMode]::Compress, $true)
    $TagBytes = Get-ChromiumTagFixture 'true'
    try { $Encoder.Write($TagBytes, 0, $TagBytes.Length) }
    finally { $Encoder.Dispose() }
    $Packed.Position = 0
    $ResultStream = [IO.Compression.DeflateStream]::new($Packed, [IO.Compression.CompressionMode]::Decompress)
    $ReadStream = { param($Name) $ResultStream }.GetNewClosure()
    $Info = Get-MsiChromiumEnterpriseInfoFromStaticTableInfo -StaticTableInfo $StaticTableInfo -ReadStream $ReadStream
    $Info.ProductTagSource | Should -BeExactly 'OuterMsiTag'
    $Info.SilentElevationBehavior | Should -BeExactly 'RequiresPreElevation'
    $ResultStream.CanRead | Should -BeFalse
    $Packed.CanRead | Should -BeFalse
  }

  It 'preserves action notices but not a guessed tag for <Failure>' -ForEach @(
    @{ Failure = 'a truncated tag'; Mode = 'Truncated' }
    @{ Failure = 'a callback error after returning a stream'; Mode = 'CallbackError' }
    @{ Failure = 'multiple returned streams'; Mode = 'Multiple' }
    @{ Failure = 'an oversized stream'; Mode = 'Oversized' }
  ) {
    $Bytes = if ($Mode -ceq 'CallbackError') { , (Get-ChromiumTagFixture 'false') }
    else { , ([Text.Encoding]::ASCII.GetBytes('Gact2.0Omaha') + [byte[]](0, 25, 5)) }
    $First = [IO.MemoryStream]::new($Bytes)
    $Second = $null
    if ($Mode -ceq 'Multiple' -or $Mode -ceq 'Oversized') {
      $First.Dispose()
      $First = [IO.MemoryStream]::new()
      if ($Mode -ceq 'Multiple') { $Second = [IO.MemoryStream]::new() }
      else { $First.SetLength(16MB + 1) }
    }
    $ReadStream = {
      param($Name)
      $First
      if ($Mode -ceq 'CallbackError') { Write-Error 'Fixture callback failure' -ErrorAction Continue }
      if ($Second) { $Second }
    }.GetNewClosure()

    $Info = Get-MsiChromiumEnterpriseInfoFromStaticTableInfo -StaticTableInfo $StaticTableInfo -ReadStream $ReadStream
    $Info.IsDetected | Should -BeTrue
    $Info.ProductTagSource | Should -BeExactly 'UnknownOuterMsiTag'
    $Info.DefaultNeedsAdmin | Should -BeExactly 'true'
    $Info.EffectiveProductTag | Should -BeNullOrEmpty
    $Info.EffectiveNeedsAdmin | Should -BeNullOrEmpty
    $Info.SilentElevationBehavior | Should -BeExactly 'Unknown'
    $Info.RequiresPreElevationForSilent | Should -BeFalse
    $Info.Diagnostics.Id | Should -Contain 'ChromiumUpdater.Metadata.OuterMsiTagIncomplete'
    $Info.Diagnostics.Id | Should -Contain 'ChromiumUpdater.Installability.ImmediateTagExtraction'
    $First.CanRead | Should -BeFalse
    if ($Second) { $Second.CanRead | Should -BeFalse }
  }
}

Describe 'Chromium enterprise MSI native callback parity' -Skip:(-not $IsWindows) -Tag Unit {
  BeforeAll {
    Import-Module "$Toolkit/Runtime.psm1" -DisableNameChecking -ErrorAction Stop
    Import-Module "$Toolkit/InstallerEvidence.psm1" -DisableNameChecking -ErrorAction Stop
    Import-Module "$Root/Plugins/Installer.MSI/Libraries/Installers/MSI.psm1" -DisableNameChecking -ErrorAction Stop
  }

  It 'matches the native tag and elevation for needsadmin=<NeedsAdmin>' -ForEach @(
    @{ NeedsAdmin = 'false'; Behavior = 'ProductTagDoesNotRequireElevation' }
    @{ NeedsAdmin = 'true'; Behavior = 'RequiresPreElevation' }
  ) {
    $Bytes = Get-ChromiumTagFixture $NeedsAdmin
    $Payload = Join-Path $TestDrive "$NeedsAdmin.bin"
    [IO.File]::WriteAllBytes($Payload, $Bytes)
    $Path = Join-Path $TestDrive "$NeedsAdmin.msi"
    $Created = [Microsoft.Deployment.WindowsInstaller.Database]::new($Path, [Microsoft.Deployment.WindowsInstaller.DatabaseOpenMode]::CreateDirect)
    try {
      $View = $Created.OpenView('INSERT INTO `_Streams` (`Name`, `Data`) VALUES (?, ?)')
      $Record = [Microsoft.Deployment.WindowsInstaller.Record]::new(2)
      try {
        $Record.SetString(1, $SignatureName)
        $Record.SetStream(2, $Payload)
        $View.Execute($Record)
      } finally { $Record.Dispose(); $View.Dispose() }
      $Created.Commit()
    } finally { $Created.Dispose() }

    $Database = [Microsoft.Deployment.WindowsInstaller.Database]::new($Path, [Microsoft.Deployment.WindowsInstaller.DatabaseOpenMode]::ReadOnly)
    try {
      $NativeInfo = Get-MsiChromiumEnterpriseInfoFromStaticTableInfo -StaticTableInfo $StaticTableInfo -Database $Database
      $CallbackStream = [IO.MemoryStream]::new($Bytes)
      $ReadStream = { param($Name) $CallbackStream }.GetNewClosure()
      $CallbackInfo = Get-MsiChromiumEnterpriseInfoFromStaticTableInfo -StaticTableInfo $StaticTableInfo -ReadStream $ReadStream
      $NativeInfo.OuterTag.NeedsAdmin | Should -BeExactly $NeedsAdmin
      $NativeInfo.SilentElevationBehavior | Should -BeExactly $Behavior
      ($CallbackInfo | ConvertTo-Json -Depth 12 -Compress) | Should -BeExactly ($NativeInfo | ConvertTo-Json -Depth 12 -Compress)
      $CallbackStream.CanRead | Should -BeFalse
      (Read-MsiChromiumUpdaterTag -Database $Database).IsTagged | Should -BeTrue
      (Read-MsiChromiumUpdaterTag -Path $Path).IsTagged | Should -BeTrue
    } finally { $Database.Dispose() }
  }
}

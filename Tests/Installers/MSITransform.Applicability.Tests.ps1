#Requires -Version 7.4
# SPDX-License-Identifier: MIT

Describe 'Managed MST and MSP applicability' {
  BeforeAll {
    . (Join-Path $PSScriptRoot '../Support/TestBootstrap.ps1')
    $Owner = Join-Path $Script:DumplingsPluginRoot 'Plugins/Installer.MSI'
    $Module = Import-Module (Join-Path $Owner 'Libraries/Installers/MSIPartial.psm1') -PassThru -ErrorAction Stop
    & $Module { Initialize-MsiManagedReader }

    $OriginalCode = '{9AC77279-50AA-4707-829B-81BDCE847294}'
    $NewCode = '{4ACCAA39-AEB2-42D2-AF76-A88D1C9BE709}'
    $UpgradeCode = '{B6D9EA91-2DE9-45E9-A6EE-30C16556971E}'
    $Revision = "${OriginalCode}2.9.25;${NewCode}8.3.10;${UpgradeCode}"

    function New-TestApplicabilityObject ([string]$TypeName, [hashtable]$Properties) {
      $Type = ('Dumplings.WindowsInstaller.Partial.' + $TypeName) -as [type]
      $Object = [Activator]::CreateInstance($Type)
      foreach ($Name in $Properties.Keys) { $Type.GetProperty($Name).SetValue($Object, $Properties[$Name]) }
      $Object
    }

    function New-TestTransformSummary ($Flags = 0, $Template = 'Intel;1033', $AuthoredRevision = $Revision) {
      New-TestApplicabilityObject MsiTransformSummary @{
        ValidationFlags = ($null -eq $Flags ? $null : [ushort]$Flags)
        ErrorFlags      = [ushort]31
        Template        = $Template
        LastSavedBy     = 'x64;1036'
        RevisionNumber  = $AuthoredRevision
      }
    }

    function New-TestTransformReadInfo ($Summary) {
      New-TestApplicabilityObject MsiTransformReadInfo @{ Status = 'Complete'; Kind = 'MST'; Summary = $Summary }
    }

    function New-TestApplicabilityBase ($Code = $OriginalCode, $Version = '2.9.25', $Upgrade = $UpgradeCode, $Language = 1033) {
      $Metadata = New-TestApplicabilityObject MsiPropertyEvidence @{ ProductCode = $Code; ProductVersion = $Version; UpgradeCode = $Upgrade; ProductLanguage = $Language }
      New-TestApplicabilityObject MsiPartialInfo @{ Status = 'Complete'; Metadata = $Metadata }
    }

    function Invoke-TestApplicability ($Summary, $Base = (New-TestApplicabilityBase)) {
      Get-MsiTransformApplicability -Transform (New-TestTransformReadInfo $Summary) -BaseDatabase $Base
    }

    function New-TestNativeBase ($Path, $Code, $Version, $Upgrade, $Language) {
      $Database = [Microsoft.Deployment.WindowsInstaller.Database]::new($Path, [Microsoft.Deployment.WindowsInstaller.DatabaseOpenMode]::Create)
      try {
        $Database.Execute('CREATE TABLE `Property` (`Property` CHAR(72) NOT NULL, `Value` CHAR(0) LOCALIZABLE PRIMARY KEY `Property`)')
        $Record = [Microsoft.Deployment.WindowsInstaller.Record]::new(2)
        try {
          foreach ($Entry in @(@('ProductCode', $Code), @('ProductVersion', $Version), @('UpgradeCode', $Upgrade), @('ProductLanguage', [string]$Language))) {
            $Record[1] = [string]$Entry[0]
            $Record[2] = [string]$Entry[1]
            $Database.Execute('INSERT INTO `Property` (`Property`, `Value`) VALUES (?, ?)', $Record)
          }
        } finally { $Record.Dispose() }
        $Database.Commit()
      } finally { $Database.Dispose() }
      $Summary = [Microsoft.Deployment.WindowsInstaller.SummaryInfo]::new($Path, $true)
      try {
        $Summary.CodePage = 1252
        $Summary.Template = "Intel;$Language"
        $Summary.PageCount = 200
        $Summary.RevisionNumber = '{EAB19913-5048-4B9E-AACE-490DBA1ECC79}'
        $Summary.Persist()
      } finally { $Summary.Dispose() }
    }

    function Read-TestNativeBase ($Path) {
      $Stream = [IO.File]::OpenRead($Path)
      try { Get-MsiPartialInfo -Stream $Stream -MaximumReadBytes 1MB -IncludeSummaryInformation }
      finally { $Stream.Dispose() }
    }
  }

  It 'returns exactly one typed result from the public command for complete and null input' {
    $Output = @(Get-MsiTransformApplicability -Transform $null -BaseDatabase $null -ErrorAction Stop)
    $Output.Count | Should -Be 1
    $Output[0].GetType().FullName | Should -BeExactly 'Dumplings.WindowsInstaller.Partial.MsiApplicabilityResult'
    $Output[0].Status.ToString() | Should -BeExactly 'Indeterminate'
    $Output[0].MissingConditions -join ',' | Should -BeExactly 'TransformRead'

    $Transform = New-TestTransformReadInfo (New-TestTransformSummary 2)
    $Output = @(Get-MsiTransformApplicability -Transform $Transform -BaseDatabase (New-TestApplicabilityBase) -ErrorAction Stop)
    $Output.Count | Should -Be 1
    $Output[0].GetType().FullName | Should -BeExactly 'Dumplings.WindowsInstaller.Partial.MsiApplicabilityResult'
    $Output[0].Status.ToString() | Should -BeExactly 'Applicable'
  }

  It 'exposes authored revisions without comparing the new code, version, or language' {
    $Summary = New-TestTransformSummary 0x0923
    $Result = Invoke-TestApplicability $Summary
    $Result.Status.ToString() | Should -BeExactly 'Applicable'
    $Result.Scope | Should -BeExactly 'TransformValidation'
    $Result.AuthoredRevision.OriginalProductCode | Should -BeExactly $OriginalCode
    $Result.AuthoredRevision.NewProductCode | Should -BeExactly $NewCode
    $Result.AuthoredRevision.NewProductVersion | Should -BeExactly '8.3.10'
    $Result.AuthoredSummary.LastSavedBy | Should -BeExactly 'x64;1036'
    $Result.Evidence.Name -join ',' | Should -BeExactly 'ProductCode,UpgradeCode,ProductLanguage,ProductVersion'
    $Result.EvidenceOnly | Should -BeTrue
    $Result.PatchApplied | Should -BeFalse
    $Result.TransformsApplied | Should -BeFalse
    $Result.PSObject.Properties.Name | Should -Not -Contain 'ProductCode'
    $Result.PSObject.Properties.Name | Should -Not -Contain 'ProductVersion'
  }

  It 'every documented relationship compares the MSI candidate to the original side: <Case>' -ForEach @(
    @{ Case = 'less than succeeds'; Flags = 0x0060; Version = '2.9.24'; Expected = 'Applicable' }
    @{ Case = 'less than excludes equality'; Flags = 0x0060; Version = '2.9.25'; Expected = 'Inapplicable' }
    @{ Case = 'less than or equal includes equality'; Flags = 0x00A0; Version = '2.9.25'; Expected = 'Applicable' }
    @{ Case = 'less than or equal excludes greater'; Flags = 0x00A0; Version = '2.10.0'; Expected = 'Inapplicable' }
    @{ Case = 'equal ignores fourth field'; Flags = 0x0120; Version = '2.9.25.900'; Expected = 'Applicable' }
    @{ Case = 'equal checks update field'; Flags = 0x0120; Version = '2.9.26'; Expected = 'Inapplicable' }
    @{ Case = 'greater or equal includes equality'; Flags = 0x0220; Version = '2.9.25'; Expected = 'Applicable' }
    @{ Case = 'greater or equal excludes lesser'; Flags = 0x0220; Version = '2.8.200'; Expected = 'Inapplicable' }
    @{ Case = 'greater than sorts numerically and ignores the new version'; Flags = 0x0420; Version = '2.10.0'; Expected = 'Applicable' }
    @{ Case = 'greater than excludes equality'; Flags = 0x0420; Version = '2.9.25'; Expected = 'Inapplicable' }
    @{ Case = 'only compare major'; Flags = 0x0108; Version = '2.10.65535'; Expected = 'Applicable' }
    @{ Case = 'only compare major and minor'; Flags = 0x0110; Version = '2.9.0'; Expected = 'Applicable' }
    @{ Case = 'depth alone defaults to equality'; Flags = 0x0010; Version = '2.10.0'; Expected = 'Inapplicable' }
    @{ Case = 'no version flags impose no constraint'; Flags = 0; Version = '255.255.65535'; Expected = 'Applicable' }
  ) {
    $Result = Invoke-TestApplicability (New-TestTransformSummary $Flags) (New-TestApplicabilityBase -Version $Version)
    $Result.Status.ToString() | Should -BeExactly $Expected
    $Result.UnsupportedFlags | Should -Be 0
  }

  It 'reports identity mismatches independently' {
    $Base = New-TestApplicabilityBase -Code $NewCode -Upgrade $NewCode -Language 1036
    $Result = Invoke-TestApplicability (New-TestTransformSummary 0x0803) $Base
    $Result.Status.ToString() | Should -BeExactly 'Inapplicable'
    $Result.Evidence.Where({ $_.Status -eq 'Mismatch' }).Name -join ',' | Should -BeExactly 'ProductCode,UpgradeCode,ProductLanguage'
    $Result.MissingConditions | Should -BeNullOrEmpty
  }

  It 'does not require base ProductLanguage for an unrestricted transform: <Template>' -ForEach @(
    @{ Template = '' }, @{ Template = 'Intel;' }, @{ Template = ';0' }
  ) {
    $Result = Invoke-TestApplicability (New-TestTransformSummary 1 $Template) (New-TestApplicabilityBase -Language $null)
    $Result.Status.ToString() | Should -BeExactly 'Applicable'
    $Result.Evidence[0].Status.ToString() | Should -BeExactly 'Match'
  }

  It 'does not substitute summary language for a missing ProductLanguage' {
    $Base = New-TestApplicabilityObject MsiPartialInfoWithSummary @{
      Status             = 'Complete'
      Metadata           = New-TestApplicabilityObject MsiPropertyEvidence @{}
      SummaryInformation = New-TestApplicabilityObject MsiSummaryEvidence @{ Template = 'Intel;1033' }
    }
    $Result = Invoke-TestApplicability (New-TestTransformSummary 0x0923) $Base
    $Result.Status.ToString() | Should -BeExactly 'Indeterminate'
    $Result.MissingConditions -join ',' | Should -BeExactly 'ProductCode,UpgradeCode,ProductLanguage,ProductVersion'
  }

  It 'keeps explicit zero flags distinct from omitted flags and missing reads' {
    (Invoke-TestApplicability (New-TestTransformSummary 0)).Status.ToString() | Should -BeExactly 'Applicable'
    (Invoke-TestApplicability (New-TestTransformSummary $null)).MissingConditions -join ',' | Should -BeExactly 'ValidationFlags'
    (Invoke-TestApplicability $null).MissingConditions -join ',' | Should -BeExactly 'TransformSummary'
    (Invoke-TestApplicability (New-TestTransformSummary 0) $null).MissingConditions -join ',' | Should -BeExactly 'BaseDatabase'
    $MalformedRead = New-TestApplicabilityObject MsiTransformReadInfo @{ Status = 'Incomplete'; Diagnostic = 'Invalid property type' }
    $Result = Get-MsiTransformApplicability -Transform $MalformedRead -BaseDatabase (New-TestApplicabilityBase)
    $Result.Status.ToString() | Should -BeExactly 'Indeterminate'
    $Result.Evidence[0].Detail | Should -BeExactly 'Invalid property type'
  }

  It 'reports unsupported flag combinations without guessing: <Flags>' -ForEach @(
    @{ Flags = 0x0004; Missing = 'Platform' }
    @{ Flags = 0x4000; Missing = 'ValidationFlags' }
    @{ Flags = 0x0018; Missing = 'ProductVersion' }
    @{ Flags = 0x0200; Missing = 'ProductVersion' }
    @{ Flags = 0x0310; Missing = 'ProductVersion' }
  ) {
    $Result = Invoke-TestApplicability (New-TestTransformSummary $Flags)
    $Result.Status.ToString() | Should -BeExactly 'Indeterminate'
    $Result.UnsupportedFlags | Should -Be $Flags
    $Result.MissingConditions -join ',' | Should -BeExactly $Missing
  }

  It 'distinguishes a proven mismatch from another unimplemented condition' {
    $Result = Invoke-TestApplicability (New-TestTransformSummary 6) (New-TestApplicabilityBase -Code $NewCode)
    $Result.Status.ToString() | Should -BeExactly 'Inapplicable'
    $Result.UnsupportedFlags | Should -Be 4
    $Result.MissingConditions -join ',' | Should -BeExactly 'Platform'
  }

  It 'does not treat malformed authored values as valid comparisons: <Case>' -ForEach @(
    @{ Case = 'extra revision field'; Value = 'ExtraField'; Condition = 'TransformRevision' }
    @{ Case = 'bad new GUID'; Value = 'BadGuid'; Condition = 'TransformRevision' }
    @{ Case = 'overlarge build number'; Value = 'BigBuild'; Condition = 'TransformRevision' }
    @{ Case = 'uncased GUID'; Value = 'Lowercase'; Condition = 'TransformRevision' }
    @{ Case = 'language list rather than one LANGID'; Value = 'Languages'; Condition = 'TransformTemplate' }
    @{ Case = 'invalid base version'; Value = 'BadVersion'; Condition = 'ProductVersion' }
  ) {
    $Authored = switch ($Value) {
      ExtraField { "$Revision;other" }
      BadGuid { $Revision.Replace($NewCode, 'invalid') }
      BigBuild { $Revision.Replace('2.9.25', '2.9.65536') }
      Lowercase { $Revision.ToLowerInvariant() }
      default { $Revision }
    }
    $Template = $Value -eq 'Languages' ? 'Intel;1033,1036' : 'Intel;1033'
    $Version = $Value -eq 'BadVersion' ? '256.1.0' : '2.9.25'
    $Result = Invoke-TestApplicability (New-TestTransformSummary -Flags 0x0123 -Template $Template -AuthoredRevision $Authored) (New-TestApplicabilityBase -Version $Version)
    $Result.Status.ToString() | Should -BeExactly 'Indeterminate'
    $Result.Evidence.Where({ $_.Status -eq 'Malformed' }).Name -join ',' | Should -BeExactly $Condition
  }

  It 'agrees with DTF on equality checks for a Windows Installer-generated MST without executing a product' -Tag NativeOracle -Skip:(-not $IsWindows) {
    if (!('Microsoft.Deployment.WindowsInstaller.Database' -as [type])) {
      Add-Type -Path (Join-Path $Owner 'Assets/Assemblies/Microsoft.Deployment.WindowsInstaller.dll') -ErrorAction Stop
    }
    $OriginalPath = Join-Path $TestDrive 'original.msi'
    $ChangedPath = Join-Path $TestDrive 'changed.msi'
    $TransformPath = Join-Path $TestDrive 'validations.mst'
    New-TestNativeBase -Path $OriginalPath -Code $OriginalCode -Version '2.9.25.4' -Upgrade $UpgradeCode -Language 1033
    New-TestNativeBase -Path $ChangedPath -Code $NewCode -Version '8.3.10' -Upgrade $UpgradeCode -Language 1036
    $Original = [Microsoft.Deployment.WindowsInstaller.Database]::new($OriginalPath, [Microsoft.Deployment.WindowsInstaller.DatabaseOpenMode]::ReadOnly)
    $Changed = [Microsoft.Deployment.WindowsInstaller.Database]::new($ChangedPath, [Microsoft.Deployment.WindowsInstaller.DatabaseOpenMode]::ReadOnly)
    try {
      $Changed.GenerateTransform($Original, $TransformPath) | Should -BeTrue
      $Changed.CreateTransformSummaryInfo($Original, $TransformPath, 'None', 'Language, Product, UpdateVersion, UpgradeCode')
    } finally { $Original.Dispose(); $Changed.Dispose() }

    $Stream = [IO.File]::OpenRead($OriginalPath)
    try { $Schema = Get-MsiTableCatalog -Stream $Stream -MaximumReadBytes 1MB }
    finally { $Stream.Dispose() }
    $Schema.Status | Should -BeExactly 'Complete' -Because $Schema.Diagnostic
    $Stream = [IO.File]::OpenRead($TransformPath)
    try { $Transform = Get-MsiTransformData -Stream $Stream -MaximumReadBytes 1MB -BaseSchema $Schema.Tables }
    finally { $Stream.Dispose() }
    $Transform.Status | Should -BeExactly 'Complete' -Because $Transform.Diagnostic
    $Transform.Summary.ValidationFlags | Should -Be 0x0823
    $Cases = @(
      , @($OriginalCode, '2.9.25.849', $UpgradeCode, 1033, $true)
      , @($NewCode, '2.9.25', $UpgradeCode, 1033, $false)
      , @($OriginalCode, '2.9.26', $UpgradeCode, 1033, $false)
      , @($OriginalCode, '2.9.25', $NewCode, 1033, $false)
      , @($OriginalCode, '2.9.25', $UpgradeCode, 1036, $false)
    )
    for ($i = 0; $i -lt $Cases.Count; $i++) {
      $Code, $Version, $Upgrade, $Language, $Expected = $Cases[$i]
      $Path = Join-Path $TestDrive "candidate-$i.msi"
      New-TestNativeBase -Path $Path -Code $Code -Version $Version -Upgrade $Upgrade -Language $Language
      $Candidate = [Microsoft.Deployment.WindowsInstaller.Database]::new($Path, [Microsoft.Deployment.WindowsInstaller.DatabaseOpenMode]::ReadOnly)
      try { $Candidate.IsTransformValid($TransformPath) | Should -Be $Expected }
      finally { $Candidate.Dispose() }
      $BaseRead = Read-TestNativeBase $Path
      $BaseRead.Status | Should -BeExactly 'Complete' -Because $BaseRead.Diagnostic
      $Result = Get-MsiTransformApplicability -Transform $Transform -BaseDatabase $BaseRead
      $Result.Status.ToString() | Should -BeExactly ($Expected ? 'Applicable' : 'Inapplicable')
    }
  }

  It 'screens the pinned MSP target and preserves both embedded comparisons without claiming a patch sequence' -Tag RealFixture {
    $Path = Resolve-DumplingsTestFixturePath 'Installers/MSI/Macrobond.Macrobond/1.33.107.0/Patch-1.33.107.0-release.x64.msp'
    if (!(Test-Path -LiteralPath $Path)) { Set-ItResult -Skipped -Because 'Offline Macrobond MSP fixture unavailable.'; return }
    (Get-FileHash -LiteralPath $Path).Hash | Should -BeExactly '09D196DE9C663EB72080D4A8AD266065CEF84729C2F9937A059B680CF5345DEE'
    $Stream = [IO.File]::OpenRead($Path)
    try { $Patch = Get-MsiPatchMetadata -Stream $Stream -MaximumReadBytes 1MB }
    finally { $Stream.Dispose() }
    $Patch.Status | Should -BeExactly 'Complete' -Because $Patch.Diagnostic
    $Base = New-TestApplicabilityBase -Code '{EC456C6A-DE4C-4C14-AF60-C33BD1A84C4B}' -Version '1.23.0.3853' -Upgrade '{A86A7B74-955C-4655-99AD-DF5F9C594227}'
    $Result = Get-MsiTransformApplicability -Transform $Patch -BaseDatabase $Base
    $Result.Status.ToString() | Should -BeExactly 'Indeterminate'
    $Result.Scope | Should -BeExactly 'PatchTargetScreening'
    $Result.Evidence[0].Status.ToString() | Should -BeExactly 'Match'
    $Result.MissingConditions -join ',' | Should -BeExactly 'PatchSequence'
    $Result.EmbeddedTransforms.StorageName -join ',' | Should -BeExactly 'RTM.1,#RTM.1'
    $Result.EmbeddedTransforms.Status -join ',' | Should -BeExactly 'Applicable,Inapplicable'
    $Result.PatchApplied | Should -BeFalse

    $LaterBase = New-TestApplicabilityBase -Code $Base.Metadata.ProductCode -Version '1.25.1' -Upgrade $Base.Metadata.UpgradeCode
    $Later = Get-MsiTransformApplicability -Transform $Patch -BaseDatabase $LaterBase
    $Later.EmbeddedTransforms.Status -join ',' | Should -BeExactly 'Applicable,Inapplicable'

    $Other = Get-MsiTransformApplicability -Transform $Patch -BaseDatabase (New-TestApplicabilityBase)
    $Other.Status.ToString() | Should -BeExactly 'Inapplicable'
    $Other.Evidence[0].Name | Should -BeExactly 'PatchTargetProductCode'
    $Other.Evidence[0].Status.ToString() | Should -BeExactly 'Mismatch'
  }

  It 'agrees with native patch applicability XML about the MSP version operand and direction' -Tag NativeOracle, RealFixture -Skip:(-not $IsWindows) {
    $Path = Resolve-DumplingsTestFixturePath 'Installers/MSI/Macrobond.Macrobond/1.33.107.0/Patch-1.33.107.0-release.x64.msp'
    if (!(Test-Path -LiteralPath $Path)) { Set-ItResult -Skipped -Because 'Offline Macrobond MSP fixture unavailable.'; return }
    (Get-FileHash -LiteralPath $Path).Hash | Should -BeExactly '09D196DE9C663EB72080D4A8AD266065CEF84729C2F9937A059B680CF5345DEE'
    if (!('Microsoft.Deployment.WindowsInstaller.Installer' -as [type])) {
      Add-Type -Path (Join-Path $Owner 'Assets/Assemblies/Microsoft.Deployment.WindowsInstaller.dll') -ErrorAction Stop
    }
    [xml]$Native = [Microsoft.Deployment.WindowsInstaller.Installer]::ExtractPatchXmlData($Path)
    $Target = $Native.MsiPatch.TargetProduct
    $Target.TargetVersion.Validate | Should -BeExactly 'true'
    $Target.TargetVersion.ComparisonType | Should -BeExactly 'GreaterThanOrEqual'
    $Target.TargetVersion.ComparisonFilter | Should -BeExactly 'MajorMinorUpdate'

    $Stream = [IO.File]::OpenRead($Path)
    try { $Patch = Get-MsiPatchMetadata -Stream $Stream -MaximumReadBytes 1MB }
    finally { $Stream.Dispose() }
    $Above = New-TestApplicabilityBase -Code $Target.TargetProductCode.'#text' -Version '1.25.1' -Upgrade $Target.UpgradeCode.'#text'
    $Below = New-TestApplicabilityBase -Code $Target.TargetProductCode.'#text' -Version '1.22.99' -Upgrade $Target.UpgradeCode.'#text'
    $Result = (Get-MsiTransformApplicability -Transform $Patch -BaseDatabase $Above).EmbeddedTransforms[0]
    $Result.AuthoredRevision.OriginalProductVersion | Should -BeExactly $Target.TargetVersion.'#text'
    $Result.AuthoredRevision.NewProductVersion | Should -BeExactly $Target.UpdatedVersion
    $Result.Status.ToString() | Should -BeExactly 'Applicable'
    $Excluded = (Get-MsiTransformApplicability -Transform $Patch -BaseDatabase $Below).EmbeddedTransforms[0]
    $Excluded.Status.ToString() | Should -BeExactly 'Inapplicable'
    $Excluded.Evidence.Where({ $_.Status -eq 'Mismatch' }).Name -join ',' | Should -BeExactly 'ProductVersion'
  }

  It 'does not give a definitive patch verdict for a malformed target list' {
    $Summary = New-TestApplicabilityObject MsiTransformSummary @{ Template = "$OriginalCode;not-a-guid" }
    $Patch = New-TestApplicabilityObject MsiTransformReadInfo @{ Kind = 'MSP'; Status = 'Complete'; Summary = $Summary }
    $Result = Get-MsiTransformApplicability -Transform $Patch -BaseDatabase (New-TestApplicabilityBase)
    $Result.Status.ToString() | Should -BeExactly 'Indeterminate'
    $Result.Evidence[0].Status.ToString() | Should -BeExactly 'Malformed'
    $Result.EmbeddedTransforms | Should -BeNullOrEmpty
  }

  It 'bounds summary text and MSP substorage count before parsing' {
    $Result = Invoke-TestApplicability (New-TestTransformSummary -AuthoredRevision ('x' * (64KB + 1)))
    $Result.Status.ToString() | Should -BeExactly 'Indeterminate'
    $Result.Evidence[0].Status.ToString() | Should -BeExactly 'Malformed'
    $Result.AuthoredRevision | Should -BeNullOrEmpty

    $Summary = New-TestApplicabilityObject MsiTransformSummary @{ Template = $OriginalCode }
    $Patch = New-TestApplicabilityObject MsiTransformReadInfo @{
      Kind               = 'MSP'
      Status             = 'Complete'
      Summary            = $Summary
      EmbeddedTransforms = [Dumplings.WindowsInstaller.Partial.MsiEmbeddedTransform[]]::new(257)
    }
    $Result = Get-MsiTransformApplicability -Transform $Patch -BaseDatabase (New-TestApplicabilityBase)
    $Result.Status.ToString() | Should -BeExactly 'Indeterminate'
    $Result.Evidence.Where({ $_.Status -eq 'Malformed' })[0].Name | Should -BeExactly 'EmbeddedTransforms'
    $Result.EmbeddedTransforms | Should -BeNullOrEmpty
  }
}

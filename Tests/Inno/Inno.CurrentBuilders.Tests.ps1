. (Join-Path $PSScriptRoot '..\Support\TestBootstrap.ps1')
. (Join-Path $PSScriptRoot '..\Support\InnoTestSetup.ps1')

Describe 'Inno 7.2 header and payload changes' -Tag Unit {
  It 'decodes the privileges enum and compression byte against the selected setup-data layout' {
    InModuleScope InnoFormat {
      $Stable = Resolve-InnoCatalogFormat -Format ($Script:InnoFormatCatalog.Formats.Where({ $_.Id -ceq '710100-u' })[0])
      $Preview = Resolve-InnoCatalogFormat -Format ($Script:InnoFormatCatalog.Formats.Where({ $_.Id -ceq '720000-u' })[0])
      $Bytes = [byte[]]::new(42 * 4 + 148)
      $Bytes[42 * 4 + 137] = 1 # SlicesPerDisk
      $Bytes[42 * 4 + 147] = 4 # cmLZMA2

      $Bytes[42 * 4 + 143] = 1
      (Read-InnoHeaderFixedData -Bytes $Bytes -Layout $Stable).PrivilegesRequired | Should -BeExactly 'poweruser'
      (Read-InnoHeaderFixedData -Bytes $Bytes -Layout $Preview).PrivilegesRequired | Should -BeExactly 'admin'
      $Bytes[42 * 4 + 143] = 2
      (Read-InnoHeaderFixedData -Bytes $Bytes -Layout $Stable).PrivilegesRequired | Should -BeExactly 'admin'
      (Read-InnoHeaderFixedData -Bytes $Bytes -Layout $Preview).PrivilegesRequired | Should -BeExactly 'lowest'
      $Bytes[42 * 4 + 143] = 3
      (Read-InnoHeaderFixedData -Bytes $Bytes -Layout $Stable).PrivilegesRequired | Should -BeExactly 'lowest'
      (Read-InnoHeaderFixedData -Bytes $Bytes -Layout $Preview).PrivilegesRequired | Should -BeExactly 'unknown:3'

      $Bytes[42 * 4 + 147] = 5 # cmZstd
      (Read-InnoHeaderFixedData -Bytes $Bytes -Layout $Preview).CompressMethod | Should -BeExactly 'Zstd'
      { Read-InnoHeaderFixedData -Bytes $Bytes -Layout $Stable } | Should -Throw '*compression method is invalid: 5*'
      $Bytes[42 * 4 + 147] = 6
      { Read-InnoHeaderFixedData -Bytes $Bytes -Layout $Preview } | Should -Throw '*compression method is invalid: 6*'
    }
  }

  It 'extracts a bounded Zstandard solid chunk and never publishes truncated or corrupt output' {
    InModuleScope InnoPayload {
      Import-InstallerArchiveDependency
      $Prefix = [Text.Encoding]::ASCII.GetBytes(('prefix-' * 256))
      $Payload = [Text.Encoding]::ASCII.GetBytes(('selected Inno payload' * 128))
      $Plain = [byte[]]($Prefix + $Payload)
      $Compressor = [ZstdSharp.Compressor]::new(3)
      try {
        $Compressed = [byte[]]::new([ZstdSharp.Compressor]::GetCompressBound($Plain.Length))
        $Length = $Compressor.Wrap($Plain, $Compressed, 0)
      } finally { $Compressor.Dispose() }

      # A 4-byte Inno chunk marker precedes the unadorned Zstandard frame.
      $Bytes = [byte[]](@(0, 0, 0, 0, 0x7A, 0x6C, 0x62, 0x1A) + $Compressed[0..($Length - 1)] + @(0xFF, 0xFF))
      $Fixture = Join-Path $TestDrive 'zstd-chunk.bin'
      [IO.File]::WriteAllBytes($Fixture, $Bytes)
      $Location = [pscustomobject]@{
        FirstSlice = 0; LastSlice = 0; StartOffset = 0L; ChunkCompressedSize = $Length
        ChunkSuboffset = $Prefix.Length; OriginalSize = $Payload.Length
        DigestAlgorithm = 'SHA256'; Digest = [Security.Cryptography.SHA256]::HashData($Payload)
        Flags = [pscustomobject]@{ ChunkCompressed = $true; ChunkEncrypted = $false; CallInstructionOptimized = $false }
      }
      $Parameters = @{
        Path = $Fixture; Offset1 = 4L; Location = $Location; CompressionMethod = 'Zstd'
        PayloadRoute = 'chunked-modern'; CallTransformRoute = 'relative24-v3'; InternalStructureVersion = 720000
      }
      $Output = Join-Path $TestDrive 'selected.bin'
      $Extracted = Write-InnoFilePayload @Parameters -OutputPath $Output
      [IO.File]::ReadAllBytes($Extracted.FullName) | Should -Be $Payload

      $Location.Digest = [byte[]]::new(32)
      $BadOutput = Join-Path $TestDrive 'rejected.bin'
      { Write-InnoFilePayload @Parameters -OutputPath $BadOutput } | Should -Throw '*does not match its stored SHA256 digest*'
      Test-Path -LiteralPath $BadOutput | Should -BeFalse

      # Make the decoder stop inside the frame header despite more bytes on disk.
      $Location.ChunkCompressedSize = 3
      { Write-InnoFilePayload @Parameters -OutputPath $BadOutput } | Should -Throw
      Test-Path -LiteralPath $BadOutput | Should -BeFalse
      Get-ChildItem -LiteralPath $TestDrive -Filter '*.partial' | Should -BeNullOrEmpty
    }
  }
}

Describe 'Current official Inno builder installers' -Tag RealFixture {
  It 'detects, inspects, and extracts ISCC.exe from <Version> without running it' -ForEach @(
    @{
      Version = '6.7.1'; Tag = 'is-6_7_1'; Name = 'innosetup-6.7.1.exe'; Id = '6700-u'; Signature = '6.7.0'
      Architectures = @('x86', 'x64', 'arm64'); Zstd = $false
      Hash        = '4D11E8050B6185E0D49BD9E8CC661A7A59F44959A621D31D11033124C4E8A7B0'
      PayloadHash = 'EB6F4410C8DB367A5F74127E8025AD2CCACC0AFABBE783959D237DF3050F97FB'
    }
    @{
      Version = '6.7.2'; Tag = 'is-6_7_2'; Name = 'innosetup-6.7.2.exe'; Id = '6700-u'; Signature = '6.7.0'
      Architectures = @('x86', 'x64', 'arm64'); Zstd = $false
      Hash        = '9F27F8386E554EB093336A1CA5C2DCACB7DBF04AB020889491D7AC53C38A12FF'
      PayloadHash = 'BB8D5F6CFADDC1446D1DB2B900B056B8393FAAEAF987BDFE25A2905702D2C9C6'
    }
    @{
      Version = '6.7.3'; Tag = 'is-6_7_3'; Name = 'innosetup-6.7.3.exe'; Id = '6700-u'; Signature = '6.7.0'
      Architectures = @('x86', 'x64', 'arm64'); Zstd = $false
      Hash        = '9C73C3BAE7ED48D44112A0F48E66742C00090BDB5BEF71D9D3C056C66E97B732'
      PayloadHash = '0A8757031B33777E4C9CBFFEE40F11A5062B36D25CBE144C1DB73B6102B80AD7'
    }
    @{
      Version = '6.7.4'; Tag = 'is-6_7_4'; Name = 'innosetup-6.7.4.exe'; Id = '6700-u'; Signature = '6.7.0'
      Architectures = @('x86', 'x64', 'arm64'); Zstd = $false
      Hash        = 'A549929319F9120716677C685535CA4671E4B937B5FDC87E2585F32D8EB30E8C'
      PayloadHash = 'F02FA0E5F237B47D7ED1EDAE9B991866EC94FE02AF61EB6A73E94F92FE8E0604'
    }
    @{
      Version = '7.1.0'; Tag = 'is-7_1_0'; Name = 'innosetup-7.1.0-x64.exe'; Id = '700003-u'; Signature = '7.0.0.3'
      Architectures = @('x64', 'arm64'); Zstd = $false
      Hash        = '0362A383ED217D4C4239B5933866DD96D3EB2102737DA92F80F6057A4B40DF2F'
      PayloadHash = 'D06EBD38F38E3CEE60A3C50CC45BD449D77E0BC6A5CABC607EA9886808E4DE1A'
    }
    @{
      Version = '7.1.1'; Tag = 'is-7_1_1'; Name = 'innosetup-7.1.1-x64.exe'; Id = '710100-u'; Signature = '7.1.1'
      Architectures = @('x64', 'arm64'); Zstd = $false
      Hash        = '8A5A6711C3766A6E5FB74F280BA0E3551E719CE94538D901FDBD1F8F9920B3F0'
      PayloadHash = 'E0F9F1DC32032650C6629F6DEE41EB6D20BA140E4E3C07C25D8A24F9BA781644'
    }
    @{
      Version = '7.2.0-preview-1'; Tag = 'is-7_2_0_0'; Name = 'innosetup-7.2.0-preview-1-x64.exe'; Id = '720000-u'; Signature = '7.2.0'
      Architectures = @('x64', 'arm64'); Zstd = $true
      Hash        = '41B5B3D89C5E03A35EDCF5A576E5E7813AC63A584BF6CE4C34B0263972B6BDAA'
      PayloadHash = 'F458E394F85AF5642024221FF67D3EC6DB2DAFAE85A6E8211A33B83B1E5672E9'
    }
  ) {
    $RelativePath = "Builders/Inno/$Version/OfficialInstaller/$Name"
    if ($env:DUMPLINGS_TEST_OFFLINE -eq '1' -and -not (Test-Path -LiteralPath (Resolve-DumplingsTestFixturePath $RelativePath) -PathType Leaf)) {
      Set-ItResult -Skipped -Because "The pinned official fixture is not cached: $RelativePath"
      return
    }
    $Fixture = Get-DumplingsTestFixture -RelativePath $RelativePath -Uri "https://github.com/jrsoftware/issrc/releases/download/$Tag/$Name" -Sha256 $Hash
    (Get-InnoProbe -Path $Fixture).Applicability | Should -BeExactly 'match'
    $Format = Get-InnoFormatInfo -Path $Fixture
    $Format.CatalogFormatId | Should -BeExactly $Id
    $Format.SignatureVersion | Should -BeExactly $Signature
    $Format.LayoutResolution | Should -BeExactly 'Exact'
    ($Format.CompressionCapabilities -contains 'Zstd') | Should -Be $Zstd

    $Info = Get-InnoInfo -Path $Fixture
    $Info.DisplayName | Should -BeExactly 'Inno Setup'
    $Info.DisplayVersion | Should -BeExactly $Version
    $Info.PrivilegesRequired | Should -BeExactly 'admin'
    $Info.DefaultScope | Should -BeExactly 'machine'
    $Info.SupportedArchitectures | Should -Be $Architectures
    $Info.MetadataTablesResolved | Should -BeTrue
    $Info.MetadataRecordCounts.Icons | Should -Be 7
    $Info.MetadataRecordCounts.Run | Should -Be 2
    $Info.MetadataRecordCounts.UninstallRun | Should -Be 1

    $Output = Join-Path $TestDrive $Version
    $File = @(Expand-InnoInstaller -Path $Fixture -DestinationPath $Output -Name 'ISCC.exe' -CollisionAction Error)
    $File | Should -HaveCount 1
    (Get-FileHash -LiteralPath $File[0].FullName).Hash | Should -BeExactly $PayloadHash
  }
}

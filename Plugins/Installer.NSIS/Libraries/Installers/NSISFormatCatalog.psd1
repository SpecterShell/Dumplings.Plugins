# License: GPL-3.0-or-later. See Modules\InstallerParsers\LICENSE.
# Format sources: https://github.com/NSIS-Dev/nsis,
# https://sourceforge.net/projects/nsisu/, https://sourceforge.net/projects/nsisbi/,
# and https://github.com/ip7z/7zip/tree/main/CPP/7zip/Archive/Nsis

@{
  SchemaVersion   = 1

  # Editions identify independently maintained compiler/runtime lines. Build
  # templates such as electron-builder and Tauri remain generator evidence.
  Editions        = @{
    official = 'Nullsoft Scriptable Install System'
    park     = 'NSIS Unicode (Jim Park)'
    nsisbi   = 'NSISBI'
  }

  VariableLayouts = @{
    'legacy-200' = @{
      HwndParent = 27; Click = 28; SavedOutDir = $null; ExePath = $null; ExeFile = $null; CustomVariableBase = 29
    }
    'legacy-225' = @{
      HwndParent = 27; Click = 28; SavedOutDir = 29; ExePath = $null; ExeFile = $null; CustomVariableBase = 30
    }
    current      = @{
      HwndParent = 29; Click = 30; SavedOutDir = 31; ExePath = 27; ExeFile = 28; CustomVariableBase = 32
    }
  }

  # Profiles describe serialized ABIs. NSIS does not write a dependable exact
  # compiler version into every installer, so byte-compatible releases share a
  # profile and expose a source-backed VersionRange instead.
  Profiles        = @(
    @{
      Id = 'official-legacy-200-ansi'; EditionId = 'official'; Generation = 'NSIS2'; VersionRange = '1.x-2.03'
      CharacterMode = 'Ansi'; CommandType = 'NSIS2'; FirstHeaderRoute = 'standard32'; HeaderRoute = 'standard'
      EntryRoute = 'standard28'; StringRoute = 'nsis2-ansi'; OpcodeRoute = 'official'; VariableRoute = 'legacy-200'
      PayloadRoute = 'standard'; CompressionRoutes = @('Stored', 'Deflate', 'Zlib', 'BZip2', 'Lzma'); ChecksumRoute = 'Crc32Optional'
      Supported = $true
    }
    @{
      Id = 'official-legacy-225-ansi'; EditionId = 'official'; Generation = 'NSIS2'; VersionRange = '2.04-2.25'
      CharacterMode = 'Ansi'; CommandType = 'NSIS2'; FirstHeaderRoute = 'standard32'; HeaderRoute = 'standard'
      EntryRoute = 'standard28'; StringRoute = 'nsis2-ansi'; OpcodeRoute = 'official'; VariableRoute = 'legacy-225'
      PayloadRoute = 'standard'; CompressionRoutes = @('Stored', 'Deflate', 'Zlib', 'BZip2', 'Lzma'); ChecksumRoute = 'Crc32Optional'
      Supported = $true
    }
    @{
      Id = 'official-nsis2-ansi'; EditionId = 'official'; Generation = 'NSIS2'; VersionRange = '2.26-2.51'
      CharacterMode = 'Ansi'; CommandType = 'NSIS2'; FirstHeaderRoute = 'standard32'; HeaderRoute = 'standard'
      EntryRoute = 'standard28'; StringRoute = 'nsis2-ansi'; OpcodeRoute = 'official'; VariableRoute = 'current'
      PayloadRoute = 'standard'; CompressionRoutes = @('Stored', 'Deflate', 'Zlib', 'BZip2', 'Lzma'); ChecksumRoute = 'Crc32Optional'
      Supported = $true
    }
    @{
      Id = 'park-2461-ansi'; EditionId = 'park'; Generation = 'Park1'; VersionRange = '<=2.46.1'
      CharacterMode = 'Ansi'; CommandType = 'Park1'; FirstHeaderRoute = 'standard32'; HeaderRoute = 'standard'
      EntryRoute = 'standard28'; StringRoute = 'nsis2-ansi'; OpcodeRoute = 'park1'; VariableRoute = 'current'
      PayloadRoute = 'standard'; CompressionRoutes = @('Stored', 'Deflate', 'Zlib', 'BZip2', 'Lzma'); ChecksumRoute = 'Crc32Optional'
      Supported = $true
    }
    @{
      Id = 'park-2462-ansi'; EditionId = 'park'; Generation = 'Park2'; VersionRange = '2.46.2'
      CharacterMode = 'Ansi'; CommandType = 'Park2'; FirstHeaderRoute = 'standard32'; HeaderRoute = 'standard'
      EntryRoute = 'standard28'; StringRoute = 'nsis2-ansi'; OpcodeRoute = 'park2'; VariableRoute = 'current'
      PayloadRoute = 'standard'; CompressionRoutes = @('Stored', 'Deflate', 'Zlib', 'BZip2', 'Lzma'); ChecksumRoute = 'Crc32Optional'
      Supported = $true
    }
    @{
      Id = 'park-2463-ansi'; EditionId = 'park'; Generation = 'Park3'; VersionRange = '>=2.46.3'
      CharacterMode = 'Ansi'; CommandType = 'Park3'; FirstHeaderRoute = 'standard32'; HeaderRoute = 'standard'
      EntryRoute = 'standard28'; StringRoute = 'nsis2-ansi'; OpcodeRoute = 'park3'; VariableRoute = 'current'
      PayloadRoute = 'standard'; CompressionRoutes = @('Stored', 'Deflate', 'Zlib', 'BZip2', 'Lzma'); ChecksumRoute = 'Crc32Optional'
      Supported = $true
    }
    @{
      Id = 'park-2461-unicode'; EditionId = 'park'; Generation = 'Park1'; VersionRange = '<=2.46.1'
      CharacterMode = 'Unicode'; CommandType = 'Park1'; FirstHeaderRoute = 'standard32'; HeaderRoute = 'standard'
      EntryRoute = 'standard28'; StringRoute = 'park-unicode'; OpcodeRoute = 'park1'; VariableRoute = 'current'
      PayloadRoute = 'standard'; CompressionRoutes = @('Stored', 'Deflate', 'Zlib', 'BZip2', 'Lzma'); ChecksumRoute = 'Crc32Optional'
      Supported = $true
    }
    @{
      Id = 'park-2462-unicode'; EditionId = 'park'; Generation = 'Park2'; VersionRange = '2.46.2'
      CharacterMode = 'Unicode'; CommandType = 'Park2'; FirstHeaderRoute = 'standard32'; HeaderRoute = 'standard'
      EntryRoute = 'standard28'; StringRoute = 'park-unicode'; OpcodeRoute = 'park2'; VariableRoute = 'current'
      PayloadRoute = 'standard'; CompressionRoutes = @('Stored', 'Deflate', 'Zlib', 'BZip2', 'Lzma'); ChecksumRoute = 'Crc32Optional'
      Supported = $true
    }
    @{
      Id = 'park-2463-unicode'; EditionId = 'park'; Generation = 'Park3'; VersionRange = '>=2.46.3'
      CharacterMode = 'Unicode'; CommandType = 'Park3'; FirstHeaderRoute = 'standard32'; HeaderRoute = 'standard'
      EntryRoute = 'standard28'; StringRoute = 'park-unicode'; OpcodeRoute = 'park3'; VariableRoute = 'current'
      PayloadRoute = 'standard'; CompressionRoutes = @('Stored', 'Deflate', 'Zlib', 'BZip2', 'Lzma'); ChecksumRoute = 'Crc32Optional'
      Supported = $true
    }
    @{
      Id = 'park-2465-115-unicode'; EditionId = 'park'; Generation = 'Park3'; VersionRange = 'Vendor build of 2.46.5'
      CharacterMode = 'Unicode'; CommandType = 'Park3'; FirstHeaderRoute = 'standard32'; HeaderRoute = 'standard'
      EntryRoute = 'standard28'; StringRoute = 'park-unicode'; OpcodeRoute = 'stub-table'; VariableRoute = 'current'
      PayloadRoute = 'standard'; CompressionRoutes = @('Stored', 'Deflate', 'Zlib', 'BZip2', 'Lzma'); ChecksumRoute = 'Crc32Optional'
      Supported         = $true
      StubMatch         = @{
        Signature = '450819A7653F0D988381E4AD3F731726'; Machine = 0x014C; CodeSize = 0x6B6A
        CodeSha256 = '7232D9CFF60F858243045E86B28082B88B4E7B426614BE37B6149779A8F2C449'
      }
      LogCommandEnabled = $false
      # Reference: https://storage.googleapis.com/google-code-archive-downloads/v2/code.google.com/unsis/nsis-2.46.5-Unicode-src.zip
      # Compare Source/exehead/{fileform.h,exec.c} against the 115 Browser 36.0.1
      # x86 stub: RET is tested at RVA 0x13AC and the remaining switch subtracts
      # 4 and indexes the table at RVA 0x2C7D. Raw 58 dispatches to RVA 0x24B1
      # (EW_DELREG). Slots with no runtime handler are marked -1, not NOP.
      OpcodeMap         = @(
        -1, -1, -1, 1, 2, 3, 4, 5, 6, 7 # 0-9
        8, 9, 10, 11, 12, -1, 13, 14, 15, 16 # 10-19
        17, 18, 19, -1, 20, 21, 22, 23, 24, 25 # 20-29
        26, 27, 28, 29, 30, 31, 32, 33, 34, 35 # 30-39
        36, 37, 38, 39, 40, 41, 42, 43, 72, 73 # 40-49
        -1, 44, 45, -1, 46, 47, 48, 49, 50, 51 # 50-59
        52, 53, 54, 55, 56, 57, 68, 69, 58, 59 # 60-69
        60, 61, 62, 63, 64, -1, -1, 67, 71     # 70-78
      )
    }
    @{
      Id = 'official-nsis3-ansi'; EditionId = 'official'; Generation = 'NSIS3'; VersionRange = '3.x'
      CharacterMode = 'Ansi'; CommandType = 'NSIS3'; FirstHeaderRoute = 'standard32'; HeaderRoute = 'standard'
      EntryRoute = 'standard28'; StringRoute = 'nsis3-ansi'; OpcodeRoute = 'official'; VariableRoute = 'current'
      PayloadRoute = 'standard'; CompressionRoutes = @('Stored', 'Deflate', 'Zlib', 'BZip2', 'Lzma'); ChecksumRoute = 'Crc32Optional'
      Supported = $true
    }
    @{
      Id = 'official-nsis3-unicode'; EditionId = 'official'; Generation = 'NSIS3'; VersionRange = '3.x'
      CharacterMode = 'Unicode'; CommandType = 'NSIS3'; FirstHeaderRoute = 'standard32'; HeaderRoute = 'standard'
      EntryRoute = 'standard28'; StringRoute = 'nsis3-unicode'; OpcodeRoute = 'official'; VariableRoute = 'current'
      PayloadRoute = 'standard'; CompressionRoutes = @('Stored', 'Deflate', 'Zlib', 'BZip2', 'Lzma'); ChecksumRoute = 'Crc32Optional'
      Supported = $true
    }
    @{
      Id = 'nsisbi-nsis3-ansi'; EditionId = 'nsisbi'; Generation = 'NSIS3'; VersionRange = 'NSISBI 3.x'
      CharacterMode = 'Ansi'; CommandType = 'NSIS3'; FirstHeaderRoute = 'nsisbi36'; HeaderRoute = 'nsisbi'
      EntryRoute = 'nsisbi36'; StringRoute = 'nsis3-ansi'; OpcodeRoute = 'official'; VariableRoute = 'current'
      PayloadRoute = 'nsisbi'; CompressionRoutes = @('Stored', 'Deflate', 'Zlib', 'BZip2', 'Lzma', 'Mtw-Zlib', 'Mtw-BZip2', 'Mtw-Lzma', 'Mtw-Lz4'); ChecksumRoute = 'Crc32PerFile'
      Supported = $true
    }
    @{
      Id = 'nsisbi-nsis3-unicode'; EditionId = 'nsisbi'; Generation = 'NSIS3'; VersionRange = 'NSISBI 3.x'
      CharacterMode = 'Unicode'; CommandType = 'NSIS3'; FirstHeaderRoute = 'nsisbi36'; HeaderRoute = 'nsisbi'
      EntryRoute = 'nsisbi36'; StringRoute = 'nsis3-unicode'; OpcodeRoute = 'official'; VariableRoute = 'current'
      PayloadRoute = 'nsisbi'; CompressionRoutes = @('Stored', 'Deflate', 'Zlib', 'BZip2', 'Lzma', 'Mtw-Zlib', 'Mtw-BZip2', 'Mtw-Lzma', 'Mtw-Lz4'); ChecksumRoute = 'Crc32PerFile'
      Supported = $true
    }
  )
}

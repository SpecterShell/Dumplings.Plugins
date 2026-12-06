#Requires -Version 7.4

# Apply default function parameters supplied by the Dumplings runner.

if ($DumplingsDefaultParameterValues) { $PSDefaultParameterValues = $DumplingsDefaultParameterValues }

# Property-list traversal ignores parser-created whitespace and comments.
$PropertyListIgnoredNodes = @('#whitespace', '#comment')

function Invoke-DataConversionCachedTypeLoad {
  param ([string]$Name, [string]$SourcePath, [string]$TypeName)
  if (Get-Command -Name 'Import-DumplingsManagedAssembly' -ErrorAction Ignore) {
    $null = Import-DumplingsManagedAssembly -Name $Name -Path @($SourcePath) -RequiredType @($TypeName)
    return
  }
  if (Get-Command -Name 'Import-InstallerManagedSource' -ErrorAction Ignore) {
    $null = Import-InstallerManagedSource -Path @($SourcePath) -TypeName $TypeName
    return
  }
  $CacheDir = $null
  $Override = $env:DUMPLINGS_ASSEMBLY_CACHE
  if (-not [string]::IsNullOrWhiteSpace($Override)) {
    $Trimmed = $Override.Trim()
    if ($Trimmed -notin '0', 'off', 'none', 'false') { $CacheDir = [IO.Path]::GetFullPath($Trimmed) }
  } elseif ($IsWindows) {
    $CacheDir = [IO.Path]::GetFullPath((Join-Path ($env:LOCALAPPDATA ?? [IO.Path]::GetTempPath()) 'Dumplings/AssemblyCache'))
  } else {
    $Base = if (-not [string]::IsNullOrWhiteSpace($env:XDG_CACHE_HOME)) { $env:XDG_CACHE_HOME } elseif (-not [string]::IsNullOrWhiteSpace($HOME)) { Join-Path $HOME '.cache' } else { [IO.Path]::GetTempPath() }
    $CacheDir = [IO.Path]::GetFullPath((Join-Path $Base 'dumplings/assemblies'))
  }
  $Loaded = $false
  if ($null -ne $CacheDir) {
    $Platform = if ($IsWindows) { 'Windows' } elseif ($IsLinux) { 'Linux' } elseif ($IsMacOS) { 'macOS' } else { 'Other' }
    $Utf8 = [Text.UTF8Encoding]::new($false)
    $Hasher = [Security.Cryptography.IncrementalHash]::CreateHash([Security.Cryptography.HashAlgorithmName]::SHA256)
    try {
      foreach ($Pair in @(
          @('schema', 'v1'), @('framework', [Runtime.InteropServices.RuntimeInformation]::FrameworkDescription),
          @('runtime', [Environment]::Version.ToString()), @('platform', $Platform),
          @('arch', [Runtime.InteropServices.RuntimeInformation]::ProcessArchitecture.ToString()),
          @('ps', $PSVersionTable.PSVersion.ToString()), @('src-name', [IO.Path]::GetFileName($SourcePath))
        )) { $Hasher.AppendData($Utf8.GetBytes("$($Pair[0])=$($Pair[1])`0")) }
      $Hasher.AppendData($Utf8.GetBytes([IO.File]::ReadAllText($SourcePath).Replace("`r`n", "`n")))
      $Hasher.AppendData([byte[]]@(0))
      $Hash16 = [Convert]::ToHexString($Hasher.GetHashAndReset()).ToLowerInvariant().Substring(0, 16)
    } finally { $Hasher.Dispose() }
    $TargetDll = Join-Path $CacheDir "$(($Name -replace '[^A-Za-z0-9._-]', '_'))-${Hash16}.dll"
    if ([IO.File]::Exists($TargetDll)) {
      try {
        $null = [Reflection.Assembly]::LoadFrom($TargetDll)
        if (([Management.Automation.PSTypeName]$TypeName).Type) { $Loaded = $true }
        else { try { [IO.File]::Delete($TargetDll) } catch { $null = $_ } }
      } catch { try { [IO.File]::Delete($TargetDll) } catch { $null = $_ } }
    }
    if (-not $Loaded) {
      $TempDll = $null
      try {
        $null = [IO.Directory]::CreateDirectory($CacheDir)
        $TempDll = Join-Path $CacheDir "$(($Name -replace '[^A-Za-z0-9._-]', '_'))-${Hash16}.${PID}.$([guid]::NewGuid().ToString('N').Substring(0, 8)).tmp.dll"
        Add-Type -LiteralPath $SourcePath -OutputAssembly $TempDll -ErrorAction Stop
        $Published = $TargetDll
        try { [IO.File]::Move($TempDll, $TargetDll, $true) } catch {
          if ([IO.File]::Exists($TargetDll)) { try { [IO.File]::Delete($TempDll) } catch { $null = $_ }; $Published = $TargetDll }
          else { $Published = $TempDll }
        }
        $TempDll = $null
        $null = [Reflection.Assembly]::LoadFrom($Published)
        if (([Management.Automation.PSTypeName]$TypeName).Type) { $Loaded = $true }
      } catch {
        if ($TempDll -and [IO.File]::Exists($TempDll)) { try { [IO.File]::Delete($TempDll) } catch { $null = $_ } }
      }
    }
  }
  if (-not $Loaded) { Add-Type -LiteralPath $SourcePath -ErrorAction Stop }
}

function Import-DataConversionHelper {
  if (([System.Management.Automation.PSTypeName]'Dumplings.DataConversion.DataConversionHelper').Type) { return }
  $Mutex = [System.Threading.Mutex]::new($false, 'Local\Dumplings-DataConversion-Loader')
  $Acquired = $false
  try {
    try { $Acquired = $Mutex.WaitOne([TimeSpan]::FromMinutes(2)) } catch [System.Threading.AbandonedMutexException] { $Acquired = $true }
    if (-not $Acquired) { throw 'Timed out waiting for DataConversionHelper compilation.' }
    if (([System.Management.Automation.PSTypeName]'Dumplings.DataConversion.DataConversionHelper').Type) { return }
    $SourcePath = (Get-Item -LiteralPath (Join-Path $PSScriptRoot 'Source/Managed/DataConversionHelper.cs') -ErrorAction Stop).FullName
    Invoke-DataConversionCachedTypeLoad -Name 'Dumplings.DataConversion' -SourcePath $SourcePath -TypeName 'Dumplings.DataConversion.DataConversionHelper'
  } finally {
    if ($Acquired) { $Mutex.ReleaseMutex() }
    $Mutex.Dispose()
  }
}

function ConvertFrom-UnixTimeSeconds {
  <#
  .SYNOPSIS
    Convert Unix time in seconds to DateTime object in UTC timezone
  .PARAMETER Seconds
    The Unix time in seconds
  #>
  [OutputType([datetime])]
  param (
    [Parameter(Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The Unix time in seconds')]
    [long]$Seconds
  )

  process {
    [System.DateTimeOffset]::FromUnixTimeSeconds($Seconds).UtcDateTime
  }
}

function ConvertFrom-UnixTimeMilliseconds {
  <#
  .SYNOPSIS
    Convert Unix time in milliseconds to DateTime object in UTC timezone
  .PARAMETER Milliseconds
    The Unix time in milliseconds
  #>
  [OutputType([datetime])]
  param (
    [Parameter(Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The Unix time in milliseconds')]
    [long]$Milliseconds
  )

  process {
    [System.DateTimeOffset]::FromUnixTimeMilliseconds($Milliseconds).UtcDateTime
  }
}

function ConvertTo-UtcDateTime {
  <#
  .SYNOPSIS
    Adjust DateTime object from specified timezone to UTC
  .PARAMETER DateTime
    The DateTime object
  .PARAMETER Id
    The TimeZoneInfo ID of the source timezone of the DateTime object
  #>
  [OutputType([datetime])]
  param (
    [Parameter(Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The DateTime object')]
    [datetime]$DateTime,

    [Parameter(Mandatory, HelpMessage = 'The TimeZoneInfo ID of the source timezone of the DateTime object')]
    [ArgumentCompleter({ [System.TimeZoneInfo]::GetSystemTimeZones() | Select-Object -ExpandProperty Id | Select-String -Pattern "^$($args[2])" -Raw | ForEach-Object -Process { $_.Contains(' ') ? "'${_}'" : $_ } })]
    [ValidateScript({ [System.TimeZoneInfo]::FindSystemTimeZoneById($_) })]
    [string]$Id
  )

  begin {
    $TimeZoneInfo = [System.TimeZoneInfo]::FindSystemTimeZoneById($Id)
  }

  process {
    [System.TimeZoneInfo]::ConvertTimeToUtc($DateTime, $TimeZoneInfo)
  }
}

function ConvertFrom-PropertyList {
  <#
  .SYNOPSIS
    Convert a property list (plist) to hashtable
  .PARAMETER Node
    The property list as a XML node
  .EXAMPLE
    Invoke-RestMethod -Uri 'https://swcatalog.apple.com/content/catalogs/others/index-windows-1.sucatalog' | ConvertFrom-PropertyList
  #>
  param (
    [Parameter(Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The nodes that containing the text')]
    [System.Xml.XmlNode]$Node
  )

  begin {
    $Nodes = [System.Collections.Generic.List[System.Object]]::new()
  }

  process {
    if ($Node.Name -notin $PropertyListIgnoredNodes) { $Nodes.Add($Node) }
  }

  end {
    Import-DataConversionHelper
    $Warnings = [System.Collections.Generic.List[string]]::new()
    foreach ($Node in $Nodes) {
      Write-Verbose -Message "Node type is $($Node.Name)"
      $Warnings.Clear()
      $Parsed = [Dumplings.DataConversion.DataConversionHelper]::ParsePropertyList($Node, $Warnings)
      foreach ($Warning in $Warnings) { Write-Warning -Message $Warning }
      Write-Output -InputObject $Parsed
    }
  }
}

function Copy-Object {
  <#
  .SYNOPSIS
    Deep clone data without serializing away scalar types, nulls, or empty arrays
  .PARAMETER InputObject
    The object to clone
  .PARAMETER Depth
    Maximum nested data depth; cycles and deeper graphs throw rather than truncate.
  .OUTPUTS
    Detached dictionaries, object records and arrays. Immutable scalar values are
    retained; arbitrary mutable .NET resources are not cloned.
  #>
  param (
    [Parameter(Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The object to clone')]
    [Alias('Value')][AllowNull()][AllowEmptyCollection()]
    $InputObject,

    [Parameter(HelpMessage = 'The depth of the object to clone')]
    [ValidateRange(0, 1024)][int]$Depth = 100
  )

  process {
    Import-DataConversionHelper
    $Copied = [Dumplings.DataConversion.DataConversionHelper]::CopyObject($InputObject, $Depth)
    if ($Copied -is [System.Collections.IEnumerable] -and $Copied -isnot [string] -and $Copied -isnot [System.Collections.IDictionary]) {
      return , $Copied
    }
    return $Copied
  }
}

function Test-ObjectValueEqual {
  <#
  .SYNOPSIS
    Compare two data values structurally and case-sensitively.
  .PARAMETER Left
    The first value.
  .PARAMETER Right
    The second value.
  #>
  [OutputType([bool])]
  param ([AllowNull()]$Left, [AllowNull()]$Right)

  Import-DataConversionHelper
  return [Dumplings.DataConversion.DataConversionHelper]::AreEqual($Left, $Right)
}

Export-ModuleMember -Function Test-ObjectValueEqual, ConvertFrom-UnixTimeSeconds, ConvertFrom-UnixTimeMilliseconds, ConvertTo-UtcDateTime, Copy-Object, ConvertFrom-PropertyList

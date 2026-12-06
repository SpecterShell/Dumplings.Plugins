#Requires -Version 7.4

# Apply default function parameters supplied by the Dumplings runner.

if ($DumplingsDefaultParameterValues) { $PSDefaultParameterValues = $DumplingsDefaultParameterValues }

$Script:DumplingsPluginConfiguration = Import-PowerShellDataFile -LiteralPath (Join-Path $PSScriptRoot '../../Defaults.psd1')

function Import-DataObjectHelper {
  if (([System.Management.Automation.PSTypeName]'Dumplings.DataObject.DataObjectHelper').Type) { return }
  $SourcePath = (Get-Item -LiteralPath (Join-Path $PSScriptRoot '../../Source/Managed/DataObjectHelper.cs') -ErrorAction Stop).FullName
  if (Get-Command -Name 'Import-DumplingsManagedAssembly' -ErrorAction Ignore) {
    $null = Import-DumplingsManagedAssembly -Name 'Dumplings.DataObject' -Path @($SourcePath) -RequiredType @('Dumplings.DataObject.DataObjectHelper')
    return
  }
  if (Get-Command -Name 'Import-InstallerManagedSource' -ErrorAction Ignore) {
    $null = Import-InstallerManagedSource -Path @($SourcePath) -TypeName 'Dumplings.DataObject.DataObjectHelper'
    return
  }
  $Mutex = [System.Threading.Mutex]::new($false, 'Local\Dumplings-DataObject-Loader')
  $Acquired = $false
  try {
    try { $Acquired = $Mutex.WaitOne([TimeSpan]::FromMinutes(2)) } catch [System.Threading.AbandonedMutexException] { $Acquired = $true }
    if (-not $Acquired) { throw 'Timed out waiting for DataObjectHelper compilation.' }
    if (([System.Management.Automation.PSTypeName]'Dumplings.DataObject.DataObjectHelper').Type) { return }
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
      $TargetDll = Join-Path $CacheDir "Dumplings.DataObject-${Hash16}.dll"
      if ([IO.File]::Exists($TargetDll)) {
        try {
          $null = [Reflection.Assembly]::LoadFrom($TargetDll)
          if (([Management.Automation.PSTypeName]'Dumplings.DataObject.DataObjectHelper').Type) { $Loaded = $true }
          else { try { [IO.File]::Delete($TargetDll) } catch { $null = $_ } }
        } catch { try { [IO.File]::Delete($TargetDll) } catch { $null = $_ } }
      }
      if (-not $Loaded) {
        $TempDll = $null
        try {
          $null = [IO.Directory]::CreateDirectory($CacheDir)
          $TempDll = Join-Path $CacheDir "Dumplings.DataObject-${Hash16}.${PID}.$([guid]::NewGuid().ToString('N').Substring(0, 8)).tmp.dll"
          Add-Type -LiteralPath $SourcePath -OutputAssembly $TempDll -ErrorAction Stop
          $Published = $TargetDll
          try { [IO.File]::Move($TempDll, $TargetDll, $true) } catch {
            if ([IO.File]::Exists($TargetDll)) { try { [IO.File]::Delete($TempDll) } catch { $null = $_ }; $Published = $TargetDll }
            else { $Published = $TempDll }
          }
          $TempDll = $null
          $null = [Reflection.Assembly]::LoadFrom($Published)
          if (([Management.Automation.PSTypeName]'Dumplings.DataObject.DataObjectHelper').Type) { $Loaded = $true }
        } catch {
          if ($TempDll -and [IO.File]::Exists($TempDll)) { try { [IO.File]::Delete($TempDll) } catch { $null = $_ } }
        }
      }
    }
    if (-not $Loaded) { Add-Type -LiteralPath $SourcePath -ErrorAction Stop }
  } finally {
    if ($Acquired) { $Mutex.ReleaseMutex() }
    $Mutex.Dispose()
  }
}

function Get-DictionaryValue {
  <#
  .SYNOPSIS
    Read the first present dictionary key, preserving null, false, and empty values.
  .PARAMETER Dictionary
    Optional dictionary. Key comparison uses the dictionary's own comparer.
  .PARAMETER Name
    Candidate keys in precedence order. Later keys are considered only when earlier keys are absent.
  .OUTPUTS
    The selected value, or null if the dictionary or all candidate keys are absent.
  #>
  param (
    [AllowNull()][Collections.IDictionary]$Dictionary,
    [Parameter(Mandatory)][string[]]$Name
  )
  if ($null -eq $Dictionary) { return $null }
  foreach ($Candidate in $Name) {
    if ($Dictionary.Contains($Candidate)) { return $Dictionary[$Candidate] }
  }
  return $null
}

function Read-BoundedXmlDocument {
  <#
  .SYNOPSIS
    Parse untrusted XML with an explicit size limit and no external resources.
  .PARAMETER Content
    Raw XML text passed directly to the XML reader without a text-formatting preprocessing step.
  .PARAMETER MaximumCharacters
    Maximum XML document length in characters, including markup.
  .OUTPUTS
    An XmlDocument with DTDs prohibited and external resolution disabled.
  #>
  [OutputType([xml])]
  [CmdletBinding()]
  param (
    [Parameter(Mandatory)][AllowEmptyString()][string]$Content,
    [Parameter(Mandatory)][ValidateRange(1, [long]::MaxValue)][long]$MaximumCharacters
  )

  $Settings = [Xml.XmlReaderSettings]::new()
  $Settings.DtdProcessing = [Xml.DtdProcessing]::Prohibit
  $Settings.XmlResolver = $null
  $Settings.MaxCharactersInDocument = $MaximumCharacters
  $TextReader = [IO.StringReader]::new($Content)
  $Reader = $null
  try {
    $Reader = [Xml.XmlReader]::Create($TextReader, $Settings)
    $Document = [Xml.XmlDocument]::new()
    $Document.XmlResolver = $null
    $Document.Load($Reader)
    return , $Document
  } finally {
    if ($Reader) { $Reader.Dispose() }
    $TextReader.Dispose()
  }
}

function ConvertFrom-Xml {
  <#
  .SYNOPSIS
    Convert XML string to XMLDocument object
  .PARAMETER Content
    The string containing the XML content
  #>
  [OutputType([xml])]
  param (
    [Parameter(Position = 0, ValueFromPipeline, ValueFromPipelineByPropertyName, Mandatory, HelpMessage = 'The string containing the XML content')]
    [AllowEmptyString()]
    [string]$Content
  )

  begin {
    $StringBuilder = [System.Text.StringBuilder]::new()
  }

  process {
    $null = $StringBuilder.AppendLine($Content)
  }

  end {
    [xml]($StringBuilder.ToString() | Convert-LineEndings)
  }
}

function ConvertFrom-Ini {
  <#
  .SYNOPSIS
    Convert INI string into ordered hashtable
  .PARAMETER Content
    The string containing the INI content
  .PARAMETER Path
    The path to an INI file. A bounded text reader resolves the path, validates its size, and streams its content.
  .PARAMETER MaximumBytes
    The maximum accepted file size for the Path parameter set
  .PARAMETER FallbackEncoding
    The legacy encoding used when the file is neither BOM-prefixed nor valid UTF-8
  .PARAMETER DuplicateKeyAction
    How duplicate keys in the same or a repeated section are handled
  .PARAMETER CommentChars
    The characters that describe a comment
    Lines starting with the characters provided will be rendered as comments
  .PARAMETER IgnoreComments
    Remove lines determined to be comments from the resulting dictionary
  .NOTES
    These codes were modified from https://github.com/lipkau/PsIni under the MIT license

    The MIT License (MIT)

    Copyright (c) 2019 Oliver Lipkau

    Permission is hereby granted, free of charge, to any person obtaining a copy
    of this software and associated documentation files (the "Software"), to deal
    in the Software without restriction, including without limitation the rights
    to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
    copies of the Software, and to permit persons to whom the Software is
    furnished to do so, subject to the following conditions:

    The above copyright notice and this permission notice shall be included in all
    copies or substantial portions of the Software.

    THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
    IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
    FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
    AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
    LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
    OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
    SOFTWARE.
  .LINK
    https://github.com/lipkau/PsIni
  #>
  [OutputType([System.Collections.Specialized.OrderedDictionary])]
  [CmdletBinding(DefaultParameterSetName = 'Content')]
  param (
    [Parameter(ParameterSetName = 'Content', Position = 0, ValueFromPipeline, ValueFromPipelineByPropertyName, Mandatory, HelpMessage = 'The string containing the INI content')]
    [AllowEmptyString()]
    [string]$Content,

    [Parameter(ParameterSetName = 'Path', Position = 0, Mandatory, HelpMessage = 'The path to the INI file')]
    [string]$Path,

    [Parameter(ParameterSetName = 'Path', HelpMessage = 'The maximum accepted file size')]
    [ValidateRange(1, [long]::MaxValue)]
    [long]$MaximumBytes = $Script:DumplingsPluginConfiguration.MaximumBytes,

    [Parameter(ParameterSetName = 'Path', HelpMessage = 'The legacy fallback text encoding name')]
    [string]$FallbackEncoding = 'Default',

    [Parameter(HelpMessage = 'How duplicate keys are handled')]
    [ValidateSet('Array', 'First', 'Last', 'Error')]
    [string]$DuplicateKeyAction = 'Array',

    [Parameter(HelpMessage = 'The characters that describe a comment')]
    [char[]]$CommentChars = @(';', '#'),

    [Parameter(HelpMessage = 'Remove lines determined to be comments from the resulting dictionary')]
    [switch]$IgnoreComments
  )

  begin {
    $StringBuilder = [System.Text.StringBuilder]::new()
  }

  process {
    if ($PSCmdlet.ParameterSetName -eq 'Content') {
      $null = $StringBuilder.AppendLine($Content)
    }
  }

  end {
    Import-DataObjectHelper
    $Text = if ($PSCmdlet.ParameterSetName -eq 'Path') {
      Read-BoundedTextFile -Path $Path -MaximumBytes $MaximumBytes -FallbackEncoding $FallbackEncoding
    } else {
      $StringBuilder.ToString()
    }
    return [Dumplings.DataObject.DataObjectHelper]::ParseIni($Text, $DuplicateKeyAction, $CommentChars, $IgnoreComments.IsPresent)
  }
}

Export-ModuleMember -Function ConvertFrom-Xml, ConvertFrom-Ini, Read-BoundedXmlDocument, Get-DictionaryValue

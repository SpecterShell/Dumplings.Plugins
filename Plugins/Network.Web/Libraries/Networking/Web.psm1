#Requires -Version 7.4

# Apply default function parameters supplied by the Dumplings runner.
if ($DumplingsDefaultParameterValues) { $PSDefaultParameterValues = $DumplingsDefaultParameterValues }

function Split-Uri {
  <#
  .SYNOPSIS
    Split the URI
  .PARAMETER Uri
    The Uniform Resource Identifier (URI) to be splitted
  .PARAMETER Parent
    The parent part of the URI
  .PARAMETER LeftPart
    The left part of the URI
  .PARAMETER Components
    The component of the URI
  .PARAMETER Format
    Control how special characters are escaped
  #>
  [OutputType([string])]
  [CmdletBinding(DefaultParameterSetName = 'ParentSet')]
  [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'Result', Justification = 'False positive')]
  param (
    [Parameter(Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The Uniform Resource Identifier (URI) to be splitted')]
    [uri]$Uri,

    [Parameter(ParameterSetName = 'ParentSet', HelpMessage = 'The parent part of the URI')]
    [switch]$Parent,

    [Parameter(ParameterSetName = 'LeftPartSet', HelpMessage = 'The left part of the URI')]
    [System.UriPartial]$LeftPart = [System.UriPartial]::Path,

    [Parameter(ParameterSetName = 'ComponentSet', HelpMessage = 'The component of the URI')]
    [System.UriComponents[]]$Components,

    [Parameter(ParameterSetName = 'ComponentSet', HelpMessage = 'Control how special characters are escaped')]
    [System.UriFormat]$Format = [System.UriFormat]::UriEscaped
  )

  process {
    switch ($PSCmdlet.ParameterSetName) {
      'ParentSet' {
        return [uri]::new($Uri, '.').OriginalString
      }
      'LeftPartSet' {
        return $Uri.GetLeftPart($LeftPart)
      }
      'ComponentSet' {
        $Components = $Components | ForEach-Object -Begin { $Result = $null } -Process { $Result = $_ -bor $Result } -End { $Result }
        return $Uri.GetComponents($Components, $Format)
      }
      default {
        throw 'Invalid parameter set'
      }
    }
  }
}

function Join-Uri {
  <#
  .SYNOPSIS
    Join the URIs
  .PARAMETER Uri
    The main URI to which the child URI is appended
  .PARAMETER ChildUri
    The elements to be applied to the main URI
  .PARAMETER AdditionalChildUri
    Additional elements to be applied to the main URI
  #>
  [OutputType([string])]
  param (
    [Parameter(Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The main URI to which the child URI is appended')]
    [uri[]]$Uri,

    [Parameter(Position = 1, Mandatory, HelpMessage = 'The elements to be applied to the main URI')]
    [string[]]$ChildUri,

    [Parameter(Position = 2, ValueFromRemainingArguments, HelpMessage = 'Additional elements to be applied to the main URI')]
    [string[]]$AdditionalChildUri
  )

  process {
    foreach ($SubUri in $Uri) {
      foreach ($SubChildUri in $ChildUri) {
        $SubUri = [uri]::new($SubUri, $SubChildUri, $true)
      }
      foreach ($SubAdditionalChildUri in $AdditionalChildUri) {
        $SubUri = [uri]::new($SubUri, $SubAdditionalChildUri, $true)
      }
      Write-Output -InputObject $SubUri.AbsoluteUri
    }
  }
}

function Get-RedirectedUrl {
  <#
  .SYNOPSIS
    Get the redirected URI for the given URI
  #>
  [OutputType([string])]
  param ()

  (Invoke-WebRequest -Method Head @args).BaseResponse.RequestMessage.RequestUri.AbsoluteUri
}

function Get-WebResponseHeader {
  <#
  .SYNOPSIS
    Get response headers without buffering the response body
  .PARAMETER Uri
    The Uniform Resource Identifier (URI)
  .PARAMETER Method
    The HTTP method for the web request
  .PARAMETER Headers
    The header hashtable for the web request
  .PARAMETER UserAgent
    The user agent string for the web request
  .PARAMETER ConnectionTimeoutSeconds
    The timeout in seconds for the web request
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The Uniform Resource Identifier (URI)')]
    [string]$Uri,

    [Parameter(HelpMessage = 'The HTTP method for the web request')]
    [ValidateSet('GET', 'HEAD')]
    [System.Net.Http.HttpMethod]$Method = [System.Net.Http.HttpMethod]::Get,

    [Parameter(HelpMessage = 'The header hashtable for the web request')]
    [System.Collections.IDictionary]$Headers,

    [Parameter(HelpMessage = 'The user agent string for the web request')]
    [string]$UserAgent,

    [Parameter(HelpMessage = 'The timeout in seconds for the web request')]
    [ValidateRange(0, [int]::MaxValue)]
    [int]$ConnectionTimeoutSeconds
  )

  process {
    $HttpClientHandler = [System.Net.Http.HttpClientHandler]@{ AllowAutoRedirect = $true }
    $HttpClient = [System.Net.Http.HttpClient]::new($HttpClientHandler)
    $HttpClient.Timeout = $ConnectionTimeoutSeconds ? [timespan]::FromSeconds($ConnectionTimeoutSeconds) : [System.Threading.Timeout]::InfiniteTimeSpan
    $HttpRequest = [System.Net.Http.HttpRequestMessage]::new($Method, $Uri)
    $HttpResponse = $null

    try {
      if ($Headers) { $Headers.GetEnumerator().ForEach({ $null = $HttpRequest.Headers.TryAddWithoutValidation($_.Key, $_.Value) }) }
      if ($UserAgent) { $HttpRequest.Headers.Add('User-Agent', $UserAgent) }

      $HttpResponse = $HttpClient.Send($HttpRequest, [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead)
      $null = $HttpResponse.EnsureSuccessStatusCode()

      $ResponseHeaders = [hashtable]::new([StringComparer]::OrdinalIgnoreCase)
      foreach ($Header in $HttpResponse.Headers) { $ResponseHeaders[$Header.Key] = @($Header.Value) }
      foreach ($Header in $HttpResponse.Content.Headers) { $ResponseHeaders[$Header.Key] = @($Header.Value) }

      [pscustomobject]@{
        StatusCode   = [int]($HttpResponse.StatusCode)
        ReasonPhrase = $HttpResponse.ReasonPhrase
        RequestUri   = $HttpResponse.RequestMessage.RequestUri.AbsoluteUri
        Headers      = $ResponseHeaders
      }
    } finally {
      if ($HttpResponse) { $HttpResponse.Dispose() }
      $HttpRequest.Dispose()
      $HttpClient.Dispose()
      $HttpClientHandler.Dispose()
    }
  }
}

function Open-RedirectHttpClient {
  [System.Net.Http.HttpClient]::new([System.Net.Http.HttpClientHandler]@{ AllowAutoRedirect = $false })
}

function Get-RedirectedUrls {
  <#
  .SYNOPSIS
    Get the redirected URIs for the given URI
  .PARAMETER Uri
    The Uniform Resource Identifier (URI)
  .PARAMETER Method
    The HTTP method for the web request
  .PARAMETER Headers
    The header hashtable for the web request
  .PARAMETER UserAgent
    The user agent string for the web request
  .PARAMETER ConnectionTimeoutSeconds
    The timeout in seconds for the web request
  #>
  [OutputType([string])]
  param (
    [Parameter(Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The Uniform Resource Identifier (URI)')]
    [string]$Uri,

    [Parameter(HelpMessage = 'The HTTP method for the web request')]
    [ValidateSet('GET', 'HEAD')]
    [System.Net.Http.HttpMethod]$Method = [System.Net.Http.HttpMethod]::Head,

    [Parameter(HelpMessage = 'The header hashtable for the web request')]
    [System.Collections.IDictionary]$Headers,

    [Parameter(HelpMessage = 'The user agent string for the web request')]
    [string]$UserAgent,

    [Parameter(HelpMessage = 'The timeout in seconds for the web request')]
    [ValidateRange(0, [int]::MaxValue)]
    [int]$ConnectionTimeoutSeconds
  )

  begin {
    $HttpClient = $null
    $HttpClient = Open-RedirectHttpClient
    $HttpClient.Timeout = $ConnectionTimeoutSeconds ? [timespan]::FromSeconds($ConnectionTimeoutSeconds) : [System.Threading.Timeout]::InfiniteTimeSpan
  }

  process {
    $ShouldContinue = $true
    $HasRedirected = $false
    do {
      $HttpRequest = [System.Net.Http.HttpRequestMessage]::new($Method, $Uri)
      $HttpResponse = $null
      try {
        if ($Headers) { $Headers.GetEnumerator().ForEach({ $null = $HttpRequest.Headers.TryAddWithoutValidation($_.Key, $_.Value) }) }
        if ($UserAgent) { $HttpRequest.Headers.Add('User-Agent', $UserAgent) }

        $HttpResponse = $HttpClient.Send($HttpRequest, [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead)

        if ($HttpResponse.Headers.Contains('Location') -and $HttpResponse.Headers.Location.AbsoluteUri -ne $Uri) {
          $Uri = $HttpResponse.Headers.Location.AbsoluteUri
          $HasRedirected = $true
          Write-Output -InputObject $Uri
        } else {
          $ShouldContinue = $false
          # Return the original URI only if it did not redirect.
          if (-not $HasRedirected) { Write-Output -InputObject $Uri }
        }
      } finally {
        if ($null -ne $HttpResponse) { $HttpResponse.Dispose() }
        $HttpRequest.Dispose()
      }
    } while ($ShouldContinue)
  }

  clean {
    # Downstream commands can stop the pipeline before end runs.
    if ($null -ne $HttpClient) { $HttpClient.Dispose() }
  }
}

function Get-RedirectedUrl1st {
  <#
  .SYNOPSIS
    Get the first redirected URI for the given URI
  #>
  [OutputType([string])]
  param ()

  Get-RedirectedUrls @args | Select-Object -First 1
}

function Get-EmbeddedJson {
  <#
  .SYNOPSIS
    Extract embedded JSON from string. Useful for JSONP content
  .PARAMETER InputObject
    The string containing the JSON
  .PARAMETER StartsFrom
    The string indicating where the JSON starts after
  .LINK
    https://stackoverflow.com/questions/48470971/how-to-deserialize-a-jsonp-response-preferably-with-jsontextreader-and-not-a-st
  .LINK
    https://github.com/PowerShell/PowerShell/blob/master/src/Microsoft.PowerShell.Commands.Utility/commands/utility/WebCmdlet/JsonObject.cs
  #>
  [OutputType([string])]
  param (
    [Parameter(Position = 0, ValueFromPipeline, ValueFromPipelineByPropertyName, Mandatory, HelpMessage = 'The string containing the JSON')]
    [ValidateNotNullOrEmpty()]
    [string]$Content,

    [Parameter(HelpMessage = 'The string indicating where the JSON starts after')]
    [string]$StartsFrom
  )

  process {
    [Newtonsoft.Json.JsonConvert]::DeserializeObject(
      $Content.Substring($Content.IndexOf($StartsFrom) + $StartsFrom.Length),
      [Newtonsoft.Json.JsonSerializerSettings]@{
        TypeNameHandling         = [Newtonsoft.Json.TypeNameHandling]::None
        MetadataPropertyHandling = [Newtonsoft.Json.MetadataPropertyHandling]::Ignore
        CheckAdditionalContent   = $false
      }
    ).ToString()
  }
}

function Get-EmbeddedLinks {
  <#
  .SYNOPSIS
    Extract embedded <a>links</a> from string
  .PARAMETER Content
    The string containing the links
  .OUTPUTS
    System.Management.Automation.PSObject[]
    One array containing links from all input strings in input and document order.
    The array is empty when no links match and is not enumerated on output.
    Assign the result before piping individual links to another command.
  #>
  [OutputType([pscustomobject[]])]
  param (
    [Parameter(Position = 0, ValueFromPipeline, ValueFromPipelineByPropertyName, Mandatory, HelpMessage = 'The string containing the links')]
    [ValidateNotNullOrEmpty()]
    [string]$Content
  )

  begin {
    $Links = [System.Collections.Generic.List[pscustomobject]]::new()
    $LinkRegex = [Microsoft.PowerShell.Commands.BasicHtmlWebResponseObject].GetNestedType('HtmlParser', [System.Reflection.BindingFlags]::NonPublic -bor [System.Reflection.BindingFlags]::Static).GetField('LinkRegex', [System.Reflection.BindingFlags]::NonPublic -bor [System.Reflection.BindingFlags]::Static).GetValue($null)
    $CreateHtmlObject = [Microsoft.PowerShell.Commands.BasicHtmlWebResponseObject].GetMethod('CreateHtmlObject', [System.Reflection.BindingFlags]::NonPublic -bor [System.Reflection.BindingFlags]::Static)
  }

  process {
    foreach ($Match in $LinkRegex.Matches($Content)) {
      $Links.Add($CreateHtmlObject.Invoke($null, @($Match.Value, 'A')))
    }
  }

  end {
    Write-Output -NoEnumerate -InputObject $Links.ToArray()
  }
}

function Read-ResponseContent {
  <#
  .SYNOPSIS
    Obtain garble-free content from the stream
  .PARAMETER Response
    The stream to read (e.g. The raw content stream from Invoke-WebRequest)
  .PARAMETER Encoding
    The content encoding
  #>
  [OutputType([string])]
  param (
    [Parameter(Position = 0, ValueFromPipeline, ValueFromPipelineByPropertyName, Mandatory, HelpMessage = 'The stream to read (e.g. The raw content stream from Invoke-WebRequest)')]
    [System.IO.Stream]$RawContentStream,

    [Parameter(HelpMessage = 'The content encoding')]
    [ArgumentCompleter({ [System.Text.Encoding]::GetEncodings() | Select-Object -ExpandProperty Name | Select-String -Pattern "^$($args[2])" -Raw | ForEach-Object -Process { $_.Contains(' ') ? "'${_}'" : $_ } })]
    [string]$Encoding
  )

  process {
    # The stream of the response content passed to function may be closed.
    # Force open the stream by setting the pointer to the beginning
    $RawContentStream.Position = 0
    if ($Encoding) {
      return [System.IO.StreamReader]::new($RawContentStream, [System.Text.Encoding]::GetEncoding($Encoding)).ReadToEnd()
    } else {
      return [System.IO.StreamReader]::new($RawContentStream).ReadToEnd()
    }
  }
}

[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'DumplingsDefaultUserAgent', Justification = 'This variable is part of the public module contract')]
$DumplingsDefaultUserAgent = [Microsoft.PowerShell.Commands.PSUserAgent].GetProperty('UserAgent', [Reflection.BindingFlags]::NonPublic -bor [Reflection.BindingFlags]::Static).GetValue($null)
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'DumplingsBrowserUserAgent', Justification = 'This variable is part of the public module contract')]
$DumplingsBrowserUserAgent = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64; rv:138.0) Gecko/20100101 Firefox/138.0'
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'DumplingsInternetExplorerUserAgent', Justification = 'This variable is part of the public module contract')]
$DumplingsInternetExplorerUserAgent = 'Mozilla/5.0 (Windows NT 10.0; WOW64; Trident/7.0; rv:11.0) like Gecko'

function Test-RetryDelayBudget {
  <#
  .SYNOPSIS
    Check a requested delay without clamping it or exceeding cumulative limits.
  .PARAMETER DelaySeconds
    Requested nonnegative delay. Non-finite and negative server values are rejected.
  .PARAMETER UsedSeconds
    Delay already consumed by this operation.
  .PARAMETER MaximumSeconds
    Per-retry limit.
  .PARAMETER MaximumTotalSeconds
    Total delay budget. Eligibility and waiting remain transport-owned.
  #>
  [OutputType([bool])]
  param ([double]$DelaySeconds, [double]$UsedSeconds, [double]$MaximumSeconds, [double]$MaximumTotalSeconds)
  if (([System.Management.Automation.PSTypeName]'Dumplings.Networking.RetryAfterParser').Type) {
    return [Dumplings.Networking.RetryAfterParser]::TestRetryDelayBudget($DelaySeconds, $UsedSeconds, $MaximumSeconds, $MaximumTotalSeconds)
  }
  return [double]::IsFinite($DelaySeconds) -and $DelaySeconds -ge 0 -and $UsedSeconds -ge 0 -and
  $DelaySeconds -le $MaximumSeconds -and $DelaySeconds -le ($MaximumTotalSeconds - $UsedSeconds)
}

$Script:HttpInstallerTransport = $null

function New-HttpRangeStream {
  <#
  .SYNOPSIS
    Open a bounded seekable HTTP stream for metadata reads.
  .DESCRIPTION
    Requires a strong ETag and exact 206 byte ranges. The opening probe may
    follow redirects; later reads remain on the final URI and use If-Match.
    There is no full-download fallback. Close or dispose the returned stream.
    A stream is for one reader and does not verify the full artifact hash.
  #>
  [CmdletBinding()]
  [OutputType([IO.Stream])]
  param (
    [Parameter(Mandatory)][object]$Uri,
    [ValidateRange(1, [int]::MaxValue)][int]$MaxRequests = 64,
    [ValidateRange(1, [long]::MaxValue)][long]$MaxBytes = 16MB,
    [ValidateRange(1, 3600)][int]$TimeoutSec = 30,
    [ValidateRange(1, 1048576)][int]$BlockSize = 64KB,
    [switch]$RecordRanges
  )

  if ($Uri -isnot [uri] -and $Uri -isnot [string]) {
    throw [IO.IOException]::new('HTTP range transport requires a URI or string.')
  }
  $Address = $Uri -is [uri] ? $Uri.OriginalString : $Uri
  $SourcePath = (Get-Item -LiteralPath (Join-Path $PSScriptRoot '../../Source/Managed/Networking/HttpRangeStream.cs') -ErrorAction Stop).FullName
  if (-not ([System.Management.Automation.PSTypeName]'Dumplings.Networking.HttpRangeStream').Type) {
    if (Get-Command -Name 'Import-DumplingsManagedAssembly' -ErrorAction Ignore) {
      $null = Import-DumplingsManagedAssembly -Name 'Dumplings.Networking.HttpRangeStream' -Path @($SourcePath) -RequiredType @('Dumplings.Networking.HttpRangeStream')
    } else {
      $Mutex = [System.Threading.Mutex]::new($false, 'Local\Dumplings-HttpRangeStream-Loader')
      $Acquired = $false
      try {
        try { $Acquired = $Mutex.WaitOne([timespan]::FromMinutes(2)) } catch [System.Threading.AbandonedMutexException] { $Acquired = $true }
        if (-not $Acquired) { throw 'Timed out loading Dumplings.Networking.HttpRangeStream.' }
        if (-not ([System.Management.Automation.PSTypeName]'Dumplings.Networking.HttpRangeStream').Type) {
          Add-Type -LiteralPath $SourcePath -ErrorAction Stop
        }
      } finally {
        if ($Acquired) { $Mutex.ReleaseMutex() }
        $Mutex.Dispose()
      }
    }
  }
  return [Dumplings.Networking.HttpRangeStream]::Open($Address, $MaxRequests, $MaxBytes, $TimeoutSec, $BlockSize, $RecordRanges.IsPresent)
}

function Register-HttpInstallerTransport {
  <#
  .SYNOPSIS
    Register an HTTP header-probe and file-download transport provider for installer tracking.
  #>
  [CmdletBinding()]
  param (
    [Parameter(Mandatory)][scriptblock]$Probe,
    [Parameter(Mandatory)][scriptblock]$Download,
    [scriptblock]$ConvertHeaders,
    [scriptblock]$TestCompleteRangeArtifact
  )

  $Script:HttpInstallerTransport = @{
    Probe                     = $Probe
    Download                  = $Download
    ConvertHeaders            = $ConvertHeaders
    TestCompleteRangeArtifact = $TestCompleteRangeArtifact
  }
}

function Invoke-HttpInstallerHeaderProbe {
  <#
  .SYNOPSIS
    Probe HTTP response headers using the registered installer transport or Invoke-WebRequest fallback.
  #>
  [CmdletBinding()]
  param (
    [Parameter(Mandatory)][uri]$Uri,
    [string]$Method = 'HEAD',
    [Collections.IDictionary]$Header,
    [string]$UserAgent,
    [string]$Proxy
  )

  $Transport = $Script:HttpInstallerTransport
  if ($Transport -and $Transport.Probe) {
    $Arguments = @{ Uri = $Uri; Method = $Method }
    if ($Header) { $Arguments['Header'] = $Header }
    if ($PSBoundParameters.ContainsKey('UserAgent') -and -not [string]::IsNullOrWhiteSpace($UserAgent)) { $Arguments['UserAgent'] = $UserAgent }
    if ($PSBoundParameters.ContainsKey('Proxy') -and -not [string]::IsNullOrWhiteSpace($Proxy)) { $Arguments['Proxy'] = $Proxy }
    return & $Transport.Probe $Arguments
  }

  $IwrParams = @{ Uri = $Uri; Method = $Method; SkipHttpErrorCheck = $true; ErrorAction = 'Stop' }
  if ($Header) { $IwrParams['Headers'] = $Header }
  if ($UserAgent) { $IwrParams['UserAgent'] = $UserAgent }
  if ($Proxy) { $IwrParams['Proxy'] = $Proxy }
  $Resp = Invoke-WebRequest @IwrParams
  $Headers = [ordered]@{}
  foreach ($Key in $Resp.Headers.Keys) { $Headers[$Key] = $Resp.Headers[$Key] }
  return [pscustomobject]@{
    StatusCode = [int]$Resp.StatusCode
    Headers    = $Headers
    Uri        = $Uri.AbsoluteUri
  }
}

function Invoke-HttpInstallerDownload {
  <#
  .SYNOPSIS
    Download an installer artifact using the registered installer transport or Invoke-WebRequest fallback.
  #>
  [CmdletBinding()]
  param (
    [Parameter(Mandatory)][uri]$Uri,
    [Parameter(Mandatory)][string]$DestinationPath,
    [Collections.IDictionary]$Header,
    [string]$UserAgent,
    [string]$Proxy
  )

  $Transport = $Script:HttpInstallerTransport
  if ($Transport -and $Transport.Download) {
    $Arguments = @{ Uri = $Uri; DestinationPath = $DestinationPath }
    if ($Header) { $Arguments['Header'] = $Header }
    if ($PSBoundParameters.ContainsKey('UserAgent') -and -not [string]::IsNullOrWhiteSpace($UserAgent)) { $Arguments['UserAgent'] = $UserAgent }
    if ($PSBoundParameters.ContainsKey('Proxy') -and -not [string]::IsNullOrWhiteSpace($Proxy)) { $Arguments['Proxy'] = $Proxy }
    return & $Transport.Download $Arguments
  }

  $IwrParams = @{ Uri = $Uri; OutFile = $DestinationPath; PassThru = $true; ErrorAction = 'Stop' }
  if ($Header) { $IwrParams['Headers'] = $Header }
  if ($UserAgent) { $IwrParams['UserAgent'] = $UserAgent }
  if ($Proxy) { $IwrParams['Proxy'] = $Proxy }
  $Resp = Invoke-WebRequest @IwrParams
  $Headers = [ordered]@{}
  foreach ($Key in $Resp.Headers.Keys) { $Headers[$Key] = $Resp.Headers[$Key] }
  $Hash = (Get-FileHash -LiteralPath $DestinationPath -Algorithm SHA256 -ErrorAction Stop).Hash
  return [pscustomobject]@{
    DestinationPath = $DestinationPath
    Sha256          = $Hash
    HttpStatusCode  = [int]$Resp.StatusCode
    Headers         = $Headers
    FinalUri        = $Uri.AbsoluteUri
    Success         = $true
    Completed       = $true
  }
}

function ConvertFrom-HttpInstallerDownloadResponseHeader {
  <#
  .SYNOPSIS
    Normalize response headers from a transport download result.
  #>
  [CmdletBinding()]
  param (
    [Parameter(Mandatory)]$Result,
    [Parameter(Mandatory)][uri]$Uri
  )

  $Transport = $Script:HttpInstallerTransport
  if ($Transport -and $Transport.ConvertHeaders) {
    return & $Transport.ConvertHeaders $Result $Uri
  }

  $StatusCode = if ($Result -is [Collections.IDictionary]) {
    $Result['HttpStatusCode'] ?? $Result['StatusCode']
  } elseif ($Result.PSObject.Properties['HttpStatusCode']) {
    $Result.HttpStatusCode
  } elseif ($Result.PSObject.Properties['StatusCode']) {
    $Result.StatusCode
  } else { $null }
  $Headers = [ordered]@{}
  $RawHeaders = if ($Result -is [Collections.IDictionary]) { $Result['Headers'] } elseif ($Result.PSObject.Properties['Headers']) { $Result.Headers } else { $null }
  if ($RawHeaders -is [Collections.IDictionary]) {
    foreach ($Key in $RawHeaders.Keys) { $Headers[$Key] = $RawHeaders[$Key] }
  }
  return [pscustomobject]@{
    StatusCode = $StatusCode
    Headers    = $Headers
    Uri        = $Uri.AbsoluteUri
  }
}

function Test-HttpInstallerCompleteRangeArtifact {
  <#
  .SYNOPSIS
    Determine whether a 206/Content-Range transport result represents a validated complete download.
  #>
  [OutputType([bool])]
  param (
    [Parameter(Mandatory)][IO.FileInfo]$File,
    [Parameter(Mandatory)]$Observation
  )

  $Transport = $Script:HttpInstallerTransport
  if ($Transport -and $Transport.TestCompleteRangeArtifact) {
    return [bool](& $Transport.TestCompleteRangeArtifact $File $Observation)
  }
  return $false
}

Export-ModuleMember -Function Split-Uri, Join-Uri, Get-RedirectedUrl, Get-WebResponseHeader, Get-RedirectedUrls, Get-RedirectedUrl1st, Get-EmbeddedJson, Get-EmbeddedLinks, Read-ResponseContent, Test-RetryDelayBudget, New-HttpRangeStream, Register-HttpInstallerTransport, Invoke-HttpInstallerHeaderProbe, Invoke-HttpInstallerDownload, ConvertFrom-HttpInstallerDownloadResponseHeader, Test-HttpInstallerCompleteRangeArtifact -Variable DumplingsDefaultUserAgent, DumplingsBrowserUserAgent, DumplingsInternetExplorerUserAgent

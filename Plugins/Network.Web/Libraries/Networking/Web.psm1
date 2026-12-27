#Requires -Version 7.6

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

$Script:WebPooledNoRedirectHandler = $null
$Script:WebPooledHandlerLock = [object]::new()
$Script:WebRedirectStatusCodes = [Collections.Generic.HashSet[int]]::new([int[]]@(301, 302, 303, 307, 308))
$Script:WebSensitiveRedirectHeaders = [Collections.Generic.HashSet[string]]::new(
  [string[]]@('Authorization', 'Proxy-Authorization', 'Cookie', 'WWW-Authenticate'),
  [StringComparer]::OrdinalIgnoreCase
)

function Get-WebPooledHttpMessageHandler {
  if ($null -ne $Script:WebPooledNoRedirectHandler) { return $Script:WebPooledNoRedirectHandler }
  [Threading.Monitor]::Enter($Script:WebPooledHandlerLock)
  try {
    if ($null -ne $Script:WebPooledNoRedirectHandler) { return $Script:WebPooledNoRedirectHandler }
    if (Test-Path -LiteralPath 'Function:\New-DumplingsHttpMessageHandler') {
      $Script:WebPooledNoRedirectHandler = New-DumplingsHttpMessageHandler `
        -AllowAutoRedirect $false `
        -UseCookies $false `
        -BufferResponseContent $false `
        -PooledConnectionLifetimeMinutes 10
    } else {
      $SocketsHandler = [System.Net.Http.SocketsHttpHandler]::new()
      $SocketsHandler.AllowAutoRedirect = $false
      $SocketsHandler.UseCookies = $false
      $SocketsHandler.PooledConnectionLifetime = [timespan]::FromMinutes(10)
      $Script:WebPooledNoRedirectHandler = $SocketsHandler
    }
    return $Script:WebPooledNoRedirectHandler
  } finally {
    [Threading.Monitor]::Exit($Script:WebPooledHandlerLock)
  }
}

$ExecutionContext.SessionState.Module.OnRemove += {
  [Threading.Monitor]::Enter($Script:WebPooledHandlerLock)
  try {
    if ($null -ne $Script:WebPooledNoRedirectHandler) {
      try { $Script:WebPooledNoRedirectHandler.Dispose() } catch { $null = $_ }
      $Script:WebPooledNoRedirectHandler = $null
    }
  } finally {
    [Threading.Monitor]::Exit($Script:WebPooledHandlerLock)
  }
}

function Get-WebUriOrigin {
  param ([Parameter(Mandatory)][uri]$Uri)
  $Scheme = $Uri.Scheme.ToLowerInvariant()
  $HostName = $Uri.IdnHost.ToLowerInvariant()
  $Port = $Uri.Port
  return "${Scheme}://${HostName}:${Port}"
}

function Open-RedirectHttpClient {
  [System.Net.Http.HttpClient]::new((Get-WebPooledHttpMessageHandler), $false)
}

function Invoke-WebManualRedirectHop {
  param (
    [Parameter(Mandatory)]$HttpClient,
    [Parameter(Mandatory)][uri]$CurrentUri,
    [Parameter(Mandatory)][System.Net.Http.HttpMethod]$Method,
    [AllowNull()][System.Collections.IDictionary]$Headers,
    [AllowNull()][string]$UserAgent,
    [Parameter(Mandatory)][bool]$StripSensitiveHeaders,
    [Parameter(Mandatory)][System.Net.CookieContainer]$Cookies,
    [System.Threading.CancellationToken]$CancellationToken = [System.Threading.CancellationToken]::None
  )

  $HttpRequest = [System.Net.Http.HttpRequestMessage]::new($Method, $CurrentUri)
  $HttpResponse = $null
  try {
    $ExplicitCookieValues = [Collections.Generic.List[string]]::new()
    if ($Headers) {
      foreach ($Entry in $Headers.GetEnumerator()) {
        $HeaderName = [string]$Entry.Key
        if ($StripSensitiveHeaders -and $Script:WebSensitiveRedirectHeaders.Contains($HeaderName)) { continue }
        if ($HeaderName -ieq 'Cookie') {
          foreach ($Val in @($Entry.Value)) {
            if (-not [string]::IsNullOrWhiteSpace([string]$Val)) { $ExplicitCookieValues.Add([string]$Val) }
          }
          continue
        }
        $null = $HttpRequest.Headers.TryAddWithoutValidation($HeaderName, $Entry.Value)
      }
    }
    $ContainerCookies = $Cookies.GetCookieHeader($CurrentUri)
    if ($ExplicitCookieValues.Count -gt 0 -or -not [string]::IsNullOrWhiteSpace($ContainerCookies)) {
      $CookieParts = [Collections.Generic.List[string]]::new()
      foreach ($Val in $ExplicitCookieValues) { $CookieParts.Add($Val) }
      if (-not [string]::IsNullOrWhiteSpace($ContainerCookies)) { $CookieParts.Add($ContainerCookies) }
      $null = $HttpRequest.Headers.TryAddWithoutValidation('Cookie', ($CookieParts -join '; '))
    }
    if ($UserAgent) { $null = $HttpRequest.Headers.TryAddWithoutValidation('User-Agent', $UserAgent) }

    $HttpResponse = if ($CancellationToken.CanBeCanceled) {
      $HttpClient.Send($HttpRequest, [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead, $CancellationToken)
    } else {
      $HttpClient.Send($HttpRequest, [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead)
    }
    $HasSetCookie = $false
    $SetCookieValues = $null
    if ($HttpResponse.Headers.TryGetValues('Set-Cookie', [ref]$SetCookieValues)) {
      foreach ($SetCookie in $SetCookieValues) {
        if (-not [string]::IsNullOrWhiteSpace($SetCookie)) {
          $HasSetCookie = $true
          try { $Cookies.SetCookies($CurrentUri, $SetCookie) } catch { $null = $_ }
        }
      }
    }

    $StatusCode = [int]$HttpResponse.StatusCode
    $NextUri = $null
    if ($Script:WebRedirectStatusCodes.Contains($StatusCode) -and $HttpResponse.Headers.Location) {
      $RawLocation = $HttpResponse.Headers.Location
      $Resolved = if ($RawLocation.IsAbsoluteUri) { $RawLocation } else { [uri]::new($CurrentUri, $RawLocation) }
      if ($Resolved.Scheme -cnotin 'http', 'https') {
        throw [InvalidOperationException]::new("Redirect target uses unsupported URI scheme '$($Resolved.Scheme)'.")
      }
      if ($CurrentUri.Scheme -ceq 'https' -and $Resolved.Scheme -ceq 'http') {
        throw [InvalidOperationException]::new("Refusing HTTPS-to-HTTP redirect downgrade from '$($CurrentUri.AbsoluteUri)' to '$($Resolved.AbsoluteUri)'.")
      }
      $NextUri = $Resolved
    }

    return [pscustomobject]@{
      Request      = $HttpRequest
      Response     = $HttpResponse
      NextUri      = $NextUri
      HasSetCookie = $HasSetCookie
    }
  } catch {
    if ($null -ne $HttpResponse) { $HttpResponse.Dispose() }
    $HttpRequest.Dispose()
    throw
  }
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
    $HttpClient = Open-RedirectHttpClient
    $HttpClient.Timeout = [System.Threading.Timeout]::InfiniteTimeSpan
    $DeadlineCts = if ($ConnectionTimeoutSeconds -gt 0) {
      [System.Threading.CancellationTokenSource]::new([timespan]::FromSeconds($ConnectionTimeoutSeconds))
    } else {
      $null
    }
    $DeadlineToken = if ($null -ne $DeadlineCts) { $DeadlineCts.Token } else { [System.Threading.CancellationToken]::None }
    $MaxRedirects = 50
    try {
      $CurrentUri = [uri]$Uri
      if ($CurrentUri.Scheme -cnotin 'http', 'https') {
        throw [ArgumentException]::new("Unsupported URI scheme '$($CurrentUri.Scheme)'.", 'Uri')
      }
      $InitialOrigin = Get-WebUriOrigin -Uri $CurrentUri
      $LeftInitialOrigin = $false
      $Cookies = [System.Net.CookieContainer]::new()
      $CurrentMethod = $Method
      $RedirectCount = 0

      while ($true) {
        $Hop = Invoke-WebManualRedirectHop -HttpClient $HttpClient -CurrentUri $CurrentUri -Method $CurrentMethod `
          -Headers $Headers -UserAgent $UserAgent -StripSensitiveHeaders:$LeftInitialOrigin -Cookies $Cookies -CancellationToken $DeadlineToken
        try {
          if ($null -ne $Hop.NextUri) {
            $RedirectCount++
            if ($RedirectCount -gt $MaxRedirects) {
              throw [InvalidOperationException]::new("Maximum automatic redirections ($MaxRedirects) exceeded for '$Uri'.")
            }
            if ((Get-WebUriOrigin -Uri $Hop.NextUri) -cne $InitialOrigin) {
              $LeftInitialOrigin = $true
            }
            if ([int]$Hop.Response.StatusCode -eq 303 -and $CurrentMethod -ne [System.Net.Http.HttpMethod]::Head) {
              $CurrentMethod = [System.Net.Http.HttpMethod]::Get
            }
            $CurrentUri = $Hop.NextUri
            continue
          }

          $null = $Hop.Response.EnsureSuccessStatusCode()
          $ResponseHeaders = [hashtable]::new([StringComparer]::OrdinalIgnoreCase)
          foreach ($Header in $Hop.Response.Headers) { $ResponseHeaders[$Header.Key] = @($Header.Value) }
          foreach ($Header in $Hop.Response.Content.Headers) { $ResponseHeaders[$Header.Key] = @($Header.Value) }
          $FinalUri = if ($null -ne $Hop.Response.RequestMessage -and $null -ne $Hop.Response.RequestMessage.RequestUri) {
            $Hop.Response.RequestMessage.RequestUri.AbsoluteUri
          } else {
            $CurrentUri.AbsoluteUri
          }
          return [pscustomobject]@{
            StatusCode   = [int]($Hop.Response.StatusCode)
            ReasonPhrase = $Hop.Response.ReasonPhrase
            RequestUri   = $FinalUri
            Headers      = $ResponseHeaders
          }
        } finally {
          $Hop.Response.Dispose()
          $Hop.Request.Dispose()
        }
      }
    } finally {
      if ($null -ne $DeadlineCts) { $DeadlineCts.Dispose() }
      $HttpClient.Dispose()
    }
  }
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
  .PARAMETER MaximumRedirection
    Maximum number of redirect hops allowed per input URI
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
    [int]$ConnectionTimeoutSeconds,

    [Parameter(HelpMessage = 'Maximum number of redirect hops allowed per input URI')]
    [ValidateRange(1, 50)]
    [int]$MaximumRedirection = 10
  )

  begin {
    $HttpClient = $null
    $HttpClient = Open-RedirectHttpClient
    $HttpClient.Timeout = [System.Threading.Timeout]::InfiniteTimeSpan
  }

  process {
    $CurrentUri = [uri]$Uri
    if ($CurrentUri.Scheme -cnotin 'http', 'https') {
      throw [ArgumentException]::new("Unsupported URI scheme '$($CurrentUri.Scheme)'.", 'Uri')
    }
    $DeadlineCts = if ($ConnectionTimeoutSeconds -gt 0) {
      [System.Threading.CancellationTokenSource]::new([timespan]::FromSeconds($ConnectionTimeoutSeconds))
    } else {
      $null
    }
    $DeadlineToken = if ($null -ne $DeadlineCts) { $DeadlineCts.Token } else { [System.Threading.CancellationToken]::None }
    $InitialOrigin = Get-WebUriOrigin -Uri $CurrentUri
    $LeftInitialOrigin = $false
    $Cookies = [System.Net.CookieContainer]::new()
    $CurrentMethod = $Method
    $HasRedirected = $false
    $RedirectCount = 0

    try {
      while ($true) {
        $Hop = Invoke-WebManualRedirectHop -HttpClient $HttpClient -CurrentUri $CurrentUri -Method $CurrentMethod `
          -Headers $Headers -UserAgent $UserAgent -StripSensitiveHeaders:$LeftInitialOrigin -Cookies $Cookies -CancellationToken $DeadlineToken
        $NextUri = $null
        $StatusCode = 0
        try {
          $NextUri = $Hop.NextUri
          $StatusCode = [int]$Hop.Response.StatusCode
        } finally {
          $Hop.Response.Dispose()
          $Hop.Request.Dispose()
        }

        if ($null -ne $NextUri) {
          $RedirectCount++
          if ($RedirectCount -gt $MaximumRedirection) {
            throw [InvalidOperationException]::new("Maximum redirections ($MaximumRedirection) exceeded for '$Uri'.")
          }
          if ((Get-WebUriOrigin -Uri $NextUri) -cne $InitialOrigin) {
            $LeftInitialOrigin = $true
          }
          if ($StatusCode -eq 303 -and $CurrentMethod -ne [System.Net.Http.HttpMethod]::Head) {
            $CurrentMethod = [System.Net.Http.HttpMethod]::Get
          }
          $ChangedUri = $NextUri.AbsoluteUri -cne $CurrentUri.AbsoluteUri
          $CurrentUri = $NextUri
          if ($ChangedUri) {
            $HasRedirected = $true
            Write-Output -InputObject $CurrentUri.AbsoluteUri
          }
        } else {
          # Return the original URI only if it did not redirect.
          if (-not $HasRedirected) { Write-Output -InputObject $CurrentUri.AbsoluteUri }
          break
        }
      }
    } finally {
      if ($null -ne $DeadlineCts) { $DeadlineCts.Dispose() }
    }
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
    if (Get-Command -Name 'Import-DumplingsManagedAssembly' -CommandType Function, Alias -ErrorAction Ignore) {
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

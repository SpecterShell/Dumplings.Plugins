. (Join-Path $PSScriptRoot '..\Support\TestBootstrap.ps1')

# SPDX-License-Identifier: Apache-2.0

BeforeAll {
  $Script:DumplingsModuleRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..'))
  if (-not (Get-Module -Name Web)) {
    Import-Module (Join-Path $Script:DumplingsModuleRoot 'Plugins\Network.Web\Libraries\Networking\Web.psm1') -Global -ErrorAction Stop
  }
}

Describe 'Get-EmbeddedLinks array contract' -Tag Unit {
  BeforeEach {
    Set-StrictMode -Version 3
  }

  It 'returns a single link as an array supporting Count, Where and indexing' {
    $Links = '<a href="/setup.exe" class="download">Download</a>' | Get-EmbeddedLinks

    ($Links -is [pscustomobject[]]) | Should -BeTrue
    $Links.Count | Should -Be 1
    $Links[0].href | Should -BeExactly '/setup.exe'
    $Links[0].class | Should -BeExactly 'download'
    $Links.Where({ $_.href.EndsWith('.exe') }, 'First')[0].href | Should -BeExactly '/setup.exe'
  }

  It 'returns an empty array when content contains no links' {
    $Links = '<p>No downloads</p>' | Get-EmbeddedLinks

    ($Links -is [pscustomobject[]]) | Should -BeTrue
    $Links.Count | Should -Be 0
    $Links.Where({ $_.href.EndsWith('.exe') }).Count | Should -Be 0
  }

  It 'collects links from every pipeline input in order without nesting arrays' {
    $Links = @(
      '<a href="/first.exe">First</a><a href="/second.zip">Second</a>'
      '<p>No links</p>'
      '<a href="/third.exe">Third</a>'
    ) | Get-EmbeddedLinks

    ($Links -is [pscustomobject[]]) | Should -BeTrue
    $Links.Count | Should -Be 3
    $Links[0].href | Should -BeExactly '/first.exe'
    $Links[1].href | Should -BeExactly '/second.zip'
    $Links[2].href | Should -BeExactly '/third.exe'
    $Selected = $Links | Where-Object { $_.href.EndsWith('.exe') } | Select-Object -ExpandProperty href
    $Selected.Count | Should -Be 2
    $Selected[1] | Should -BeExactly '/third.exe'
  }

  It 'returns an empty array for an empty input pipeline' {
    $Links = @() | Get-EmbeddedLinks

    ($Links -is [pscustomobject[]]) | Should -BeTrue
    $Links.Count | Should -Be 0
  }
}

Describe 'Get-RedirectedUrls resource ownership' -Tag Unit {
  BeforeEach {
    $ErrorActionPreference = 'Stop'
    $Client = [pscustomobject]@{
      Requests      = [Collections.Generic.List[Net.Http.HttpRequestMessage]]::new()
      Responses     = [Collections.Generic.List[Net.Http.HttpResponseMessage]]::new()
      Locations     = @('https://example.test/hop', 'https://example.test/download')
      FailOnRequest = 0
      Timeout       = [timespan]::Zero
      DisposeCount  = 0
    }
    $Client | Add-Member ScriptMethod Send {
      param($Request, $CompletionOption)
      if ($CompletionOption -ne [Net.Http.HttpCompletionOption]::ResponseHeadersRead) {
        throw 'Expected a headers-only request.'
      }
      $this.Requests.Add($Request)
      if ($this.Requests.Count -eq $this.FailOnRequest) {
        throw [Net.Http.HttpRequestException]::new('Simulated redirect request failure')
      }

      $Response = [Net.Http.HttpResponseMessage]::new()
      if ($this.Responses.Count -lt $this.Locations.Count) {
        $Response.StatusCode = [Net.HttpStatusCode]::Found
        $Response.Headers.Location = [uri]$this.Locations[$this.Responses.Count]
      }
      $this.Responses.Add($Response)
      return $Response
    }
    $Client | Add-Member ScriptMethod Dispose { $this.DisposeCount++ }
    Mock Open-RedirectHttpClient -ModuleName Web { $Client }
  }

  AfterEach {
    foreach ($Request in $Client.Requests) {
      $DisposeError = try { $Request.Method = [Net.Http.HttpMethod]::Get } catch { $_.Exception.InnerException }
      $DisposeError | Should -BeOfType ([ObjectDisposedException])
    }
    foreach ($Response in $Client.Responses) {
      $DisposeError = try { $Response.StatusCode = [Net.HttpStatusCode]::OK } catch { $_.Exception.InnerException }
      $DisposeError | Should -BeOfType ([ObjectDisposedException])
    }
    $Client.DisposeCount | Should -Be 1
  }

  It 'disposes every hop on normal completion and preserves redirect order' {
    $Urls = @(Get-RedirectedUrls 'https://example.test/start')
    ($Urls -join ',') | Should -BeExactly 'https://example.test/hop,https://example.test/download'
    $Client.Requests.Count | Should -Be 3
    $Client.Responses.Count | Should -Be 3
  }

  It 'returns the input URL when there is no redirect' {
    $Client.Locations = @()
    Get-RedirectedUrls 'https://example.test/start' | Should -BeExactly 'https://example.test/start'
    $Client.Requests.Count | Should -Be 1
    $Client.Responses.Count | Should -Be 1
  }

  It 'disposes the first hop and client when downstream stops the pipeline' {
    Get-RedirectedUrls 'https://example.test/start' | Select-Object -First 1 | Should -BeExactly 'https://example.test/hop'
    $Client.Requests.Count | Should -Be 1
    $Client.Responses.Count | Should -Be 1
  }

  It 'disposes the first hop and client through the first-URL wrapper' {
    Get-RedirectedUrl1st 'https://example.test/start' | Should -BeExactly 'https://example.test/hop'
    $Client.Requests.Count | Should -Be 1
    $Client.Responses.Count | Should -Be 1
  }

  It 'disposes the failed request and client when the next send throws' {
    $Client.FailOnRequest = 2
    { Get-RedirectedUrls 'https://example.test/start' } | Should -Throw '*Simulated redirect request failure*'
    $Client.Requests.Count | Should -Be 2
    $Client.Responses.Count | Should -Be 1
  }

  It 'disposes the first hop and client when a downstream command throws' {
    { Get-RedirectedUrls 'https://example.test/start' | ForEach-Object { throw 'Simulated downstream failure' } } | Should -Throw '*Simulated downstream failure*'
    $Client.Requests.Count | Should -Be 1
    $Client.Responses.Count | Should -Be 1
  }
}

Describe 'Get-RedirectedUrls and Get-WebResponseHeader redirect security, pooling, and cookie isolation' -Tag Unit {
  BeforeEach {
    $ErrorActionPreference = 'Stop'
  }

  It 'treats 201 Created with Location as terminal without sending a second request' {
    $Seen = [Collections.Generic.List[string]]::new()
    $Client = [pscustomobject]@{ DisposeCount = 0; Timeout = [timespan]::Zero }
    $Client | Add-Member ScriptMethod Send {
      param($Request, $CompletionOption)
      $Seen.Add($Request.RequestUri.AbsoluteUri)
      $Resp = [Net.Http.HttpResponseMessage]::new([Net.HttpStatusCode]::Created)
      $Resp.Headers.Location = [uri]'https://example.test/created-resource'
      return $Resp
    }
    $Client | Add-Member ScriptMethod Dispose { $this.DisposeCount++ }
    Mock Open-RedirectHttpClient -ModuleName Web { $Client }

    $Out = @(Get-RedirectedUrls 'https://example.test/start')
    $Out | Should -BeExactly @('https://example.test/start')
    $Seen.Count | Should -Be 1
    $Client.DisposeCount | Should -Be 1
  }

  It 'resolves relative Location headers and resets state cleanly across pipeline inputs' {
    $StepMap = @{
      'https://example.test/dir/start' = @{ Code = 302; Location = '../next/file.exe' }
      'https://example.test/next/file.exe' = @{ Code = 200; Location = $null }
      'https://other.test/a' = @{ Code = 301; Location = '/b' }
      'https://other.test/b' = @{ Code = 200; Location = $null }
    }
    $Client = [pscustomobject]@{ DisposeCount = 0; Timeout = [timespan]::Zero }
    $Client | Add-Member ScriptMethod Send {
      param($Request, $CompletionOption)
      $Spec = $StepMap[$Request.RequestUri.AbsoluteUri]
      $Resp = [Net.Http.HttpResponseMessage]::new([Net.HttpStatusCode]$Spec.Code)
      if ($Spec.Location) { $Resp.Headers.Location = [uri]::new($Spec.Location, [UriKind]::RelativeOrAbsolute) }
      return $Resp
    }
    $Client | Add-Member ScriptMethod Dispose { $this.DisposeCount++ }
    Mock Open-RedirectHttpClient -ModuleName Web { $Client }

    $Urls = @('https://example.test/dir/start', 'https://other.test/a' | Get-RedirectedUrls)
    $Urls | Should -BeExactly @('https://example.test/next/file.exe', 'https://other.test/b')
    $Client.DisposeCount | Should -Be 1
  }

  It 'enforces MaximumRedirection before emitting the rejected hop and rejects loops' {
    $Client = [pscustomobject]@{ DisposeCount = 0; HopIndex = 0; Timeout = [timespan]::Zero }
    $Client | Add-Member ScriptMethod Send {
      param($Request, $CompletionOption)
      $this.HopIndex++
      $Resp = [Net.Http.HttpResponseMessage]::new([Net.HttpStatusCode]::Found)
      $Resp.Headers.Location = [uri]"https://example.test/hop-$($this.HopIndex)"
      return $Resp
    }
    $Client | Add-Member ScriptMethod Dispose { $this.DisposeCount++ }
    Mock Open-RedirectHttpClient -ModuleName Web { $Client }

    $Emitted = [Collections.Generic.List[string]]::new()
    {
      Get-RedirectedUrls 'https://example.test/start' -MaximumRedirection 2 | ForEach-Object { $Emitted.Add($_) }
    } | Should -Throw '*Maximum redirections (2) exceeded*'
    @($Emitted) | Should -BeExactly @('https://example.test/hop-1', 'https://example.test/hop-2')

    # 2-hop cycle a -> b -> a must also terminate via MaximumRedirection
    $LoopClient = [pscustomobject]@{ DisposeCount = 0; Timeout = [timespan]::Zero }
    $LoopClient | Add-Member ScriptMethod Send {
      param($Request, $CompletionOption)
      $Resp = [Net.Http.HttpResponseMessage]::new([Net.HttpStatusCode]::Found)
      $Resp.Headers.Location = if ($Request.RequestUri.AbsolutePath -ceq '/a') { [uri]'https://example.test/b' } else { [uri]'https://example.test/a' }
      return $Resp
    }
    $LoopClient | Add-Member ScriptMethod Dispose { $this.DisposeCount++ }
    Mock Open-RedirectHttpClient -ModuleName Web { $LoopClient }

    { Get-RedirectedUrls 'https://example.test/a' -MaximumRedirection 3 | Out-Null } | Should -Throw '*Maximum redirections (3) exceeded*'

    # Cookie-free same-URI self-loop must also throw at MaximumRedirection instead of returning success
    $SelfLoopClient = [pscustomobject]@{ DisposeCount = 0; Timeout = [timespan]::Zero }
    $SelfLoopClient | Add-Member ScriptMethod Send {
      param($Request, $CompletionOption)
      $Resp = [Net.Http.HttpResponseMessage]::new([Net.HttpStatusCode]::Found)
      $Resp.Headers.Location = [uri]'https://example.test/self'
      return $Resp
    }
    $SelfLoopClient | Add-Member ScriptMethod Dispose { $this.DisposeCount++ }
    Mock Open-RedirectHttpClient -ModuleName Web { $SelfLoopClient }

    { Get-RedirectedUrls 'https://example.test/self' -MaximumRedirection 2 | Out-Null } | Should -Throw '*Maximum redirections (2) exceeded*'
  }

  It 'rejects non-http(s) schemes and HTTPS-to-HTTP downgrades including through Get-RedirectedUrl1st' {
    foreach ($Case in @(
        @{ Start = 'https://example.test/start'; Target = 'file:///etc/passwd'; Pattern = '*unsupported URI scheme*' }
        @{ Start = 'https://example.test/start'; Target = 'http://example.test/downgraded'; Pattern = '*HTTPS-to-HTTP*' }
      )) {
      $TargetUri = $Case.Target
      $Client = [pscustomobject]@{ DisposeCount = 0; Timeout = [timespan]::Zero }
      $Client | Add-Member ScriptMethod Send {
        param($Request, $CompletionOption)
        $Resp = [Net.Http.HttpResponseMessage]::new([Net.HttpStatusCode]::Found)
        $Resp.Headers.Location = [uri]$TargetUri
        return $Resp
      }
      $Client | Add-Member ScriptMethod Dispose { $this.DisposeCount++ }
      Mock Open-RedirectHttpClient -ModuleName Web { $Client }

      { Get-RedirectedUrl1st $Case.Start } | Should -Throw $Case.Pattern
    }
  }

  It 'permanently strips sensitive headers after leaving initial origin (including return-to-origin) without mutating caller Headers' {
    $Observed = [Collections.Generic.List[hashtable]]::new()
    $Route = @{
      'https://origin.test/1' = 'https://cdn.test/2'
      'https://cdn.test/2'    = 'https://origin.test/3'
      'https://origin.test/3' = $null
    }
    $Client = [pscustomobject]@{ DisposeCount = 0; Timeout = [timespan]::Zero }
    $Client | Add-Member ScriptMethod Send {
      param($Request, $CompletionOption)
      $Observed.Add(@{
          Uri     = $Request.RequestUri.AbsoluteUri
          Auth    = $Request.Headers.Contains('Authorization')
          Proxy   = $Request.Headers.Contains('Proxy-Authorization')
          Cookie  = $Request.Headers.Contains('Cookie')
          WwwAuth = $Request.Headers.Contains('WWW-Authenticate')
          Custom  = $Request.Headers.Contains('X-Custom')
        })
      $Next = $Route[$Request.RequestUri.AbsoluteUri]
      $Resp = [Net.Http.HttpResponseMessage]::new($(if ($Next) { [Net.HttpStatusCode]::Found } else { [Net.HttpStatusCode]::OK }))
      if ($Next) { $Resp.Headers.Location = [uri]$Next }
      return $Resp
    }
    $Client | Add-Member ScriptMethod Dispose { $this.DisposeCount++ }
    Mock Open-RedirectHttpClient -ModuleName Web { $Client }

    $CallerHeaders = @{
      Authorization         = 'Bearer secret-token'
      'Proxy-Authorization' = 'Basic proxy-cred'
      Cookie                = 'explicit=1'
      'WWW-Authenticate'    = 'Bearer realm="test"'
      'X-Custom'            = 'keep-me'
    }
    $Snapshot = $CallerHeaders.Clone()

    $Res = Get-WebResponseHeader -Uri 'https://origin.test/1' -Headers $CallerHeaders
    $Res.RequestUri | Should -BeExactly 'https://origin.test/3'
    $Observed.Count | Should -Be 3
    # Hop 1 (initial origin): all headers present
    $Observed[0].Auth | Should -BeTrue
    $Observed[0].Proxy | Should -BeTrue
    $Observed[0].Cookie | Should -BeTrue
    $Observed[0].WwwAuth | Should -BeTrue
    $Observed[0].Custom | Should -BeTrue
    # Hop 2 (cross-origin) & Hop 3 (returned to initial origin): all 4 sensitive headers permanently stripped; custom preserved
    foreach ($Idx in 1, 2) {
      $Observed[$Idx].Auth | Should -BeFalse
      $Observed[$Idx].Proxy | Should -BeFalse
      $Observed[$Idx].Cookie | Should -BeFalse
      $Observed[$Idx].WwwAuth | Should -BeFalse
      $Observed[$Idx].Custom | Should -BeTrue
    }
    # Caller dictionary untouched
    foreach ($Key in $Snapshot.Keys) {
      $CallerHeaders[$Key] | Should -BeExactly $Snapshot[$Key]
    }
  }

  It 'maintains per-call cookie continuity across hops while isolating cookies between separate calls' {
    $SentCookies = [Collections.Generic.List[string]]::new()
    $Client = [pscustomobject]@{ DisposeCount = 0; Timeout = [timespan]::Zero }
    $Client | Add-Member ScriptMethod Send {
      param($Request, $CompletionOption)
      $Vals = $null
      $CookieHeader = if ($Request.Headers.TryGetValues('Cookie', [ref]$Vals)) { ($Vals -join '; ') } else { '' }
      $SentCookies.Add("$($Request.RequestUri.AbsolutePath)|$CookieHeader")
      if ($Request.RequestUri.AbsolutePath -ceq '/login') {
        $Resp = [Net.Http.HttpResponseMessage]::new([Net.HttpStatusCode]::Found)
        $Resp.Headers.Location = [uri]'https://example.test/download'
        $null = $Resp.Headers.TryAddWithoutValidation('Set-Cookie', 'session=abc123; Path=/')
        return $Resp
      }
      return [Net.Http.HttpResponseMessage]::new([Net.HttpStatusCode]::OK)
    }
    $Client | Add-Member ScriptMethod Dispose { $this.DisposeCount++ }
    Mock Open-RedirectHttpClient -ModuleName Web { $Client }

    $null = Get-WebResponseHeader -Uri 'https://example.test/login'
    $null = Get-WebResponseHeader -Uri 'https://example.test/download'
    $SentCookies.Count | Should -Be 3
    $SentCookies[0] | Should -BeExactly '/login|'
    $SentCookies[1] | Should -BeLike '/download|*session=abc123*'
    # Second independent call must NOT inherit the cookie from call 1!
    $SentCookies[2] | Should -BeExactly '/download|'
  }

  It 'follows a same-URI Set-Cookie redirect to the final location and enforces a single deadline across redirects' {
    # 1. Same-URI redirect with Set-Cookie advances to the actual download URI
    $Client = [pscustomobject]@{ DisposeCount = 0; CallCount = 0; Timeout = [timespan]::Zero }
    $Client | Add-Member ScriptMethod Send {
      param($Request, $CompletionOption)
      $this.CallCount++
      $Vals = $null
      $HasCookie = $Request.Headers.TryGetValues('Cookie', [ref]$Vals) -and (($Vals -join '; ') -like '*gate=ok*')
      if (-not $HasCookie) {
        $Resp = [Net.Http.HttpResponseMessage]::new([Net.HttpStatusCode]::Found)
        $Resp.Headers.Location = [uri]'https://example.test/gate'
        $null = $Resp.Headers.TryAddWithoutValidation('Set-Cookie', 'gate=ok; Path=/')
        return $Resp
      }
      if ($Request.RequestUri.AbsolutePath -ceq '/gate') {
        $Resp = [Net.Http.HttpResponseMessage]::new([Net.HttpStatusCode]::Found)
        $Resp.Headers.Location = [uri]'https://example.test/final.exe'
        return $Resp
      }
      return [Net.Http.HttpResponseMessage]::new([Net.HttpStatusCode]::OK)
    }
    $Client | Add-Member ScriptMethod Dispose { $this.DisposeCount++ }
    Mock Open-RedirectHttpClient -ModuleName Web { $Client }

    $Urls = @(Get-RedirectedUrls 'https://example.test/gate')
    $Urls | Should -BeExactly @('https://example.test/final.exe')
    $Client.CallCount | Should -Be 3

    # 2. Single deadline CancellationToken spans all redirect hops in Get-WebResponseHeader
    $SlowClient = [pscustomobject]@{ DisposeCount = 0; Hop = 0; Timeout = [timespan]::Zero }
    $SlowClient | Add-Member ScriptMethod Send {
      param($Request, $CompletionOption, $Token)
      $this.Hop++
      $Token.WaitHandle.WaitOne(700) | Out-Null
      $Token.ThrowIfCancellationRequested()
      $Resp = [Net.Http.HttpResponseMessage]::new([Net.HttpStatusCode]::Found)
      $Resp.Headers.Location = [uri]"https://example.test/slow-$($this.Hop)"
      return $Resp
    }
    $SlowClient | Add-Member ScriptMethod Dispose { $this.DisposeCount++ }
    Mock Open-RedirectHttpClient -ModuleName Web { $SlowClient }

    { Get-WebResponseHeader -Uri 'https://example.test/slow-0' -ConnectionTimeoutSeconds 1 } | Should -Throw
    $SlowClient.Hop | Should -BeLessOrEqual 2
  }

  It 'reuses the pooled handler across calls and reads headers of a >1 MiB GET response without buffering the body' {
    $HttpMod = Join-Path $Script:DumplingsModuleRoot 'Plugins\Network.Http\Libraries\Networking\Http.psm1'
    Import-Module $HttpMod -Force
    $WebMod = Get-Module -Name Web
    $H1 = & $WebMod { Get-WebPooledHttpMessageHandler }
    $H2 = & $WebMod { Get-WebPooledHttpMessageHandler }
    [object]::ReferenceEquals($H1, $H2) | Should -BeTrue
    $H1 | Should -Not -BeNullOrEmpty

    # Start a local loopback HTTP listener returning a 2 MiB body to prove BufferResponseContent=$false + ResponseHeadersRead works end-to-end
    $Listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    $Listener.Start()
    $Port = ([Net.IPEndPoint]$Listener.LocalEndpoint).Port
    $ServerJob = Start-ThreadJob -ArgumentList $Listener -ScriptBlock {
      param($TcpListener)
      try {
        $Client = $TcpListener.AcceptTcpClient()
        try {
          $Stream = $Client.GetStream()
          $Buf = [byte[]]::new(4096)
          $null = $Stream.Read($Buf, 0, $Buf.Length)
          $PayloadSize = 2 * 1024 * 1024
          $HeaderBytes = [Text.Encoding]::ASCII.GetBytes(
            "HTTP/1.1 200 OK`r`nContent-Type: application/octet-stream`r`nContent-Length: $PayloadSize`r`nX-Probe: large-ok`r`nConnection: close`r`n`r`n"
          )
          $Stream.Write($HeaderBytes, 0, $HeaderBytes.Length)
          $Chunk = [byte[]]::new(65536)
          $Remaining = $PayloadSize
          while ($Remaining -gt 0) {
            $ToWrite = [Math]::Min($Chunk.Length, $Remaining)
            try { $Stream.Write($Chunk, 0, $ToWrite) } catch { break }
            $Remaining -= $ToWrite
          }
        } finally {
          $Client.Close()
        }
      } finally {
        $TcpListener.Stop()
      }
    }
    try {
      $HeaderResult = Get-WebResponseHeader -Uri "http://127.0.0.1:$Port/big.bin" -Method GET -ConnectionTimeoutSeconds 15
      $HeaderResult.StatusCode | Should -Be 200
      $HeaderResult.Headers['X-Probe'] | Should -Contain 'large-ok'
      $HeaderResult.Headers['Content-Length'] | Should -Contain ([string](2 * 1024 * 1024))
    } finally {
      try { $Listener.Stop() } catch { $null = $_ }
      $null = $ServerJob | Wait-Job -Timeout 5
      $ServerJob | Remove-Job -Force -ErrorAction SilentlyContinue
    }
  }
}

. (Join-Path $PSScriptRoot '..\Support\TestBootstrap.ps1')

# SPDX-License-Identifier: Apache-2.0

BeforeAll {
  $Script:DumplingsModuleRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..'))
  Import-Module (Join-Path $Script:DumplingsModuleRoot 'Plugins\Network.Web\Libraries\Networking\Web.psm1') -Force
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

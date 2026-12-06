# SPDX-License-Identifier: Apache-2.0

function ConvertFrom-ElectronBuilderUpdateFeed {
  <#
  .SYNOPSIS
    Convert electron-builder latest.yml content into update feed metadata
  .PARAMETER Content
    The already-fetched electron-builder latest.yml feed string
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Position = 0, ValueFromPipeline, ValueFromPipelineByPropertyName, Mandatory, HelpMessage = 'The already-fetched electron-builder latest.yml feed string')]
    [string]$Content
  )

  process {
    if (-not (Get-Command -Name 'ConvertFrom-Yaml' -ErrorAction 'SilentlyContinue')) {
      throw 'ConvertFrom-ElectronBuilderUpdateFeed requires ConvertFrom-Yaml to parse the provided feed content'
    }

    # Only parse the provided string. Some update endpoints need custom request
    # headers or query parameters, so fetching remains the caller's responsibility.
    $Feed = $Content | ConvertFrom-Yaml
    if ($null -eq $Feed) { throw 'The electron-builder update feed is empty or invalid' }

    $Files = @($Feed.files | ForEach-Object -Process {
        [pscustomobject]@{
          Url          = $_.url
          Sha512       = $_.sha512
          Size         = $_.size
          BlockMapSize = $_.blockMapSize
        }
      })

    [pscustomobject]@{
      Version           = $Feed.version
      Path              = $Feed.path
      Sha512            = $Feed.sha512
      Files             = $Files
      ReleaseDate       = $Feed.releaseDate
      StagingPercentage = $Feed.stagingPercentage
    }
  }
}

function ConvertFrom-ElectronBuilderLatestYaml {
  <#
  .SYNOPSIS
    Convert electron-builder latest.yml content into update feed metadata
  .PARAMETER Content
    The already-fetched electron-builder latest.yml feed string
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Position = 0, ValueFromPipeline, ValueFromPipelineByPropertyName, Mandatory, HelpMessage = 'The already-fetched electron-builder latest.yml feed string')]
    [string]$Content
  )

  process {
    ConvertFrom-ElectronBuilderUpdateFeed -Content $Content
  }
}

Export-ModuleMember -Function ConvertFrom-ElectronBuilderUpdateFeed, ConvertFrom-ElectronBuilderLatestYaml

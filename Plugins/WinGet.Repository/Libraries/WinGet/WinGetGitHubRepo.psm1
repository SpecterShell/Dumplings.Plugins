# Apply default function parameters
if ($DumplingsDefaultParameterValues) { $PSDefaultParameterValues = $DumplingsDefaultParameterValues }
# Force stop on error
$ErrorActionPreference = 'Stop'
# Force stop on undefined variables or properties
Set-StrictMode -Version 3

$Script:DumplingsPluginConfiguration = Import-PowerShellDataFile -LiteralPath (Join-Path $PSScriptRoot '../../Defaults.psd1')

function Get-WinGetGitHubPackagePath {
  <#
  .SYNOPSIS
    Get the relative path of a package, a version of the package, or a manifest of the version of the package
  .DESCRIPTION
    Get the relative path of
    - a package, or
    - a version, if the version parameter is provided, or
    - a version/installer manifest, if the version parameter is provided and the manifest type parameter is set to version/installer, or
    - a locale manifest, if the version parameter is provided, the manifest type parameter is set to locale, and the locale parameter is provided.
  .PARAMETER PackageIdentifier
    The identifier of the package
  .PARAMETER PackageVersion
    The version fo the package
  .PARAMETER ManifestType
    The type of the manifest
  .PARAMETER Locale
    The locale of the locale manifest
  .PARAMETER RootPath
    The path to the root folder of the manifests repository
  .EXAMPLE
    PS> Get-WinGetGitHubPackagePath -PackageIdentifier 'SpecterShell.Dumplings'

    s/SpecterShell/Dumplings
  .EXAMPLE
    PS> Get-WinGetGitHubPackagePath -PackageIdentifier 'SpecterShell.Dumplings' -PackageVersion '1.14.514'

    s/SpecterShell/Dumplings/1.14.514
  .EXAMPLE
    PS> Get-WinGetGitHubPackagePath -PackageIdentifier 'SpecterShell.Dumplings' -PackageVersion '1.14.514' -ManifestType 'installer'

    s/SpecterShell/Dumplings/1.14.514/SpecterShell.Dumplings.installer.yaml
  .EXAMPLE
    PS> Get-WinGetGitHubPackagePath -PackageIdentifier 'SpecterShell.Dumplings' -PackageVersion '1.14.514' -ManifestType 'locale' -Locale 'en-US'

    s/SpecterShell/Dumplings/1.14.514/SpecterShell.Dumplings.locale.en-US.yaml
  #>
  [OutputType([string])]
  param (
    [Parameter(Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The identifier of the package')]
    # TODO: Fetch validation pattern from schemas
    [ValidatePattern('^[^\.\s\\/:\*\?\"<>\|\x01-\x1f]{1,32}(\.[^\.\s\\/:\*\?\"<>\|\x01-\x1f]{1,32}){1,7}$')]
    [ValidateLength(0, 128)]
    [string]$PackageIdentifier,
    [Parameter(Position = 1, HelpMessage = 'The version of the package')]
    [ValidatePattern('^[^\\/:\*\?\"<>\|\x01-\x1f]+$')]
    [ValidateLength(0, 128)]
    [string]$PackageVersion,
    [Parameter(Position = 2, HelpMessage = 'The type of the manifest')]
    [ValidateScript({ $_ -in @('version', 'installer', 'locale') }, ErrorMessage = "ManifestType '{0}' must be one of: version, installer, locale.")]
    [ArgumentCompleter({
        param($commandName, $parameterName, $wordToComplete, $commandAst, $fakeBoundParameters)
        $Prefix = if ($null -eq $wordToComplete) { '' } else { $wordToComplete.Trim("'", '"') }
        $Types = [ordered]@{
          version   = 'Package version manifest (<id>.yaml)'
          installer = 'Installer manifest (<id>.installer.yaml)'
          locale    = 'Locale manifest (<id>.locale.<tag>.yaml)'
        }
        foreach ($Key in $Types.Keys) {
          if ([string]::IsNullOrEmpty($Prefix) -or $Key -like "$Prefix*") {
            [System.Management.Automation.CompletionResult]::new($Key, $Key, [System.Management.Automation.CompletionResultType]::ParameterValue, $Types[$Key])
          }
        }
      })]
    [string]$ManifestType,
    [Parameter(Position = 3, HelpMessage = 'The locale of the locale manifest')]
    [ValidatePattern('^([a-zA-Z]{2,3}|[iI]-[a-zA-Z]+|[xX]-[a-zA-Z]{1,8})(-[a-zA-Z]{1,8})*$')]
    [ValidateLength(0, 20)]
    [ArgumentCompleter({
        param($commandName, $parameterName, $wordToComplete, $commandAst, $fakeBoundParameters)
        $Prefix = if ($null -eq $wordToComplete) { '' } else { $wordToComplete.Trim("'", '"') }
        $Locales = [ordered]@{
          'en-US' = 'English (United States)'
          'zh-CN' = 'Chinese (Simplified, China)'
          'zh-TW' = 'Chinese (Traditional, Taiwan)'
          'ja-JP' = 'Japanese (Japan)'
          'ko-KR' = 'Korean (South Korea)'
          'de-DE' = 'German (Germany)'
          'fr-FR' = 'French (France)'
          'es-ES' = 'Spanish (Spain)'
          'pt-BR' = 'Portuguese (Brazil)'
          'ru-RU' = 'Russian (Russia)'
        }
        foreach ($Key in $Locales.Keys) {
          if ([string]::IsNullOrEmpty($Prefix) -or $Key -like "$Prefix*") {
            [System.Management.Automation.CompletionResult]::new($Key, $Key, [System.Management.Automation.CompletionResultType]::ParameterValue, $Locales[$Key])
          }
        }
      })]
    [string]$Locale,
    [Parameter(HelpMessage = 'The path to the root folder of the manifests repository')]
    [ValidateNotNull()]
    [string]$RootPath = ''
  )

  process {
    # s
    $Path = $RootPath ? "${RootPath}/$($PackageIdentifier.ToLower().Chars(0))" : $PackageIdentifier.ToLower().Chars(0)

    # s/SpecterShell/Dumplings
    $PackageIdentifier.Split('.').ForEach({ $Path = "${Path}/${_}" })

    # If the package version is provided, append it to the path
    # s/SpecterShell/Dumplings/1.14.514
    if ($PackageVersion) {
      $Path = "${Path}/${PackageVersion}"

      # If the manifest type is provided, append the manifest file name to the path
      if ($ManifestType) {
        switch ($ManifestType) {
          # s/SpecterShell/Dumplings/1.14.514/SpecterShell.Dumplings.yaml
          'version' { $Path = "${Path}/${PackageIdentifier}.yaml" }
          # s/SpecterShell/Dumplings/1.14.514/SpecterShell.Dumplings.installer.yaml
          'installer' { $Path = "${Path}/${PackageIdentifier}.installer.yaml" }
          # s/SpecterShell/Dumplings/1.14.514/SpecterShell.Dumplings.locale.en-US.yaml
          'locale' {
            if (-not $Locale) { throw 'Locale must be provided when manifest type is locale' }
            $Path = "${Path}/${PackageIdentifier}.locale.${Locale}.yaml"
          }
        }
      }
    }

    return $Path
  }
}

function Get-WinGetGitHubPackageVersion {
  <#
  .SYNOPSIS
    Get the available versions of a package from the remote repository
  .PARAMETER PackageIdentifier
    The identifier of the package
  .PARAMETER RepoOwner
    The owner of the repository
  .PARAMETER RepoName
    The name of the repository
  .PARAMETER RepoBranch
    The branch name of the repository
  .PARAMETER RootPath
    The path to the root folder of the manifests repository
  .PARAMETER AllowMissing
    Return no versions for HTTP 404. Authentication and transport failures still throw.
  #>
  [OutputType([string[]])]
  param (
    [Parameter(Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The identifier of the package')]
    [string]$PackageIdentifier,
    [Parameter(Mandatory, HelpMessage = 'The owner of the repository')]
    [string]$RepoOwner,
    [Parameter(Mandatory, HelpMessage = 'The name of the repository')]
    [string]$RepoName,
    [Parameter(Mandatory, HelpMessage = 'The branch name of the repository')]
    [string]$RepoBranch,
    [Parameter(Mandatory, HelpMessage = 'The path to the root folder of the manifests repository')]
    [string]$RootPath,
    [switch]$AllowMissing
  )

  process {
    $Prefix = Get-WinGetGitHubPackagePath -PackageIdentifier $PackageIdentifier -RootPath $RootPath

    # https://docs.github.com/rest/git/trees#get-a-tree
    try {
      $Response = Invoke-GitHubApi -Uri "https://api.github.com/repos/${RepoOwner}/${RepoName}/git/trees/${RepoBranch}:${Prefix}?recursive=true"
    } catch {
      # The GitHub proxy retains the original HTTP exception as its inner exception.
      # Only a confirmed missing path may activate the pending-package fallback.
      for ($Exception = $_.Exception; $Exception; $Exception = $Exception.InnerException) {
        $ResponseProperty = $Exception.PSObject.Properties['Response']
        $StatusProperty = $Exception.PSObject.Properties['StatusCode']
        $Status = if ($ResponseProperty -and $ResponseProperty.Value) { $ResponseProperty.Value.StatusCode } elseif ($StatusProperty) { $StatusProperty.Value }
        if ($AllowMissing -and $null -ne $Status -and [int]$Status -eq 404) { return }
      }
      throw
    }
    $Response.tree |
      ForEach-Object -Process { if ($_.type -eq 'blob' -and $_.path -match "^([^/]+)/$([regex]::Escape($PackageIdentifier))\.yaml$") { $Matches[1] } } |
      Sort-Object -Property { [WinGetVersion]$_ } -Stable
  }
}

function Get-WinGetGitHubManifests {
  <#
  .SYNOPSIS
    Get the available manifests of a package version from the remote repository
  .PARAMETER PackageIdentifier
    The identifier of the package
  .PARAMETER PackageVersion
    The version of the package
  .PARAMETER RepoOwner
    The owner of the repository
  .PARAMETER RepoName
    The name of the repository
  .PARAMETER RepoBranch
    The branch name of the repository
  .PARAMETER RootPath
    The path to the root folder of the manifests repository
  .PARAMETER Path
    The path to the folder containing the manifests
  #>
  [OutputType([pscustomobject[]])]
  param (
    [Parameter(Position = 0, Mandatory, HelpMessage = 'The identifier of the package')]
    [string]$PackageIdentifier,
    [Parameter(ParameterSetName = 'RootPath', Position = 1, Mandatory, HelpMessage = 'The version of the package')]
    [string]$PackageVersion,
    [Parameter(Mandatory, HelpMessage = 'The owner of the repository')]
    [string]$RepoOwner,
    [Parameter(Mandatory, HelpMessage = 'The name of the repository')]
    [string]$RepoName,
    [Parameter(Mandatory, HelpMessage = 'The branch name of the repository')]
    [string]$RepoBranch,
    [Parameter(ParameterSetName = 'RootPath', Mandatory, HelpMessage = 'The path to the root folder of the manifests repository')]
    [string]$RootPath,
    [Parameter(ParameterSetName = 'Path', Mandatory, HelpMessage = 'The path to the folder containing the manifests')]
    [string]$Path
  )

  process {
    $Prefix = $PSCmdlet.ParameterSetName -eq 'Path' ? $Path : (Get-WinGetGitHubPackagePath -PackageIdentifier $PackageIdentifier -PackageVersion $PackageVersion -RootPath $RootPath)

    <#
    # https://docs.github.com/rest/repos/contents#get-repository-content
    $Response = Invoke-GitHubApi -Uri "https://api.github.com/repos/${RepoOwner}/${RepoName}/${Prefix}?ref=${RepoBranch}"
    if ($Response -isnot [System.Collections.IEnumerable]) { throw "${Prefix} is not a directory" }
    $Response | Where-Object -FilterScript {
      $_.type -eq 'file' -and (
        $_.name -ceq "${PackageIdentifier}.yaml" -or
        $_.name -ceq "${PackageIdentifier}.installer.yaml" -or
        $_.name -clike "${PackageIdentifier}.locale.*.yaml"
      )
    }
    #>

    # https://docs.github.com/rest/git/trees#get-a-tree
    $Response = Invoke-GitHubApi -Uri "https://api.github.com/repos/${RepoOwner}/${RepoName}/git/trees/${RepoBranch}:${Prefix}"
    $Response.tree | Where-Object -FilterScript {
      $_.type -eq 'blob' -and (
        $_.path -ceq "${PackageIdentifier}.yaml" -or
        $_.path -ceq "${PackageIdentifier}.installer.yaml" -or
        $_.path -clike "${PackageIdentifier}.locale.*.yaml"
      )
    }
  }
}

function Read-WinGetGitHubManifestContent {
  <#
  .SYNOPSIS
    Read the content of a manifest file from the remote repository
  .PARAMETER Path
    The path to the manifest
  .PARAMETER RepoOwner
    The owner of the repository
  .PARAMETER RepoName
    The name of the repository
  .PARAMETER RepoBranch
    The branch name of the repository
  #>
  [OutputType([string])]
  param (
    [Parameter(ParameterSetName = 'Path', ValueFromPipeline, Mandatory, HelpMessage = 'The path to the manifest')]
    [string]$Path,
    [Parameter(ParameterSetName = 'Uri', ValueFromPipeline, ValueFromPipelineByPropertyName, DontShow, Mandatory, HelpMessage = 'The URI to the manifest')]
    [Alias('Url')]
    [string]$Uri,
    [Parameter(ParameterSetName = 'Path', Mandatory, HelpMessage = 'The owner of the repository')]
    [string]$RepoOwner,
    [Parameter(ParameterSetName = 'Path', Mandatory, HelpMessage = 'The name of the repository')]
    [string]$RepoName,
    [Parameter(ParameterSetName = 'Path', Mandatory, HelpMessage = 'The branch name of the repository')]
    [string]$RepoBranch
  )

  process {
    # https://docs.github.com/rest/repos/contents#get-repository-content
    $Response = $PSCmdlet.ParameterSetName -eq 'Uri' ? (Invoke-GitHubApi -Uri $Uri) : (Invoke-GitHubApi -Uri "https://api.github.com/repos/${RepoOwner}/${RepoName}/contents/${Path}?ref=${RepoBranch}")
    return $Response.content.Replace("`n", '') | ConvertFrom-Base64
  }
}

function Read-WinGetGitHubManifests {
  <#
  .SYNOPSIS
    Read the manifests for a package from the remote repository
  .DESCRIPTION
    Read the installer, locale and version manifests for a package from the remote repository using the provided package identifier.
  .PARAMETER PackageIdentifier
    The package identifier of the manifest
  .PARAMETER PackageVersion
    The version of the package
  .PARAMETER RepoOwner
    The owner of the repository
  .PARAMETER RepoName
    The name of the repository
  .PARAMETER RepoBranch
    The branch name of the repository
  .PARAMETER RootPath
    The path to the root folder of the manifests repository
  .PARAMETER Path
    The path to the folder containing the manifests
  #>
  [OutputType([System.Collections.Specialized.OrderedDictionary])]
  param (
    [Parameter(Position = 0, Mandatory, HelpMessage = 'The package identifier of the manifest')]
    [string]$PackageIdentifier,
    [Parameter(ParameterSetName = 'RootPath', Position = 1, Mandatory, HelpMessage = 'The version of the package')]
    [string]$PackageVersion,
    [Parameter(Mandatory, HelpMessage = 'The owner of the repository')]
    [string]$RepoOwner,
    [Parameter(Mandatory, HelpMessage = 'The name of the repository')]
    [string]$RepoName,
    [Parameter(Mandatory, HelpMessage = 'The branch name of the repository')]
    [string]$RepoBranch,
    [Parameter(ParameterSetName = 'RootPath', Mandatory, HelpMessage = 'The path to the root folder of the manifests repository')]
    [string]$RootPath,
    [Parameter(ParameterSetName = 'Path', Mandatory, HelpMessage = 'The path to the folder containing the manifests')]
    [string]$Path
  )

  $Prefix = $PSCmdlet.ParameterSetName -eq 'Path' ? $Path : (Get-WinGetGitHubPackagePath -PackageIdentifier $PackageIdentifier -PackageVersion $PackageVersion -RootPath $RootPath)

  $Response = Invoke-GitHubApi -Uri 'https://api.github.com/graphql' -Method Post -Body @{
    query = @"
{
  repository(owner: "${RepoOwner}", name: "${RepoName}") {
    object(expression: "${RepoBranch}:${Prefix}") {
      ... on Tree {
        entries {
          name
          type
          object {
            ... on Blob {
              text
            }
          }
        }
      }
    }
  }
}
"@
  }

  $ManifestItems = $Response.data.repository.object.entries.Where({ $_.type -eq 'blob' })

  # Process mandatory version manifest. The number of version manifests must be exactly one.
  $VersionManifestItem = $ManifestItems.Where({ $_.name -ceq "${PackageIdentifier}.yaml" })
  if ($VersionManifestItem.Count -gt 1) { throw "Multiple version manifests found for package '$PackageIdentifier'. Please ensure there is only one version manifest." }
  elseif ($VersionManifestItem.Count -eq 0) { throw "No version manifest found for package '$PackageIdentifier'. Please ensure the version manifest exists." }
  else { $VersionManifestContent = $VersionManifestItem[0].object.text }

  # Process optional installer manifest. The number of installer manifests must be zero or one.
  $InstallerManifestContent = $null
  $InstallerManifestItem = $ManifestItems.Where({ $_.name -ceq "${PackageIdentifier}.installer.yaml" })
  if ($InstallerManifestItem.Count -gt 1) { throw "Multiple installer manifests found for package '$PackageIdentifier'. Please ensure there is only one installer manifest." }
  elseif ($InstallerManifestItem.Count -eq 1) { $InstallerManifestContent = $InstallerManifestItem[0].object.text }

  # Process optional locale manifests. The number of locale manifests can be zero or more.
  $LocaleManifestContent = [ordered]@{}
  $ManifestItems | ForEach-Object -Process {
    if ($_.name -match "^$([regex]::Escape($PackageIdentifier))\.locale\.(.+)\.yaml$") {
      $LocaleManifestContent[$Matches[1]] = $_.object.text
    }
  }

  return [ordered]@{
    Version   = $VersionManifestContent
    Installer = $InstallerManifestContent
    Locale    = $LocaleManifestContent
  }
}

function Get-WinGetGitHubBranch {
  <#
  .SYNOPSIS
    Get the branch of a GitHub repository
  .PARAMETER RepoOwner
    The owner of the repository
  .PARAMETER RepoName
    The name of the repository
  .PARAMETER RepoBranch
    The branch name of the repository
  .PARAMETER RepoRef
    The reference of the repository. Format: "ref/heads/branch" or "ref/tags/tag"
  #>
  [OutputType([pscustomobject[]])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The owner of the repository')]
    [string]$RepoOwner,
    [Parameter(Mandatory, HelpMessage = 'The name of the repository')]
    [string]$RepoName,
    [Parameter(ParameterSetName = 'Branch', Mandatory, HelpMessage = 'The branch name of the repository')]
    [string]$RepoBranch,
    [Parameter(ParameterSetName = 'Ref', Mandatory, HelpMessage = 'The reference of the repository. Format: "ref/heads/branch" or "ref/tags/tag"')]
    [string]$RepoRef
  )

  # Get the branches of the repository
  $Response = Invoke-GitHubApi -Uri "https://api.github.com/repos/${RepoOwner}/${RepoName}/git/$($PSCmdlet.ParameterSetName -eq 'Ref' ? $RepoRef : "ref/heads/${RepoBranch}")"

  return $Response
}

function Get-WinGetGitHubComparison {
  <#
  .SYNOPSIS
    Compare two Git references through the GitHub compare API.
  .DESCRIPTION
    Returns the commit and file delta from Base to Head. A ref may be qualified
    with an owner (for example, "fork-owner:feature-branch") when comparing a
    branch from a fork against the upstream repository.
  .PARAMETER Base
    Base branch, tag, commit SHA, or owner-qualified Git reference.
  .PARAMETER Head
    Head branch, tag, commit SHA, or owner-qualified Git reference.
  .PARAMETER RepoOwner
    Owner of the repository whose fork network contains both references.
  .PARAMETER RepoName
    Name of the repository whose fork network contains both references.
  .OUTPUTS
    The GitHub comparison response, including status, ahead_by, and files.
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The base Git reference')]
    [ValidateNotNullOrWhiteSpace()]
    [string]$Base,
    [Parameter(Mandatory, HelpMessage = 'The head Git reference')]
    [ValidateNotNullOrWhiteSpace()]
    [string]$Head,
    [Parameter(Mandatory, HelpMessage = 'The owner of the repository')]
    [ValidateNotNullOrWhiteSpace()]
    [string]$RepoOwner,
    [Parameter(Mandatory, HelpMessage = 'The name of the repository')]
    [ValidateNotNullOrWhiteSpace()]
    [string]$RepoName
  )

  # Encode each ref independently so the three-dot comparison delimiter remains
  # part of the endpoint while slashes and owner qualifiers stay unambiguous.
  $BaseReference = [Uri]::EscapeDataString($Base)
  $HeadReference = [Uri]::EscapeDataString($Head)
  return (Invoke-GitHubApi -Uri "https://api.github.com/repos/${RepoOwner}/${RepoName}/compare/${BaseReference}...${HeadReference}")
}

function New-WinGetGitHubBranch {
  <#
  .SYNOPSIS
    Create a new branch in a GitHub repository
  .PARAMETER Name
    The name of the new branch to create
  .PARAMETER RepoOwner
    The owner of the repository
  .PARAMETER RepoName
    The name of the repository
  .PARAMETER RepoBranch
    The source branch of the repository from which the new branch will be created
  .PARAMETER RepoRef
    The reference of the source branch from which the new branch will be created. Format: "refs/heads/branch" or "refs/tags/tag"
  .PARAMETER SourceSha
    Optional immutable source commit captured when reading reference manifests.
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Position = 0, Mandatory, HelpMessage = 'The name of the new branch to create')]
    [string]$Name,
    [Parameter(Mandatory, HelpMessage = 'The owner of the repository')]
    [string]$RepoOwner,
    [Parameter(Mandatory, HelpMessage = 'The name of the repository')]
    [string]$RepoName,
    [Parameter(ParameterSetName = 'Branch', Mandatory, HelpMessage = 'The source branch of the repository from which the new branch will be created')]
    [string]$RepoBranch,
    [Parameter(ParameterSetName = 'Ref', Mandatory, HelpMessage = 'The reference of the source branch from which the new branch will be created. Format: "refs/heads/branch" or "refs/tags/tag"')]
    [string]$RepoRef,
    [ValidatePattern('^(?:[a-fA-F0-9]{40}|[a-fA-F0-9]{64})$')][string]$SourceSha
  )

  # Get the reference of the source branch
  if (-not $SourceSha) {
    $SourceBranch = Get-WinGetGitHubBranch -RepoOwner $RepoOwner -RepoName $RepoName -RepoBranch $RepoBranch
    $SourceSha = $SourceBranch.object.sha
  }

  # Create the new branch
  $Response = Invoke-GitHubApi -Uri "https://api.github.com/repos/${RepoOwner}/${RepoName}/git/refs" -Method Post -Body @{
    ref = $PSCmdlet.ParameterSetName -eq 'Ref' ? $RepoRef : "refs/heads/${Name}"
    sha = $SourceSha
  }

  return $Response
}

function Remove-WinGetGitHubBranch {
  <#
  .SYNOPSIS
    Delete a branch reference from a GitHub repository.
  .PARAMETER Name
    Branch name to delete.
  .PARAMETER RepoOwner
    Owner of the repository.
  .PARAMETER RepoName
    Name of the repository.
  #>
  [CmdletBinding(SupportsShouldProcess)]
  param (
    [Parameter(Position = 0, Mandatory, HelpMessage = 'The branch name to delete')]
    [ValidateNotNullOrWhiteSpace()]
    [string]$Name,
    [Parameter(Mandatory, HelpMessage = 'The owner of the repository')]
    [ValidateNotNullOrWhiteSpace()]
    [string]$RepoOwner,
    [Parameter(Mandatory, HelpMessage = 'The name of the repository')]
    [ValidateNotNullOrWhiteSpace()]
    [string]$RepoName
  )

  $EncodedName = [Uri]::EscapeDataString($Name)
  if ($PSCmdlet.ShouldProcess("${RepoOwner}/${RepoName}:refs/heads/${Name}", 'Delete GitHub branch')) {
    return (Invoke-GitHubApi -Uri "https://api.github.com/repos/${RepoOwner}/${RepoName}/git/refs/heads/${EncodedName}" -Method Delete)
  }
}

function Assert-WinGetGitHubGraphQLCommit {
  <#
  .SYNOPSIS
    Surface GraphQL errors and return the created commit OID
  .DESCRIPTION
    GitHub GraphQL reports failures as HTTP 200 responses with an errors
    collection and a null payload instead of a failing status code. Reading
    the commit OID without checking would silently treat a rejected commit as
    created, leaving the branch unchanged.
  .PARAMETER Response
    The GraphQL response returned by Invoke-GitHubApi
  .PARAMETER Operation
    The operation description used in error messages
  .OUTPUTS
    The OID of the created commit.
  #>
  [OutputType([string])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The GraphQL response returned by Invoke-GitHubApi')]
    $Response,
    [Parameter(Mandatory, HelpMessage = 'The operation description used in error messages')]
    [string]$Operation
  )

  $ErrorsProperty = $Response.PSObject.Properties['errors']
  if ($null -ne $ErrorsProperty -and @($ErrorsProperty.Value).Count -gt 0) {
    $Messages = @($ErrorsProperty.Value | ForEach-Object -Process { [string]$_.message })
    throw "GitHub GraphQL rejected ${Operation}: $($Messages -join '; ')"
  }

  $CommitOid = [string]$Response.data.createCommitOnBranch.commit.oid
  if ([string]::IsNullOrWhiteSpace($CommitOid)) { throw "GitHub GraphQL did not return a commit for ${Operation}." }
  return $CommitOid
}

function Invoke-WinGetGitHubCommitMutation {
  <#
  .SYNOPSIS
    Create one commit on a GitHub branch with optimistic-head reconciliation.
  .DESCRIPTION
    GitHub's createCommitOnBranch mutation is not idempotent. An HTTP client
    retry can replay a mutation that GitHub already accepted, causing the
    second request to fail because expectedHeadOid now points at the parent of
    the newly created commit. This helper disables implicit HTTP retries and
    explicitly reconciles the branch after an ambiguous failure.

    If the branch advanced to a commit with the requested message and attempted
    head as its sole parent, the first mutation succeeded and that commit OID is
    returned. Otherwise, the mutation is retried against the observed branch
    head. This is safe for Dumplings' task-specific submission branches and
    avoids both duplicate commits and stale-head failures.
  .PARAMETER RepoOwner
    The owner of the repository containing the branch.
  .PARAMETER RepoName
    The name of the repository containing the branch.
  .PARAMETER RepoBranch
    The branch to update.
  .PARAMETER ExpectedHeadOid
    The branch head expected by the first mutation attempt.
  .PARAMETER CommitMessage
    The commit headline. It is also used to identify a mutation that succeeded
    before its response was lost.
  .PARAMETER FileChanges
    GraphQL fileChanges input containing additions and/or deletions.
  .PARAMETER Operation
    Human-readable operation description used in diagnostics.
  .PARAMETER MaximumAttempts
    Maximum number of explicit mutation attempts.
  .PARAMETER RequireUnchangedHead
    Reject an unrelated branch advance instead of replaying changes onto it. Used for existing PR branches.
  .OUTPUTS
    The OID of the created or reconciled commit.
  #>
  [OutputType([string])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The owner of the repository')]
    [ValidateNotNullOrWhiteSpace()]
    [string]$RepoOwner,
    [Parameter(Mandatory, HelpMessage = 'The name of the repository')]
    [ValidateNotNullOrWhiteSpace()]
    [string]$RepoName,
    [Parameter(Mandatory, HelpMessage = 'The branch to update')]
    [ValidateNotNullOrWhiteSpace()]
    [string]$RepoBranch,
    [Parameter(Mandatory, HelpMessage = 'The expected branch head OID')]
    [ValidateNotNullOrWhiteSpace()]
    [string]$ExpectedHeadOid,
    [Parameter(Mandatory, HelpMessage = 'The commit headline')]
    [ValidateNotNullOrWhiteSpace()]
    [string]$CommitMessage,
    [Parameter(Mandatory, HelpMessage = 'The GraphQL fileChanges input')]
    [System.Collections.IDictionary]$FileChanges,
    [Parameter(Mandatory, HelpMessage = 'The operation description used in diagnostics')]
    [ValidateNotNullOrWhiteSpace()]
    [string]$Operation,
    [Parameter(HelpMessage = 'The maximum number of explicit mutation attempts')]
    [ValidateRange(1, 10)]
    [int]$MaximumAttempts = $Script:DumplingsPluginConfiguration.MaximumAttempts,
    [switch]$RequireUnchangedHead
  )

  $Mutation = @'
mutation CreateCommitOnBranch($input: CreateCommitOnBranchInput!) {
  createCommitOnBranch(input: $input) {
    commit {
      oid
    }
  }
}
'@
  $AttemptHeadOid = $ExpectedHeadOid

  foreach ($Attempt in 1..$MaximumAttempts) {
    try {
      # Never let Invoke-RestMethod replay this non-idempotent mutation. Any
      # retry must first inspect the branch to determine whether GitHub applied
      # the preceding request.
      $Response = Invoke-GitHubApi -Uri 'https://api.github.com/graphql' -Method Post -MaximumRetryCount 0 -Body @{
        query     = $Mutation
        variables = @{
          input = @{
            branch          = @{
              repositoryNameWithOwner = "${RepoOwner}/${RepoName}"
              branchName              = $RepoBranch
            }
            message         = @{ headline = $CommitMessage }
            fileChanges     = $FileChanges
            expectedHeadOid = $AttemptHeadOid
          }
        }
      }
      return Assert-WinGetGitHubGraphQLCommit -Response $Response -Operation $Operation
    } catch {
      $MutationError = $_
      $FailureKind = Get-PullRequestFailureKind $MutationError
      if ($FailureKind -in 'RateLimited', 'PermissionDenied') {
        throw $MutationError.Exception
      }
    }

    try {
      # A failed client request can still have committed server-side. Read the
      # authoritative branch head before deciding whether another POST is safe.
      $CurrentHeadOid = [string](Get-WinGetGitHubBranch -RepoOwner $RepoOwner -RepoName $RepoName -RepoBranch $RepoBranch).object.sha
      if ([string]::IsNullOrWhiteSpace($CurrentHeadOid)) {
        throw "GitHub did not return the current head of ${RepoOwner}/${RepoName}:${RepoBranch}."
      }

      if ($CurrentHeadOid -cne $AttemptHeadOid) {
        $EncodedHeadOid = [Uri]::EscapeDataString($CurrentHeadOid)
        $CurrentCommit = Invoke-GitHubApi -Uri "https://api.github.com/repos/${RepoOwner}/${RepoName}/git/commits/${EncodedHeadOid}" -MaximumRetryCount 0
        $Parents = @($CurrentCommit.parents)
        $IsRecoveredCommit = $Parents.Count -eq 1 -and
        [string]$Parents[0].sha -ceq $AttemptHeadOid -and
        [string]$CurrentCommit.message -ceq $CommitMessage

        if ($IsRecoveredCommit) {
          Write-Verbose "Recovered ${Operation} at ${CurrentHeadOid}; GitHub advanced the branch before the mutation response was received."
          return $CurrentHeadOid
        }

        if ($RequireUnchangedHead) {
          throw 'The referenced pull-request branch advanced. Refusing to overwrite concurrent changes; rerun against its new head.'
        }

        # Another operation advanced this task branch. Preserve that work and
        # retry the requested file changes against the actual current head.
        $AttemptHeadOid = $CurrentHeadOid
      }
    } catch {
      $ReconKind = Get-PullRequestFailureKind $_
      if ($ReconKind -in 'RateLimited', 'PermissionDenied') {
        throw $_.Exception
      }
      throw [System.InvalidOperationException]::new("Failed to reconcile ${Operation} after an ambiguous GitHub response. Mutation error: $MutationError Reconciliation error: $_", $_.Exception)
    }

    if ($Attempt -eq $MaximumAttempts) {
      throw "Failed to create ${Operation} after ${MaximumAttempts} attempts: $MutationError"
    }

    Start-Sleep -Seconds 1
  }
}

function ConvertTo-WinGetGitHubManifestFileAddition {
  <#
  .SYNOPSIS
    Build deterministic GraphQL file additions from a raw manifest bundle.
  .PARAMETER Manifest
    Bundle containing Version, Installer, and locale YAML strings.
  .PARAMETER PackageIdentifier
    Identifier used for physical manifest filenames.
  .PARAMETER Prefix
    Repository-relative version directory, without a trailing slash.
  .OUTPUTS
    File additions with repository paths and base64-encoded UTF-8, LF-normalized content.
  #>
  param (
    [Parameter(Mandatory)][System.Collections.IDictionary]$Manifest,
    [Parameter(Mandatory)][string]$PackageIdentifier,
    [Parameter(Mandatory)][string]$Prefix
  )

  $Manifests = [ordered]@{}
  if (-not $Manifest['Version']) { throw 'The version manifest is null or empty.' }
  $Manifests["${PackageIdentifier}.yaml"] = $Manifest['Version']
  if ($Manifest['Installer']) { $Manifests["${PackageIdentifier}.installer.yaml"] = $Manifest['Installer'] }
  if ($Manifest['Locale']) {
    foreach ($Entry in $Manifest['Locale'].GetEnumerator()) { $Manifests["${PackageIdentifier}.locale.$($Entry.Key).yaml"] = $Entry.Value }
  }
  foreach ($Entry in $Manifests.GetEnumerator()) {
    [ordered]@{
      path     = "${Prefix}/$($Entry.Key)"
      contents = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($Entry.Value.ReplaceLineEndings("`n")))
    }
  }
}

function Add-WinGetGitHubManifests {
  <#
  .SYNOPSIS
    Add a package version to the remote repository
  .DESCRIPTION
    Add a package version to the remote repository using GitHub GraphQL API CreateCommitOnBranch mutation.
  .PARAMETER PackageIdentifier
    The package identifier of the manifest
  .PARAMETER PackageVersion
    The version of the package
  .PARAMETER RepoOwner
    The owner of the repository
  .PARAMETER RepoName
    The name of the repository
  .PARAMETER RepoBranch
    The branch name of the repository
  .PARAMETER RepoSha
    The SHA of the commit to create the new commit from
  .PARAMETER RootPath
    The path to the root folder of the manifests repository
  .PARAMETER Path
    The path to the folder containing the manifests
  .PARAMETER Manifest
    The manifest(s) to add
  .PARAMETER CommitMessage
    The message of the commit
  .PARAMETER RemovePath
    Exact manifest paths under this package to delete in the same atomic commit.
  .PARAMETER RequireUnchangedHead
    Do not replay changes after an unrelated branch advance.
  .OUTPUTS
    The SHA of the commit created in the remote repository.
  #>
  [OutputType([string])]
  [CmdletBinding(DefaultParameterSetName = 'RootPath')]
  param (
    [Parameter(Position = 0, Mandatory, HelpMessage = 'The package identifier of the manifest')]
    [string]$PackageIdentifier,
    [Parameter(ParameterSetName = 'RootPath', Position = 1, Mandatory, HelpMessage = 'The version of the package')]
    [string]$PackageVersion,
    [Parameter(Mandatory, HelpMessage = 'The owner of the repository')]
    [string]$RepoOwner,
    [Parameter(Mandatory, HelpMessage = 'The name of the repository')]
    [string]$RepoName,
    [Parameter(Mandatory, HelpMessage = 'The branch name of the repository')]
    [string]$RepoBranch,
    [Parameter(HelpMessage = 'The SHA of the commit to create the new commit from')]
    [string]$RepoSha = (Get-WinGetGitHubBranch -RepoOwner $RepoOwner -RepoName $RepoName -RepoBranch $RepoBranch).object.sha,
    [Parameter(ParameterSetName = 'RootPath', Mandatory, HelpMessage = 'The path to the root folder of the manifests repository')]
    [string]$RootPath,
    [Parameter(ParameterSetName = 'Path', Mandatory, HelpMessage = 'The path to the folder containing the manifests')]
    [string]$Path,
    [Parameter(ValueFromPipeline, Mandatory, HelpMessage = 'The manifest(s) to add')]
    [System.Collections.IDictionary[]]$Manifest,
    [Parameter(Mandatory, HelpMessage = 'The message of the commit')]
    [ValidateNotNullOrWhiteSpace()]
    [string]$CommitMessage,
    [Parameter(ParameterSetName = 'RootPath')]
    [string[]]$RemovePath = @(),
    [switch]$RequireUnchangedHead
  )

  process {
    $Prefix = $PSCmdlet.ParameterSetName -eq 'Path' ? $Path : (Get-WinGetGitHubPackagePath -PackageIdentifier $PackageIdentifier -PackageVersion $PackageVersion -RootPath $RootPath)

    if ($Manifest.Count -ne 1) { throw 'One raw manifest bundle is required per commit.' }
    $Additions = @(ConvertTo-WinGetGitHubManifestFileAddition -Manifest $Manifest[0] -PackageIdentifier $PackageIdentifier -Prefix $Prefix)
    $FileChanges = [ordered]@{ additions = $Additions }
    if ($RemovePath.Count) {
      $PackagePrefix = (Get-WinGetGitHubPackagePath -PackageIdentifier $PackageIdentifier -RootPath $RootPath) + '/'
      $Deletions = [Collections.Generic.List[System.Collections.IDictionary]]::new()
      foreach ($Deletion in @($RemovePath | Select-Object -Unique)) {
        if (-not $Deletion.StartsWith($PackagePrefix, [StringComparison]::Ordinal) -or $Deletion.Split('/') -contains '..' -or $Deletion.Split('/') -contains '.' -or -not $Deletion.EndsWith('.yaml', [StringComparison]::Ordinal)) {
          throw "Refusing to delete a path outside the package's manifest files: $Deletion"
        }
        if ($Deletion -cin $Additions.path) { throw "A manifest cannot be added and deleted in the same commit: $Deletion" }
        $Deletions.Add([ordered]@{ path = $Deletion })
      }
      $FileChanges.deletions = $Deletions.ToArray()
    }

    return Invoke-WinGetGitHubCommitMutation `
      -RepoOwner $RepoOwner `
      -RepoName $RepoName `
      -RepoBranch $RepoBranch `
      -ExpectedHeadOid $RepoSha `
      -CommitMessage $CommitMessage `
      -FileChanges $FileChanges `
      -RequireUnchangedHead:$RequireUnchangedHead `
      -Operation "the manifest commit for ${RepoOwner}/${RepoName}:${RepoBranch}"
  }
}

function Remove-WinGetGitHubManifests {
  <#
  .SYNOPSIS
    Remove a package version from the remote repository
  .DESCRIPTION
    Remove a package version from the remote repository using GitHub GraphQL API CreateCommitOnBranch mutation.
  .PARAMETER PackageIdentifier
    The package identifier of the manifest
  .PARAMETER PackageVersion
    The version of the package
  .PARAMETER RepoOwner
    The owner of the repository
  .PARAMETER RepoName
    The name of the repository
  .PARAMETER RepoBranch
    The branch name of the repository
  .PARAMETER RepoSha
    The SHA of the commit to create the new commit from
  .PARAMETER RootPath
    The path to the root folder of the manifests repository
  .PARAMETER Path
    The path to the folder containing the manifests
  .PARAMETER CommitMessage
    The message of the commit
  .OUTPUTS
    The SHA of the commit created in the remote repository.
  #>
  [OutputType([string])]
  [CmdletBinding(DefaultParameterSetName = 'RootPath')]
  param (
    [Parameter(Position = 0, Mandatory, HelpMessage = 'The package identifier of the manifest')]
    [string]$PackageIdentifier,
    [Parameter(ParameterSetName = 'RootPath', Position = 1, Mandatory, HelpMessage = 'The version of the package')]
    [string]$PackageVersion,
    [Parameter(Mandatory, HelpMessage = 'The owner of the repository')]
    [string]$RepoOwner,
    [Parameter(Mandatory, HelpMessage = 'The name of the repository')]
    [string]$RepoName,
    [Parameter(Mandatory, HelpMessage = 'The branch name of the repository')]
    [string]$RepoBranch,
    [Parameter(HelpMessage = 'The SHA of the commit to create the new commit from')]
    [string]$RepoSha = (Get-WinGetGitHubBranch -RepoOwner $RepoOwner -RepoName $RepoName -RepoBranch $RepoBranch).object.sha,
    [Parameter(ParameterSetName = 'RootPath', Mandatory, HelpMessage = 'The path to the root folder of the manifests repository')]
    [string]$RootPath,
    [Parameter(ParameterSetName = 'Path', Mandatory, HelpMessage = 'The path to the folder containing the manifests')]
    [string]$Path,
    [Parameter(Mandatory, HelpMessage = 'The message of the commit')]
    [string]$CommitMessage
  )

  process {
    $Prefix = $PSCmdlet.ParameterSetName -eq 'Path' ? $Path : (Get-WinGetGitHubPackagePath -PackageIdentifier $PackageIdentifier -PackageVersion $PackageVersion -RootPath $RootPath)
    # Suppress the Boolean results so the function outputs only the commit OID.
    $null = $PSBoundParameters.Remove('RepoSha'); $null = $PSBoundParameters.Remove('CommitMessage')
    $Manifests = Get-WinGetGitHubManifests @PSBoundParameters

    $Deletions = [System.Collections.Generic.List[System.Collections.IDictionary]]::new()
    foreach ($ManifestEntry in $Manifests) {
      $Deletions.Add([ordered]@{ path = "${Prefix}/$($ManifestEntry.path)" })
    }

    return Invoke-WinGetGitHubCommitMutation `
      -RepoOwner $RepoOwner `
      -RepoName $RepoName `
      -RepoBranch $RepoBranch `
      -ExpectedHeadOid $RepoSha `
      -CommitMessage $CommitMessage `
      -FileChanges ([ordered]@{ deletions = $Deletions.ToArray() }) `
      -Operation "the manifest removal commit for ${RepoOwner}/${RepoName}:${RepoBranch}"
  }
}

function Get-PullRequestFailureKind {
  param ([System.Management.Automation.ErrorRecord]$Failure)

  if (Get-Command -Name 'Get-NetworkConfirmedRejectionKind' -CommandType Function, Alias -ErrorAction Ignore) {
    $ConfirmedKind = Get-NetworkConfirmedRejectionKind -ErrorObject $Failure
    if ($ConfirmedKind) { return $ConfirmedKind }
  } elseif ((Get-Command -Name 'Test-NetworkRateLimitException' -CommandType Function, Alias -ErrorAction Ignore) -and (Test-NetworkRateLimitException -ErrorObject $Failure)) {
    return 'RateLimited'
  }
  for ($Cause = $Failure.Exception; $null -ne $Cause; $Cause = $Cause.InnerException) {
    if ($Cause.Data -and $Cause.Data.Contains('GitHubError')) {
      $Meta = $Cause.Data['GitHubError']
      if ($Meta -is [Collections.IDictionary]) {
        if ([bool]$Meta['IsRateLimited']) { return 'RateLimited' }
        if ([bool]$Meta['IsPermissionDenied']) { return 'PermissionDenied' }
      }
    }
  }

  # The GitHub proxy wraps the transport exception and includes GitHub's
  # validation details in its diagnostic. Keep the status and message separate.
  $Status = $null
  $TransportFailure = $false
  for ($Cause = $Failure.Exception; $null -ne $Cause; $Cause = $Cause.InnerException) {
    $Response = ($Cause.PSObject.Properties['Response'])?.Value
    $Status = if ($Response) { ($Response.PSObject.Properties['StatusCode'])?.Value }
    $Status = $Status ?? ($Cause.PSObject.Properties['StatusCode'])?.Value
    if ($null -ne $Status) { break }
    if ($Cause -is [TimeoutException] -or $Cause -is [System.Threading.Tasks.TaskCanceledException] -or
      $Cause -is [System.Net.Http.HttpRequestException]) { $TransportFailure = $true }
  }

  if ($Status -eq 429 -or ($Status -eq 403 -and $Failure.Exception.Message -imatch 'rate limit|secondary rate limit|retry after:')) { return 'RateLimited' }
  if ($Status -in @(401, 403)) { return 'PermissionDenied' }
  if ($Status -eq 422 -and ($Failure.Exception.Message -match '\bpull request already exists\b' -or
      ($Failure.ErrorDetails -and $Failure.ErrorDetails.Message -match '\bpull request already exists\b'))) { return 'Duplicate' }
  if ($Status -eq 408 -or ($Status -ge 500 -and $Status -lt 600) -or ($null -eq $Status -and $TransportFailure)) { return 'Ambiguous' }
}

function Assert-PullRequestMatchesPlan {
  param ($PullRequest, [string]$HeadRepository, [string]$HeadBranch, [string]$HeadSha,
    [string]$BaseRepository, [string]$BaseBranch, [scriptblock]$TestChanges)

  if ($PullRequest.number -le 0 -or -not $PullRequest.html_url -or
    -not $PullRequest.head.repo -or $PullRequest.head.repo.full_name -ine $HeadRepository -or
    $PullRequest.head.ref -cne $HeadBranch -or $PullRequest.head.sha -ine $HeadSha -or
    -not $PullRequest.base.repo -or $PullRequest.base.repo.full_name -ine $BaseRepository -or
    $PullRequest.base.ref -cne $BaseBranch) {
    throw "The pull request does not match the planned repositories, refs and head commit for '${HeadRepository}:${HeadBranch}'."
  }
  if ($PullRequest.state -eq 'closed' -and $PullRequest.merged -ne $true) {
    throw "Pull request #$($PullRequest.number) is closed without merging. Review it before publishing this head again."
  }
  if ($PullRequest.state -notin 'open', 'closed') {
    throw "Pull request #$($PullRequest.number) returned an unknown state."
  }
  if ($TestChanges) {
    $MatchesPlan = & $TestChanges $PullRequest
    if ($MatchesPlan -isnot [bool] -or -not $MatchesPlan) {
      throw "Pull request #$($PullRequest.number) does not match the planned file changes."
    }
  }
}

function Find-PullRequestByHeadAndBase {
  param ([string]$Endpoint, [string]$Head, [string]$Base, [switch]$WaitForVisibility, [securestring]$Token)

  $Query = "state=all&head=$([Uri]::EscapeDataString($Head))&base=$([Uri]::EscapeDataString($Base))"
  $ReadOptions = @{
    MaximumRetryCount        = 0
    ConnectionTimeoutSeconds = $Script:DumplingsPluginConfiguration.ConnectionTimeoutSeconds
    OperationTimeoutSeconds  = $Script:DumplingsPluginConfiguration.OperationTimeoutSeconds
  }
  if ($null -ne $Token) { $ReadOptions.Token = $Token }
  for ($Attempt = 1; $Attempt -le 3; $Attempt++) {
    if ($Attempt -gt 1) { Start-Sleep -Seconds 1 }
    try {
      $Response = Invoke-GitHubApi -Uri "${Endpoint}?${Query}" @ReadOptions
      $Candidates = @($Response | Where-Object { $null -ne $_ })
      if ($Candidates.Count -gt 1) { throw "Multiple pull requests match '${Head}' against '${Base}'. Inspect them before submitting again." }
      if ($Candidates.Count -eq 1) {
        $Number = [int]$Candidates[0].number
        if ($Number -le 0) { throw 'GitHub did not return a usable pull request number.' }
        # The list endpoint does not establish whether a closed PR was merged.
        $PullRequest = Invoke-GitHubApi -Uri "${Endpoint}/${Number}" @ReadOptions
        if ($PullRequest.number -ne $Number) { throw 'GitHub returned a different pull request than requested.' }
        return $PullRequest
      }
      if (-not $WaitForVisibility) { return }
    } catch {
      if ($Attempt -eq 3 -or (Get-PullRequestFailureKind $_) -ne 'Ambiguous') { throw }
    }
  }
}

function New-WinGetGitHubPullRequest {
  <#
  .SYNOPSIS
    Create a GitHub pull request, or reconcile one for the exact head and base.
  .PARAMETER Title
    The title of the pull request
  .PARAMETER Body
    The body content of the pull request
  .PARAMETER Head
    The writer's branch as "owner:branch", or just "branch" for the target repository.
  .PARAMETER Base
    The base branch of the pull request
  .PARAMETER RepoOwner
    The owner of the repository
  .PARAMETER RepoName
    The name of the repository
  .PARAMETER HeadRepoName
    The writer repository name if it differs from RepoName. The head owner comes from Head, never from the token.
  .PARAMETER ExpectedHeadSha
    The immutable planned head commit. If omitted, capture the current writer branch SHA before checking or creating a PR.
  .PARAMETER TestChanges
    Optional read-only callback receiving the verified PR object. It must return a single Boolean confirming that the PR's changes match the plan.
  .PARAMETER Token
    Optional borrowed token from a bound credential provider. An explicitly empty token is rejected instead of using ambient credentials.
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The title of the pull request')]
    [string]$Title,
    [Parameter(Mandatory, HelpMessage = 'The body content of the pull request')]
    [AllowEmptyString()]
    [string]$Body,
    [Parameter(Mandatory, HelpMessage = 'The head branch of the pull request (format: "branch" or "owner:branch")')]
    [string]$Head,
    [Parameter(Mandatory, HelpMessage = 'The base branch of the pull request')]
    [string]$Base,
    [Parameter(Mandatory, HelpMessage = 'The owner of the repository')]
    [string]$RepoOwner,
    [Parameter(Mandatory, HelpMessage = 'The name of the repository')]
    [string]$RepoName,
    [ValidatePattern('\A[a-z0-9_.-]+\z')]
    [string]$HeadRepoName = $RepoName,
    [ValidatePattern('\A(?:[0-9a-f]{40}|[0-9a-f]{64})\z')]
    [string]$ExpectedHeadSha,
    [scriptblock]$TestChanges,
    [securestring]$Token
  )

  $WriterOwner, $HeadBranch = $Head -split ':', 2
  if ($HeadBranch) {
    if ($WriterOwner -notmatch '\A[a-z0-9][a-z0-9-]*\z' -or $HeadBranch.Contains(':')) { throw 'The PR head must be a branch or owner:branch.' }
  } else {
    if ($Head.Contains(':')) { throw 'The PR head must include a branch name.' }
    $WriterOwner, $HeadBranch = $RepoOwner, $Head
  }
  if ($HeadRepoName -in '.', '..') { throw 'Invalid PR head repository name.' }
  $HeadRepository = "${WriterOwner}/${HeadRepoName}"
  $BaseRepository = "${RepoOwner}/${RepoName}"
  $Endpoint = "https://api.github.com/repos/${BaseRepository}/pulls"
  $Lookup = @{ Endpoint = $Endpoint; Head = "${WriterOwner}:${HeadBranch}"; Base = $Base }
  $TokenArguments = @{}
  if ($PSBoundParameters.ContainsKey('Token')) {
    if ($null -eq $Token -or !$Token.Length) { throw 'An explicitly supplied GitHub token must not be empty.' }
    $TokenArguments.Token = $Token
    $Lookup.Token = $Token
  }

  if (-not $ExpectedHeadSha) {
    $RefPath = ($HeadBranch.Split('/') | ForEach-Object { [Uri]::EscapeDataString($_) }) -join '/'
    $ExpectedHeadSha = (Invoke-GitHubApi -Uri "https://api.github.com/repos/${HeadRepository}/git/ref/heads/${RefPath}" @TokenArguments -MaximumRetryCount 0 -ConnectionTimeoutSeconds 15 -OperationTimeoutSeconds 15).object.sha
    if ($ExpectedHeadSha -notmatch '\A(?:[0-9a-f]{40}|[0-9a-f]{64})\z') { throw 'GitHub did not return a usable planned head SHA.' }
  }
  $Plan = @{
    HeadRepository = $HeadRepository; HeadBranch = $HeadBranch; HeadSha = $ExpectedHeadSha
    BaseRepository = $BaseRepository; BaseBranch = $Base; TestChanges = $TestChanges
  }
  $PullRequest = Find-PullRequestByHeadAndBase @Lookup
  if ($PullRequest) {
    Assert-PullRequestMatchesPlan -PullRequest $PullRequest @Plan
    return $PullRequest
  }

  $RequestBody = @{
    title = $Title
    body  = $Body
    head  = if ($HeadRepository -ieq $BaseRepository) { $HeadBranch } else { $Lookup.Head }
    base  = $Base
  }
  if ($WriterOwner -ieq $RepoOwner -and $HeadRepoName -ine $RepoName) { $RequestBody.head_repo = $HeadRepoName }

  try {
    # Never let native retries replay a non-idempotent PR creation POST.
    $PullRequest = Invoke-GitHubApi -Uri $Endpoint -Method Post -MaximumRetryCount 0 -Body $RequestBody @TokenArguments
  } catch {
    if ((Get-PullRequestFailureKind $_) -notin 'Duplicate', 'Ambiguous') { throw }
    $CreationError = $_.Exception
    # A lost response does not give us permission to issue another POST.
    $PullRequest = Find-PullRequestByHeadAndBase @Lookup -WaitForVisibility
    if (-not $PullRequest) {
      throw [System.InvalidOperationException]::new("Could not confirm PR creation for '$($Lookup.Head)' against '${Base}'. Retain the branch for reconciliation. $($CreationError.Message)", $CreationError)
    }
  }
  Assert-PullRequestMatchesPlan -PullRequest $PullRequest @Plan
  return $PullRequest
}

function Find-WinGetGitHubPullRequest {
  <#
  .SYNOPSIS
    Find pull requests in a GitHub repository
  .PARAMETER Query
    The search query for finding pull requests
  .PARAMETER MaximumResults
    Maximum search results in the first page. The default preserves GitHub's 30-result page size.
  #>
  [OutputType([pscustomobject[]])]
  param (
    [Parameter(Position = 0, Mandatory, HelpMessage = 'The search query for finding pull requests')]
    [string]$Query,
    [ValidateRange(1, 100)][int]$MaximumResults = 30
  )

  return (Invoke-GitHubApi -Uri "https://api.github.com/search/issues?q=$([Uri]::EscapeDataString($Query))&per_page=${MaximumResults}")
}

function Get-WinGetGitHubPullRequest {
  <#
  .SYNOPSIS
    Read authoritative PR state, author, base, head, and changed-file count.
  .PARAMETER PullRequestNumber
    Pull request number in the upstream repository.
  .PARAMETER RepoOwner
    Owner of the upstream repository.
  .PARAMETER RepoName
    Name of the upstream repository.
  #>
  param (
    [Parameter(Mandatory)][ValidateRange(1, [int]::MaxValue)][int]$PullRequestNumber,
    [Parameter(Mandatory)][string]$RepoOwner,
    [Parameter(Mandatory)][string]$RepoName
  )
  Invoke-GitHubApi -Uri "https://api.github.com/repos/${RepoOwner}/${RepoName}/pulls/${PullRequestNumber}"
}

function Get-WinGetGitHubPullRequestForHead {
  <#
  .SYNOPSIS
    List pull requests in any state targeting a specific head owner and branch.
  .PARAMETER HeadOwner
    Owner of the head branch repository.
  .PARAMETER HeadBranch
    Exact branch name in the head repository.
  .PARAMETER RepoOwner
    Owner of the upstream repository.
  .PARAMETER RepoName
    Name of the upstream repository.
  .OUTPUTS
    Zero or more pull request objects matching the head ref in any state.
  #>
  [OutputType([object[]])]
  param (
    [Parameter(Mandatory)][string]$HeadOwner,
    [Parameter(Mandatory)][string]$HeadBranch,
    [Parameter(Mandatory)][string]$RepoOwner,
    [Parameter(Mandatory)][string]$RepoName
  )

  $HeadFilter = [Uri]::EscapeDataString("${HeadOwner}:${HeadBranch}")
  $Response = Invoke-GitHubApi -Uri "https://api.github.com/repos/${RepoOwner}/${RepoName}/pulls?head=${HeadFilter}&state=all&per_page=100"
  if ($null -eq $Response) { return [object[]]@() }
  return [object[]]@($Response)
}

function Set-WinGetGitHubPullRequestTitle {
  <#
  .SYNOPSIS
    Update a PR title without replacing its body or review metadata.
  .PARAMETER PullRequestNumber
    Pull request number in the upstream repository.
  .PARAMETER Title
    New title for the submitted version.
  .PARAMETER RepoOwner
    Owner of the upstream repository.
  .PARAMETER RepoName
    Name of the upstream repository.
  .PARAMETER Token
    Optional string or SecureString credential for this title update only.
    When omitted, Invoke-GitHubApi uses the normal Dumplings token.
  #>
  param (
    [Parameter(Mandatory)][int]$PullRequestNumber,
    [Parameter(Mandatory)][string]$Title,
    [Parameter(Mandatory)][string]$RepoOwner,
    [Parameter(Mandatory)][string]$RepoName,
    [Parameter()][object]$Token
  )
  $TokenArguments = @{}
  if ($PSBoundParameters.ContainsKey('Token')) { $TokenArguments.Token = $Token }
  Invoke-GitHubApi -Uri "https://api.github.com/repos/${RepoOwner}/${RepoName}/pulls/${PullRequestNumber}" -Method Patch -Body @{ title = $Title } @TokenArguments
}

function Get-WinGetGitHubPullRequestFile {
  <#
  .SYNOPSIS
    Enumerate every changed file reported for a GitHub pull request.
  .DESCRIPTION
    Reads the paginated pull-request files endpoint in 100-item pages. GitHub
    limits this endpoint to 3,000 files; exceeding that limit is fatal because a
    partial list cannot be used for exact change comparison.
  .PARAMETER PullRequestNumber
    Number of the pull request to inspect.
  .PARAMETER RepoOwner
    Owner of the repository containing the pull request.
  .PARAMETER RepoName
    Name of the repository containing the pull request.
  .OUTPUTS
    Changed-file objects returned by GitHub.
  #>
  [OutputType([pscustomobject[]])]
  param (
    [Parameter(Position = 0, Mandatory, HelpMessage = 'The pull request number')]
    [ValidateRange(1, [int]::MaxValue)]
    [int]$PullRequestNumber,
    [Parameter(Mandatory, HelpMessage = 'The owner of the repository')]
    [ValidateNotNullOrWhiteSpace()]
    [string]$RepoOwner,
    [Parameter(Mandatory, HelpMessage = 'The name of the repository')]
    [ValidateNotNullOrWhiteSpace()]
    [string]$RepoName
  )

  $Files = [System.Collections.Generic.List[object]]::new()
  for ($Page = 1; $Page -le 30; $Page++) {
    # Invoke-RestMethod returns a JSON array as one pipeline
    # object. Wrapping that call in @() therefore creates a nested Object[] and
    # makes the complete page look like one file without filename/status
    # properties. Assignment preserves the JSON array itself, which foreach
    # can enumerate exactly once for both one-file and multi-file responses.
    $Response = Invoke-GitHubApi -Uri "https://api.github.com/repos/${RepoOwner}/${RepoName}/pulls/${PullRequestNumber}/files?per_page=100&page=${Page}"
    $PageCount = 0
    foreach ($File in $Response) {
      if ($null -ne $File) {
        $Files.Add($File)
        $PageCount++
      }
    }

    if ($PageCount -lt 100) { return $Files.ToArray() }
  }

  throw "Pull request #${PullRequestNumber} contains at least 3,000 changed files; GitHub cannot return a complete file list for exact comparison."
}

function Close-WinGetGitHubPullRequest {
  <#
  .SYNOPSIS
    Close a pull request in a GitHub repository
  .PARAMETER PullRequestNumber
    The number of the pull request to close
  .PARAMETER RepoOwner
    The owner of the repository
  .PARAMETER RepoName
    The name of the repository
  #>
  param (
    [Parameter(Position = 0, Mandatory, HelpMessage = 'The number of the pull request to close')]
    [int]$PullRequestNumber,
    [Parameter(Mandatory, HelpMessage = 'The owner of the repository')]
    [string]$RepoOwner,
    [Parameter(Mandatory, HelpMessage = 'The name of the repository')]
    [string]$RepoName
  )

  return (Invoke-GitHubApi -Uri "https://api.github.com/repos/${RepoOwner}/${RepoName}/pulls/${PullRequestNumber}" -Method Patch -Body @{ state = 'closed' })
}

function Open-WinGetGitHubPullRequest {
  <#
  .SYNOPSIS
    Open a pull request in a GitHub repository
  .PARAMETER PullRequestNumber
    The number of the pull request to open
  .PARAMETER RepoOwner
    The owner of the repository
  .PARAMETER RepoName
    The name of the repository
  #>
  param (
    [Parameter(Position = 0, Mandatory, HelpMessage = 'The number of the pull request to open')]
    [int]$PullRequestNumber,
    [Parameter(Mandatory, HelpMessage = 'The owner of the repository')]
    [string]$RepoOwner,
    [Parameter(Mandatory, HelpMessage = 'The name of the repository')]
    [string]$RepoName
  )

  return (Invoke-GitHubApi -Uri "https://api.github.com/repos/${RepoOwner}/${RepoName}/pulls/${PullRequestNumber}" -Method Patch -Body @{ state = 'open' })
}

function Get-WinGetGitHubApiTokenUser {
  <#
  .SYNOPSIS
    Read the account authenticated by a GitHub API token.
  .PARAMETER Token
    Optional string or SecureString credential to inspect without changing the
    normal Dumplings token. When omitted, use the default credential.
  .OUTPUTS
    GitHub user response containing the authenticated account's login.
  #>
  param ([Parameter()][object]$Token)

  $TokenArguments = @{}
  if ($PSBoundParameters.ContainsKey('Token')) { $TokenArguments.Token = $Token }
  return (Invoke-GitHubApi -Uri 'https://api.github.com/user' @TokenArguments)
}

Export-ModuleMember -Function '*-WinGet*' -Variable 'DumplingsWinGetGitHubRepoDefaultOwner', 'DumplingsWinGetGitHubRepoDefaultName', 'DumplingsWinGetGitHubRepoDefaultBranch', 'DumplingsWinGetGitHubRepoDefaultRootPath'

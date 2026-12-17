#Requires -Version 7.6
# SPDX-License-Identifier: Apache-2.0

$Defaults = Import-PowerShellDataFile -LiteralPath (Join-Path $PSScriptRoot 'Defaults.psd1')

@{
  Provides = @('host.secrets')
  Requires = @{
    'core.host' = $null
  }
  Apply    = {
    param($Context, $Config)
    $HostContext = $Context.Services['core.host']
    $EnvVarName = if ($Config -and $Config.Contains('EnvVariable') -and -not [string]::IsNullOrWhiteSpace([string]$Config['EnvVariable'])) {
      [string]$Config['EnvVariable']
    } else { [string]$Defaults.EnvVariable }
    $SecretRel = if ($Config -and $Config.Contains('SecretPath') -and -not [string]::IsNullOrWhiteSpace([string]$Config['SecretPath'])) {
      [string]$Config['SecretPath']
    } else { [string]$Defaults.SecretPath }

    $RootPath = if ($HostContext -and $HostContext.Contains('RootPath') -and $HostContext['RootPath']) { [string]$HostContext['RootPath'] } else { $PWD.Path }
    $SecretFull = if ([IO.Path]::IsPathRooted($SecretRel)) { $SecretRel } else { Join-Path $RootPath $SecretRel }

    $HadSecretVar = Test-Path -LiteralPath 'Variable:Global:DumplingsSecret'
    $PriorSecret = if ($HadSecretVar) { $Global:DumplingsSecret } else { $null }

    $ParseSecretYaml = {
      param([string]$YamlText, [string]$SourceLabel)
      $Result = $null
      $AuthorTokenError = $null
      $PriorErrCount = if ($null -ne $global:Error) { $global:Error.Count } else { 0 }
      $PriorErrTop = if ($PriorErrCount -gt 0) { $global:Error[0] } else { $null }
      try {
        $YamlStreamType = 'YamlDotNet.RepresentationModel.YamlStream' -as [type]
        if ($null -ne $YamlStreamType) {
          $Stream = $YamlStreamType::new()
          $Reader = [IO.StringReader]::new($YamlText)
          try { $Stream.Load($Reader) } finally { $Reader.Dispose() }
          if ($Stream.Documents.Count -gt 0 -and $Stream.Documents[0].RootNode -is [YamlDotNet.RepresentationModel.YamlMappingNode]) {
            $RootNode = [YamlDotNet.RepresentationModel.YamlMappingNode]$Stream.Documents[0].RootNode
            $AuthorTopMatches = [Collections.Generic.List[object]]::new()
            foreach ($Entry in $RootNode.Children.GetEnumerator()) {
              if ($Entry.Key -is [YamlDotNet.RepresentationModel.YamlScalarNode] -and
                [string]::Equals([string]$Entry.Key.Value, 'GitHubPullRequestAuthorTokens', [StringComparison]::OrdinalIgnoreCase)) {
                $AuthorTopMatches.Add($Entry.Value)
              }
            }
            if ($AuthorTopMatches.Count -gt 1) {
              $AuthorTokenError = "Secret 'GitHubPullRequestAuthorTokens' is defined ambiguously."
            } elseif ($AuthorTopMatches.Count -eq 1 -and $AuthorTopMatches[0] -is [YamlDotNet.RepresentationModel.YamlMappingNode]) {
              $MapNode = [YamlDotNet.RepresentationModel.YamlMappingNode]$AuthorTopMatches[0]
              $SeenAuthors = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
              foreach ($Sub in $MapNode.Children.GetEnumerator()) {
                if ($Sub.Key -isnot [YamlDotNet.RepresentationModel.YamlScalarNode]) {
                  $AuthorTokenError = "Secret 'GitHubPullRequestAuthorTokens' contains a malformed author key."
                  break
                }
                $SubKey = [string]$Sub.Key.Value
                if ([string]::IsNullOrWhiteSpace($SubKey) -or $SubKey -cnotmatch '\A[A-Za-z0-9]+(?:-[A-Za-z0-9]+)*(?:\[bot\])?\z') {
                  $AuthorTokenError = "Secret 'GitHubPullRequestAuthorTokens' contains a malformed author key."
                  break
                }
                if (-not $SeenAuthors.Add($SubKey)) {
                  $AuthorTokenError = "Secret 'GitHubPullRequestAuthorTokens' contains ambiguous entries for pull request author '$SubKey'."
                  break
                }
              }
            }
          }
        }
        $Parsed = $YamlText | ConvertFrom-Yaml -Ordered
        if ($Parsed -is [Collections.IDictionary]) {
          $Result = $Parsed
          if ($null -ne $AuthorTokenError) {
            $Result['GitHubPullRequestAuthorTokens'] = [pscustomobject]@{ __DumplingsAuthorTokenConfigError = $AuthorTokenError }
          }
        }
      } catch {
        if (Get-Command -Name Write-Log -ErrorAction Ignore) {
          Write-Log -Object "Failed to parse secrets from $SourceLabel (invalid YAML syntax or duplicate keys)." -Level Warning
        }
        if (-not [string]::IsNullOrWhiteSpace($YamlText)) {
          $Result = [ordered]@{
            __DumplingsSecretParseError   = [pscustomobject]@{
              __DumplingsAuthorTokenConfigError = "Secret source $SourceLabel could not be parsed cleanly."
            }
            GitHubPullRequestAuthorTokens = [pscustomobject]@{
              __DumplingsAuthorTokenConfigError = "Secret source $SourceLabel could not be parsed cleanly."
            }
          }
        }
      } finally {
        if ($null -ne $global:Error) {
          while ($global:Error.Count -gt 0) {
            if ($null -ne $PriorErrTop -and [object]::ReferenceEquals($global:Error[0], $PriorErrTop)) { break }
            if ($null -eq $PriorErrTop -and $PriorErrCount -gt 0 -and $global:Error.Count -le $PriorErrCount) { break }
            $global:Error.RemoveAt(0)
          }
        }
      }
      return $Result
    }

    $Secret = [ordered]@{}
    $EnvYaml = [Environment]::GetEnvironmentVariable($EnvVarName)
    if (-not [string]::IsNullOrWhiteSpace($EnvYaml)) {
      $Parsed = & $ParseSecretYaml $EnvYaml "environment variable '$EnvVarName'"
      if ($Parsed -is [Collections.IDictionary]) {
        foreach ($Pair in $Parsed.GetEnumerator()) { $Secret[$Pair.Key] = $Pair.Value }
      }
    }

    if ([IO.File]::Exists($SecretFull)) {
      $FileText = $null
      try {
        $FileText = [IO.File]::ReadAllText($SecretFull)
      } catch {
        if (Get-Command -Name Write-Log -ErrorAction Ignore) {
          Write-Log -Object "Failed to load secrets from '$SecretFull': $_" -Level Warning
        }
      }
      if ($null -ne $FileText) {
        $FileParsed = & $ParseSecretYaml $FileText "'$SecretFull'"
        if ($FileParsed -is [Collections.IDictionary]) {
          foreach ($Pair in $FileParsed.GetEnumerator()) { $Secret[$Pair.Key] = $Pair.Value }
        }
      }
    }

    $Global:DumplingsSecret = $Secret
    if ($HostContext -is [Collections.IDictionary]) {
      $HostContext['Secret'] = $Secret
    }

    $UndoSecret = {
      if ($HadSecretVar) { $Global:DumplingsSecret = $PriorSecret } else { Remove-Variable -Name DumplingsSecret -Scope Global -ErrorAction Ignore }
    }.GetNewClosure()
    $null = $Context.Effect({ $UndoSecret }.GetNewClosure())

    $SecretRef = $Secret
    $Context.Provide('host.secrets', [pscustomobject]@{
        Secret = $Secret
        Keys   = [string[]]@($Secret.Keys)
        Get    = {
          param([Parameter(Mandatory)][string]$Name, $Default = $null)
          if ($SecretRef.Contains($Name)) { $SecretRef[$Name] } else { $Default }
        }.GetNewClosure()
      })
  }.GetNewClosure()
}

# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.4

function Get-WinGetRepositoryChange {
  <#
  .SYNOPSIS
    Classify a proposed winget-pkgs change using two local Git trees.
  .DESCRIPTION
    Reads Git objects only. Does not inspect YAML, import code from the reviewed
    tree, access GitHub or attest that the changed manifest documents are valid.
    Invalid policy results are returned as data. Invalid revisions and Git errors throw.
  .PARAMETER Repository
    Path to the local repository, including a bare repository.
  .PARAMETER Base
    Base tree or commit. For a pull request, pass the reviewed merge base.
  .PARAMETER Head
    The proposed tree or commit. Uncommitted working tree edits are ignored.
  .OUTPUTS
    An object with the resolved tree IDs, IsValid, version changes and diagnostics.
  #>
  [CmdletBinding()]
  param (
    [Parameter(Mandatory)][string]$Repository,
    [Parameter(Mandatory)][string]$Base,
    [Parameter(Mandatory)][string]$Head
  )

  $root = (Get-Item -LiteralPath $Repository -ErrorAction Stop).FullName
  $git = (Get-Command git -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
  # Git supplies its own list of repository-local environment overrides.
  $localVariables = @(& $git rev-parse --local-env-vars)
  if ($LASTEXITCODE -ne 0 -or !$localVariables.Count) { throw 'Cannot enumerate Git repository overrides.' }
  function Read-Git([string[]]$Arguments) {
    # Native pipeline output splits on line breaks. Raw Git records use NUL so that a
    # path containing a newline cannot be mistaken for two independently changed files.
    $start = [Diagnostics.ProcessStartInfo]::new($git)
    $start.WorkingDirectory = $root
    $start.UseShellExecute = $false
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $start.StandardOutputEncoding = [Text.Encoding]::UTF8
    foreach ($variable in $localVariables) { $null = $start.Environment.Remove($variable) }
    $null = $start.Environment.Remove('GIT_NAMESPACE')
    $start.Environment['GIT_NO_REPLACE_OBJECTS'] = '1'
    $start.Environment['GIT_NO_LAZY_FETCH'] = '1'
    $start.Environment['GIT_ALLOW_PROTOCOL'] = ''
    foreach ($arg in $Arguments) { $start.ArgumentList.Add($arg) }
    $process = [Diagnostics.Process]::Start($start)
    try {
      $stderr = $process.StandardError.ReadToEndAsync()
      $stdout = $process.StandardOutput.ReadToEnd()
      $process.WaitForExit()
      if ($process.ExitCode) { throw "git $($Arguments[0]) failed: $($stderr.GetAwaiter().GetResult().Trim())" }
      $stdout
    } finally { $process.Dispose() }
  }

  $baseTree = (Read-Git @('rev-parse', '--verify', '--end-of-options', "${Base}^{tree}")).Trim()
  $headTree = (Read-Git @('rev-parse', '--verify', '--end-of-options', "${Head}^{tree}")).Trim()
  $raw = Read-Git @('diff', '--raw', '-z', '--no-ext-diff', '--no-renames', '--no-textconv', '--ignore-submodules=none', $baseTree, $headTree, '--')
  $items = $raw.Split([char]0, [StringSplitOptions]::RemoveEmptyEntries)
  $issues = [Collections.Generic.List[object]]::new()
  $leaves = [Collections.Generic.SortedDictionary[string, object]]::new([StringComparer]::Ordinal)
  $packages = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  if (!$items.Count) { $issues.Add(@{ Id = 'EmptyChange'; Path = $null }) }
  for ($i = 0; $i -lt $items.Count; $i += 2) {
    $header, $path = $items[$i], $items[$i + 1]
    if ($header -cnotmatch '^:(000000|100644|100755) (000000|100644|100755) [0-9a-f]+ [0-9a-f]+ [AMD]$') {
      $issues.Add(@{ Id = 'UnsupportedFileMode'; Path = $path })
      continue
    }
    $p = $path.Split('/')
    if ($p.Count -lt 6 -or $p[0] -cne 'manifests' -or $path -match '[\x00-\x1f\\:*?"<>|]') {
      $issues.Add(@{ Id = 'InvalidManifestPath'; Path = $path })
      continue
    }
    $segments = $p[2..($p.Count - 3)]
    $id = $segments -join '.'
    $name = $p[-1]
    if ($segments -match '\.' -or $p[1] -cne $id.Substring(0, 1).ToLowerInvariant() -or
      ($name -cne "$id.yaml" -and $name -cne "$id.installer.yaml" -and $name -cnotmatch ('^' + [regex]::Escape($id) + '\.locale\.[A-Za-z0-9-]+\.yaml\z'))) {
      $issues.Add(@{ Id = 'InvalidManifestPath'; Path = $path })
      continue
    }
    $leaf = $path.Substring(0, $path.LastIndexOf('/'))
    $null = $packages.Add($id)
    if (!$leaves.ContainsKey($leaf)) {
      $leaves.Add($leaf, [ordered]@{ PackageIdentifier = $id; Version = $p[-2]; Directory = $leaf; Action = $null })
    }
  }
  # A locale addition/deletion in an existing version is a Modify. File status
  # alone cannot distinguish that from adding/removing an entire version.
  if ($leaves.Count -le 2) {
    $inspected = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($leaf in $leaves.Keys) {
      $existsBefore = Read-Git @('--literal-pathspecs', 'ls-tree', '-d', '--name-only', '-z', $baseTree, '--', $leaf)
      $existsAfter = Read-Git @('--literal-pathspecs', 'ls-tree', '-d', '--name-only', '-z', $headTree, '--', $leaf)
      $leaves[$leaf].Action = if (!$existsBefore) { 'Add' } elseif (!$existsAfter) { 'Remove' } else { 'Modify' }
      if (!$existsAfter) { continue }
      # A new directory may turn a previously valid version into a parent. Inspect
      # the surviving leaf and its package ancestors in the proposed tree only.
      $directory = $leaf
      while ($directory.Split('/').Count -ge 4 -and $inspected.Add($directory)) {
        $entries = (Read-Git @('ls-tree', '-z', "${headTree}:$directory")).Split([char]0, [StringSplitOptions]::RemoveEmptyEntries)
        if (($entries -cmatch '^040000 tree ') -and ($entries -cmatch '^[0-9]+ blob [0-9a-f]+\t[^\x00]*\.yaml\z')) {
          $issues.Add(@{ Id = 'NonLeafManifestDirectory'; Path = $directory })
        }
        $directory = $directory.Substring(0, $directory.LastIndexOf('/'))
      }
    }
  }
  if ($packages.Count -gt 1) { $issues.Add(@{ Id = 'MultiplePackages'; Path = $null }) }
  if ($leaves.Count -gt 1 -and ($leaves.Count -ne 2 -or 'Add' -notin $leaves.Values.Action -or 'Remove' -notin $leaves.Values.Action)) {
    $issues.Add(@{ Id = 'UnsupportedVersionCombination'; Path = $null })
  }
  [pscustomobject]@{
    BaseTree = $baseTree; HeadTree = $headTree; IsValid = !$issues.Count
    Versions    = @($leaves.Values)
    Diagnostics = $issues.ToArray()
  }
}

Export-ModuleMember -Function Get-WinGetRepositoryChange

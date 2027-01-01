# SPDX-License-Identifier: MIT

function Get-IndependentInstallerImportPath {
  <#
  .SYNOPSIS
    Return the infrastructure module paths for a parser's isolated session, in load order.
  .PARAMETER LibraryRoot
    Libraries directory of the family export, worker export, or checkout family.
  .PARAMETER ModuleName
    Parser module name. Advanced Installer only imports the primitives it uses.
  .PARAMETER RequireAll
    Fail before dispatch if a worker installation is incomplete.
  #>
  [OutputType([string])]
  param([string]$LibraryRoot, [string]$ModuleName, [switch]$RequireAll)

  $support = Join-Path $LibraryRoot 'Infrastructure'
  if (![IO.Directory]::Exists($support)) { $support = Join-Path $LibraryRoot '../../Installer.Toolkit/Libraries/Infrastructure' }
  $modules = @(
    'Runtime', 'Binary', 'FileSystem', 'Archive'
    if ($ModuleName -ne 'AdvancedInstaller') { 'PE' }
    'InstallerDiagnostics', 'InstallerEvidence', 'InstallerInspectionContract'
  )
  foreach ($module in $modules) {
    $path = Join-Path $support "$module.psm1"
    if ($module -eq 'FileSystem' -and [IO.File]::Exists((Join-Path $support '../ParserSupport/FileSystem.psm1'))) {
      $path = Join-Path $support '../ParserSupport/FileSystem.psm1'
    }
    if ([IO.File]::Exists($path)) { $path }
    elseif ($RequireAll) { throw "Missing infrastructure module for ${ModuleName}: $path" }
  }
}

function Invoke-IndependentInstallerCommand {
  <#
  .SYNOPSIS
    Invoke one exported family command in a private runspace in this process.
  .PARAMETER LibraryRoot
    The independent plugin's installed Libraries directory.
  .PARAMETER ModuleName
    Trusted installer module basename supplied by the adapter.
  .PARAMETER Command
    Export selected by the adapter for the requested operation.
  .PARAMETER Path
    Literal input file in the calling runspace.
  .PARAMETER Stream
    Borrowed readable, seekable input for a stream-capable command. Passed by
    reference to the private runspace, restored on return and never disposed.
  .PARAMETER Options
    Native parser arguments. Resolve filesystem options before entering the new
    runspace, which does not inherit the caller's current directory or PSDrives.
  .PARAMETER ImportPath
    Ordered absolute helper module paths from an independent plugin's recipe.
    When omitted, load the infrastructure for this parser from the export or checkout.
  .PARAMETER TypeTable
    Optional read-only type metadata owned by the adapter. Only use it for
    parsers whose imports do not install or update PowerShell type data.
  .PARAMETER PromptHost
    Caller host for an explicit facade extraction with CollisionAction Prompt.
    Without this host, independent operations remain noninteractive.
  .OUTPUTS
    The native command's results. Parser errors propagate to the family registry.
  #>
  [CmdletBinding(DefaultParameterSetName = 'Path', PositionalBinding = $false)]
  param (
    [Parameter(Mandatory, Position = 0)][string]$LibraryRoot,
    [Parameter(Mandatory, Position = 1)][ValidatePattern('^[a-zA-Z0-9]+$')][string]$ModuleName,
    [Parameter(Mandatory, Position = 2)][ValidatePattern('^[A-Za-z]+-[A-Za-z0-9]+$')][string]$Command,
    [Parameter(Mandatory, Position = 3, ParameterSetName = 'Path')][string]$Path,
    [Parameter(Mandatory, ParameterSetName = 'Stream')][IO.Stream]$Stream,
    [Parameter(Position = 4)][Collections.IDictionary]$Options = @{},
    [Parameter(Position = 5)][AllowEmptyCollection()][string[]]$ImportPath,
    [Parameter(Position = 6)][Management.Automation.Runspaces.TypeTable]$TypeTable,
    [Parameter(Position = 7)][Management.Automation.Host.PSHost]$PromptHost
  )

  $parameters = @{} + $Options
  $filterContractOptions = $false
  if ($parameters.ContainsKey('__DumplingsInspectionContract')) {
    $filterContractOptions = [bool]$parameters['__DumplingsInspectionContract']
    $null = $parameters.Remove('__DumplingsInspectionContract')
  }
  if ($parameters.ContainsKey('Path') -or $parameters.ContainsKey('Stream')) { throw 'Specify the input with Path or Stream, not inside Options.' }
  $expand = $Command -like 'Expand-*'
  $prompt = $expand -and $parameters['CollisionAction'] -eq 'Prompt'
  if ($prompt -and !$PromptHost) {
    throw "$ModuleName is noninteractive and does not accept CollisionAction Prompt."
  }
  $borrowedPosition = $null
  if ($PSCmdlet.ParameterSetName -eq 'Stream') {
    if (!$Stream.CanRead -or !$Stream.CanSeek) { throw 'Independent stream inspection requires a readable, seekable stream.' }
    $borrowedPosition = $Stream.Position
    $parameters.Stream = $Stream
  } else { $parameters.Path = $Path }
  foreach ($key in 'Path', 'DestinationPath', 'DiskSourcePath', 'ExternalDataPath', 'DataPath', 'RepositoryPath', 'PackagePath') {
    if (!$parameters[$key]) { continue }
    $resolved = foreach ($value in $parameters[$key]) {
      $provider = $drive = $null
      $literal = $PSCmdlet.SessionState.Path.GetUnresolvedProviderPathFromPSPath($value, [ref]$provider, [ref]$drive)
      if ($provider.Name -ne 'FileSystem') { throw "Expected a filesystem path for ${key}: $value" }
      $literal
    }
    # Single-path and array-valued parameters have different native contracts.
    if ($key -in 'Path', 'DestinationPath') { $parameters[$key] = [string]$resolved }
    else { $parameters[$key] = [string[]]@($resolved) }
  }

  # Use PowerShell's session initialization API instead of invoking generated
  # script text. Even global imports made by format readers stay in this session.
  $state = [System.Management.Automation.Runspaces.InitialSessionState]::CreateDefault2()
  $state.ThrowOnRunspaceOpenError = $true
  if ($null -ne $TypeTable) {
    # Member-access rules can outlive a disposed runspace and retain its type
    # table. Share the metadata without sharing parser state or file handles.
    $state.Types.Clear()
    $state.Types.Add([Management.Automation.Runspaces.SessionStateTypeEntry]::new($TypeTable))
  }
  if (!$PSBoundParameters.ContainsKey('ImportPath')) {
    $ImportPath = @(Get-IndependentInstallerImportPath -LibraryRoot $LibraryRoot -ModuleName $ModuleName)
  }
  if ($ImportPath) { $state.ImportPSModule($ImportPath) }
  $state.ImportPSModule([string[]]@(Join-Path $LibraryRoot "Installers/$ModuleName.psm1"))
  $session = if ($prompt) { [runspacefactory]::CreateRunspace($PromptHost, $state) }
  else { [runspacefactory]::CreateRunspace($state) }
  try {
    $session.Open()
    $entry = $null
    if ($filterContractOptions -or ($expand -and !$parameters.ContainsKey('CollisionAction'))) {
      $entry = $session.SessionStateProxy.InvokeCommand.GetCommand("$ModuleName\$Command", [Management.Automation.CommandTypes]::Function)
    }
    if ($filterContractOptions -and $entry) {
      $contractOptionNames = @('Architecture', 'Scope', 'Locale', 'CommandLine', 'InvocationMode', 'InstallerSwitches', 'ExtractEmbeddedPayloads', 'SourceHint', 'InstallerTypeHint', 'Session', 'MemberPath')
      foreach ($optKey in @($parameters.Keys)) {
        if ($optKey -cin $contractOptionNames -and -not $entry.Parameters.ContainsKey($optKey)) {
          $null = $parameters.Remove($optKey)
        }
      }
    }
    if ($expand -and !$parameters.ContainsKey('CollisionAction')) {
      if ($entry -and $entry.Parameters.ContainsKey('CollisionAction')) { $parameters.CollisionAction = 'Rename' }
    }
    $shell = [powershell]::Create()
    try {
      $shell.Runspace = $session
      $null = $shell.AddCommand("$ModuleName\$Command").AddParameters($parameters).AddParameter('ErrorAction', 'Stop')
      $output = $shell.Invoke()
      # Handled parser exceptions can set HadErrors without emitting an error record.
      if ($shell.Streams.Error.Count) { $PSCmdlet.ThrowTerminatingError($shell.Streams.Error[0]) }
      $output
    } finally {
      $shell.Dispose()
    }
  } finally {
    $session.Dispose()
    if ($null -ne $borrowedPosition) { $Stream.Position = $borrowedPosition }
  }
}

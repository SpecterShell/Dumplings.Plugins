# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.4

# Keep delivery provider scriptblocks strictly runspace-local so module-bound
# scriptblocks from one worker runspace are never invoked concurrently or after
# teardown from another ThreadJob runspace.
$Script:TaskDeliveryProviderRegistry = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::OrdinalIgnoreCase)

function Register-DumplingsTaskDeliveryProvider {
  <#
  .SYNOPSIS
    Register delivery callbacks (submission, publication, Ice metadata) for task effects in the current runspace.
  #>
  [CmdletBinding()]
  param (
    [Parameter(Mandatory)][ValidateSet('Legacy', 'Publication')][string]$Kind,
    [Parameter(Mandatory)][Collections.IDictionary]$Handlers
  )

  $Current = [ordered]@{}
  $Existing = $null
  if ($Script:TaskDeliveryProviderRegistry.TryGetValue($Kind, [ref]$Existing) -and $Existing -is [Collections.IDictionary]) {
    foreach ($Key in $Existing.Keys) { $Current[$Key] = $Existing[$Key] }
  }
  foreach ($Key in $Handlers.Keys) { $Current[$Key] = $Handlers[$Key] }
  $Script:TaskDeliveryProviderRegistry[$Kind] = $Current
}

function Get-DumplingsTaskDeliveryProvider {
  <#
  .SYNOPSIS
    Retrieve a registered task delivery provider by kind for the current runspace.
  #>
  [CmdletBinding()]
  param ([Parameter(Mandatory)][ValidateSet('Legacy', 'Publication')][string]$Kind)

  $Provider = $null
  if ($Script:TaskDeliveryProviderRegistry.TryGetValue($Kind, [ref]$Provider)) {
    return $Provider
  }
  return $null
}

function Get-TaskEffectField {
  param ($Context, [string]$Name)

  if ($Context -is [Collections.IDictionary]) { return , $Context[$Name] }
  $Property = $Context.PSObject.Properties[$Name]
  if ($Property) { return , $Property.Value }
}

function Write-TaskEffectConsole {
  param ($Message, [string]$Level = 'Log')

  if (Get-Command Write-Log -ErrorAction Ignore) { $null = Write-Log -Object $Message -Level $Level }
  else { Write-Information -MessageData $Message -InformationAction Continue }
}

function Get-TaskEffectConfigView {
  param ($Context, [Collections.IDictionary]$SubmissionOptions)

  if ($null -eq $SubmissionOptions -or $SubmissionOptions.Count -eq 0) {
    return $Context.Config
  }
  $Allowed = @('IgnorePRCheck', 'WinGetIdentifier', 'WinGetNewPackageIdentifier', 'RemoveLastVersion')
  $Merged = [ordered]@{}
  if ($Context.Config -is [Collections.IDictionary]) {
    foreach ($Key in $Context.Config.Keys) { $Merged[$Key] = $Context.Config[$Key] }
  }
  foreach ($Key in $SubmissionOptions.Keys) {
    if ($Key -cnotin $Allowed) {
      throw "Unsupported submission override '$Key'. Allowed keys: $($Allowed -join ', ')."
    }
    $Merged[$Key] = $SubmissionOptions[$Key]
  }
  return $Merged
}

function Get-TaskEffectView {
  param ($Context, [Collections.IDictionary]$Arguments)

  $HasSubmissionOverrides = $Arguments.ContainsKey('SubmissionOptions') -and $null -ne $Arguments['SubmissionOptions'] -and $Arguments['SubmissionOptions'].Count -gt 0
  if (-not ($Arguments.ContainsKey('CurrentState') -or $Arguments.ContainsKey('LastState') -or $Arguments.ContainsKey('InstallerFiles') -or $HasSubmissionOverrides)) {
    # The adopted release owns late signer observations, its saved log, and verified file evidence.
    return $Context
  }

  # The manifest engine annotates installer entries and the signature observer updates state.
  # Neither may modify the caller's snapshot or patch an unrelated, previously written log.
  $Prior = if ($Arguments.ContainsKey('LastState')) { $Arguments.LastState } else { $Context.LastState }
  $EffectiveConfig = if ($HasSubmissionOverrides) { Get-TaskEffectConfigView -Context $Context -SubmissionOptions $Arguments['SubmissionOptions'] } else { $Context.Config }
  $View = [pscustomobject]@{
    Name = $Context.Name; Config = $EffectiveConfig; Path = $Context.Path
    Services              = Get-TaskEffectField $Context Services
    PublicationResults    = [Collections.Generic.List[object]]::new()
    CurrentState          = Copy-Object ($Arguments.CurrentState ?? $Context.CurrentState)
    LastState             = Copy-Object ($Prior ?? @{})
    InstallerFiles        = Copy-Object ($Arguments.InstallerFiles ?? $Context.InstallerFiles)
    InstallerFileEvidence = $Context.InstallerFileEvidence
    InstallerSignatureRecords = [ordered]@{}; InstallerSignatureFiles = @{}; InstallerSignatureSources = @{}
    WrittenStatePath      = $null
    Logs                  = Get-TaskEffectField $Context Logs
    MessageEnabled        = $false
  }
  return $View
}

function Write-DumplingsTaskLog {
  <#
  .SYNOPSIS
    Write one message using the task's normal logging and notification settings.
  .PARAMETER Context
    Task context. Without a Logs collection, write to the console only.
  .PARAMETER Message
    Text to record. When supplying an ErrorRecord, use this to describe the failed operation.
  .PARAMETER Level
    Task log severity. Error does not throw. Verbose uses the task's existing verbose log behavior.
  .PARAMETER ErrorRecord
    Caught error to log at the selected level. Writes the formatted ErrorRecord (with script location) to the host; use -Verbose for the script stack trace.
  .PARAMETER NoNotify
    Record the log without refreshing the adopted state's notification.
  .OUTPUTS
    None.
  #>
  [CmdletBinding(DefaultParameterSetName = 'Text')]
  param (
    [Parameter(Mandatory)]$Context,
    [Parameter(Mandatory, ParameterSetName = 'Text')]
    [Parameter(ParameterSetName = 'Caught')][AllowEmptyString()][string]$Message,
    [ValidateScript({ $_ -in @('Verbose', 'Log', 'Info', 'Warning', 'Error') }, ErrorMessage = "Level '{0}' must be one of: Verbose, Log, Info, Warning, Error.")]
    [ArgumentCompleter({
        param($commandName, $parameterName, $wordToComplete, $commandAst, $fakeBoundParameters)
        $Prefix = if ($null -eq $wordToComplete) { '' } else { $wordToComplete.Trim("'", '"') }
        $Levels = [ordered]@{
          Verbose = 'Verbose diagnostic message (honors task verbose log setting)'
          Log     = 'Standard task log entry'
          Info    = 'Informational status message'
          Warning = 'Non-fatal warning message'
          Error   = 'Error-level log entry (does not throw)'
        }
        foreach ($Key in $Levels.Keys) {
          if ([string]::IsNullOrEmpty($Prefix) -or $Key -like "$Prefix*") {
            [System.Management.Automation.CompletionResult]::new($Key, $Key, [System.Management.Automation.CompletionResultType]::ParameterValue, $Levels[$Key])
          }
        }
      })]
    [string]$Level = 'Log',
    [Parameter(Mandatory, ParameterSetName = 'Caught')][System.Management.Automation.ErrorRecord]$ErrorRecord,
    [switch]$NoNotify
  )
  if ($PSCmdlet.ParameterSetName -eq 'Caught') {
    $Detail = $ErrorRecord.ToString()
    # A web error may format an entire response body. Keep that out of the task notification.
    if ($Detail -match '[\r\n]') { $Detail = ($ErrorRecord.Exception.Message.Trim() -split '\r\n|\r|\n', 2)[0] }
    $Message = if ($Message) { "${Message}: $Detail" } else { $Detail }
  }
  Write-TaskEffectConsole $Message $Level
  if ($PSCmdlet.ParameterSetName -eq 'Caught') { $ErrorRecord | Out-Host }
  if ($Level -ne 'Verbose') {
    $Logs = Get-TaskEffectField $Context Logs
    if ($null -ne $Logs) {
      $Prefix = $Level -eq 'Error' ? "`u{274C} " : ($Level -eq 'Warning' ? "`u{26A0}`u{FE0F} " : '')
      $null = $Logs.Add("${Prefix}${Message}")
      if (-not $NoNotify -and (Get-TaskEffectField $Context MessageEnabled)) { Send-DumplingsTaskMessage -Context $Context }
    }
  }

  if ($PSCmdlet.ParameterSetName -eq 'Caught') {
    $Invocation = $ErrorRecord.InvocationInfo
    if ($Invocation.ScriptName) { Write-Verbose "$($Invocation.ScriptName):$($Invocation.ScriptLineNumber):$($Invocation.OffsetInLine)" }
    if ($ErrorRecord.ScriptStackTrace) { Write-Verbose $ErrorRecord.ScriptStackTrace }
  }
}

function Write-DumplingsTaskWarning {
  <#
  .SYNOPSIS
    Log a caught task error once, write the formatted ErrorRecord (with location) to the host, and send its script location and stack to the verbose stream.
  .PARAMETER Context
    Task that owns the log and its notification settings.
  .PARAMETER ErrorRecord
    The original error from the catch block, usually $_.
  .PARAMETER Message
    Optional description of the operation that failed, such as 'Could not read the release notes'.
  .PARAMETER NoNotify
    Record the warning without refreshing the adopted state's notification.
  .OUTPUTS
    None. Use -Verbose to see the diagnostic location and stack without adding them to notifications.
  #>
  [CmdletBinding()]
  param (
    [Parameter(Mandatory)]$Context,
    [Parameter(Mandatory)][System.Management.Automation.ErrorRecord]$ErrorRecord,
    [ValidateNotNullOrEmpty()][string]$Message,
    [switch]$NoNotify
  )
  Write-DumplingsTaskLog @PSBoundParameters -Level Warning
}

function New-DumplingsTaskLogger {
  <#
  .SYNOPSIS
    Bind a task context to a message/level callback for synchronous helpers.
  .PARAMETER Context
    Task context or detached task view to log against.
  .PARAMETER NoNotify
    Record messages without refreshing the adopted state's notification.
  .OUTPUTS
    A scriptblock to invoke in the creating runspace.
  #>
  [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Creates an in-memory callback without invoking it.')]
  [OutputType([scriptblock])]
  param ([Parameter(Mandatory)]$Context, [switch]$NoNotify)

  $WriteTaskLog = Get-Command Write-DumplingsTaskLog -CommandType Function
  $Binding = @{ Context = $Context; NoNotify = $NoNotify }
  { param($Message, $Level) & $WriteTaskLog @Binding -Message $Message -Level $Level }.GetNewClosure()
}

function Get-TaskEffectRenderView {
  param ($Context, $CurrentState, $LastState, $Status, $Logs)

  @{ Config = (Get-TaskEffectField $Context Config) ?? @{}; CurrentState = $CurrentState; LastState = $LastState; Status = $Status; Logs = $Logs }
}

function Show-DumplingsTaskState {
  <#
  .SYNOPSIS
    Render a release snapshot to the console without adopting it or notifying anyone.
  .PARAMETER Context
    Task context supplying defaults for the render.
  .PARAMETER CurrentState
    Release snapshot. Defaults to the context's current state.
  .PARAMETER LastState
    Prior release. An explicit null means no previous release.
  .PARAMETER Status
    Status flags for the renderer. Defaults to the context flags.
  .PARAMETER Logs
    Log lines to render. An empty array suppresses the context log.
  #>
  [CmdletBinding()]
  param (
    [Parameter(Mandatory)]$Context,
    [ValidateNotNull()][Collections.IDictionary]$CurrentState = (Get-TaskEffectField $Context CurrentState),
    [AllowNull()][Collections.IDictionary]$LastState = (Get-TaskEffectField $Context LastState),
    [Alias('StatusFlags')][string[]]$Status = (Get-TaskEffectField $Context Status),
    [string[]]$Logs = (Get-TaskEffectField $Context Logs)
  )
  $View = Get-TaskEffectRenderView -Context $Context -CurrentState $CurrentState -LastState $LastState -Status $Status -Logs $Logs
  ConvertTo-PackageTaskMessage -Task $View -Format Markdown | Show-Markdown | ForEach-Object { Write-TaskEffectConsole $_ }
}

function Write-DumplingsTaskState {
  <#
  .SYNOPSIS
    Persist a prepared release when enabled, using the task's configured state format.
  .PARAMETER Context
    PackageTask owning the destination. With no overrides, signer observations belong to this task.
    With StateFormat 2, an optional IceSnapshot and SourceInputCursor travel with the
    immutable log. SnapshotId is set when the release is written or reused. Dry runs do not write.
  .PARAMETER CurrentState
    Complete release snapshot. Omit to use the task's current state.
  .PARAMETER LastState
    Prior signer history. Omit to use context history; pass null for first observation.
  .PARAMETER InstallerFiles
    Borrowed URL-to-path map for observing available installers. Defaults to the context map.
  #>
  [CmdletBinding()]
  param (
    [Parameter(Mandatory)]$Context,
    [ValidateNotNull()][Collections.IDictionary]$CurrentState,
    [AllowNull()][Collections.IDictionary]$LastState,
    [ValidateNotNull()][Collections.IDictionary]$InstallerFiles
  )
  $UseSnapshots = $Context.Config.StateFormat -eq 2
  if ($UseSnapshots -and (-not $Global:DumplingsPreference.EnableWrite -or $Global:DumplingsPreference['Dry'])) { return }
  $Task = Get-TaskEffectView $Context $PSBoundParameters
  Register-PackageTaskCachedInstallerSignature -Task $Task -Logger (New-DumplingsTaskLogger -Context $Task)
  if (-not $Global:DumplingsPreference.EnableWrite) { return }
  if ([string]::IsNullOrWhiteSpace([string]$Context.Path)) {
    Write-Log -Object "Skipping state write for in-memory task '$($Context.Name)' (no task directory)" -Level Verbose
    return
  }

  if ($UseSnapshots) {
    Write-DumplingsTaskSnapshot -Context $Context -CurrentState $Task.CurrentState
    return
  }

  $Stamp = Get-Date -AsUTC -Format "yyyyMMdd'T'HHmmss'Z'"
  $LogName = "Log_${Stamp}.yaml"
  $LogPath = Join-Path $Context.Path $LogName
  # Two explicit writes in the same second must not share a late-signature destination.
  if (Test-Path -LiteralPath $LogPath) {
    $LogName = "Log_${Stamp}_$([IO.Path]::GetRandomFileName()).yaml"
    $LogPath = Join-Path $Context.Path $LogName
  }
  Write-Log -Object "Writing current state to log file ${LogPath}"
  $Task.CurrentState | ConvertTo-Yaml -OutFile $LogPath -ErrorAction Stop
  $StatePath = Join-Path $Context.Path 'State.yaml'
  Write-Log -Object "Linking current state to the latest log file ${StatePath}"
  $null = New-Item -Path $StatePath -ItemType SymbolicLink -Value $LogName -Force -ErrorAction Stop
  $Task.WrittenStatePath = $LogPath
}

function Send-DumplingsTaskMessage {
  <#
  .SYNOPSIS
    Queue a rendered release snapshot or a distinct plain-text notification when messaging is enabled.
  .PARAMETER Context
    PackageTask owning the queue session and its coalescing ticket.
  .PARAMETER FollowLog
    Refresh the adopted state when subsequent task logs arrive. Cannot be combined with snapshot overrides.
  .PARAMETER CurrentState
    Complete release to render. Defaults to the context state.
  .PARAMETER LastState
    Prior snapshot for the renderer. An explicit null means no previous release.
  .PARAMETER Status
    Status flags for the renderer. Defaults to the context flags.
  .PARAMETER Logs
    Log lines to render. An empty array suppresses the context log.
  .PARAMETER Message
    Custom text. Does not replace any state notification or share its queue key.
  #>
  [CmdletBinding(DefaultParameterSetName = 'State')]
  param (
    [Parameter(Mandatory)]$Context,
    [Parameter(ParameterSetName = 'State')][switch]$FollowLog,
    [Parameter(ParameterSetName = 'State')][ValidateNotNull()][Collections.IDictionary]$CurrentState = (Get-TaskEffectField $Context CurrentState),
    [Parameter(ParameterSetName = 'State')][AllowNull()][Collections.IDictionary]$LastState = (Get-TaskEffectField $Context LastState),
    [Parameter(ParameterSetName = 'State')][Alias('StatusFlags')][string[]]$Status = (Get-TaskEffectField $Context Status),
    [Parameter(ParameterSetName = 'State')][string[]]$Logs = (Get-TaskEffectField $Context Logs),
    [Parameter(Mandatory, ParameterSetName = 'Custom')][AllowEmptyString()][string]$Message
  )
  if ($FollowLog) {
    foreach ($Name in 'CurrentState', 'LastState', 'Status', 'Logs') {
      if ($PSBoundParameters.ContainsKey($Name)) { throw '-FollowLog requires the adopted task state. Omit snapshot overrides.' }
    }
    $Context.MessageEnabled = $true
  }
  if (-not $Global:DumplingsPreference.EnableMessage) { return }
  $Custom = $PSCmdlet.ParameterSetName -eq 'Custom'
  try {
    if ($Custom) {
      $null = Send-QueuedTelegramMessage -Message $Message
      return
    }
    $Identifier = Get-PackageTaskIdentifier -Config $Context.Config -Fallback $Context.Name
    $SessionKey = "PackageState:${Identifier}:$($Context.MessageSessionGeneration)"
    $View = Get-TaskEffectRenderView -Context $Context -CurrentState $CurrentState -LastState $LastState -Status $Status -Logs $Logs
    # Only the immutable rendered text crosses the queue boundary.
    $Text = ConvertTo-PackageTaskMessage -Task $View -Format Telegram
    if ($Context.LastQueuedSessionKey -ceq $SessionKey -and $Context.LastQueuedMessage -ceq $Text -and $Context.LastQueuedTicket -and $Context.LastQueuedTicket.State -notin @('Failed', 'Cancelled', 'Superseded')) { return }
    $Context.LastQueuedTicket = Send-QueuedTelegramMessage -Message $Text -AsMarkdown -QueueKey $SessionKey -SessionKey $SessionKey
    $Context.LastQueuedSessionKey = $SessionKey
    $Context.LastQueuedMessage = $Text
  } catch {
    Write-DumplingsTaskLog -Context $Context -Message "Failed to send $($Custom ? 'custom' : 'default') message: ${_}" -Level Error -NoNotify
  }
}

function Reset-DumplingsTaskMessage {
  <#
  .SYNOPSIS
    Start a fresh notification session without cancelling queued generations or changing follow-log mode.
  .PARAMETER Context
    Task context with a MessageSessionGeneration counter.
  #>
  [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Changes only the in-memory notification session for this context.')]
  param ([Parameter(Mandatory)]$Context)

  $Context.MessageSessionGeneration++
  if ($Context.PSObject.Properties['MessageSession'] -or ($Context -is [Collections.IDictionary] -and $Context.Contains('MessageSession'))) {
    $Context.MessageSession = [Collections.Generic.List[Tuple[string, long]]]::new()
  }
}

function Submit-DumplingsTaskManifest {
  <#
  .SYNOPSIS
    Claim the task's WinGet destination and submit the selected release using normal runner policy.
  .PARAMETER Context
    PackageTask owning configuration and the submission claim. EnableSubmit is required even for dry runs.
  .PARAMETER CurrentState
    Complete release snapshot for all manifest helpers. Omit to use context state.
  .PARAMETER LastState
    Prior state for submission and signer comparisons. An explicit null means no prior history.
  .PARAMETER InstallerFiles
    Borrowed URL-to-path map. Defaults to the context's registered files.
  #>
  [CmdletBinding()]
  param (
    [Parameter(Mandatory)]$Context,
    [ValidateNotNull()][Collections.IDictionary]$CurrentState,
    [AllowNull()][Collections.IDictionary]$LastState,
    [ValidateNotNull()][Collections.IDictionary]$InstallerFiles,
    [AllowNull()][Collections.IDictionary]$SubmissionOptions
  )
  if (-not $Global:DumplingsPreference.EnableSubmit) { return }
  $EffectiveConfig = Get-TaskEffectConfigView -Context $Context -SubmissionOptions $SubmissionOptions
  if (-not ($EffectiveConfig.Contains('WinGetPackageIdentifier') -or $EffectiveConfig.Contains('WinGetIdentifier'))) { return }
  $Bindings = Get-TaskEffectField $Context Services
  if ($Bindings -and $Bindings.Keys -ccontains 'publish') {
    $PubProvider = Get-DumplingsTaskDeliveryProvider -Kind 'Publication'
    if (-not $PubProvider -or -not $PubProvider.Contains('InvokePublication') -or -not $PubProvider.Contains('SaveReceipt')) {
      throw 'No publication delivery provider is registered for bound task publications.'
    }
    # An explicit empty selection disables publication, rather than falling back
    # to global repository preferences. Each target gets an independent view.
    $Task = Get-TaskEffectView $Context $PSBoundParameters
    $Failures = [Collections.Generic.List[Exception]]::new()
    foreach ($Publication in $Bindings['publish']) {
      try {
        $SkipAnalysis = $Global:DumplingsPreference.SkipInstallerAnalysis -or $EffectiveConfig.SkipInstallerAnalysis
        $OutputRoot = Get-Variable DumplingsOutput -Scope Global -ValueOnly -ErrorAction Ignore
        $OutputRoot ??= Join-Path $PWD 'Outputs'
        $OutputPath = Join-Path (Join-Path (Join-Path $OutputRoot 'WinGet') $Task.Name) $Publication.Id
        $Result = & $PubProvider['InvokePublication'] $Publication $Task ([bool]$Global:DumplingsPreference['Dry']) $OutputPath ([bool]$SkipAnalysis) (New-DumplingsTaskLogger -Context $Task)
        $Results = Get-TaskEffectField $Task PublicationResults
        if ($null -ne $Results) { $Results.Add($Result) }
        & $PubProvider['SaveReceipt'] $Task $Result
        $Link = if ($Result['PullRequestUrl']) { " - $($Result.PullRequestUrl)" } else { '' }
        Write-DumplingsTaskLog -Context $Task -Message "Publication '$($Publication.Id)': $($Result.Status)$Link" -Level Info
      } catch {
        $Failures.Add($_.Exception)
        Write-DumplingsTaskWarning -Context $Task -Message "Publication '$($Publication.Id)' failed" -ErrorRecord $_
      }
    }
    if ($Failures.Count) { throw [AggregateException]::new('One or more manifest publications failed; successful target receipts were retained.', $Failures) }
    return
  }
  [string]$Identifier = Get-PackageTaskIdentifier -Config $EffectiveConfig
  if ([string]::IsNullOrWhiteSpace($Identifier)) { throw 'The effective WinGet submission identifier is null or empty' }
  $LegacyProvider = Get-DumplingsTaskDeliveryProvider -Kind 'Legacy'
  if (-not $LegacyProvider -or -not $LegacyProvider.Contains('SendManifest')) {
    throw 'No legacy manifest submission provider is registered.'
  }
  $Task = Get-TaskEffectView $Context $PSBoundParameters
  $IsDynamic = [bool](Get-TaskEffectField $Context IsDynamic)
  $ParentTask = Get-TaskEffectField $Context ParentTask
  $AllowOwners = if ($IsDynamic -and -not [string]::IsNullOrWhiteSpace([string]$ParentTask)) { @([string]$ParentTask) } else { @() }
  if ((Get-Command -Name Test-DumplingsCoordinatorRpc -ErrorAction Ignore) -and (Test-DumplingsCoordinatorRpc)) {
    $ClaimResult = if ($LegacyProvider.Contains('RequestClaim')) {
      & $LegacyProvider['RequestClaim'] $Identifier $Context.Name $AllowOwners $Global:DumplingsStorage
    } else {
      Invoke-DumplingsCoordinatorRpc -Method 'core.claim.acquire' -Params @{
        Namespace  = 'winget.submission'
        Key        = $Identifier
        Owner      = $Context.Name
        AllowOwner = $AllowOwners
      }
    }
    if (-not [bool]$ClaimResult['Acquired']) {
      $Owner = [string]$ClaimResult['Owner']
      Write-DumplingsTaskLog -Context $Task -Message "Skipping WinGet submission for ${Identifier}; task '${Owner}' already owns the submission claim" -Level Warning
      return
    }
  } else {
    $Claims = if ($LegacyProvider.Contains('GetClaimRegistry')) {
      & $LegacyProvider['GetClaimRegistry'] $Global:DumplingsStorage
    } elseif ($Global:DumplingsStorage) {
      $Global:DumplingsStorage['__DumplingsWinGetSubmissionClaims']
    } else { $null }
    if ($Claims -isnot [Collections.Concurrent.ConcurrentDictionary[string, string]]) { throw 'The runner-wide WinGet submission claim registry is unavailable or invalid' }

    [string]$Owner = $null
    if (-not $Claims.TryAdd($Identifier, $Context.Name)) {
      $null = $Claims.TryGetValue($Identifier, [ref]$Owner)
      $OwnedByParent = $IsDynamic -and -not [string]::IsNullOrWhiteSpace([string]$ParentTask) -and $Owner -ceq [string]$ParentTask
      if ($Owner -cne $Context.Name -and -not $OwnedByParent) {
        Write-DumplingsTaskLog -Context $Task -Message "Skipping WinGet submission for ${Identifier}; task '${Owner}' already owns the submission claim" -Level Warning
        return
      }
    }
  }
  Write-DumplingsTaskLog -Context $Task -Message 'Submitting WinGet manifests' -Level Info
  $SkipAnalysis = $Global:DumplingsPreference.SkipInstallerAnalysis -or $EffectiveConfig.SkipInstallerAnalysis
  & $LegacyProvider['SendManifest'] $Task ([bool]$SkipAnalysis) (New-DumplingsTaskLogger -Context $Task)
}

function Resume-DumplingsTaskSubmission {
  <#
  .SYNOPSIS
    Handle submission intent for the latest accepted release after a source confirms no update.
  .PARAMETER Context
    Package task context that loaded the accepted snapshot.
  .PARAMETER SourceVersion
    Source cursor that just returned no update. Must match the accepted source version.
  .PARAMETER InstallerUrl
    Expected version-pinned installer URL for this source version.
  .OUTPUTS
    True if a pending intent handled this poll, even when submission is disabled.
  #>
  [CmdletBinding()]
  [OutputType([bool])]
  param (
    [Parameter(Mandatory)]$Context,
    [Parameter(Mandatory)][string]$SourceVersion,
    [Parameter(Mandatory)][string]$InstallerUrl
  )

  $Preference = $Global:DumplingsPreference
  if ($Context.Config.StateFormat -ne 2 -or $Preference['Dry'] -or !$Context.SnapshotId -or
    $SourceVersion -cne $Context.LastState.Version -or !$Context.LastState.FullSubmissionIntent) { return $false }
  $Intent = $Context.LastState.FullSubmissionIntent
  $ReferenceId = $Context.Config['WinGetPackageIdentifier'] ?? $Context.Config['WinGetIdentifier']
  $LegacyProvider = Get-DumplingsTaskDeliveryProvider -Kind 'Legacy'
  if (-not $LegacyProvider -or -not $LegacyProvider.Contains('GetRepository')) {
    throw 'No legacy manifest submission provider is registered.'
  }
  $Repository = & $LegacyProvider['GetRepository'] $Context.Config $true
  if ($Intent.ReferenceIdentifier -cne $ReferenceId -or $Intent.PackageIdentifier -cne (Get-PackageTaskIdentifier -Config $Context.Config) -or
    $Intent.PackageVersion -cne ($Context.LastState.RealVersion ?? $Context.LastState.Version) -or
    !(Test-ObjectValueEqual -Left $Intent.Repository -Right $Repository)) {
    throw 'The saved full submission intent does not match the current WinGet profile.'
  }
  $Receipts = $Context.TaskData['Submissions']
  $Receipt = ${Receipts}?["Log_$($Context.SnapshotId)"]
  if ($Receipt.PackageIdentifier -ceq $Intent.PackageIdentifier -and $Receipt.PackageVersion -ceq $Intent.PackageVersion -and
    ($Receipt.Status -in 'NoChanges', 'AlreadyPublished' -or ($Receipt.Status -eq 'Submitted' -and $Receipt.PullRequestNumber -gt 0))) { return $false }
  if ($Preference['EnableWrite'] -and $Preference['EnableSubmit']) {
    if (@($Context.LastState.Installer).Count -ne 1 -or $Context.LastState.Installer[0].InstallerUrl -cne $InstallerUrl) {
      throw 'The saved full submission does not contain the expected version-pinned installer URL.'
    }
    $Context.CurrentState = Copy-Object $Context.LastState
    Submit-DumplingsTaskManifest -Context $Context
  }
  return $true
}

if (Get-Command -Name Register-InstallerSignatureHostAdapter -ErrorAction Ignore) {
  Register-InstallerSignatureHostAdapter `
    -LoggerFactory { param($Task) New-DumplingsTaskLogger -Context $Task } `
    -GetTaskData { param($Task) Get-DumplingsTaskData -Context $Task } `
    -SaveTaskData { param($Task) Save-DumplingsTaskData -Context $Task }
}

Export-ModuleMember -Function Register-DumplingsTaskDeliveryProvider, Get-DumplingsTaskDeliveryProvider, Write-DumplingsTaskLog, Write-DumplingsTaskWarning, New-DumplingsTaskLogger, Show-DumplingsTaskState, Write-DumplingsTaskState, Send-DumplingsTaskMessage, Reset-DumplingsTaskMessage, Submit-DumplingsTaskManifest, Resume-DumplingsTaskSubmission

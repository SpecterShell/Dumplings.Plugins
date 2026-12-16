# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.6

# Keep delivery provider scriptblocks strictly runspace-local so module-bound
# scriptblocks from one worker runspace are never invoked concurrently or after
# teardown from another ThreadJob runspace.
$Script:TaskDeliveryProviderRegistry = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::OrdinalIgnoreCase)
$Script:DumplingsPluginConfiguration = Import-PowerShellDataFile -LiteralPath (Join-Path $PSScriptRoot '../../Defaults.psd1')

function Add-DumplingsSecretVariants {
  param (
    [Parameter(Mandatory)][string]$Value,
    [Parameter(Mandatory)][AllowEmptyCollection()][Collections.Generic.HashSet[string]]$Collected
  )

  $null = $Collected.Add($Value)
  $UriEscaped = [Uri]::EscapeDataString($Value)
  if ($UriEscaped -cne $Value) {
    $null = $Collected.Add($UriEscaped)
    $UriEscapedLower = [regex]::Replace($UriEscaped, '%[0-9A-F]{2}', { param($m) $m.Value.ToLowerInvariant() })
    if ($UriEscapedLower -cne $UriEscaped) { $null = $Collected.Add($UriEscapedLower) }
  }
  $FormEncoded = [Net.WebUtility]::UrlEncode($Value)
  if ($FormEncoded -cne $Value) {
    $null = $Collected.Add($FormEncoded)
    $FormEncodedLower = [regex]::Replace($FormEncoded, '%[0-9A-F]{2}', { param($m) $m.Value.ToLowerInvariant() })
    if ($FormEncodedLower -cne $FormEncoded) { $null = $Collected.Add($FormEncodedLower) }
  }
}

function Get-DumplingsSecretStrings {
  param (
    $Node,
    [Collections.Generic.HashSet[string]]$Collected,
    [string]$KeyName = '',
    [bool]$UnderCredentialKey = $false
  )

  if ($null -eq $Node) { return }
  $IsCredKey = $UnderCredentialKey -or ($KeyName -imatch 'secret|token|key|pass|pwd|auth|cookie|cred|bearer|private|webhook|pin')
  if ($Node -is [string]) {
    $Trimmed = $Node.Trim()
    if ([string]::IsNullOrEmpty($Trimmed)) { return }
    if ($Trimmed -iin @('true', 'false', 'null', 'none')) { return }
    $MinLen = if ($IsCredKey) { 3 } else { 12 }
    if ($Trimmed.Length -ge $MinLen) {
      Add-DumplingsSecretVariants -Value $Trimmed -Collected $Collected
    }
    return
  }
  if ($IsCredKey -and ($Node -is [int] -or $Node -is [long] -or $Node -is [decimal] -or $Node -is [double] -or $Node -is [uint32] -or $Node -is [uint64])) {
    $NumText = [Convert]::ToString($Node, [Globalization.CultureInfo]::InvariantCulture)
    if (-not [string]::IsNullOrWhiteSpace($NumText) -and $NumText.Length -ge 3) {
      Add-DumplingsSecretVariants -Value $NumText -Collected $Collected
    }
    return
  }
  if ($Node -is [Collections.IDictionary]) {
    # Use GetEnumerator() rather than .Values so a key literally named 'Values' cannot shadow enumeration.
    foreach ($Entry in $Node.GetEnumerator()) {
      $ChildKey = [string]$Entry.Key
      $ChildCred = $UnderCredentialKey -or ($ChildKey -imatch 'secret|token|key|pass|pwd|auth|cookie|cred|bearer|private|webhook|pin')
      Get-DumplingsSecretStrings -Node $Entry.Value -Collected $Collected -KeyName $ChildKey -UnderCredentialKey $ChildCred
    }
    return
  }
  if ($Node -is [Collections.IEnumerable]) {
    foreach ($Item in $Node) {
      Get-DumplingsSecretStrings -Node $Item -Collected $Collected -KeyName $KeyName -UnderCredentialKey $UnderCredentialKey
    }
  }
}

function Protect-DumplingsNotificationText {
  [OutputType([string])]
  param (
    [AllowNull()][AllowEmptyString()][string]$Text,
    [int]$MaximumLength = 500
  )

  if ([string]::IsNullOrEmpty($Text)) { return '' }
  $Sanitized = $Text

  $Secrets = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  $SecretVar = Get-Variable -Name DumplingsSecret -Scope Global -ErrorAction Ignore
  if ($SecretVar -and $null -ne $SecretVar.Value) {
    Get-DumplingsSecretStrings -Node $SecretVar.Value -Collected $Secrets
  }
  foreach ($EnvName in 'GH_DUMPLINGS_TOKEN', 'GITHUB_TOKEN', 'TG_BOT_TOKEN', 'MT_BOT_TOKEN') {
    $Val = [Environment]::GetEnvironmentVariable($EnvName)
    if (-not [string]::IsNullOrWhiteSpace($Val) -and $Val.Length -ge 3) {
      Add-DumplingsSecretVariants -Value $Val -Collected $Secrets
    }
  }
  foreach ($Secret in @($Secrets | Sort-Object Length -Descending)) {
    if ($Sanitized.Contains($Secret, [StringComparison]::Ordinal)) {
      $Sanitized = $Sanitized.Replace($Secret, '<redacted>')
    }
  }

  $Sanitized = [regex]::Replace($Sanitized, '\bbot\d+:[A-Za-z0-9_-]{16,}\b', 'bot<redacted>')
  $Sanitized = [regex]::Replace($Sanitized, '\b(?:gh[pousr]_[A-Za-z0-9_]{16,}|github_pat_[A-Za-z0-9_]{16,})\b', '<redacted>')
  $Sanitized = [regex]::Replace($Sanitized, '(?i)\b(Bearer\s+)\S+', '$1<redacted>')

  if ($MaximumLength -gt 0 -and $Sanitized.Length -gt $MaximumLength) {
    $Sanitized = $Sanitized.Substring(0, $MaximumLength) + '...[truncated]'
  }
  return $Sanitized
}

function Format-DumplingsNotificationErrorLine {
  [OutputType([string])]
  param (
    [Parameter(Mandatory)][System.Management.Automation.ErrorRecord]$ErrorRecord,
    [string]$Prefix
  )

  $Detail = $ErrorRecord.ToString()
  if ($Detail -match '[\r\n]') {
    $ExceptionMsg = if ($ErrorRecord.Exception -and -not [string]::IsNullOrWhiteSpace($ErrorRecord.Exception.Message)) {
      $ErrorRecord.Exception.Message.Trim()
    } else {
      $Detail.Trim()
    }
    $Detail = ($ExceptionMsg -split '\r\n|\r|\n', 2)[0]
  }
  $Combined = if (-not [string]::IsNullOrWhiteSpace($Prefix)) {
    "${Prefix}: ${Detail}"
  } else {
    $Detail
  }
  return Protect-DumplingsNotificationText -Text $Combined
}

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
  $Allowed = @('IgnorePRCheck', 'WinGetIdentifier', 'WinGetNewPackageIdentifier', 'RemoveLastVersion', 'HistoricalUpdate', 'WinGetExistingPackageAction')
  $Merged = [ordered]@{}
  if ($Context.Config -is [Collections.IDictionary]) {
    foreach ($Key in $Context.Config.Keys) { $Merged[$Key] = $Context.Config[$Key] }
  }
  foreach ($Key in $SubmissionOptions.Keys) {
    if ($Key -cnotin $Allowed) {
      throw "Unsupported submission override '$Key'. Allowed keys: $($Allowed -join ', ')."
    }
    if ($Key -ceq 'HistoricalUpdate' -and $SubmissionOptions[$Key] -isnot [bool]) {
      throw 'Submission override HistoricalUpdate must be a boolean.'
    }
    if ($Key -ceq 'RemoveLastVersion' -and $SubmissionOptions[$Key] -isnot [bool]) {
      throw 'Submission override RemoveLastVersion must be a boolean.'
    }
    if ($Key -ceq 'WinGetExistingPackageAction' -and [string]$SubmissionOptions[$Key] -cnotin 'NewPullRequest', 'UpdatePullRequest') {
      throw "Submission override WinGetExistingPackageAction must be NewPullRequest or UpdatePullRequest."
    }
    $Merged[$Key] = $SubmissionOptions[$Key]
  }
  return $Merged
}

function Register-DumplingsInstallerVerification {
  <#
  .SYNOPSIS
    Register lazy checksum and/or detached cryptographic signature verification for one installer URL.
  .DESCRIPTION
    Validates all options and static Config.InstallerVerification policy floors eagerly without
    performing network requests. Cryptographic trust roots must be pinned statically in
    Config.InstallerVerification.TrustRoots and referenced by name.
  #>
  [CmdletBinding()]
  param (
    [Parameter(Mandatory)]$Context,
    [Parameter(Mandatory)][string]$InstallerUrl,
    [string]$ExpectedHash,
    [ValidateSet('', 'SHA256', 'SHA384', 'SHA512')][string]$ChecksumAlgorithm = '',
    [ValidateSet('Auto', 'Base64', 'Bare')][string]$ChecksumFormat = 'Auto',
    [string]$ChecksumUrl,
    [string]$ChecksumText,
    [string]$ChecksumFileName,
    [switch]$RequireFilenameMatch,
    [string]$ChecksumSignatureUrl,
    [string]$ChecksumSignatureText,
    [switch]$ChecksumClearsigned,
    [string]$ChecksumTrustRoot,
    [string]$SignatureUrl,
    [string]$SignatureText,
    [string]$SignaturePath,
    [string]$SignatureTrustRoot,
    [string]$ExpectedVersion,
    [Collections.IDictionary]$Headers,
    [ValidateSet('', 'Enforce', 'Warn')][string]$Mode = '',
    [switch]$AllowHttpSignedSidecar
  )

  $TaskConfig = Get-TaskEffectField $Context Config
  $VerConfig = if ($TaskConfig -is [Collections.IDictionary] -and $TaskConfig.Contains('InstallerVerification')) {
    $TaskConfig['InstallerVerification']
  } else { $null }
  $TaskPath = [string](Get-TaskEffectField $Context Path)
  $ResolvedConfig = Resolve-InstallerVerificationConfig -Config $VerConfig -TaskRootPath $TaskPath

  $RawSpec = [ordered]@{}
  if ($PSBoundParameters.ContainsKey('ExpectedHash')) { $RawSpec['ExpectedHash'] = $ExpectedHash }
  if ($PSBoundParameters.ContainsKey('ChecksumAlgorithm') -and $ChecksumAlgorithm) { $RawSpec['ChecksumAlgorithm'] = $ChecksumAlgorithm }
  if ($PSBoundParameters.ContainsKey('ChecksumFormat')) { $RawSpec['ChecksumFormat'] = $ChecksumFormat }
  if ($PSBoundParameters.ContainsKey('ChecksumUrl')) { $RawSpec['ChecksumUrl'] = $ChecksumUrl }
  if ($PSBoundParameters.ContainsKey('ChecksumText')) { $RawSpec['ChecksumText'] = $ChecksumText }
  if ($PSBoundParameters.ContainsKey('ChecksumFileName')) { $RawSpec['ChecksumFileName'] = $ChecksumFileName }
  if ($RequireFilenameMatch) { $RawSpec['RequireFilenameMatch'] = $true }
  if ($PSBoundParameters.ContainsKey('ChecksumSignatureUrl')) { $RawSpec['ChecksumSignatureUrl'] = $ChecksumSignatureUrl }
  if ($PSBoundParameters.ContainsKey('ChecksumSignatureText')) { $RawSpec['ChecksumSignatureText'] = $ChecksumSignatureText }
  if ($ChecksumClearsigned) { $RawSpec['ChecksumClearsigned'] = $true }
  if ($PSBoundParameters.ContainsKey('ChecksumTrustRoot')) { $RawSpec['ChecksumTrustRoot'] = $ChecksumTrustRoot }
  if ($PSBoundParameters.ContainsKey('SignatureUrl')) { $RawSpec['SignatureUrl'] = $SignatureUrl }
  if ($PSBoundParameters.ContainsKey('SignatureText')) { $RawSpec['SignatureText'] = $SignatureText }
  if ($PSBoundParameters.ContainsKey('SignaturePath')) { $RawSpec['SignaturePath'] = $SignaturePath }
  if ($PSBoundParameters.ContainsKey('SignatureTrustRoot')) { $RawSpec['SignatureTrustRoot'] = $SignatureTrustRoot }
  if ($PSBoundParameters.ContainsKey('ExpectedVersion')) { $RawSpec['ExpectedVersion'] = $ExpectedVersion }
  if ($PSBoundParameters.ContainsKey('Headers') -and $null -ne $Headers) { $RawSpec['Headers'] = $Headers }
  if ($PSBoundParameters.ContainsKey('Mode') -and $Mode) { $RawSpec['Mode'] = $Mode }
  if ($AllowHttpSignedSidecar) { $RawSpec['AllowHttpSignedSidecar'] = $true }

  $Spec = New-InstallerVerificationSpec -InstallerUrl $InstallerUrl -RawSpec $RawSpec -ResolvedConfig $ResolvedConfig
  $Registry = Get-TaskEffectField $Context InstallerVerifications
  if ($Registry -isnot [Collections.IDictionary]) {
    $Registry = New-InstallerOrdinalDictionary
    if ($Context -is [Collections.IDictionary]) {
      $Context['InstallerVerifications'] = $Registry
    } elseif ($Context.PSObject.Properties['InstallerVerifications']) {
      $Context.InstallerVerifications = $Registry
    } else {
      Add-Member -InputObject $Context -MemberType NoteProperty -Name InstallerVerifications -Value $Registry -Force
    }
  }
  if ($Registry.Contains($Spec.InstallerUrl)) {
    $Existing = $Registry[$Spec.InstallerUrl]
    if ($Existing.PolicyDigest -cne $Spec.PolicyDigest) {
      throw "Conflicting installer verification registration for '$($Spec.InstallerUrl)'."
    }
    return
  }
  $Registry[$Spec.InstallerUrl] = $Spec
}

function Get-TaskEffectView {
  param ($Context, [Collections.IDictionary]$Arguments)

  $HasSubmissionOverrides = $Arguments.ContainsKey('SubmissionOptions') -and $null -ne $Arguments['SubmissionOptions'] -and $Arguments['SubmissionOptions'].Count -gt 0
  if (-not ($Arguments.ContainsKey('CurrentState') -or $Arguments.ContainsKey('LastState') -or $Arguments.ContainsKey('InstallerFiles') -or $Arguments.ContainsKey('InstallerVerifications') -or $HasSubmissionOverrides)) {
    # The adopted release owns late signer observations, its saved log, and verified file evidence.
    return $Context
  }

  # The manifest engine annotates installer entries and the signature observer updates state.
  # Neither may modify the caller's snapshot or patch an unrelated, previously written log.
  $Prior = if ($Arguments.ContainsKey('LastState')) { $Arguments.LastState } else { $Context.LastState }
  $EffectiveConfig = if ($HasSubmissionOverrides) { Get-TaskEffectConfigView -Context $Context -SubmissionOptions $Arguments['SubmissionOptions'] } else { $Context.Config }
  $ViewCurrentState = Copy-Object ($Arguments.CurrentState ?? $Context.CurrentState)
  $ViewFiles = Copy-InstallerOrdinalDictionary ($Arguments.InstallerFiles ?? $Context.InstallerFiles)
  $CtxVerifications = Get-TaskEffectField $Context InstallerVerifications
  $ViewVerifications = if ($Arguments.ContainsKey('InstallerVerifications') -and $null -ne $Arguments['InstallerVerifications']) {
    Copy-InstallerOrdinalDictionary $Arguments['InstallerVerifications']
  } elseif ($Arguments.ContainsKey('CurrentState') -and $null -ne $CtxVerifications) {
    # Only carry registrations matching canonical URLs in the overridden CurrentState.
    $AllowedUrls = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($Row in @($ViewCurrentState['Installer'])) {
      if ($Row -is [Collections.IDictionary] -and -not [string]::IsNullOrWhiteSpace([string]$Row['InstallerUrl'])) {
        try { $null = $AllowedUrls.Add((Get-InstallerVerificationUrlKey -Uri ([string]$Row['InstallerUrl']))) } catch { $null = $_ }
      }
    }
    $Filtered = New-InstallerOrdinalDictionary
    foreach ($Pair in $CtxVerifications.GetEnumerator()) {
      $K = Get-InstallerVerificationUrlKey -Uri ([string]$Pair.Key)
      if ($AllowedUrls.Contains($K)) { $Filtered[$K] = Copy-Object -Value $Pair.Value }
    }
    $Filtered
  } else {
    Copy-InstallerOrdinalDictionary $CtxVerifications
  }
  $ContextScriptPath = [string](Get-TaskEffectField $Context ScriptPath)
  $HasDiskOwner = -not [string]::IsNullOrWhiteSpace($ContextScriptPath) -and ($Context.PSObject.Properties['TaskData'] -or ($Context -is [Collections.IDictionary] -and $Context.Contains('TaskData')))
  $IsSecondarySubmission = [bool](
    $Arguments.ContainsKey('CurrentState') -or
    ($HasSubmissionOverrides -and $Arguments['SubmissionOptions'].Contains('WinGetIdentifier'))
  )
  $SharedResults = Get-TaskEffectField $Context PublicationResults
  if ($null -eq $SharedResults) { $SharedResults = [Collections.Generic.List[object]]::new() }
  $View = [pscustomobject]@{
    Name                   = $Context.Name; Config = $EffectiveConfig; Path = $Context.Path
    ScriptPath             = if ($HasDiskOwner -and -not $IsSecondarySubmission) { $ContextScriptPath } else { $null }
    StateOwner             = if ($HasDiskOwner -and -not $IsSecondarySubmission) { $Context } else { $null }
    IsSecondarySubmission  = $IsSecondarySubmission
    SnapshotId             = if (-not $IsSecondarySubmission) { Get-TaskEffectField $Context SnapshotId } else { $null }
    ParentTask             = Get-TaskEffectField $Context ParentTask
    IsDynamic              = [bool](Get-TaskEffectField $Context IsDynamic)
    Services               = Get-TaskEffectField $Context Services
    PublicationResults     = $SharedResults
    CurrentState           = $ViewCurrentState
    LastState              = Copy-Object ($Prior ?? @{})
    InstallerFiles         = $ViewFiles
    InstallerFileEvidence  = $Context.InstallerFileEvidence
    InstallerVerifications = $ViewVerifications
    InstallerSignatureRecords = [ordered]@{}; InstallerSignatureFiles = @{}; InstallerSignatureSources = @{}
    WrittenStatePath       = $null
    Logs                   = Get-TaskEffectField $Context Logs
    MessageEnabled         = $false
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
    $Message = Format-DumplingsNotificationErrorLine -ErrorRecord $ErrorRecord -Prefix $Message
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
  $TaskVerConfig = if ($Task.Config -is [Collections.IDictionary] -and $Task.Config.Contains('InstallerVerification')) { $Task.Config['InstallerVerification'] } else { $null }
  $TaskVerifications = Get-TaskEffectField $Task InstallerVerifications
  if ($null -ne $TaskVerConfig -or ($null -ne $TaskVerifications -and $TaskVerifications.Count -gt 0)) {
    $RawAcq = if ($Task.Config -is [Collections.IDictionary] -and $Task.Config.Contains('WinGetInstallerAcquisitionPolicy')) {
      [string]$Task.Config['WinGetInstallerAcquisitionPolicy']
    } else { '' }
    $AcquisitionPolicy = Resolve-InstallerAcquisitionPolicy -Policy $RawAcq
    $StagingLogger = {
      param($Message, $Level)
      Write-DumplingsTaskLog -Context $Task -Message $Message -Level $Level -NoNotify
    }.GetNewClosure()
    $Verified = Invoke-PackageTaskInstallerVerification -CandidateState $Task.CurrentState `
      -VerificationConfig $TaskVerConfig -Verifications $TaskVerifications `
      -TaskRootPath ([string]$Task.Path) -AcquisitionPolicy $AcquisitionPolicy `
      -ExistingFileMaps @($Task.InstallerFiles) -ExistingFileEvidence ($Task.InstallerFileEvidence ?? (New-InstallerPathDictionary)) `
      -Services (Get-TaskEffectField $Task Services) -Logger $StagingLogger
    if ($Verified.Protected) {
      $Task.CurrentState = $Verified.CandidateState
      foreach ($Pair in $Verified.StagedFiles.GetEnumerator()) {
        $Context.InstallerFiles[$Pair.Key] = $Pair.Value
        if (-not [object]::ReferenceEquals($Task, $Context)) { $Task.InstallerFiles[$Pair.Key] = $Pair.Value }
      }
      foreach ($EvPath in $Verified.FileEvidence.Keys) {
        Merge-InstallerFileEvidence -Destination $Context.InstallerFileEvidence -Path $EvPath -Entry $Verified.FileEvidence[$EvPath]
        if (-not [object]::ReferenceEquals($Task, $Context) -and -not [object]::ReferenceEquals($Task.InstallerFileEvidence, $Context.InstallerFileEvidence)) {
          Merge-InstallerFileEvidence -Destination $Task.InstallerFileEvidence -Path $EvPath -Entry $Verified.FileEvidence[$EvPath]
        }
      }
    }
  }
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

function Get-DumplingsTaskMessageTransports {
  [OutputType([string[]])]
  param ()

  $Result = [Collections.Generic.List[string]]::new()
  $Seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  $Configured = if ($Script:DumplingsPluginConfiguration -and $null -ne $Script:DumplingsPluginConfiguration['Transports']) {
    @($Script:DumplingsPluginConfiguration['Transports'])
  } else {
    @('Telegram')
  }
  foreach ($Entry in $Configured) {
    $Name = [string]$Entry
    if ([string]::IsNullOrWhiteSpace($Name)) { continue }
    if ($Seen.Add($Name)) {
      $Result.Add($Name)
    }
  }
  if ($Result.Count -eq 0) {
    return [string[]]@('Telegram')
  }
  return [string[]]$Result.ToArray()
}

function Sync-DumplingsRemoteTicketState {
  param ([AllowNull()]$Ticket)

  if ($null -eq $Ticket) { return }
  if (-not ($Ticket.PSObject.Properties['IsRemote'] -and [bool]$Ticket.IsRemote)) { return }
  if ($Ticket.PSObject.Properties['IsCompleted'] -and [bool]$Ticket.IsCompleted) { return }
  if (-not ((Get-Command -Name 'Test-DumplingsCoordinatorRpc' -ErrorAction Ignore) -and (Test-DumplingsCoordinatorRpc))) { return }
  try {
    $StateRes = Invoke-DumplingsCoordinatorRpc -Method 'messaging.ticket-state' -Params @{ RequestId = $Ticket.RequestId.ToString() } -TimeoutMilliseconds 2000
    if ($null -eq $StateRes) {
      Write-TaskEffectConsole "Coordinator ticket-state lookup returned empty response for '$($Ticket.RequestId)'; retaining prior deduplication state to avoid duplicate sends." 'Warning'
      return
    }
    if (-not [bool]$StateRes['Found']) {
      Write-TaskEffectConsole "Coordinator ticket-state lookup reported ticket '$($Ticket.RequestId)' not found; retaining prior deduplication state to avoid replaying uncertain delivery." 'Warning'
      return
    }
    if (-not [string]::IsNullOrWhiteSpace([string]$StateRes['State'])) {
      $ParsedState = [Dumplings.Messaging.MessageQueueRequestState]$StateRes['State']
      [Nullable[guid]]$SupersededBy = if ($StateRes.ContainsKey('SupersededByRequestId') -and -not [string]::IsNullOrWhiteSpace([string]$StateRes['SupersededByRequestId'])) {
        [guid]$StateRes['SupersededByRequestId']
      } else { $null }
      $Ticket.SyncRemoteState($ParsedState, $StateRes['ErrorMessage'], $SupersededBy)
    }
  } catch {
    $Msg = [string]$_.Exception.Message
    if ($Msg.Length -gt 160) { $Msg = $Msg.Substring(0, 160) + '...' }
    Write-TaskEffectConsole "Coordinator ticket-state lookup failed for '$($Ticket.RequestId)' (${Msg}); retaining prior deduplication state to avoid replaying uncertain delivery." 'Warning'
  }
}

function Get-DumplingsTaskTransportDedupState {
  param (
    [Parameter(Mandatory)]$Context,
    [Parameter(Mandatory)][string]$Transport,
    [Parameter(Mandatory)][bool]$IsPrimary
  )

  $Map = Get-TaskEffectField $Context LastQueuedByTransport
  if ($Map -is [Collections.IDictionary] -and $Map.Contains($Transport)) {
    return $Map[$Transport]
  }
  if ($IsPrimary) {
    return [pscustomobject]@{
      SessionKey = Get-TaskEffectField $Context LastQueuedSessionKey
      Message    = Get-TaskEffectField $Context LastQueuedMessage
      Ticket     = Get-TaskEffectField $Context LastQueuedTicket
    }
  }
  return $null
}

function Set-DumplingsTaskTransportDedupState {
  param (
    [Parameter(Mandatory)]$Context,
    [Parameter(Mandatory)][string]$Transport,
    [Parameter(Mandatory)][bool]$IsPrimary,
    [Parameter(Mandatory)][string]$SessionKey,
    [Parameter(Mandatory)][string]$Message,
    [Parameter(Mandatory)]$Ticket
  )

  $Entry = [pscustomobject]@{
    SessionKey = $SessionKey
    Message    = $Message
    Ticket     = $Ticket
  }
  $Map = Get-TaskEffectField $Context LastQueuedByTransport
  if ($Map -isnot [Collections.IDictionary]) {
    $Map = [ordered]@{}
    if ($Context -is [Collections.IDictionary]) {
      $Context['LastQueuedByTransport'] = $Map
    } elseif ($Context.PSObject.Properties['LastQueuedByTransport']) {
      $Context.LastQueuedByTransport = $Map
    } else {
      Add-Member -InputObject $Context -MemberType NoteProperty -Name LastQueuedByTransport -Value $Map -Force
    }
  }
  $Map[$Transport] = $Entry
  if ($IsPrimary) {
    if ($Context.PSObject.Properties['LastQueuedTicket'] -or ($Context -is [Collections.IDictionary] -and $Context.Contains('LastQueuedTicket'))) {
      $Context.LastQueuedTicket = $Ticket
    }
    if ($Context.PSObject.Properties['LastQueuedSessionKey'] -or ($Context -is [Collections.IDictionary] -and $Context.Contains('LastQueuedSessionKey'))) {
      $Context.LastQueuedSessionKey = $SessionKey
    }
    if ($Context.PSObject.Properties['LastQueuedMessage'] -or ($Context -is [Collections.IDictionary] -and $Context.Contains('LastQueuedMessage'))) {
      $Context.LastQueuedMessage = $Message
    }
  }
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
  $Custom = $PSCmdlet.ParameterSetName -eq 'Custom'
  if (-not $Custom) {
    $TaskConfig = Get-TaskEffectField $Context Config
    $TaskVerConfig = if ($TaskConfig -is [Collections.IDictionary] -and $TaskConfig.Contains('InstallerVerification')) { $TaskConfig['InstallerVerification'] } else { $null }
    $TaskVerifications = Get-TaskEffectField $Context InstallerVerifications
    if ($null -ne $TaskVerConfig -or ($null -ne $TaskVerifications -and $TaskVerifications.Count -gt 0)) {
      $EffectiveVerifications = if ($PSBoundParameters.ContainsKey('CurrentState') -and $null -ne $TaskVerifications) {
        $AllowedUrls = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        foreach ($Row in @($CurrentState['Installer'])) {
          if ($Row -is [Collections.IDictionary] -and -not [string]::IsNullOrWhiteSpace([string]$Row['InstallerUrl'])) {
            try { $null = $AllowedUrls.Add((Get-InstallerVerificationUrlKey -Uri ([string]$Row['InstallerUrl']))) } catch { $null = $_ }
          }
        }
        $Filtered = New-InstallerOrdinalDictionary
        foreach ($Pair in $TaskVerifications.GetEnumerator()) {
          $K = Get-InstallerVerificationUrlKey -Uri ([string]$Pair.Key)
          if ($AllowedUrls.Contains($K)) { $Filtered[$K] = $Pair.Value }
        }
        $Filtered
      } else { $TaskVerifications }
      Assert-PackageTaskReleaseVerified -CandidateState $CurrentState -VerificationConfig $TaskVerConfig `
        -Verifications $EffectiveVerifications -TaskRootPath ([string](Get-TaskEffectField $Context Path)) `
        -FileEvidence (Get-TaskEffectField $Context InstallerFileEvidence)
    }
  }
  if ($FollowLog) {
    foreach ($Name in 'CurrentState', 'LastState', 'Status', 'Logs') {
      if ($PSBoundParameters.ContainsKey($Name)) { throw '-FollowLog requires the adopted task state. Omit snapshot overrides.' }
    }
    $Context.MessageEnabled = $true
  }
  if (-not $Global:DumplingsPreference.EnableMessage) { return }
  $Transports = @(Get-DumplingsTaskMessageTransports)
  $PrimaryTransport = if ($Transports -ccontains 'Telegram') { 'Telegram' } else { $Transports[0] }

  if ($Custom) {
    foreach ($Transport in $Transports) {
      try {
        if ($Transport -ceq 'Matrix') {
          $null = Send-QueuedMatrixMessage -Message $Message
        } else {
          $null = Send-QueuedTelegramMessage -Message $Message
        }
      } catch {
        Write-DumplingsTaskLog -Context $Context -Message "Failed to send custom ${Transport} message: ${_}" -Level Error -NoNotify
      }
    }
    return
  }

  $Identifier = Get-PackageTaskIdentifier -Config $Context.Config -Fallback $Context.Name
  $SessionKey = "PackageState:${Identifier}:$($Context.MessageSessionGeneration)"
  $View = Get-TaskEffectRenderView -Context $Context -CurrentState $CurrentState -LastState $LastState -Status $Status -Logs $Logs

  foreach ($Transport in $Transports) {
    $IsPrimary = $Transport -ceq $PrimaryTransport
    try {
      # Only the immutable rendered text crosses the queue boundary.
      $Text = if ($Transport -ceq 'Matrix') {
        ConvertTo-PackageTaskMessage -Task $View -Format Markdown
      } else {
        ConvertTo-PackageTaskMessage -Task $View -Format Telegram
      }
      $Prior = Get-DumplingsTaskTransportDedupState -Context $Context -Transport $Transport -IsPrimary $IsPrimary
      if ($Prior -and $Prior.SessionKey -ceq $SessionKey -and $Prior.Message -ceq $Text -and $Prior.Ticket) {
        Sync-DumplingsRemoteTicketState -Ticket $Prior.Ticket
        if ($Prior.Ticket.State -notin @('Failed', 'Cancelled', 'Superseded')) {
          continue
        }
      }
      $Ticket = if ($Transport -ceq 'Matrix') {
        Send-QueuedMatrixMessage -Message $Text -AsMarkdown -QueueKey $SessionKey -SessionKey $SessionKey
      } else {
        Send-QueuedTelegramMessage -Message $Text -AsMarkdown -QueueKey $SessionKey -SessionKey $SessionKey
      }
      Set-DumplingsTaskTransportDedupState -Context $Context -Transport $Transport -IsPrimary $IsPrimary -SessionKey $SessionKey -Message $Text -Ticket $Ticket
    } catch {
      Write-DumplingsTaskLog -Context $Context -Message "Failed to send default ${Transport} message: ${_}" -Level Error -NoNotify
    }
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
  $Map = Get-TaskEffectField $Context LastQueuedByTransport
  if ($Map -is [Collections.IDictionary]) {
    $Map.Clear()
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
    [AllowNull()][Collections.IDictionary]$SubmissionOptions,
    [switch]$IsRecovery,
    [AllowNull()][object[]]$OverridePublications
  )
  if (-not $Global:DumplingsPreference.EnableSubmit) { return }
  $EffectiveConfig = Get-TaskEffectConfigView -Context $Context -SubmissionOptions $SubmissionOptions
  if (-not ($EffectiveConfig.Contains('WinGetPackageIdentifier') -or $EffectiveConfig.Contains('WinGetIdentifier'))) { return }
  $Bindings = Get-TaskEffectField $Context Services
  $HasExplicitOverridePubs = $PSBoundParameters.ContainsKey('OverridePublications') -and $null -ne $OverridePublications
  if ($HasExplicitOverridePubs -or ($Bindings -and $Bindings.Keys -ccontains 'publish')) {
    $PubProvider = Get-DumplingsTaskDeliveryProvider -Kind 'Publication'
    if (-not $PubProvider -or -not $PubProvider.Contains('InvokePublication') -or -not $PubProvider.Contains('SaveReceipt')) {
      throw 'No publication delivery provider is registered for bound task publications.'
    }
    $SelectedPubs = if ($HasExplicitOverridePubs) {
      @($OverridePublications | Where-Object { $null -ne $_ })
    } elseif ($PubProvider.Contains('SelectPublications')) {
      @(& $PubProvider['SelectPublications'] @($Bindings['publish']) $EffectiveConfig)
    } else {
      @($Bindings['publish'])
    }
    # An explicit empty selection disables publication, rather than falling back
    # to global repository preferences. Each target gets an independent view.
    $Task = Get-TaskEffectView $Context $PSBoundParameters
    $Failures = [Collections.Generic.List[Exception]]::new()
    foreach ($Publication in $SelectedPubs) {
      try {
        $SkipAnalysis = $Global:DumplingsPreference.SkipInstallerAnalysis -or $EffectiveConfig.SkipInstallerAnalysis
        $OutputRoot = Get-Variable DumplingsOutput -Scope Global -ValueOnly -ErrorAction Ignore
        $OutputRoot ??= Join-Path $PWD 'Outputs'
        $OutputPath = Join-Path (Join-Path (Join-Path $OutputRoot 'WinGet') $Task.Name) $Publication.Id
        $Result = & $PubProvider['InvokePublication'] $Publication $Task ([bool]$Global:DumplingsPreference['Dry']) $OutputPath ([bool]$SkipAnalysis) (New-DumplingsTaskLogger -Context $Task) ([bool]$IsRecovery)
        if ($Result -is [Collections.IDictionary]) {
          $BaseTaskId = Get-PackageTaskIdentifier -Config $Context.Config
          if (-not $Result.Contains('TaskPackageIdentifier') -and -not [string]::IsNullOrWhiteSpace($BaseTaskId)) {
            $Result['TaskPackageIdentifier'] = $BaseTaskId
          }
          if (-not $Result.Contains('IsSecondarySubmission')) {
            $Result['IsSecondarySubmission'] = [bool](Get-TaskEffectField $Task IsSecondarySubmission)
          }
        }
        $Results = Get-TaskEffectField $Task PublicationResults
        if ($null -ne $Results) { $Results.Add($Result) }
        & $PubProvider['SaveReceipt'] $Task $Result
        $Link = if ($Result['PullRequestUrl']) { " - $($Result.PullRequestUrl)" } else { '' }
        Write-DumplingsTaskLog -Context $Task -Message "Publication '$($Publication.Id)': $($Result.Status)$Link" -Level Info
      } catch {
        $Failures.Add($_.Exception)
        $Results = Get-TaskEffectField $Task PublicationResults
        if ($null -ne $Results) {
          $FailedPkgId = Get-PackageTaskIdentifier -Config $EffectiveConfig
          $FailedVer = [string]($Task.CurrentState['RealVersion'] ?? $Task.CurrentState['Version'])
          $BaseTaskId = Get-PackageTaskIdentifier -Config $Context.Config
          $Results.Add([ordered]@{
              TargetId              = [string]$Publication.Id
              PackageIdentifier     = $FailedPkgId
              PackageVersion        = $FailedVer
              SourceVersion         = [string]$Task.CurrentState['Version']
              TaskPackageIdentifier = $BaseTaskId
              IsSecondarySubmission = [bool](Get-TaskEffectField $Task IsSecondarySubmission)
              Status                = 'Failed'
              Error                 = [string]$_.Exception.Message
            })
        }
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

  # During coexistence/reverse cutover, acquire the unified physical destination claim key
  # so Legacy and WinGet.Publication always contend on the exact same destination claim!
  $UnifiedClaimKey = $null
  $PubProviderForClaim = Get-DumplingsTaskDeliveryProvider -Kind 'Publication'
  if ($LegacyProvider.Contains('GetRepository') -and $PubProviderForClaim -and $PubProviderForClaim.Contains('GetDestinationClaimKey')) {
    try {
      $LegacyRepo = & $LegacyProvider['GetRepository'] $EffectiveConfig $false
      if ($LegacyRepo -and -not [string]::IsNullOrWhiteSpace([string]$LegacyRepo['UpstreamOwner']) -and -not [string]::IsNullOrWhiteSpace([string]$LegacyRepo['UpstreamName'])) {
        $UnifiedClaimKey = & $PubProviderForClaim['GetDestinationClaimKey'] 'GitHub' ([string]$LegacyRepo['UpstreamOwner']) ([string]$LegacyRepo['UpstreamName']) '' ([string]$LegacyRepo['RootPath']) $Identifier 'PullRequest' ([string]$LegacyRepo['UpstreamBranch'])
      }
    } catch { $UnifiedClaimKey = $null }
  }
  $UnifiedClaimAcquired = $false
  if (-not [string]::IsNullOrWhiteSpace($UnifiedClaimKey) -and (Get-Command -Name 'Request-DumplingsClaim' -ErrorAction Ignore)) {
    $UnifiedClaimResult = Request-DumplingsClaim -Namespace 'winget.destination' -Key $UnifiedClaimKey -Owner $Context.Name -AllowOwner $AllowOwners
    if (-not [bool]$UnifiedClaimResult['Acquired']) {
      $Owner = [string]$UnifiedClaimResult['Owner']
      Write-DumplingsTaskLog -Context $Task -Message "Skipping WinGet submission for ${Identifier}; task '${Owner}' already owns the submission claim" -Level Warning
      return
    }
    $UnifiedClaimAcquired = $true
  }

  if (-not $UnifiedClaimAcquired) {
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
  $SavedSubOptions = if ($Intent -is [Collections.IDictionary] -and $Intent.Contains('SubmissionOptions') -and $Intent['SubmissionOptions'] -is [Collections.IDictionary] -and $Intent['SubmissionOptions'].Count -gt 0) {
    $Intent['SubmissionOptions']
  } else { $null }
  $EffectiveConfigForIntent = if ($null -ne $SavedSubOptions) {
    Get-TaskEffectConfigView -Context $Context -SubmissionOptions $SavedSubOptions
  } else {
    $Context.Config
  }
  $ReferenceId = $EffectiveConfigForIntent['WinGetPackageIdentifier'] ?? $EffectiveConfigForIntent['WinGetIdentifier']
  $ExpectedId = Get-PackageTaskIdentifier -Config $EffectiveConfigForIntent
  $ExpectedVer = [string]($Context.LastState.RealVersion ?? $Context.LastState.Version)

  # Dispatch strictly by saved intent shape so BOTH legacy -> publication and publication -> legacy
  # transitions recover outstanding intents cleanly!
  if ($Intent -is [Collections.IDictionary] -and $Intent.Contains('PublicationBindings')) {
    if ($Intent.ReferenceIdentifier -cne $ReferenceId -or $Intent.PackageIdentifier -cne $ExpectedId -or $Intent.PackageVersion -cne $ExpectedVer) {
      throw 'The saved publication submission intent does not match the current WinGet profile.'
    }
    $SavedBindings = @($Intent['PublicationBindings'] | Where-Object { $null -ne $_ })
    if ($SavedBindings.Count -eq 0) { return $false }

    $PubProvider = Get-DumplingsTaskDeliveryProvider -Kind 'Publication'
    if (-not $PubProvider -or -not $PubProvider.Contains('GetIceBinding')) {
      throw 'No publication delivery provider is registered for recovering saved publication intents.'
    }
    $Services = Get-TaskEffectField $Context Services
    $AvailableByKey = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
    $AmbiguousKeys = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($RoleName in 'publish', 'recoveryPublish') {
      $BoundList = $null
      if ($Services -is [Collections.Generic.IReadOnlyDictionary[string, object]]) {
        $null = $Services.TryGetValue($RoleName, [ref]$BoundList)
      } elseif ($Services -is [Collections.IDictionary] -and $Services.Contains($RoleName)) {
        $BoundList = $Services[$RoleName]
      }
      foreach ($Pub in @($BoundList)) {
        if ($null -eq $Pub) { continue }
        try {
          $B = & $PubProvider['GetIceBinding'] $Pub
          $K = ConvertTo-Json -InputObject @($B.Mode, $B.Writer.Kind, [string]$B.Writer.RepositoryId, $B.Writer.ManifestPath, $B.Destination.Kind, [string]$B.Destination.RepositoryId, $B.Destination.ManifestPath, $B.BaseRef) -Compress
          if ($AvailableByKey.ContainsKey($K)) {
            if (-not [object]::ReferenceEquals($AvailableByKey[$K], $Pub) -and [string]$AvailableByKey[$K].Id -cne [string]$Pub.Id) {
              $null = $AmbiguousKeys.Add($K)
            }
          } else {
            $AvailableByKey[$K] = $Pub
          }
        } catch { $null = $_ }
      }
    }

    $SettledStatuses = @('Submitted', 'AlreadyPublished', 'UpdatedPullRequest', 'ExistingPullRequest', 'Committed', 'Unchanged')
    $SavedReceipts = if ($Context.TaskData -is [Collections.IDictionary] -and $Context.TaskData['Publications'] -is [Collections.IDictionary]) {
      @($Context.TaskData['Publications'].psbase.Values)
    } else { @() }

    $UnsettledPubs = [Collections.Generic.List[object]]::new()
    foreach ($Binding in $SavedBindings) {
      $BKey = ConvertTo-Json -InputObject @($Binding.Mode, $Binding.Writer.Kind, [string]$Binding.Writer.RepositoryId, $Binding.Writer.ManifestPath, $Binding.Destination.Kind, [string]$Binding.Destination.RepositoryId, $Binding.Destination.ManifestPath, $Binding.BaseRef) -Compress
      $Confirmed = @($SavedReceipts | Where-Object {
          $_.SnapshotId -eq $Context.SnapshotId -and
          $_.PackageIdentifier -ceq $Intent.PackageIdentifier -and
          $_.PackageVersion -ceq $Intent.PackageVersion -and
          $_.Status -cin $SettledStatuses -and
          (ConvertTo-Json -InputObject @($_.Mode, $_.Writer.Kind, [string]$_.Writer.RepositoryId, $_.Writer.ManifestPath, $_.Destination.Kind, [string]$_.Destination.RepositoryId, $_.Destination.ManifestPath, $_.BaseRef) -Compress) -ceq $BKey
        })
      if ($Confirmed.Count -gt 0) { continue }
      if ($AmbiguousKeys.Contains($BKey)) {
        throw "The saved publication submission intent matches multiple bound publications for '$BKey'."
      }
      if (-not $AvailableByKey.ContainsKey($BKey)) {
        throw "The saved publication submission intent requires a bound publication matching '$BKey'."
      }
      $UnsettledPubs.Add($AvailableByKey[$BKey])
    }
    if ($UnsettledPubs.Count -eq 0) { return $false }
    if ($Preference['EnableWrite'] -and $Preference['EnableSubmit']) {
      if (@($Context.LastState.Installer).Count -ne 1 -or $Context.LastState.Installer[0].InstallerUrl -cne $InstallerUrl) {
        throw 'The saved full submission does not contain the expected version-pinned installer URL.'
      }
      $Context.CurrentState = Copy-Object $Context.LastState
      $ReplayArgs = @{ Context = $Context; IsRecovery = $true; OverridePublications = $UnsettledPubs.ToArray() }
      if ($null -ne $SavedSubOptions) { $ReplayArgs['SubmissionOptions'] = $SavedSubOptions }
      Submit-DumplingsTaskManifest @ReplayArgs
    }
    return $true
  }

  $LegacyProvider = Get-DumplingsTaskDeliveryProvider -Kind 'Legacy'
  if (-not $LegacyProvider -or -not $LegacyProvider.Contains('GetRepository')) {
    throw 'No legacy manifest submission provider is registered.'
  }
  $Repository = & $LegacyProvider['GetRepository'] $EffectiveConfigForIntent $true
  if ($Intent.ReferenceIdentifier -cne $ReferenceId -or $Intent.PackageIdentifier -cne $ExpectedId -or
    $Intent.PackageVersion -cne $ExpectedVer -or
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
    # Acquire the unified destination claim before legacy recovery so it contends cleanly with Publication!
    $PubProviderForClaim = Get-DumplingsTaskDeliveryProvider -Kind 'Publication'
    if ($PubProviderForClaim -and $PubProviderForClaim.Contains('GetDestinationClaimKey') -and (Get-Command -Name 'Request-DumplingsClaim' -ErrorAction Ignore)) {
      $RecClaimKey = & $PubProviderForClaim['GetDestinationClaimKey'] 'GitHub' ([string]$Repository['UpstreamOwner']) ([string]$Repository['UpstreamName']) '' ([string]$Repository['RootPath']) $ExpectedId 'PullRequest' ([string]$Repository['UpstreamBranch'])
      $RecClaim = Request-DumplingsClaim -Namespace 'winget.destination' -Key $RecClaimKey -Owner $Context.Name
      if (-not [bool]$RecClaim['Acquired']) {
        Write-DumplingsTaskLog -Context $Context -Message "Skipping legacy recovery for ${ExpectedId}; task '$($RecClaim.Owner)' already owns the destination claim" -Level Warning
        return $true
      }
    }
    # Always route a legacy intent to Legacy delivery when available (even if preset switched to Publication).
    if ($LegacyProvider.Contains('SendManifest')) {
      $LegacyViewParams = if ($null -ne $SavedSubOptions) { @{ SubmissionOptions = $SavedSubOptions } } else { @{} }
      $LegacyOnlyView = Get-TaskEffectView $Context $LegacyViewParams
      & $LegacyProvider['SendManifest'] $LegacyOnlyView ([bool]($Preference['SkipInstallerAnalysis'] -or $EffectiveConfigForIntent['SkipInstallerAnalysis'])) (New-DumplingsTaskLogger -Context $Context)
    } else {
      $LegacyReplayArgs = @{ Context = $Context; IsRecovery = $true }
      if ($null -ne $SavedSubOptions) { $LegacyReplayArgs['SubmissionOptions'] = $SavedSubOptions }
      Submit-DumplingsTaskManifest @LegacyReplayArgs
    }
  }
  return $true
}

function Invoke-DumplingsTaskUncaughtErrorNotification {
  <#
  .SYNOPSIS
    Deliver a sanitized last-resort notification for an uncaught task error during task:after.
  #>
  [CmdletBinding()]
  param (
    [AllowNull()]$Task,
    [string]$TaskName,
    [AllowNull()]$InvocationError,
    [ValidateSet('', 'FollowedOnly', 'Always', 'Never')][string]$Policy
  )

  if ($null -eq $InvocationError) { return }
  $PrefVar = Get-Variable -Name DumplingsPreference -Scope Global -ErrorAction Ignore
  if (-not ($PrefVar -and $PrefVar.Value -and [bool]$PrefVar.Value['EnableMessage'])) { return }

  $EffectivePolicy = if (-not [string]::IsNullOrWhiteSpace($Policy)) {
    $Policy
  } elseif ($Script:DumplingsPluginConfiguration -and -not [string]::IsNullOrWhiteSpace([string]$Script:DumplingsPluginConfiguration['UncaughtErrorNotificationPolicy'])) {
    [string]$Script:DumplingsPluginConfiguration['UncaughtErrorNotificationPolicy']
  } else {
    'FollowedOnly'
  }
  if ($EffectivePolicy -ceq 'Never') { return }

  $ErrorRecord = if ($InvocationError -is [System.Management.Automation.ErrorRecord]) {
    $InvocationError
  } elseif ($InvocationError -is [Exception]) {
    [System.Management.Automation.ErrorRecord]::new($InvocationError, 'UncaughtTaskError', [System.Management.Automation.ErrorCategory]::NotSpecified, $null)
  } else {
    [System.Management.Automation.ErrorRecord]::new([InvalidOperationException]::new([string]$InvocationError), 'UncaughtTaskError', [System.Management.Automation.ErrorCategory]::NotSpecified, $null)
  }

  $Logs = if ($null -ne $Task) { Get-TaskEffectField $Task Logs } else { $null }
  $IsFollowed = ($null -ne $Task) -and [bool](Get-TaskEffectField $Task MessageEnabled) -and ($null -ne $Logs)

  if ($IsFollowed) {
    $IsPublicationAggregate = ($ErrorRecord.Exception -is [AggregateException]) -and
      ($ErrorRecord.Exception.Message -like 'One or more manifest publications failed*')
    if ($IsPublicationAggregate) {
      $HasPublicationWarning = $false
      foreach ($Entry in @($Logs)) {
        if ([string]$Entry -like "*Publication '*' failed*") {
          $HasPublicationWarning = $true
          break
        }
      }
      if ($HasPublicationWarning) {
        Send-DumplingsTaskMessage -Context $Task
        return
      }
    }

    $Formatted = Format-DumplingsNotificationErrorLine -ErrorRecord $ErrorRecord -Prefix 'Task failed'
    $ExpectedEntry = "`u{274C} ${Formatted}"
    if ($Logs.Count -gt 0 -and [string]$Logs[$Logs.Count - 1] -ceq $ExpectedEntry) {
      Send-DumplingsTaskMessage -Context $Task
      return
    }
    Write-DumplingsTaskLog -Context $Task -Message $Formatted -Level Error
    return
  }

  if ($EffectivePolicy -cne 'Always') { return }

  $Label = $TaskName
  if ($null -ne $Task) {
    $Config = Get-TaskEffectField $Task Config
    if ($Config -is [Collections.IDictionary]) {
      $Label = Get-PackageTaskIdentifier -Config $Config -Fallback ($TaskName ?? (Get-TaskEffectField $Task Name))
    } elseif ([string]::IsNullOrWhiteSpace($Label)) {
      $Label = [string](Get-TaskEffectField $Task Name)
    }
  }
  if ([string]::IsNullOrWhiteSpace($Label)) { $Label = 'UnknownTask' }
  $SafeKey = if (-not [string]::IsNullOrWhiteSpace($TaskName)) { $TaskName } else { $Label }
  $Line = Format-DumplingsNotificationErrorLine -ErrorRecord $ErrorRecord -Prefix $Label
  $Transports = @(Get-DumplingsTaskMessageTransports)
  foreach ($Transport in $Transports) {
    try {
      if ($Transport -ceq 'Matrix') {
        $null = Send-QueuedMatrixMessage -Message "`u{274C} ${Line}" -QueueKey "TaskError:${SafeKey}"
      } else {
        $null = Send-QueuedTelegramMessage -Message "`u{274C} ${Line}" -QueueKey "TaskError:${SafeKey}"
      }
    } catch {
      Write-TaskEffectConsole "Failed to send uncaught-error ${Transport} notification for '${SafeKey}': ${_}" 'Warning'
    }
  }
}

if (Get-Command -Name Register-InstallerSignatureHostAdapter -ErrorAction Ignore) {
  Register-InstallerSignatureHostAdapter `
    -LoggerFactory { param($Task) New-DumplingsTaskLogger -Context $Task } `
    -GetTaskData { param($Task) Get-DumplingsTaskData -Context $Task } `
    -SaveTaskData { param($Task) Save-DumplingsTaskData -Context $Task }
}

Export-ModuleMember -Function Get-TaskEffectConfigView, Register-DumplingsTaskDeliveryProvider, Get-DumplingsTaskDeliveryProvider, Register-DumplingsInstallerVerification, Write-DumplingsTaskLog, Write-DumplingsTaskWarning, New-DumplingsTaskLogger, Show-DumplingsTaskState, Write-DumplingsTaskState, Send-DumplingsTaskMessage, Reset-DumplingsTaskMessage, Submit-DumplingsTaskManifest, Resume-DumplingsTaskSubmission, Invoke-DumplingsTaskUncaughtErrorNotification

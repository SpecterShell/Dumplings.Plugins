#Requires -Version 7.6
# SPDX-License-Identifier: Apache-2.0

# Standalone status sanitization, dashboard rendering, and deterministic multi-run
# history merging. Has zero external plugin dependencies so CI deployment jobs can
# import this module directly without activating task runtimes.

$Script:StatusRedactionRegexOpts = [Text.RegularExpressions.RegexOptions]::Compiled -bor [Text.RegularExpressions.RegexOptions]::CultureInvariant
$Script:StatusRedactionRegexOptsIgnoreCase = $Script:StatusRedactionRegexOpts -bor [Text.RegularExpressions.RegexOptions]::IgnoreCase
$Script:StatusRedactionRules = @(
  @{ Regex = [regex]::new('\b(Authorization\s*[:=]\s*(?:Bearer|Basic|Token)\s+)(?!<redacted>|\[REDACTED\])(?:"[^"]*"|''[^'']*''|[^\s,;''"&)}\]]+)', $Script:StatusRedactionRegexOptsIgnoreCase); Replacement = '$1<redacted>' }
  @{ Regex = [regex]::new('(https?://)([^/\s@]+)@', $Script:StatusRedactionRegexOptsIgnoreCase); Replacement = '$1<redacted>@' }
  @{ Regex = [regex]::new('([?&](?:access_token|refresh_token|id_token|token|sig|signature|key|apikey|api_key|secret|auth|auth_token|password|client_secret|private_token|session|session_id|sas|sv|se|sp|sr|x-amz-signature|x-amz-credential|x-amz-security-token|x-goog-signature|x-goog-credential|x-goog-security-token)=)(?!<redacted>|\[REDACTED\])[^&#\s"'')\]}]+', $Script:StatusRedactionRegexOptsIgnoreCase); Replacement = '$1<redacted>' }
  @{ Regex = [regex]::new('\b((?:password|passwd|pwd|secret|client_secret|token|access_token|refresh_token|id_token|auth_token|private_token|api_key|apikey|authorization)\s*[:=]\s*)(?!<redacted>|\[REDACTED\]|(?:Bearer|Basic|Token)\s+(?:<redacted>|\[REDACTED\]))(?:"[^"]*"|''[^'']*''|[^\s,;''"&)}\]]+)', $Script:StatusRedactionRegexOptsIgnoreCase); Replacement = '$1<redacted>' }
  @{ Regex = [regex]::new('(?<![A-Za-z0-9])bot\d+:[A-Za-z0-9_-]{16,}(?![A-Za-z0-9_-])', $Script:StatusRedactionRegexOpts); Replacement = 'bot<redacted>' }
  @{ Regex = [regex]::new('(?<![A-Za-z0-9])(?:gh[pousr]_[A-Za-z0-9_]{16,}|github_pat_[A-Za-z0-9_]{16,})(?![A-Za-z0-9_])', $Script:StatusRedactionRegexOpts); Replacement = '<redacted>' }
  @{ Regex = [regex]::new('(?<![A-Za-z0-9])syt_[A-Za-z0-9_=-]{16,}(?![A-Za-z0-9_=-])', $Script:StatusRedactionRegexOpts); Replacement = '<redacted>' }
  @{ Regex = [regex]::new('\b((?:Bearer|Basic|Token)\s+)(?![:=]|<redacted>|\[REDACTED\])(?:"[^"]*"|''[^'']*''|[^\s,;''"&)}\]]+)', $Script:StatusRedactionRegexOptsIgnoreCase); Replacement = '$1<redacted>' }
)
$Script:StatusSecretEnvNames = @('GH_DUMPLINGS_TOKEN', 'GITHUB_TOKEN', 'TG_BOT_TOKEN', 'MT_BOT_TOKEN', 'DUMPLINGS_SECRET')
$Script:StatusSecretLengthComparer = [Comparison[string]] {
  param([string]$Left, [string]$Right)
  $Cmp = $Right.Length.CompareTo($Left.Length)
  if ($Cmp -ne 0) { return $Cmp }
  return [StringComparer]::Ordinal.Compare($Left, $Right)
}
$Script:StatusCachedRawSecrets = $null
$Script:StatusCachedSortedVariants = [string[]]@()

function Add-StatusSecretVariant {
  param (
    [string]$Value,
    [System.Collections.Generic.HashSet[string]]$Collected
  )

  if ([string]::IsNullOrWhiteSpace($Value) -or $Value.Length -lt 6) { return }
  $null = $Collected.Add($Value)
  $Escaped = [Uri]::EscapeDataString($Value)
  if ($Escaped -cne $Value -and $Escaped.Length -ge 6) { $null = $Collected.Add($Escaped) }
}

function Add-StatusRawSecretString {
  param (
    [object]$Node,
    [System.Collections.Generic.List[string]]$Collected,
    [int]$Depth = 0
  )

  if ($null -eq $Node -or $Depth -gt 8) { return }
  if ($Node -is [string]) {
    if (-not [string]::IsNullOrWhiteSpace($Node) -and $Node.Length -ge 6) {
      $Collected.Add($Node)
    }
    return
  }
  if ($Node -is [Collections.IDictionary]) {
    foreach ($Entry in $Node.GetEnumerator()) {
      Add-StatusRawSecretString -Node $Entry.Value -Collected $Collected -Depth ($Depth + 1)
    }
    return
  }
  if ($Node -is [Collections.IEnumerable]) {
    foreach ($Item in $Node) {
      Add-StatusRawSecretString -Node $Item -Collected $Collected -Depth ($Depth + 1)
    }
  }
}

function Get-StatusCachedBaseSecretVariant {
  $RawList = [Collections.Generic.List[string]]::new()
  $SecretVar = Get-Variable -Name DumplingsSecret -Scope Global -ErrorAction Ignore
  if ($SecretVar -and $null -ne $SecretVar.Value) {
    Add-StatusRawSecretString -Node $SecretVar.Value -Collected $RawList
  }
  foreach ($EnvName in $Script:StatusSecretEnvNames) {
    $Val = [Environment]::GetEnvironmentVariable($EnvName)
    if (-not [string]::IsNullOrWhiteSpace($Val) -and $Val.Length -ge 6) {
      $RawList.Add($Val)
    }
  }

  $CachedRaw = $Script:StatusCachedRawSecrets
  $MatchesCache = ($null -ne $CachedRaw) -and ($CachedRaw.Length -eq $RawList.Count)
  if ($MatchesCache) {
    for ($i = 0; $i -lt $CachedRaw.Length; $i++) {
      if (-not [StringComparer]::Ordinal.Equals($CachedRaw[$i], $RawList[$i])) {
        $MatchesCache = $false
        break
      }
    }
  }
  if ($MatchesCache) {
    return , $Script:StatusCachedSortedVariants
  }

  $Variants = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  foreach ($Raw in $RawList) {
    Add-StatusSecretVariant -Value $Raw -Collected $Variants
  }
  $Sorted = [string[]]::new($Variants.Count)
  if ($Variants.Count -gt 0) {
    $Variants.CopyTo($Sorted)
    [Array]::Sort($Sorted, $Script:StatusSecretLengthComparer)
  }
  $Script:StatusCachedRawSecrets = $RawList.ToArray()
  $Script:StatusCachedSortedVariants = $Sorted
  return , $Sorted
}

function Protect-DumplingsStatusText {
  <#
  .SYNOPSIS
    Redact credentials, tokens, and signed URL secrets from public status text.
  .PARAMETER Text
    Raw log or error text.
  .PARAMETER MaximumLength
    Optional truncation limit applied AFTER redaction. Zero disables truncation.
  .PARAMETER ExtraSecrets
    Optional additional literal secret values to redact.
  #>
  [CmdletBinding()]
  [OutputType([string])]
  param (
    [AllowNull()][AllowEmptyString()][string]$Text,
    [ValidateRange(0, 1048576)][int]$MaximumLength = 0,
    [AllowNull()][string[]]$ExtraSecrets
  )

  if ([string]::IsNullOrEmpty($Text)) { return '' }
  $Sanitized = $Text

  $BaseSecrets = Get-StatusCachedBaseSecretVariant
  $EffectiveSecrets = if ($ExtraSecrets -and $ExtraSecrets.Count -gt 0) {
    $Merged = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($BaseItem in $BaseSecrets) { $null = $Merged.Add($BaseItem) }
    foreach ($SecretItem in $ExtraSecrets) {
      Add-StatusSecretVariant -Value $SecretItem -Collected $Merged
    }
    $MergedArray = [string[]]::new($Merged.Count)
    if ($Merged.Count -gt 0) {
      $Merged.CopyTo($MergedArray)
      [Array]::Sort($MergedArray, $Script:StatusSecretLengthComparer)
    }
    $MergedArray
  } else {
    $BaseSecrets
  }

  foreach ($Secret in $EffectiveSecrets) {
    if ($Sanitized.Contains($Secret, [StringComparison]::Ordinal)) {
      $Sanitized = $Sanitized.Replace($Secret, '<redacted>')
    }
  }

  # Well-known token, URL credential, and key-value patterns (preserving already-redacted placeholders)
  foreach ($Rule in $Script:StatusRedactionRules) {
    $Sanitized = $Rule.Regex.Replace($Sanitized, $Rule.Replacement)
  }

  if ($MaximumLength -gt 0 -and $Sanitized.Length -gt $MaximumLength) {
    $Sanitized = $Sanitized.Substring(0, $MaximumLength) + '...[truncated]'
  }
  return $Sanitized
}

function Test-DumplingsStatusRunKey {
  <#
  .SYNOPSIS
    Verify that a runKey is a safe, bounded filename stem without traversal segments.
  #>
  [CmdletBinding()]
  [OutputType([bool])]
  param ([AllowNull()][string]$RunKey)

  if ([string]::IsNullOrWhiteSpace($RunKey)) { return $false }
  if ($RunKey.Length -gt 128) { return $false }
  if ($RunKey.StartsWith('.') -or $RunKey.Contains('..')) { return $false }
  if ($RunKey -cnotmatch '\A[A-Za-z0-9][A-Za-z0-9._-]{0,127}\z') { return $false }
  # Reject credential-shaped or secret-containing run keys so they never become public filenames/index entries.
  if ((Protect-DumplingsStatusText -Text $RunKey) -cne $RunKey) { return $false }
  return $true
}

function New-DumplingsStatusRunKey {
  <#
  .SYNOPSIS
    Construct a deterministic, filesystem-safe runKey for a status snapshot.
  #>
  [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Pure string constructor.')]
  [CmdletBinding()]
  [OutputType([string])]
  param (
    [Parameter(Mandatory)][datetimeoffset]$TimestampUtc,
    [AllowNull()][string]$RunId,
    [AllowNull()][string]$RunAttempt,
    [AllowNull()][string]$LocalSuffix
  )

  $Stamp = $TimestampUtc.ToUniversalTime().ToString('yyyy-MM-ddTHH-mm-ssZ', [Globalization.CultureInfo]::InvariantCulture)
  $CleanRunId = if (-not [string]::IsNullOrWhiteSpace($RunId)) {
    [regex]::Replace($RunId.Trim(), '[^A-Za-z0-9_-]', '')
  } else { '' }
  $CleanAttempt = if (-not [string]::IsNullOrWhiteSpace($RunAttempt)) {
    [regex]::Replace($RunAttempt.Trim(), '[^A-Za-z0-9_-]', '')
  } else { '' }

  $Key = if ($CleanRunId) {
    if ($CleanAttempt) { "${Stamp}_run-${CleanRunId}-a${CleanAttempt}" }
    else { "${Stamp}_run-${CleanRunId}" }
  } else {
    $Suffix = if (-not [string]::IsNullOrWhiteSpace($LocalSuffix)) {
      [regex]::Replace($LocalSuffix.Trim(), '[^A-Za-z0-9_-]', '')
    } else {
      [guid]::NewGuid().ToString('N').Substring(0, 8)
    }
    if (-not $Suffix) { $Suffix = 'local' }
    "${Stamp}_local-${Suffix}"
  }
  if ($Key.Length -gt 128) { $Key = $Key.Substring(0, 128) }
  if (-not (Test-DumplingsStatusRunKey -RunKey $Key)) {
    throw "Generated invalid runKey '$Key'."
  }
  return $Key
}

function Get-DumplingsTaskStatusPage {
  <#
  .SYNOPSIS
    Return the static task status dashboard page supporting latest and historical runs.
  #>
  [CmdletBinding()]
  [OutputType([string])]
  param ()

  return @'
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Dumplings task status</title>
<style>
:root { color-scheme: light dark; }
* { box-sizing: border-box; }
body { font-family: system-ui, -apple-system, "Segoe UI", Roboto, sans-serif; margin: 0; padding: 1.5rem 2rem 3rem; line-height: 1.45; }
h1 { font-size: 1.4rem; margin: 0 0 .25rem; }
a { color: inherit; }
.meta { opacity: .75; font-size: .9rem; margin: 0 0 .75rem; }
.banner { display: none; padding: .45rem .75rem; margin: 0 0 .8rem; border-radius: .4rem; font-size: .88rem; background: light-dark(#fff8c5, #3b2e00); color: light-dark(#6f4200, #f5d67b); }
.summary { display: flex; flex-wrap: wrap; gap: .5rem; margin: 0 0 1rem; padding: 0; list-style: none; }
.controls { display: flex; flex-wrap: wrap; align-items: center; gap: .5rem; margin-bottom: .8rem; }
.controls input, .controls select, .controls button { padding: .35rem .6rem; font-size: .95rem; border: 1px solid light-dark(#c8c8c8, #555); border-radius: .4rem; background: light-dark(#fff, #1e1e1e); color: inherit; }
.controls button { cursor: pointer; }
.controls input { flex: 1 1 16rem; }
.controls .count { opacity: .7; font-size: .85rem; }
table { border-collapse: collapse; width: 100%; font-size: .92rem; }
th, td { text-align: left; padding: .4rem .6rem; border-bottom: 1px solid light-dark(#e3e3e3, #3a3a3a); vertical-align: top; }
th { position: sticky; top: 0; background: light-dark(#fff, #121212); }
tbody tr:hover td { background: light-dark(#f6f6f6, #242424); }
td.name { font-weight: 600; }
td.name .identifier { display: block; font-weight: 400; opacity: .7; font-size: .82rem; overflow-wrap: anywhere; }
td.version { overflow-wrap: anywhere; }
.badge { display: inline-block; padding: .1rem .55rem; border-radius: 1rem; font-size: .8rem; font-weight: 700; white-space: nowrap; }
.state-Succeeded { background: #dafbe1; color: #116329; }
.state-Failed { background: #ffebe9; color: #a40e26; }
.state-Skipped { background: #f0e7ff; color: #6240b8; }
.state-Blocked { background: #fff1e0; color: #8a4600; }
.state-Running { background: #ddf4ff; color: #0550ae; }
.state-Pending { background: #eaeef2; color: #57606a; }
.flag { display: inline-block; padding: .05rem .45rem; margin: .05rem .15rem .05rem 0; border-radius: .3rem; font-size: .78rem; background: light-dark(#eef1f4, #2c333b); }
details { font-size: .85rem; }
details summary { cursor: pointer; opacity: .8; }
details pre { margin: .35rem 0 .6rem; padding: .5rem .7rem; border-radius: .4rem; background: light-dark(#f3f4f6, #1c2128); white-space: pre-wrap; overflow-wrap: anywhere; max-height: 18rem; overflow-y: auto; }
details.error summary { color: #cf222e; opacity: 1; }
.footer { margin-top: 1.5rem; font-size: .82rem; opacity: .65; }
</style>
</head>
<body>
<h1>Dumplings task status</h1>
<p class="meta" id="meta">Loading status...</p>
<p class="banner" id="banner"></p>
<ul class="summary" id="summary"></ul>
<div class="controls">
<select id="run-select" aria-label="Select run" style="display:none"></select>
<input id="filter" type="search" placeholder="Filter by task, identifier, version, or category" aria-label="Filter tasks">
<select id="state" aria-label="Filter by state"><option value="">All states</option></select>
<button id="expand-all" type="button" title="Expand the logs of every shown task">Expand all logs</button>
<button id="collapse-all" type="button">Collapse all logs</button>
<span class="count">Showing <span id="shown">0</span> / <span id="total">0</span></span>
</div>
<table id="tasks">
<thead><tr><th>Task</th><th>State</th><th>Version</th><th>Flags</th><th>Details</th></tr></thead>
<tbody></tbody>
</table>
<p class="footer">Machine-readable data: <a id="data-link" href="status.json">status.json</a> | <a href="history/index.json">history/index.json</a> | <a href="history/failures.json">history/failures.json</a></p>
<script>
(function () {
  var STATE_ORDER = ['Failed', 'Blocked', 'Running', 'Pending', 'Skipped', 'Succeeded'];
  var RUN_KEY_RE = /^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$/;
  var historyKeys = {};
  var currentRows = [];
  var controlsBound = false;
  var loadSeq = 0;

  function el(tag, className, text) {
    var node = document.createElement(tag);
    if (className) { node.className = className; }
    if (text !== undefined && text !== null) { node.textContent = text; }
    return node;
  }

  function isValidRunKey(key) {
    return typeof key === 'string' && RUN_KEY_RE.test(key) && key.indexOf('..') === -1;
  }

  function safeHttpsUrl(raw) {
    if (typeof raw !== 'string' || !raw) { return null; }
    try {
      var parsed = new URL(raw);
      if (parsed.protocol !== 'https:') { return null; }
      return parsed.href;
    } catch (e) {
      return null;
    }
  }

  function applyFilter() {
    var q = document.getElementById('filter');
    var s = document.getElementById('state');
    var text = q.value.toLowerCase();
    var state = s.value;
    var visible = 0;
    for (var i = 0; i < currentRows.length; i++) {
      var row = currentRows[i];
      var match = (!state || (state === '__PendingPublication' ? (row.getAttribute('data-pending-pub') === '1') : row.getAttribute('data-state') === state)) && (!text || row.getAttribute('data-search').indexOf(text) !== -1);
      row.style.display = match ? '' : 'none';
      if (match) { visible++; }
    }
    document.getElementById('shown').textContent = visible;
  }

  function bindControlsOnce() {
    if (controlsBound) { return; }
    controlsBound = true;
    var q = document.getElementById('filter');
    var s = document.getElementById('state');
    var runSel = document.getElementById('run-select');
    q.addEventListener('input', applyFilter);
    s.addEventListener('change', applyFilter);
    runSel.addEventListener('change', function () {
      var selected = runSel.value;
      if (!selected) {
        loadReport('status.json', null);
      } else if (isValidRunKey(selected) && historyKeys[selected]) {
        loadReport('history/runs/' + encodeURIComponent(selected) + '.json', selected);
      }
    });
    function setOpen(details, open) {
      for (var i = 0; i < details.length; i++) { details[i].open = open; }
    }
    document.getElementById('expand-all').addEventListener('click', function () {
      var details = [];
      for (var i = 0; i < currentRows.length; i++) {
        if (currentRows[i].style.display === 'none') { continue; }
        var rowDetails = currentRows[i].querySelectorAll('details');
        for (var j = 0; j < rowDetails.length; j++) { details.push(rowDetails[j]); }
      }
      if (details.length >= 100 && !window.confirm('This will expand ' + details.length + ' log sections and may slow down the page. Continue?')) { return; }
      setOpen(details, true);
    });
    document.getElementById('collapse-all').addEventListener('click', function () {
      setOpen(document.querySelectorAll('#tasks details'), false);
    });
  }

  function renderMeta(data) {
    var meta = document.getElementById('meta');
    meta.textContent = 'Generated ' + (data.generatedAt || '') + ' | Stop reason: ' + (data.stopReason || '');
    if (!data.run) { return; }
    meta.appendChild(document.createTextNode(' | '));
    var runLabel = (data.run.workflow || 'Workflow') + ' run #' + (data.run.runNumber || '');
    if (data.run.runAttempt && String(data.run.runAttempt) !== '1') {
      runLabel += ' (attempt ' + data.run.runAttempt + ')';
    }
    var runHref = safeHttpsUrl(data.run.url);
    if (runHref) {
      var runLink = el('a', null, runLabel);
      runLink.href = runHref;
      runLink.rel = 'noopener noreferrer';
      meta.appendChild(runLink);
    } else {
      meta.appendChild(document.createTextNode(runLabel));
    }
    var commitSha = data.run.actualCommit || data.run.commit;
    if (commitSha) {
      meta.appendChild(document.createTextNode(' (' + String(commitSha).substring(0, 7) + ')'));
    }
  }

  function renderBanner(data) {
    var banner = document.getElementById('banner');
    if (data.compacted) {
      var retained = (data.tasks || []).length;
      var total = data.summary && typeof data.summary.total === 'number' ? data.summary.total : retained;
      banner.textContent = 'Compact historical snapshot: showing ' + retained + ' non-clean or updated tasks out of ' + total + ' total (' + (data.omittedCleanTaskCount || 0) + ' clean succeeded tasks omitted).';
      banner.style.display = 'block';
    } else {
      banner.textContent = '';
      banner.style.display = 'none';
    }
  }

  function renderSummary(data) {
    var summary = document.getElementById('summary');
    summary.textContent = '';
    var stateSelect = document.getElementById('state');
    var previousState = stateSelect.value;
    stateSelect.textContent = '';
    var allOpt = el('option', null, 'All states');
    allOpt.value = '';
    stateSelect.appendChild(allOpt);

    var sum = data.summary || {};
    summary.appendChild(el('li', 'badge', (sum.total || 0) + ' tasks'));
    STATE_ORDER.forEach(function (state) {
      var count = sum[state.toLowerCase()] || 0;
      if (count <= 0) { return; }
      summary.appendChild(el('li', 'badge state-' + state, count + ' ' + state.toLowerCase()));
      var option = el('option', null, state + ' (' + count + ')');
      option.value = state;
      stateSelect.appendChild(option);
    });
    if ((sum.pendingPublication || 0) > 0) {
      var ppLabel = sum.pendingPublication + ' pending pub';
      if ((sum.pendingPublicationPlans || 0) > sum.pendingPublication) {
        ppLabel += ' (' + sum.pendingPublicationPlans + ' plans)';
      }
      summary.appendChild(el('li', 'badge state-Blocked', ppLabel));
      var ppOpt = el('option', null, 'Pending Publication (' + sum.pendingPublication + ')');
      ppOpt.value = '__PendingPublication';
      stateSelect.appendChild(ppOpt);
    }
    stateSelect.value = previousState;
    if (stateSelect.value !== previousState) { stateSelect.value = ''; }
  }

  function renderRows(data) {
    var tbody = document.querySelector('#tasks tbody');
    tbody.textContent = '';
    currentRows = [];
    var repoHref = data.run ? safeHttpsUrl(data.run.repositoryUrl) : null;
    var commitSha = data.run ? (data.run.actualCommit || data.run.commit) : null;
    var linkBase = repoHref && commitSha && /^[0-9a-fA-F]{7,64}$/.test(commitSha) ? repoHref.replace(/\/+$/, '') + '/tree/' + commitSha + '/Tasks/' : null;
    var tasks = data.tasks || [];
    tasks.forEach(function (task) {
      var row = document.createElement('tr');
      row.setAttribute('data-state', task.state || '');
      row.setAttribute('data-pending-pub', (task.pendingPublicationCount || 0) > 0 ? '1' : '0');
      row.setAttribute('data-search', ((task.name || '') + ' ' + (task.identifier || '') + ' ' + (task.version || '') + ' ' + (task.errorCategory || '') + ((task.pendingPublicationCount || 0) > 0 ? ' pending-publication' : '')).toLowerCase());

      var nameCell = el('td', 'name');
      if (linkBase) {
        var nameLink = el('a', null, task.name);
        nameLink.href = linkBase + encodeURIComponent(task.name);
        nameLink.rel = 'noopener noreferrer';
        nameCell.appendChild(nameLink);
      } else {
        nameCell.appendChild(document.createTextNode(task.name || ''));
      }
      if (task.identifier && task.identifier !== task.name) {
        nameCell.appendChild(el('span', 'identifier', task.identifier));
      }
      row.appendChild(nameCell);

      var stateCell = document.createElement('td');
      stateCell.appendChild(el('span', 'badge state-' + (task.state || 'Pending'), task.state || ''));
      row.appendChild(stateCell);

      row.appendChild(el('td', 'version', task.version || ''));

      var flagsCell = el('td', 'flags');
      (task.statuses || []).forEach(function (flag) {
        flagsCell.appendChild(el('span', 'flag', flag));
        flagsCell.appendChild(document.createTextNode(' '));
      });
      if (task.errorCategory) {
        flagsCell.appendChild(el('span', 'flag', 'cat:' + task.errorCategory));
      }
      if ((task.pendingPublicationCount || 0) > 0) {
        flagsCell.appendChild(document.createTextNode(' '));
        flagsCell.appendChild(el('span', 'flag', 'pending-pub:' + task.pendingPublicationCount));
      }
      row.appendChild(flagsCell);

      var detailsCell = el('td', 'details');
      var logs = task.logs || [];
      if (logs.length > 0) {
        var logDetails = document.createElement('details');
        logDetails.appendChild(el('summary', null, 'Logs (' + logs.length + ')'));
        logDetails.appendChild(el('pre', null, logs.join('\n')));
        detailsCell.appendChild(logDetails);
      }
      if (task.error) {
        var errorDetails = document.createElement('details');
        errorDetails.className = 'error';
        errorDetails.appendChild(el('summary', null, 'Error'));
        errorDetails.appendChild(el('pre', null, task.error));
        detailsCell.appendChild(errorDetails);
      }
      row.appendChild(detailsCell);

      tbody.appendChild(row);
      currentRows.push(row);
    });
    document.getElementById('total').textContent = tasks.length;
  }

  function loadReport(url, selectedRunKey) {
    var seq = ++loadSeq;
    var link = document.getElementById('data-link');
    link.href = url;
    link.textContent = url;
    return fetch(url)
      .then(function (response) {
        if (!response.ok) { throw new Error('HTTP ' + response.status); }
        return response.json();
      })
      .then(function (data) {
        if (seq !== loadSeq) { return; }
        link.href = url;
        link.textContent = url;
        renderMeta(data);
        renderBanner(data);
        renderSummary(data);
        renderRows(data);
        bindControlsOnce();
        applyFilter();
        var sel = document.getElementById('run-select');
        if (sel) { sel.value = selectedRunKey || ''; }
      })
      .catch(function (error) {
        if (seq !== loadSeq) { return; }
        document.getElementById('meta').textContent = 'Failed to load ' + url + ': ' + error.message +
          '. If you opened this file from disk, view the published GitHub Pages site instead.';
      });
  }

  function initHistory() {
    var params = new URLSearchParams(window.location.search);
    var requestedRun = params.get('run');
    fetch('history/index.json')
      .then(function (r) { return r.ok ? r.json() : null; })
      .then(function (idx) {
        if (!idx || !Array.isArray(idx.runs) || idx.runs.length === 0) {
          return loadReport('status.json', null);
        }
        var sel = document.getElementById('run-select');
        sel.textContent = '';
        var latestOpt = el('option', null, 'Latest run');
        latestOpt.value = '';
        sel.appendChild(latestOpt);
        idx.runs.forEach(function (entry) {
          if (!entry || !isValidRunKey(entry.runKey)) { return; }
          historyKeys[entry.runKey] = entry;
          var label = (entry.generatedAt || entry.runKey);
          if (entry.run && entry.run.runNumber) { label += ' (#' + entry.run.runNumber + ')'; }
          if (entry.summary && typeof entry.summary.failed === 'number') { label += ' - ' + entry.summary.failed + ' failed'; }
          if (entry.compacted) { label += ' [compact]'; }
          var opt = el('option', null, label);
          opt.value = entry.runKey;
          sel.appendChild(opt);
        });
        sel.style.display = '';
        if (requestedRun && isValidRunKey(requestedRun) && historyKeys[requestedRun]) {
          return loadReport('history/runs/' + encodeURIComponent(requestedRun) + '.json', requestedRun);
        }
        return loadReport('status.json', null);
      })
      .catch(function () {
        return loadReport('status.json', null);
      });
  }

  initHistory();
})();
</script>
</body>
</html>
'@
}

function ConvertFrom-StatusJsonStrict {
  param ([Parameter(Mandatory)][string]$JsonText)
  ConvertFrom-Json -InputObject $JsonText -AsHashtable -DateKind String -ErrorAction Stop
}

function Get-StatusReportTimestampUtc {
  param ([Collections.IDictionary]$Report)
  $Raw = if ($Report.Contains('generatedAt')) { [string]$Report['generatedAt'] } else { $null }
  $Parsed = [datetimeoffset]::MinValue
  if (-not [string]::IsNullOrWhiteSpace($Raw) -and [datetimeoffset]::TryParse($Raw, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal -bor [Globalization.DateTimeStyles]::AdjustToUniversal, [ref]$Parsed)) {
    return $Parsed
  }
  return [datetimeoffset]::UnixEpoch
}

function ConvertTo-SanitizedStatusScalar {
  param (
    [AllowNull()][object]$Value,
    [int]$MaximumLength = 512
  )
  if ($null -eq $Value) { return $null }
  $Str = [string]$Value
  if ([string]::IsNullOrWhiteSpace($Str)) { return $null }
  return (Protect-DumplingsStatusText -Text $Str -MaximumLength $MaximumLength)
}

function ConvertTo-SanitizedNumberMap {
  param ([AllowNull()][object]$Source)
  if ($Source -isnot [Collections.IDictionary]) { return $null }
  $Out = [ordered]@{}
  foreach ($Entry in $Source.GetEnumerator()) {
    $Key = ConvertTo-SanitizedStatusScalar -Value $Entry.Key -MaximumLength 128
    if (-not $Key) { continue }
    if ($null -eq $Entry.Value) { continue }
    try {
      $Num = [double]$Entry.Value
      if (-not [double]::IsNaN($Num) -and -not [double]::IsInfinity($Num)) {
        $Out[$Key] = if ($Num -eq [Math]::Truncate($Num) -and $Num -ge [long]::MinValue -and $Num -le [long]::MaxValue) { [long]$Num } else { [Math]::Round($Num, 3) }
      }
    } catch { $null = $_ }
  }
  return $Out
}

function ConvertTo-SanitizedRunMetadata {
  param ([AllowNull()][object]$RawRun)
  if ($RawRun -isnot [Collections.IDictionary]) { return $null }
  $Out = [ordered]@{}
  foreach ($Field in 'workflow', 'runNumber', 'runId', 'runAttempt', 'repository', 'commit', 'actualCommit', 'url', 'repositoryUrl') {
    if ($RawRun.Contains($Field)) {
      $Out[$Field] = ConvertTo-SanitizedStatusScalar -Value $RawRun[$Field] -MaximumLength 512
    }
  }
  if ($Out.Count -eq 0) { return $null }
  return $Out
}

function ConvertTo-SanitizedSummaryMetadata {
  param (
    [AllowNull()][object]$RawSummary,
    [int]$FallbackTotal
  )
  $Out = [ordered]@{
    total                   = $FallbackTotal
    succeeded               = 0
    failed                  = 0
    skipped                 = 0
    blocked                 = 0
    running                 = 0
    pending                 = 0
    updated                 = 0
    pendingPublication      = 0
    pendingPublicationPlans = 0
    failureCategories       = [ordered]@{}
  }
  if ($RawSummary -isnot [Collections.IDictionary]) { return $Out }
  foreach ($Field in 'total', 'succeeded', 'failed', 'skipped', 'blocked', 'running', 'pending', 'updated', 'pendingPublication', 'pendingPublicationPlans') {
    if ($RawSummary.Contains($Field) -and $null -ne $RawSummary[$Field]) {
      try {
        $Val = [int]$RawSummary[$Field]
        if ($Val -ge 0) { $Out[$Field] = $Val }
      } catch { $null = $_ }
    }
  }
  if ($RawSummary.Contains('failureCategories') -and $RawSummary['failureCategories'] -is [Collections.IDictionary]) {
    foreach ($Entry in $RawSummary['failureCategories'].GetEnumerator()) {
      $CatKey = ConvertTo-SanitizedStatusScalar -Value $Entry.Key -MaximumLength 64
      if (-not $CatKey) { continue }
      try {
        $CountVal = [int]$Entry.Value
        if ($CountVal -ge 0) { $Out['failureCategories'][$CatKey] = $CountVal }
      } catch { $null = $_ }
    }
  }
  return $Out
}

function ConvertTo-SanitizedTelemetryMetadata {
  param ([AllowNull()][object]$RawTelemetry)
  if ($RawTelemetry -isnot [Collections.IDictionary]) { return $null }
  $Out = [ordered]@{}
  if ($RawTelemetry.Contains('elapsedSeconds') -and $null -ne $RawTelemetry['elapsedSeconds']) {
    try {
      $Elapsed = [double]$RawTelemetry['elapsedSeconds']
      if (-not [double]::IsNaN($Elapsed) -and -not [double]::IsInfinity($Elapsed) -and $Elapsed -ge 0) {
        $Out['elapsedSeconds'] = [Math]::Round($Elapsed, 3)
      }
    } catch { $null = $_ }
  }
  foreach ($IntField in 'slowTaskHeartbeatCount', 'highMemoryAlertCount') {
    if ($RawTelemetry.Contains($IntField) -and $null -ne $RawTelemetry[$IntField]) {
      try {
        $Val = [int]$RawTelemetry[$IntField]
        if ($Val -ge 0) { $Out[$IntField] = $Val }
      } catch { $null = $_ }
    }
  }
  if ($RawTelemetry.Contains('peaks')) {
    $Peaks = ConvertTo-SanitizedNumberMap -Source $RawTelemetry['peaks']
    if ($null -ne $Peaks) { $Out['peaks'] = $Peaks }
  }
  if ($RawTelemetry.Contains('diskSummary')) {
    $Disk = ConvertTo-SanitizedNumberMap -Source $RawTelemetry['diskSummary']
    if ($null -ne $Disk) { $Out['diskSummary'] = $Disk }
  }
  if ($RawTelemetry.Contains('topSlowTasks') -and $null -ne $RawTelemetry['topSlowTasks']) {
    $SlowList = [Collections.Generic.List[object]]::new()
    foreach ($Item in @($RawTelemetry['topSlowTasks'] | Select-Object -First 32)) {
      if ($Item -isnot [Collections.IDictionary]) { continue }
      $ElapsedSec = $null
      if ($Item.Contains('elapsedSeconds') -and $null -ne $Item['elapsedSeconds']) {
        try {
          $ParsedEl = [double]$Item['elapsedSeconds']
          if (-not [double]::IsNaN($ParsedEl) -and -not [double]::IsInfinity($ParsedEl) -and $ParsedEl -ge 0) {
            $ElapsedSec = [Math]::Round($ParsedEl, 3)
          }
        } catch { $ElapsedSec = $null }
      }
      $SlowList.Add([ordered]@{
          task           = ConvertTo-SanitizedStatusScalar -Value $Item['task'] -MaximumLength 256
          worker         = ConvertTo-SanitizedStatusScalar -Value $Item['worker'] -MaximumLength 128
          elapsedSeconds = $ElapsedSec
          outcome        = ConvertTo-SanitizedStatusScalar -Value $Item['outcome'] -MaximumLength 64
        })
    }
    $Out['topSlowTasks'] = $SlowList.ToArray()
  }
  if ($Out.Count -eq 0) { return $null }
  return $Out
}

function Get-StatusNormalizedSnapshot {
  <#
  .SYNOPSIS
    Normalize and sanitize a v2 status snapshot dictionary. Rejects pre-v2 or unsanitized snapshots.
  #>
  param (
    [Parameter(Mandatory)][Collections.IDictionary]$Raw,
    [AllowNull()][string]$FallbackRunKey
  )

  $RawSchemaVersion = $null
  $HasIntegralSchemaVersion = $false
  if ($Raw.Contains('schemaVersion') -and $null -ne $Raw['schemaVersion']) {
    $CandidateVer = $Raw['schemaVersion']
    if ($CandidateVer -is [int] -or $CandidateVer -is [long] -or $CandidateVer -is [int16] -or $CandidateVer -is [byte]) {
      $RawSchemaVersion = [long]$CandidateVer
      $HasIntegralSchemaVersion = $true
    }
  }
  # Require integral schemaVersion >= 2 and an actual JSON boolean true sanitized marker.
  if (-not $HasIntegralSchemaVersion -or $RawSchemaVersion -lt 2 -or -not $Raw.Contains('sanitized') -or ($Raw['sanitized'] -isnot [bool]) -or (-not $Raw['sanitized'])) {
    throw "Status snapshot must use integral schemaVersion >= 2 with boolean sanitized=true (got schemaVersion=$($Raw['schemaVersion']))."
  }

  $TimestampUtc = Get-StatusReportTimestampUtc -Report $Raw
  $GeneratedAt = if ($Raw.Contains('generatedAt') -and -not [string]::IsNullOrWhiteSpace([string]$Raw['generatedAt'])) {
    Protect-DumplingsStatusText -Text ([string]$Raw['generatedAt']) -MaximumLength 64
  } else {
    $TimestampUtc.ToString('yyyy-MM-ddTHH:mm:ssZ', [Globalization.CultureInfo]::InvariantCulture)
  }

  $Run = ConvertTo-SanitizedRunMetadata -RawRun ($Raw.Contains('run') ? $Raw['run'] : $null)
  $RunId = if ($Run -and $Run.Contains('runId')) { [string]$Run['runId'] } else { $null }
  $RunAttempt = if ($Run -and $Run.Contains('runAttempt')) { [string]$Run['runAttempt'] } else { $null }

  $RunKey = if ($Raw.Contains('runKey') -and (Test-DumplingsStatusRunKey -RunKey ([string]$Raw['runKey']))) {
    [string]$Raw['runKey']
  } elseif (-not [string]::IsNullOrWhiteSpace($FallbackRunKey) -and (Test-DumplingsStatusRunKey -RunKey $FallbackRunKey)) {
    $FallbackRunKey
  } else {
    New-DumplingsStatusRunKey -TimestampUtc $TimestampUtc -RunId $RunId -RunAttempt $RunAttempt
  }

  $StopReason = if ($Raw.Contains('stopReason') -and -not [string]::IsNullOrWhiteSpace([string]$Raw['stopReason'])) {
    Protect-DumplingsStatusText -Text ([string]$Raw['stopReason']) -MaximumLength 128
  } else {
    'Completed'
  }
  $IsCompacted = $Raw.Contains('compacted') -and ($Raw['compacted'] -is [bool]) -and ($Raw['compacted'] -eq $true)

  $Tasks = [Collections.Generic.List[object]]::new()
  foreach ($TaskObj in @($Raw['tasks'])) {
    if ($TaskObj -isnot [Collections.IDictionary]) { continue }
    $TaskName = ConvertTo-SanitizedStatusScalar -Value $TaskObj['name'] -MaximumLength 256
    if ([string]::IsNullOrWhiteSpace($TaskName)) { continue }
    [string[]]$Statuses = @()
    if ($TaskObj.Contains('statuses') -and $null -ne $TaskObj['statuses']) {
      $Statuses = [string[]]@($TaskObj['statuses'] | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) } | Select-Object -First 64 | ForEach-Object {
          Protect-DumplingsStatusText -Text ([string]$_) -MaximumLength 128
        })
    }
    [string[]]$SanitizedLogs = @()
    if ($TaskObj.Contains('logs') -and $null -ne $TaskObj['logs']) {
      $SanitizedLogs = [string[]]@($TaskObj['logs'] | Where-Object { $null -ne $_ } | ForEach-Object { Protect-DumplingsStatusText -Text ([string]$_) })
    }
    $SanitizedError = if ($TaskObj.Contains('error') -and -not [string]::IsNullOrWhiteSpace([string]$TaskObj['error'])) {
      Protect-DumplingsStatusText -Text ([string]$TaskObj['error'])
    } else {
      $null
    }
    $DurationVal = $null
    if ($TaskObj.Contains('durationSeconds') -and $null -ne $TaskObj['durationSeconds']) {
      try {
        $ParsedDur = [double]$TaskObj['durationSeconds']
        if (-not [double]::IsNaN($ParsedDur) -and -not [double]::IsInfinity($ParsedDur) -and $ParsedDur -ge 0) {
          $DurationVal = [Math]::Round($ParsedDur, 3)
        }
      } catch { $DurationVal = $null }
    }
    $UpdatedVal = if ($TaskObj.Contains('updated') -and ($TaskObj['updated'] -is [bool])) {
      [bool]$TaskObj['updated']
    } else {
      [bool]($Statuses -contains 'Updated')
    }
    $SubmittedVal = if ($TaskObj.Contains('submitted') -and ($TaskObj['submitted'] -is [bool])) {
      [bool]$TaskObj['submitted']
    } else {
      $null
    }
    $CleanVersion = ConvertTo-SanitizedStatusScalar -Value $TaskObj['version'] -MaximumLength 256
    $CleanRealVersion = ConvertTo-SanitizedStatusScalar -Value $TaskObj['realVersion'] -MaximumLength 256
    $CleanPackageVersion = if ($TaskObj.Contains('packageVersion')) {
      ConvertTo-SanitizedStatusScalar -Value $TaskObj['packageVersion'] -MaximumLength 256
    } else {
      $CleanVersion
    }
    $PendingPubCount = 0
    if ($TaskObj.Contains('pendingPublicationCount') -and $null -ne $TaskObj['pendingPublicationCount']) {
      try {
        $ParsedPpc = [int]$TaskObj['pendingPublicationCount']
        if ($ParsedPpc -gt 0) { $PendingPubCount = $ParsedPpc }
      } catch { $PendingPubCount = 0 }
    }
    $PendingPubList = [Collections.Generic.List[object]]::new()
    if ($TaskObj.Contains('pendingPublications') -and $null -ne $TaskObj['pendingPublications']) {
      $AllowedKinds = [Collections.Generic.Dictionary[string, string]]::new([StringComparer]::Ordinal)
      foreach ($K in 'InPlaceUpdate', 'BranchAction', 'Commit', 'Remove', 'Unknown') { $AllowedKinds[$K] = $K }
      $AllowedStatuses = [Collections.Generic.Dictionary[string, string]]::new([StringComparer]::Ordinal)
      foreach ($S in 'Prepared', 'AwaitingTitle', 'AwaitingPullRequest', 'UpdatedPullRequest', 'Submitted', 'AlreadyPublished', 'Committed', 'Unchanged', 'ExistingPullRequest', 'Failed', 'Unknown') {
        $AllowedStatuses[$S] = $S
      }
      foreach ($PItem in @($TaskObj['pendingPublications'] | Select-Object -First 16)) {
        if ($PItem -isnot [Collections.IDictionary]) { continue }
        $RawPk = if ($PItem.Contains('planKey')) { [string]$PItem['planKey'] } else { $null }
        $CleanPk = if (-not [string]::IsNullOrWhiteSpace($RawPk) -and $RawPk -cmatch '\A[0-9a-fA-F]{6,64}\z') {
          $RawPk.Substring(0, [Math]::Min(12, $RawPk.Length)).ToLowerInvariant()
        } else { $null }
        $SnapVal = $null
        if ($PItem.Contains('snapshotId') -and $null -ne $PItem['snapshotId']) {
          [long]$ParsedSnap = 0L
          if ([long]::TryParse([string]$PItem['snapshotId'], [Globalization.NumberStyles]::None, [Globalization.CultureInfo]::InvariantCulture, [ref]$ParsedSnap) -and $ParsedSnap -gt 0) {
            $SnapVal = $ParsedSnap
          }
        }
        $PrVal = $null
        if ($PItem.Contains('pullRequestNumber') -and $null -ne $PItem['pullRequestNumber']) {
          [int]$ParsedPr = 0
          if ([int]::TryParse([string]$PItem['pullRequestNumber'], [Globalization.NumberStyles]::None, [Globalization.CultureInfo]::InvariantCulture, [ref]$ParsedPr) -and $ParsedPr -gt 0) {
            $PrVal = $ParsedPr
          }
        }
        $RawKind = if ($PItem.Contains('kind')) { [string]$PItem['kind'] } else { '' }
        [string]$CleanKind = $null
        if (-not $AllowedKinds.TryGetValue($RawKind, [ref]$CleanKind)) { $CleanKind = 'Unknown' }
        $RawSt = if ($PItem.Contains('status')) { [string]$PItem['status'] } else { '' }
        [string]$CleanSt = $null
        if (-not $AllowedStatuses.TryGetValue($RawSt, [ref]$CleanSt)) { $CleanSt = 'Unknown' }
        $PendingPubList.Add([ordered]@{
            planKey           = $CleanPk
            packageIdentifier = ConvertTo-SanitizedStatusScalar -Value ($PItem.Contains('packageIdentifier') ? $PItem['packageIdentifier'] : $null) -MaximumLength 256
            version           = ConvertTo-SanitizedStatusScalar -Value ($PItem.Contains('version') ? $PItem['version'] : $null) -MaximumLength 256
            snapshotId        = $SnapVal
            kind              = $CleanKind
            status            = $CleanSt
            pullRequestNumber = $PrVal
          })
      }
    }
    if ($PendingPubList.Count -gt $PendingPubCount) { $PendingPubCount = $PendingPubList.Count }
    [object[]]$PendingPubArr = $PendingPubList.ToArray()

    $Tasks.Add([ordered]@{
        name                    = $TaskName
        state                   = (ConvertTo-SanitizedStatusScalar -Value $TaskObj['state'] -MaximumLength 64) ?? ''
        identifier              = ConvertTo-SanitizedStatusScalar -Value $TaskObj['identifier'] -MaximumLength 256
        version                 = $CleanVersion
        realVersion             = $CleanRealVersion
        packageVersion          = $CleanPackageVersion
        statuses                = $Statuses
        logs                    = $SanitizedLogs
        error                   = $SanitizedError
        errorCategory           = ConvertTo-SanitizedStatusScalar -Value $TaskObj['errorCategory'] -MaximumLength 64
        worker                  = ConvertTo-SanitizedStatusScalar -Value $TaskObj['worker'] -MaximumLength 128
        durationSeconds         = $DurationVal
        updated                 = $UpdatedVal
        submitted               = $SubmittedVal
        submissionStatus        = ConvertTo-SanitizedStatusScalar -Value $TaskObj['submissionStatus'] -MaximumLength 128
        pendingPublicationCount = $PendingPubCount
        pendingPublications     = $PendingPubArr
      })
  }

  $Summary = ConvertTo-SanitizedSummaryMetadata -RawSummary ($Raw.Contains('summary') ? $Raw['summary'] : $null) -FallbackTotal $Tasks.Count
  $Telemetry = ConvertTo-SanitizedTelemetryMetadata -RawTelemetry ($Raw.Contains('telemetry') ? $Raw['telemetry'] : $null)

  $Normalized = [ordered]@{
    schemaVersion = 2
    sanitized     = $true
    runKey        = $RunKey
    generatedAt   = $GeneratedAt
    stopReason    = $StopReason
    compacted     = $IsCompacted
    run           = $Run
    summary       = $Summary
    telemetry     = $Telemetry
    tasks         = $Tasks.ToArray()
  }
  if ($IsCompacted) {
    [string[]]$CleanNames = @()
    if ($Raw.Contains('cleanSucceededTasks') -and $null -ne $Raw['cleanSucceededTasks']) {
      $CleanNames = [string[]]@($Raw['cleanSucceededTasks'] | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) } | ForEach-Object {
          Protect-DumplingsStatusText -Text ([string]$_) -MaximumLength 256
        } | Sort-Object -Unique)
    }
    $Normalized['cleanSucceededTasks'] = $CleanNames
    $OmittedCount = $CleanNames.Count
    if ($Raw.Contains('omittedCleanTaskCount') -and $null -ne $Raw['omittedCleanTaskCount']) {
      try {
        $ParsedOmitted = [int]$Raw['omittedCleanTaskCount']
        if ($ParsedOmitted -ge 0) { $OmittedCount = $ParsedOmitted }
      } catch { $OmittedCount = $CleanNames.Count }
    }
    $Normalized['omittedCleanTaskCount'] = $OmittedCount
  }

  return [pscustomobject]@{
    RunKey       = $RunKey
    RunId        = $RunId
    RunAttempt   = $RunAttempt
    TimestampUtc = $TimestampUtc
    Payload      = $Normalized
  }
}

function ConvertTo-CompactedStatusSnapshot {
  param ([Parameter(Mandatory)][Collections.IDictionary]$Payload)

  if ($Payload.Contains('compacted') -and ($Payload['compacted'] -is [bool]) -and $Payload['compacted']) {
    return $Payload
  }

  $RetainedTasks = [Collections.Generic.List[object]]::new()
  $CleanSucceeded = [Collections.Generic.List[string]]::new()
  foreach ($Task in @($Payload['tasks'])) {
    if ($Task -isnot [Collections.IDictionary]) { continue }
    $TaskUpdated = $Task.Contains('updated') -and ($Task['updated'] -is [bool]) -and $Task['updated']
    $TaskPendingPubCount = if ($Task.Contains('pendingPublicationCount') -and $null -ne $Task['pendingPublicationCount']) { [int]$Task['pendingPublicationCount'] } else { 0 }
    $IsCleanSucceeded = ([string]$Task['state'] -ceq 'Succeeded') -and
      (-not $TaskUpdated) -and
      ($TaskPendingPubCount -eq 0) -and
      (@($Task['statuses']).Count -eq 0) -and
      [string]::IsNullOrWhiteSpace([string]$Task['error'])
    if ($IsCleanSucceeded) {
      $CleanSucceeded.Add([string]$Task['name'])
    } else {
      $RetainedTasks.Add($Task)
    }
  }
  [string[]]$CleanArray = @($CleanSucceeded | Sort-Object -Unique)

  return [ordered]@{
    schemaVersion         = 2
    sanitized             = $true
    runKey                = [string]$Payload['runKey']
    generatedAt           = [string]$Payload['generatedAt']
    stopReason            = [string]$Payload['stopReason']
    compacted             = $true
    omittedCleanTaskCount = $CleanArray.Count
    run                   = $Payload['run']
    summary               = $Payload['summary']
    telemetry             = $Payload['telemetry']
    tasks                 = $RetainedTasks.ToArray()
    cleanSucceededTasks   = $CleanArray
  }
}

function Build-DumplingsStatusFailuresIndex {
  param (
    [Parameter(Mandatory)][object[]]$RetainedEntries,
    [Parameter(Mandatory)][datetimeoffset]$GeneratedAtUtc
  )

  # Entries are sorted newest-first. Track per-task observation history accurately:
  # - Failed: increments failureCount; if streak still open, increments consecutiveFailures.
  # - Succeeded (in tasks or cleanSucceededTasks): closes consecutive failure streak.
  # - Skipped / Blocked: counted separately, suspends streak without closing or incrementing.
  # - Absent or stopReason == 'Incomplete': no observation.
  $ByTask = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::OrdinalIgnoreCase)

  foreach ($Entry in $RetainedEntries) {
    $Payload = $Entry.Payload
    if ([string]$Payload['stopReason'] -ceq 'Incomplete') { continue }
    $RunKey = [string]$Payload['runKey']
    $GeneratedAt = [string]$Payload['generatedAt']

    $SeenInRun = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)

    foreach ($Task in @($Payload['tasks'])) {
      if ($Task -isnot [Collections.IDictionary]) { continue }
      $Name = [string]$Task['name']
      if ([string]::IsNullOrWhiteSpace($Name) -or -not $SeenInRun.Add($Name)) { continue }

      $State = [string]$Task['state']
      $Acc = $null
      if (-not $ByTask.TryGetValue($Name, [ref]$Acc)) {
        $Acc = [ordered]@{
          name                  = $Name
          identifier            = $Task['identifier']
          version               = $Task['version']
          lastObservedAt        = $GeneratedAt
          lastState             = $State
          failureCount          = 0
          consecutiveFailures   = 0
          skippedOrBlockedCount = 0
          firstFailedAt         = $null
          lastFailedAt          = $null
          lastErrorCategory     = $null
          lastError             = $null
          failedRunKeys         = [Collections.Generic.List[string]]::new()
          _streakOpen           = $true
        }
        $ByTask[$Name] = $Acc
      } else {
        if (-not $Acc['identifier'] -and $Task['identifier']) { $Acc['identifier'] = $Task['identifier'] }
        if (-not $Acc['version'] -and $Task['version']) { $Acc['version'] = $Task['version'] }
      }

      if ($State -ceq 'Failed') {
        $Acc['failureCount']++
        if ($Acc['_streakOpen']) { $Acc['consecutiveFailures']++ }
        if (-not $Acc['lastFailedAt']) {
          $Acc['lastFailedAt'] = $GeneratedAt
          $Acc['lastErrorCategory'] = $Task['errorCategory']
          $Acc['lastError'] = $Task['error']
        }
        $Acc['firstFailedAt'] = $GeneratedAt
        $Acc['failedRunKeys'].Add($RunKey)
      } elseif ($State -ceq 'Succeeded') {
        $Acc['_streakOpen'] = $false
      } elseif ($State -cin 'Skipped', 'Blocked') {
        $Acc['skippedOrBlockedCount']++
      }
    }

    if ($Payload.Contains('cleanSucceededTasks')) {
      foreach ($CleanName in @($Payload['cleanSucceededTasks'])) {
        $Name = [string]$CleanName
        if ([string]::IsNullOrWhiteSpace($Name) -or -not $SeenInRun.Add($Name)) { continue }
        $Acc = $null
        if ($ByTask.TryGetValue($Name, [ref]$Acc)) {
          $Acc['_streakOpen'] = $false
        } else {
          $ByTask[$Name] = [ordered]@{
            name                  = $Name
            identifier            = $null
            version               = $null
            lastObservedAt        = $GeneratedAt
            lastState             = 'Succeeded'
            failureCount          = 0
            consecutiveFailures   = 0
            skippedOrBlockedCount = 0
            firstFailedAt         = $null
            lastFailedAt          = $null
            lastErrorCategory     = $null
            lastError             = $null
            failedRunKeys         = [Collections.Generic.List[string]]::new()
            _streakOpen           = $false
          }
        }
      }
    }
  }

  $UnsortedFailed = @(
    foreach ($Acc in $ByTask.Values) {
      if ($Acc['failureCount'] -le 0) { continue }
      [ordered]@{
        name                  = $Acc['name']
        identifier            = $Acc['identifier']
        version               = $Acc['version']
        lastObservedAt        = $Acc['lastObservedAt']
        lastState             = $Acc['lastState']
        failureCount          = $Acc['failureCount']
        consecutiveFailures   = $Acc['consecutiveFailures']
        skippedOrBlockedCount = $Acc['skippedOrBlockedCount']
        firstFailedAt         = $Acc['firstFailedAt']
        lastFailedAt          = $Acc['lastFailedAt']
        lastErrorCategory     = $Acc['lastErrorCategory']
        lastError             = $Acc['lastError']
        failedRunKeys         = [string[]]$Acc['failedRunKeys'].ToArray()
      }
    }
  )
  [object[]]$FailedTasks = @($UnsortedFailed | Sort-Object -Property @{ Expression = { -$_.consecutiveFailures } }, @{ Expression = { -$_.failureCount } }, @{ Expression = { $_.name } })

  return [ordered]@{
    schemaVersion = 2
    generatedAt   = $GeneratedAtUtc.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ', [Globalization.CultureInfo]::InvariantCulture)
    retainedRuns  = $RetainedEntries.Count
    taskCount     = $FailedTasks.Count
    tasks         = $FailedTasks
  }
}

function Merge-DumplingsStatusHistory {
  <#
  .SYNOPSIS
    Merge current and historical status.json snapshots, apply tiered retention and
    byte-budget pruning, rebuild history/index.json and history/failures.json, and
    assemble a clean GitHub Pages output directory.
  #>
  [CmdletBinding()]
  [OutputType([hashtable])]
  param (
    [Parameter(Mandatory)][ValidateNotNullOrWhiteSpace()][string]$CurrentStatusFile,
    [AllowNull()][string]$HistoryDirectory,
    [Parameter(Mandatory)][ValidateNotNullOrWhiteSpace()][string]$OutputDirectory,
    [ValidateRange(1, 1000)][int]$MaxFullRuns = 24,
    [ValidateRange(1, 5000)][int]$MaxCompactRuns = 168,
    [ValidateRange(1, 365)][int]$MaxAgeDays = 7,
    [ValidateRange(65536, 1073741824)][long]$MaxTotalBytes = 104857600,
    [AllowNull()][datetimeoffset]$NowUtc,
    [switch]$NoHtml
  )

  if ($MaxFullRuns -gt $MaxCompactRuns) {
    throw "MaxFullRuns ($MaxFullRuns) must be less than or equal to MaxCompactRuns ($MaxCompactRuns)."
  }
  if (-not (Test-Path -LiteralPath $CurrentStatusFile -PathType Leaf)) {
    throw "Current status file not found: $CurrentStatusFile"
  }

  $Utf8NoBom = [Text.UTF8Encoding]::new($false)
  $EffectiveNow = if ($null -ne $NowUtc) { $NowUtc.ToUniversalTime() } else { [datetimeoffset]::UtcNow }
  $CutoffUtc = $EffectiveNow.AddDays(-$MaxAgeDays)

  $MaxFutureUtc = $EffectiveNow.AddMinutes(10)
  $AllEntries = [Collections.Generic.List[object]]::new()

  # Load historical snapshots first (if present)
  if (-not [string]::IsNullOrWhiteSpace($HistoryDirectory) -and (Test-Path -LiteralPath $HistoryDirectory -PathType Container)) {
    $RunsDir = Join-Path $HistoryDirectory 'runs'
    $CandidateFiles = @()
    if (Test-Path -LiteralPath $RunsDir -PathType Container) {
      $CandidateFiles += @(Get-ChildItem -LiteralPath $RunsDir -Filter '*.json' -File -ErrorAction SilentlyContinue)
    }
    foreach ($File in $CandidateFiles) {
      $Stem = [IO.Path]::GetFileNameWithoutExtension($File.Name)
      if (-not (Test-DumplingsStatusRunKey -RunKey $Stem)) {
        Write-Warning "Skipping historical snapshot with unsafe filename '$($File.Name)'."
        continue
      }
      try {
        $Parsed = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($File.FullName, $Utf8NoBom)) -AsHashtable -DateKind String -NoEnumerate -ErrorAction Stop
        if ($Parsed -isnot [Collections.IDictionary]) { continue }
        $NormalizedSnap = Get-StatusNormalizedSnapshot -Raw $Parsed -FallbackRunKey $Stem
        if ($NormalizedSnap.TimestampUtc -gt $MaxFutureUtc) {
          Write-Warning "Skipping historical snapshot '$($File.Name)' with implausible future timestamp '$($NormalizedSnap.Payload['generatedAt'])'."
          continue
        }
        $AllEntries.Add($NormalizedSnap)
      } catch {
        Write-Warning "Skipping corrupt historical snapshot '$($File.Name)': $($_.Exception.Message)"
      }
    }
  }

  # Load current snapshot last so it wins deduplication for identical runKey / (runId, runAttempt)
  $CurrentParsed = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($CurrentStatusFile, $Utf8NoBom)) -AsHashtable -DateKind String -NoEnumerate -ErrorAction Stop
  if ($CurrentParsed -isnot [Collections.IDictionary]) {
    throw "Current status JSON must be an object: $CurrentStatusFile"
  }
  $CurrentEntry = Get-StatusNormalizedSnapshot -Raw $CurrentParsed -FallbackRunKey $null
  if ($CurrentEntry.TimestampUtc -gt $MaxFutureUtc) {
    throw "Current status snapshot has implausible future timestamp '$($CurrentEntry.Payload['generatedAt'])' (max allowed '$($MaxFutureUtc.ToString('O'))')."
  }
  $AllEntries.Add($CurrentEntry)

  # Enforce independent uniqueness of BOTH (runId, runAttempt) AND runKey (case-insensitive
  # filename identity on Windows/Pages). Later entries (including CurrentEntry) supersede
  # earlier conflicting entries so two index records can never map to the same snapshot file.
  $ByRunKey = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::OrdinalIgnoreCase)
  $ByRunIdentity = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
  $GetRunIdentity = {
    param ($Item)
    if (-not [string]::IsNullOrWhiteSpace($Item.RunId)) {
      $AttemptPart = if (-not [string]::IsNullOrWhiteSpace($Item.RunAttempt)) { $Item.RunAttempt } else { '1' }
      return "run:$($Item.RunId):a${AttemptPart}"
    }
    return $null
  }
  foreach ($Entry in $AllEntries) {
    $Identity = & $GetRunIdentity $Entry
    $ExistingById = $null
    if ($Identity -and $ByRunIdentity.TryGetValue($Identity, [ref]$ExistingById)) {
      $null = $ByRunKey.Remove($ExistingById.RunKey)
      $null = $ByRunIdentity.Remove($Identity)
    }
    $ExistingByKey = $null
    if ($ByRunKey.TryGetValue($Entry.RunKey, [ref]$ExistingByKey)) {
      $ExistingId = & $GetRunIdentity $ExistingByKey
      if ($ExistingId -and $ExistingId -cne $Identity) {
        Write-Warning "Status history runKey collision on '$($Entry.RunKey)' between '$ExistingId' and '$Identity'; keeping latest entry."
      }
      if ($ExistingId) { $null = $ByRunIdentity.Remove($ExistingId) }
      $null = $ByRunKey.Remove($Entry.RunKey)
    }
    $ByRunKey[$Entry.RunKey] = $Entry
    if ($Identity) { $ByRunIdentity[$Identity] = $Entry }
  }

  # Sort newest-first by parsed UTC timestamp, deterministic tie-breaker by RunKey descending
  $Sorted = @(
    $ByRunKey.Values | Sort-Object -Property @{ Expression = { $_.TimestampUtc }; Descending = $true }, @{ Expression = { $_.RunKey }; Descending = $true }
  )

  # Count valid non-expired prior snapshots distinct from current BEFORE count/byte-budget pruning
  # so callers can distinguish intentional policy eviction from recovery failure.
  $ValidPriorSnapshotsLoaded = @($Sorted | Where-Object { $_.RunKey -cne $CurrentEntry.RunKey -and $_.TimestampUtc -ge $CutoffUtc }).Count
  $PrunedByPolicyCount = 0

  # Apply age and count pruning (always keep at least the newest run)
  $Kept = [Collections.Generic.List[object]]::new()
  for ($i = 0; $i -lt $Sorted.Count; $i++) {
    $Entry = $Sorted[$i]
    if ($i -gt 0) {
      if ($Entry.TimestampUtc -lt $CutoffUtc) { continue }
      if ($Kept.Count -ge $MaxCompactRuns) {
        if ($Entry.RunKey -cne $CurrentEntry.RunKey) { $PrunedByPolicyCount++ }
        continue
      }
    }
    $Kept.Add($Entry)
  }

  # Apply tiered compaction: latest MaxFullRuns full, older compacted (keep already-compacted compact)
  $Prepared = [Collections.Generic.List[object]]::new()
  for ($i = 0; $i -lt $Kept.Count; $i++) {
    $Entry = $Kept[$i]
    $Payload = if ($i -ge $MaxFullRuns) {
      ConvertTo-CompactedStatusSnapshot -Payload $Entry.Payload
    } else {
      $Entry.Payload
    }
    $Json = ConvertTo-Json -InputObject $Payload -Depth 10 -Compress
    $Bytes = $Utf8NoBom.GetBytes($Json)
    $Sha256 = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($Bytes)).ToLowerInvariant()
    $Prepared.Add([pscustomobject]@{
        RunKey       = [string]$Payload['runKey']
        TimestampUtc = $Entry.TimestampUtc
        Payload      = $Payload
        Json         = $Json
        SizeBytes    = [long]$Bytes.Length
        Sha256       = $Sha256
      })
  }

  $HtmlContent = if (-not $NoHtml) { Get-DumplingsTaskStatusPage } else { $null }
  $HtmlBytes = if ($null -ne $HtmlContent) { [long]$Utf8NoBom.GetByteCount($HtmlContent) } else { [long]0 }

  # Helper to build index.json & failures.json and measure total byte footprint
  $BuildIndexes = {
    param ([object[]]$Items)
    $RunMetaList = @(foreach ($Item in $Items) {
        $P = $Item.Payload
        $TelemetryBrief = $null
        if ($P['telemetry'] -is [Collections.IDictionary]) {
          $TelemetryBrief = [ordered]@{
            elapsedSeconds         = $P['telemetry']['elapsedSeconds']
            slowTaskHeartbeatCount = $P['telemetry']['slowTaskHeartbeatCount']
            highMemoryAlertCount   = $P['telemetry']['highMemoryAlertCount']
            peaks                  = $P['telemetry']['peaks']
          }
        }
        [ordered]@{
          runKey      = $Item.RunKey
          generatedAt = $P['generatedAt']
          stopReason  = $P['stopReason']
          compacted   = [bool]$P['compacted']
          path        = "history/runs/$($Item.RunKey).json"
          sizeBytes   = $Item.SizeBytes
          sha256      = $Item.Sha256
          run         = $P['run']
          summary     = $P['summary']
          telemetry   = $TelemetryBrief
        }
      })
    $IndexObj = [ordered]@{
      schemaVersion = 2
      generatedAt   = $EffectiveNow.ToString('yyyy-MM-ddTHH:mm:ssZ', [Globalization.CultureInfo]::InvariantCulture)
      retention     = [ordered]@{
        maxFullRuns    = $MaxFullRuns
        maxCompactRuns = $MaxCompactRuns
        maxAgeDays     = $MaxAgeDays
        maxTotalBytes  = $MaxTotalBytes
      }
      runCount      = $RunMetaList.Count
      runs          = $RunMetaList
    }
    $FailuresObj = Build-DumplingsStatusFailuresIndex -RetainedEntries $Items -GeneratedAtUtc $EffectiveNow
    $IndexJson = ConvertTo-Json -InputObject $IndexObj -Depth 10 -Compress
    $FailuresJson = ConvertTo-Json -InputObject $FailuresObj -Depth 10 -Compress
    $SnapshotBytes = [long]0
    foreach ($Item in $Items) { $SnapshotBytes += $Item.SizeBytes }
    # Root status.json duplicates the newest snapshot; include index.html when rendered.
    $RootStatusBytes = if ($Items.Count -gt 0) { $Items[0].SizeBytes } else { [long]0 }
    $TotalBytes = $SnapshotBytes + $RootStatusBytes + $HtmlBytes + [long]$Utf8NoBom.GetByteCount($IndexJson) + [long]$Utf8NoBom.GetByteCount($FailuresJson)
    return [pscustomobject]@{
      IndexJson    = $IndexJson
      FailuresJson = $FailuresJson
      TotalBytes   = $TotalBytes
    }
  }

  # Byte-budget pruning (drop oldest runs until TotalBytes <= MaxTotalBytes; always keep newest)
  $RetainedList = [Collections.Generic.List[object]]::new($Prepared)
  $Indexes = & $BuildIndexes $RetainedList.ToArray()
  while ($RetainedList.Count -gt 1 -and $Indexes.TotalBytes -gt $MaxTotalBytes) {
    $Dropped = $RetainedList[$RetainedList.Count - 1]
    if ($Dropped.RunKey -cne $CurrentEntry.RunKey) { $PrunedByPolicyCount++ }
    $RetainedList.RemoveAt($RetainedList.Count - 1)
    $Indexes = & $BuildIndexes $RetainedList.ToArray()
  }
  $BudgetExceededByNewestOnly = ($RetainedList.Count -eq 1 -and $Indexes.TotalBytes -gt $MaxTotalBytes)
  if ($BudgetExceededByNewestOnly) {
    Write-Warning "Newest status snapshot alone ($($Indexes.TotalBytes) bytes) exceeds MaxTotalBytes ($MaxTotalBytes bytes); retaining newest run."
  }

  # Assemble clean staging output directory
  $OutFull = (New-Item -Path $OutputDirectory -ItemType Directory -Force).FullName
  $OutHistoryDir = (New-Item -Path (Join-Path $OutFull 'history') -ItemType Directory -Force).FullName
  $OutRunsDir = (New-Item -Path (Join-Path $OutHistoryDir 'runs') -ItemType Directory -Force).FullName

  # Remove stale files inside OutRunsDir that are no longer retained
  $RetainedFileNames = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
  foreach ($Item in $RetainedList) { $null = $RetainedFileNames.Add("$($Item.RunKey).json") }
  foreach ($Existing in @(Get-ChildItem -LiteralPath $OutRunsDir -Filter '*.json' -File -ErrorAction SilentlyContinue)) {
    if (-not $RetainedFileNames.Contains($Existing.Name)) {
      Remove-Item -LiteralPath $Existing.FullName -Force -ErrorAction SilentlyContinue
    }
  }

  foreach ($Item in $RetainedList) {
    [IO.File]::WriteAllText((Join-Path $OutRunsDir "$($Item.RunKey).json"), $Item.Json, $Utf8NoBom)
  }
  [IO.File]::WriteAllText((Join-Path $OutHistoryDir 'index.json'), $Indexes.IndexJson, $Utf8NoBom)
  [IO.File]::WriteAllText((Join-Path $OutHistoryDir 'failures.json'), $Indexes.FailuresJson, $Utf8NoBom)

  # Root status.json ALWAYS reflects the newest retained run (never regresses on older redeploy)
  [IO.File]::WriteAllText((Join-Path $OutFull 'status.json'), $RetainedList[0].Json, $Utf8NoBom)
  if (-not $NoHtml) {
    [IO.File]::WriteAllText((Join-Path $OutFull 'index.html'), $HtmlContent, $Utf8NoBom)
  }

  return @{
    OutputDirectory            = $OutFull
    LatestRunKey               = $RetainedList[0].RunKey
    CurrentRunKey              = $CurrentEntry.RunKey
    RetainedRunKeys            = [string[]]@($RetainedList | ForEach-Object { $_.RunKey })
    RetainedRuns               = $RetainedList.Count
    FullRuns                   = @($RetainedList | Where-Object { -not $_.Payload['compacted'] }).Count
    CompactRuns                = @($RetainedList | Where-Object { [bool]$_.Payload['compacted'] }).Count
    ValidPriorSnapshotsLoaded  = $ValidPriorSnapshotsLoaded
    PrunedByPolicyCount        = $PrunedByPolicyCount
    TotalBytes                 = $Indexes.TotalBytes
    BudgetExceededByNewestOnly = $BudgetExceededByNewestOnly
  }
}

Export-ModuleMember -Function Protect-DumplingsStatusText, Test-DumplingsStatusRunKey, New-DumplingsStatusRunKey, Get-DumplingsTaskStatusPage, Merge-DumplingsStatusHistory

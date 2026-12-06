# SPDX-License-Identifier: MIT

function Start-MSIXHttpTestServer {
  param([Parameter(Mandatory)][string]$Path, [switch]$IgnoreRange)

  $Listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
  $Cancellation = [Threading.CancellationTokenSource]::new()
  $Requests = [Collections.Concurrent.ConcurrentQueue[object]]::new()
  $Listener.Start()
  try {
    $Job = Start-ThreadJob -ArgumentList $Listener, $Cancellation, $Requests, $Path, $IgnoreRange.IsPresent -ScriptBlock {
      param($Listener, $Cancellation, $Requests, $Path, $IgnoreRange)

      $ErrorActionPreference = 'Stop'
      $File = [IO.File]::OpenRead($Path)
      $Buffer = [byte[]]::new(64KB)
      try {
        while (!$Cancellation.IsCancellationRequested) {
          try { $Client = $Listener.AcceptTcpClientAsync($Cancellation.Token).AsTask().GetAwaiter().GetResult() }
          catch [OperationCanceledException] { break }
          try {
            $Client.ReceiveTimeout = $Client.SendTimeout = 5000
            $Stream = $Client.GetStream()
            $Reader = [IO.StreamReader]::new($Stream, [Text.Encoding]::ASCII, $false, 1024, $true)
            try {
              $Request = $Reader.ReadLine()
              $Range = $null
              while ($Line = $Reader.ReadLine()) {
                if ($Line.StartsWith('Range:', [StringComparison]::OrdinalIgnoreCase)) { $Range = $Line.Substring(6).Trim() }
              }
            } finally { $Reader.Dispose() }

            $Headers = "ETag: `"msix-fixture`"`r`nAccept-Ranges: bytes`r`nConnection: close`r`n"
            $Length = 0L
            if ($Request -like 'HEAD *') {
              $Status = '200 OK'
              $Headers += "Content-Length: $($File.Length)`r`n"
            } elseif ($IgnoreRange) {
              $Status = '200 OK'
              $Headers += "Content-Length: 0`r`n"
            } elseif ($Request -like 'GET *' -and $Range -match '\Abytes=([0-9]+)-([0-9]+)\z' -and
              [long]$Matches[1] -le [long]$Matches[2] -and [long]$Matches[1] -lt $File.Length) {
              $Status = '206 Partial Content'
              $Start = [long]$Matches[1]
              $End = [Math]::Min([long]$Matches[2], $File.Length - 1)
              $Length = $End - $Start + 1
              $Headers += "Content-Range: bytes $Start-$End/$($File.Length)`r`nContent-Length: $Length`r`n"
              $File.Position = $Start
            } else {
              $Status = '416 Range Not Satisfiable'
              $Headers += "Content-Range: bytes */$($File.Length)`r`nContent-Length: 0`r`n"
            }
            $Response = [Text.Encoding]::ASCII.GetBytes("HTTP/1.1 $Status`r`n$Headers`r`n")
            $Stream.Write($Response, 0, $Response.Length)
            $Remaining = $Length
            while ($Remaining -gt 0) {
              $Count = [int][Math]::Min($Remaining, $Buffer.Length)
              $File.ReadExactly($Buffer, 0, $Count)
              $Stream.Write($Buffer, 0, $Count)
              $Remaining -= $Count
            }
            $Requests.Enqueue([pscustomobject]@{ Request = $Request; Range = $Range; Status = $Status; BodyBytes = $Length })
          } finally { $Client.Dispose() }
        }
      } finally { $File.Dispose() }
    }
  } catch {
    $Listener.Stop()
    $Cancellation.Dispose()
    throw
  }

  [pscustomobject]@{
    Uri          = [uri]"http://127.0.0.1:$($Listener.LocalEndpoint.Port)/fixture"
    Listener     = $Listener
    Cancellation = $Cancellation
    Requests     = $Requests
    Job          = $Job
  }
}

function Stop-MSIXHttpTestServer {
  param([Parameter(Mandatory)]$Server)

  try {
    $Server.Cancellation.Cancel()
    $null = Wait-Job $Server.Job -Timeout 10
    if ($Server.Job.State -notin 'Completed', 'Failed') { throw 'The MSIX loopback server did not stop.' }
    $null = Receive-Job $Server.Job -ErrorAction Stop
  } finally {
    $Server.Listener.Stop()
    Remove-Job $Server.Job -Force
    $Server.Cancellation.Dispose()
  }
}

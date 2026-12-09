# Part of e2e-update.ps1 (dot-sourced; it shares the script scope: parameters, $P, the install facts, $script:*).
# desktop.log tailing and the parsers of its update lines.
function New-LogTail([string]$Path) {
  $len = [long]0
  if (Test-Path -LiteralPath $Path) { $len = (Get-Item -LiteralPath $Path).Length }
  return [pscustomobject]@{ Path = $Path; Offset = $len; Lines = (New-Object System.Collections.ArrayList) }
}

function Update-LogTail($Tail) {
  $new = New-Object System.Collections.ArrayList
  if (-not (Test-Path -LiteralPath $Tail.Path)) { return ,$new }
  $fs = [IO.File]::Open($Tail.Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
  try {
    if ($fs.Length -lt $Tail.Offset) { $Tail.Offset = [long]0 }   # rotated
    $avail = $fs.Length - $Tail.Offset
    if ($avail -le 0) { return ,$new }
    $count = [int][Math]::Min($avail, 16MB)
    $buf = New-Object byte[] $count
    $fs.Position = $Tail.Offset
    $read = 0
    while ($read -lt $count) {
      $n = $fs.Read($buf, $read, $count - $read)
      if ($n -le 0) { break }
      $read += $n
    }
    if ($read -le 0) { return ,$new }
    $last = [Array]::LastIndexOf($buf, [byte]10, $read - 1)
    if ($last -lt 0) { return ,$new }                              # no complete line yet
    $text = [Text.Encoding]::UTF8.GetString($buf, 0, $last + 1)
    $Tail.Offset += ($last + 1)
    foreach ($l in ($text -split "`r?`n")) {
      $c = $l.Replace([string][char]0, '').Trim()
      if ($c) { [void]$Tail.Lines.Add($c); [void]$new.Add($c) }
    }
  } finally {
    $fs.Dispose()
  }
  return ,$new
}

# Waits until every $Want pattern matched a new line, a $FailOn pattern matched, the process exited or the timeout passed.
function Wait-LogEvents($Tail, [hashtable]$Want, [hashtable]$FailOn = @{}, [int]$TimeoutSec = 600, [int]$ProcessId = 0) {
  $r = @{ Found = @{}; Failed = $null; FailedLine = $null; TimedOut = $false; Exited = $false }
  $deadline = (Get-Date).AddSeconds($TimeoutSec)
  while ($true) {
    $exited = $false
    if ($ProcessId -gt 0 -and -not (Get-Process -Id $ProcessId -ErrorAction SilentlyContinue)) { $exited = $true }
    foreach ($line in (Update-LogTail $Tail)) {
      foreach ($k in @($Want.Keys)) {
        if (-not $r.Found.ContainsKey($k) -and $line -match $Want[$k]) { $r.Found[$k] = $line }
      }
      foreach ($k in @($FailOn.Keys)) {
        if ($null -eq $r.Failed -and $line -match $FailOn[$k]) { $r.Failed = $k; $r.FailedLine = $line }
      }
    }
    if ($null -ne $r.Failed) { break }
    if ($r.Found.Count -eq $Want.Count) { break }
    if ($exited) { $r.Exited = $true; break }
    if ((Get-Date) -gt $deadline) { $r.TimedOut = $true; break }
    Start-Sleep -Milliseconds 1000
  }
  return $r
}

function Find-Line($Lines, [string]$Pattern) {
  foreach ($l in @($Lines)) { if ($l -match $Pattern) { return $l } }
  return $null
}

function ConvertFrom-Kb([string]$S) {
  return [long]([double]::Parse(($S -replace ',', ''), [Globalization.CultureInfo]::InvariantCulture) * 1024)
}

# What the download was: delta (blockmap) or full, and how many bytes, from electron-updater's and the app's lines.
function Get-DeltaInfo($Lines) {
  $i = [ordered]@{
    delta = $null; newFileBytes = $null; downloadBytes = $null; percent = $null
    blockMapsLine = $false; fallback = $false; fallbackLine = $null; appBytes = $null; appSaysDelta = $null; source = $null
  }
  foreach ($l in @($Lines)) {
    $m = [regex]::Match($l, $P.DeltaPlan)
    if ($m.Success) {
      $i.newFileBytes = ConvertFrom-Kb $m.Groups['full'].Value
      $i.downloadBytes = ConvertFrom-Kb $m.Groups['down'].Value
      if ($i.newFileBytes -gt 0) { $i.percent = [Math]::Round(100.0 * $i.downloadBytes / $i.newFileBytes, 2) }
    }
    if ($l -match $P.BlockMaps) { $i.blockMapsLine = $true }
    if ($l -match $P.DeltaFallback) { $i.fallback = $true; $i.fallbackLine = $l }
    $a = [regex]::Match($l, $P.AppBytes, 'IgnoreCase')
    if ($a.Success) {
      # updater.ts writes binary units ("842.8 KB fetched of 222.5 MB"); older lines gave plain bytes
      $mult = @{ 'bytes' = 1; 'B' = 1; 'KB' = 1024; 'MB' = 1048576; 'GB' = 1073741824 }[$a.Groups['unit'].Value.ToUpper() -replace '^BYTES$', 'bytes']
      if ($null -eq $mult) { $mult = 1 }
      $i.appBytes = [long]([double]($a.Groups['bytes'].Value -replace ',', '') * $mult)
    }
    if ($l -match $P.AppDelta) { $i.appSaysDelta = $true } elseif ($l -match $P.AppFull) { $i.appSaysDelta = $false }
  }
  if ($null -ne $i.downloadBytes) {
    $i.delta = -not $i.fallback
    $i.source = 'electron-updater "Full: .. To download: .." line'
  } elseif ($null -ne $i.appSaysDelta) {
    $i.delta = $i.appSaysDelta -and -not $i.fallback
    $i.source = 'app "update: downloaded" line'
  } elseif ($i.fallback) {
    $i.delta = $false
    $i.source = 'fallback line'
  }
  return $i
}

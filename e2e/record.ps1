# Part of e2e-update.ps1 (dot-sourced; it shares the script scope: parameters, $P, the install facts, $script:*).
# Recording: notes, named checks, steps, waits.
function Write-Note([string]$Text) {
  $line = '{0} {1}' -f (Get-Date -Format 'HH:mm:ss'), $Text
  Write-Host $line
  if ($script:LogFile) { try { Add-Content -LiteralPath $script:LogFile -Value $line -Encoding UTF8 } catch { } }
}

function Add-Check([string]$Name, [string]$Status, [string]$Detail = '', [double]$Seconds = -1) {
  $c = [ordered]@{
    name    = $Name
    status  = $Status
    detail  = $Detail
    seconds = $(if ($Seconds -ge 0) { [Math]::Round($Seconds, 1) } else { $null })
    at      = [Math]::Round(((Get-Date) - $script:T0).TotalSeconds, 1)
  }
  [void]$script:Checks.Add($c)
  $extra = ''
  if ($Seconds -ge 0) { $extra = ' ({0:N1} s)' -f $Seconds }
  Write-Note ('[{0}] {1}{2}{3}' -f $Status, $Name, $extra, $(if ($Detail) { ': ' + $Detail } else { '' }))
}

function Test-That([string]$Name, [bool]$Condition, [string]$Detail = '', [double]$Seconds = -1) {
  if ($Condition) { Add-Check $Name 'PASS' $Detail $Seconds } else { Add-Check $Name 'FAIL' $Detail $Seconds }
  return $Condition
}

# Runs a block; an exception becomes a FAIL check named after the step. Returns $true when nothing was thrown.
function Invoke-Step([string]$Name, [scriptblock]$Block) {
  Write-Note "== $Name"
  $sw = [Diagnostics.Stopwatch]::StartNew()
  try {
    & $Block
    return $true
  } catch {
    $msg = $_.Exception.Message
    $where = ''
    if ($_.InvocationInfo) { $where = ' (line {0})' -f $_.InvocationInfo.ScriptLineNumber }
    Add-Check "$Name" 'FAIL' ("exception: $msg$where") $sw.Elapsed.TotalSeconds
    return $false
  }
}

function Wait-Until([int]$TimeoutSec, [scriptblock]$Condition, [int]$IntervalMs = 1000) {
  $deadline = (Get-Date).AddSeconds($TimeoutSec)
  while ($true) {
    if (& $Condition) { return $true }
    if ((Get-Date) -gt $deadline) { return $false }
    Start-Sleep -Milliseconds $IntervalMs
  }
}

function Expand-Pattern([string]$Name, [string]$Version = '') {
  return $P[$Name].Replace('{v}', [regex]::Escape($Version))
}

function ConvertTo-Ver([string]$V) { return [version](($V -split '-')[0]) }

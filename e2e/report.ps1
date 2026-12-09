# Part of e2e-update.ps1 (dot-sourced; it shares the script scope: parameters, $P, the install facts, $script:*).
# The report: report.json, report.md.
function Get-LogTailLines([int]$N) {
  if (-not (Test-Path -LiteralPath $DesktopLog)) { return @() }
  $fs = [IO.File]::Open($DesktopLog, [IO.FileMode]::Open, [IO.FileAccess]::Read, ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
  try {
    $sr = New-Object IO.StreamReader($fs, [Text.Encoding]::UTF8)
    $all = $sr.ReadToEnd() -split "`r?`n" | ForEach-Object { $_.Replace([string][char]0, '').Trim() } | Where-Object { $_ }
  } finally { $fs.Dispose() }
  return @($all | Select-Object -Last $N)
}

function Write-Report {
  $fails = @($script:Checks | Where-Object { $_.status -eq 'FAIL' }).Count
  $passes = @($script:Checks | Where-Object { $_.status -eq 'PASS' }).Count
  $ok = ($fails -eq 0 -and $passes -gt 0)
  $u = Get-UninstallInfo
  $script:Final.installedVersion = $(if ($u) { [string]$u.DisplayVersion } else { $null })
  $tailLines = Get-LogTailLines 120
  $report = [ordered]@{
    result        = $(if ($ok) { 'PASS' } else { 'FAIL' })
    parameterSet  = $SetName
    repo          = $Repo
    fromVersion   = $FromVersion
    toVersion     = $ToVersion
    mode          = $(if ($SetName -eq 'Update') { $Mode } else { $null })
    tamperRepo    = $(if ($SetName -eq 'Tamper') { $TamperRepo } else { $null })
    tamperVersion = $TamperVersion
    machine       = [ordered]@{ computer = $env:COMPUTERNAME; user = $env:USERNAME; os = [Environment]::OSVersion.VersionString; ps = $PSVersionTable.PSVersion.ToString(); ci = [bool]$env:GITHUB_ACTIONS }
    started       = $script:T0.ToString('o')
    seconds       = [Math]::Round(((Get-Date) - $script:T0).TotalSeconds, 1)
    replaced      = $script:Pre
    final         = $script:Final
    counts        = [ordered]@{ pass = $passes; fail = $fails; skip = @($script:Checks | Where-Object { $_.status -eq 'SKIP' }).Count; info = @($script:Checks | Where-Object { $_.status -eq 'INFO' }).Count }
    runs          = $script:Runs
    checks        = $script:Checks
    patterns      = $P
    desktopLogTail = $tailLines
  }
  $json = Join-Path $WorkDir 'report.json'
  ConvertTo-Json -InputObject $report -Depth 8 | Set-Content -LiteralPath $json -Encoding UTF8

  $md = New-Object System.Collections.ArrayList
  $esc = { param($s) ([string]$s -replace '\|', '\|' -replace "`r?`n", ' ') }
  [void]$md.Add("# Rule Zero desktop E2E: $($report.result)")
  [void]$md.Add('')
  [void]$md.Add(('- set **{0}**, repo `{1}`, {2} -> {3}{4}' -f $report.parameterSet, $Repo, $FromVersion, $(if ($ToVersion) { $ToVersion } else { $TamperVersion }), $(if ($report.mode) { ", mode $($report.mode)" } elseif ($report.tamperRepo) { ", tamper repo ``$TamperRepo``" } else { '' })))
  [void]$md.Add(('- {0} pass, {1} fail, {2} skip, {3} info; {4:N0} s; {5}, {6}, PowerShell {7}' -f $passes, $fails, $report.counts.skip, $report.counts.info, $report.seconds, $env:COMPUTERNAME, $report.machine.os, $report.machine.ps))
  [void]$md.Add(('- install found before the run: **{0}**; after the run: **{1}**' -f $(if ($script:Pre.Contains('installedVersion') -and $script:Pre.installedVersion) { $script:Pre.installedVersion } else { 'none' }), $(if ($script:Final.installedVersion) { $script:Final.installedVersion } else { 'none' })))
  [void]$md.Add('')
  if ($script:Runs.Count -gt 0) {
    [void]$md.Add('| run | from -> to | delta | downloaded bytes | of bytes | % | app bytes | download s | install s |')
    [void]$md.Add('|---|---|---|---|---|---|---|---|---|')
    foreach ($r in $script:Runs) {
      $d = $r.download
      if ($d) {
        [void]$md.Add(('| {0} | {1} -> {2} | {3} | {4} | {5} | {6} | {7} | {8} | {9} |' -f $r.mode, $r.from, $r.to, $d.delta, $d.downloadBytes, $d.newFileBytes, $d.percent, $d.appBytes, $r.downloadSeconds, $(if ($r.Contains('installSeconds')) { $r.installSeconds } else { '' })))
      } else {
        [void]$md.Add(('| {0} | {1} -> {2} | not run | | | | | | |' -f $r.mode, $r.from, $r.to))
      }
    }
    [void]$md.Add('')
  }
  [void]$md.Add('| # | check | status | s | detail |')
  [void]$md.Add('|---|---|---|---|---|')
  $i = 0
  foreach ($c in $script:Checks) {
    $i++
    $st = $c.status
    if ($st -eq 'FAIL') { $st = '**FAIL**' }
    [void]$md.Add(('| {0} | {1} | {2} | {3} | {4} |' -f $i, (& $esc $c.name), $st, $c.seconds, (& $esc $c.detail)))
  }
  [void]$md.Add('')
  [void]$md.Add('## desktop.log (last 120 lines)')
  [void]$md.Add('')
  [void]$md.Add('```')
  foreach ($l in $tailLines) { [void]$md.Add($l) }
  [void]$md.Add('```')
  Set-Content -LiteralPath (Join-Path $WorkDir 'report.md') -Value @($md) -Encoding UTF8
  Write-Note ("report: {0} ({1} pass, {2} fail) in {3}" -f $report.result, $passes, $fails, $WorkDir)
  return $ok
}

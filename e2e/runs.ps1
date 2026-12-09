# Part of e2e-update.ps1 (dot-sourced; it shares the script scope: parameters, $P, the install facts, $script:*).
# The runs: update (OnQuit, WhenReady), tamper, preflight.
function Invoke-UpdateRun([string]$RunMode) {
  $L = "update $RunMode"
  $run = [ordered]@{ mode = $RunMode; from = $FromVersion; to = $ToVersion; downloadSeconds = $null; installSeconds = $null; download = $null; log = $null }
  [void]$script:Runs.Add($run)
  $have = Get-DisplayVersion
  if ($have -ne $FromVersion) { Add-Check "$L`: run" 'SKIP' "installed version is '$have', not $FromVersion"; return }
  if (-not (Test-Path -LiteralPath $AppExe)) { Add-Check "$L`: run" 'SKIP' "no $AppExe"; return }

  $tail = New-LogTail $DesktopLog
  $envs = @{ RZ_ENGINE = '0'; RZ_UPDATE_REPO = $Repo }
  if ($RunMode -eq 'WhenReady') { $envs['RZ_UPDATE_INSTALL_WHEN_READY'] = '1' }
  $sw = [Diagnostics.Stopwatch]::StartNew()
  $proc = Start-App $envs
  Add-Check "$L`: app started" 'INFO' ("pid {0}, env {1}" -f $proc.Id, (($envs.Keys | Sort-Object | ForEach-Object { "$_=$($envs[$_])" }) -join ' '))

  $want = @{
    started     = (Expand-Pattern 'Started' $FromVersion)
    available   = (Expand-Pattern 'Available' $ToVersion)
    signatureOk = (Expand-Pattern 'SignatureOk')
    downloaded  = (Expand-Pattern 'Downloaded' $ToVersion)
  }
  $fail = @{ refused = (Expand-Pattern 'SignatureRefused'); error = (Expand-Pattern 'UpdateError') }
  $r = Wait-LogEvents $tail $want $fail $TimeoutSec $proc.Id
  $run.downloadSeconds = [Math]::Round($sw.Elapsed.TotalSeconds, 1)
  $why = ''
  if ($r.Failed) { $why = " (stopped on $($r.Failed): $($r.FailedLine))" }
  elseif ($r.TimedOut) { $why = " (timeout $TimeoutSec s)" }
  elseif ($r.Exited -and $r.Found.Count -lt $want.Count) { $why = ' (app exited)' }
  foreach ($k in 'started', 'available', 'signatureOk', 'downloaded') {
    $line = $null
    if ($r.Found.ContainsKey($k)) { $line = $r.Found[$k] }
    [void](Test-That "$L`: log '$k'" ($null -ne $line) ($(if ($line) { $line } else { "not seen$why" })))
  }
  $d = Get-DeltaInfo $tail.Lines
  $run.download = $d
  $dd = 'delta {0}; {1} of {2} bytes ({3}%); app says {4} bytes; source: {5}{6}' -f $d.delta, $d.downloadBytes, $d.newFileBytes, $d.percent, $d.appBytes, $d.source, $(if ($d.fallback) { '; FALLBACK: ' + $d.fallbackLine } else { '' })
  [void](Test-That "$L`: downloaded as a delta" ($d.delta -eq $true) $dd $run.downloadSeconds)

  $sw2 = [Diagnostics.Stopwatch]::StartNew()
  if ($RunMode -eq 'OnQuit') {
    if ($r.Exited) {
      Add-Check "$L`: app closes gracefully" 'FAIL' 'the app exited before it was asked to'
    } else {
      $s = Stop-AppGracefully $proc.Id 60
      [void](Test-That "$L`: app closes gracefully within 60 s" $s.Graceful $s.Detail $s.Seconds)
    }
  } else {
    $quit = Wait-Until 180 { $proc.HasExited }
    [void](Test-That "$L`: app quits by itself to install" $quit ("pid {0} {1}" -f $proc.Id, $(if ($quit) { 'exited' } else { 'still running after 180 s' })) $sw2.Elapsed.TotalSeconds)
    if (-not $quit) { [void](Stop-AppGracefully $proc.Id 30) }
  }
  [void](Update-LogTail $tail)
  $inst = Find-Line $tail.Lines (Expand-Pattern 'Installing')
  [void](Test-That "$L`: log 'installing'" ($null -ne $inst) ($(if ($inst) { $inst } else { 'not seen' })))

  # The installer shows its progress (no /S) and starts the new version when done (--force-run), in both modes (Timothy
  # 2026-12-09); its command line is read while it runs.
  $script:installerCmd = $null
  $installed = Wait-Until $TimeoutSec {
    if (-not $script:installerCmd) {
      $i = @(Get-InstallerProcesses | Where-Object { $_.Name -like 'RuleZero-Setup*' -and $_.CommandLine })
      if ($i.Count -gt 0) { $script:installerCmd = [string]$i[0].CommandLine }
    }
    (Get-DisplayVersion) -eq $ToVersion -and @(Get-InstallerProcesses).Count -eq 0
  } 500
  $run.installSeconds = [Math]::Round($sw2.Elapsed.TotalSeconds, 1)
  [void](Test-That "$L`: installer finished, DisplayVersion = $ToVersion" $installed ("DisplayVersion " + (Get-DisplayVersion) + "; installers: " + (Format-Procs (Get-InstallerProcesses))) $run.installSeconds)

  if ($script:installerCmd) {
    [void](Test-That "$L`: installer shows its progress (no /S)" ($script:installerCmd -cnotmatch '(^|\s)/S(\s|$)') $script:installerCmd)
    [void](Test-That "$L`: installer starts the app again (--force-run)" ($script:installerCmd -match '(^|\s)--force-run(\s|$)') $script:installerCmd)
  } else {
    Add-Check "$L`: installer command line" 'INFO' 'not caught while it ran (too short a run, or no access to its command line)'
  }

  # Both modes start the new version again (--force-run).
  $script:relaunched = $null
  $back = Wait-Until 180 {
    $m = @(Get-AppMainProcesses | Where-Object { $_.ProcessId -ne $proc.Id -and (Test-SamePath $_.ExecutablePath $AppExe) })
    if ($m.Count -gt 0) { $script:relaunched = $m[0]; return $true }
    return $false
  }
  $rv = Get-ExeVersion $AppExe
  [void](Test-That "$L`: relaunched on $ToVersion" ($back -and (Test-ExeVersion $rv $ToVersion)) ($(if ($back) { "pid $($script:relaunched.ProcessId), exe version $rv, command line: $($script:relaunched.CommandLine)" } else { 'no new app process within 180 s' })) $sw2.Elapsed.TotalSeconds)
  if ($back) { [void](Test-That "$L`: relaunch carries --updated" ([string]$script:relaunched.CommandLine -match '(^|\s)--updated(\s|$)') ([string]$script:relaunched.CommandLine)) }
  $r2 = Wait-LogEvents $tail @{ started = (Expand-Pattern 'Started' $ToVersion) } @{} 90 0
  [void](Test-That "$L`: log 'started' for $ToVersion" ($r2.Found.ContainsKey('started')) ($(if ($r2.Found.ContainsKey('started')) { $r2.Found['started'] } else { 'not seen within 90 s' })))
  if ($back) {
    $s = Stop-AppGracefully $script:relaunched.ProcessId 60
    [void](Test-That "$L`: relaunched app closes gracefully within 60 s" $s.Graceful $s.Detail $s.Seconds)
  }

  $clean = Wait-Until 30 { @(Get-AppProcesses).Count -eq 0 -and @(Get-EngineProcesses).Count -eq 0 }
  [void](Test-That "$L`: no app or engine process left" $clean ((Format-Procs (Get-AppProcesses)) + ' / ' + (Format-Procs (Get-EngineProcesses))))
  Test-InstallState $ToVersion "$L`: after"
  $run.log = Save-LogSegment $tail $RunMode
}

function Invoke-TamperRun {
  $L = 'tamper'
  $run = [ordered]@{ mode = 'Tamper'; from = $FromVersion; to = $TamperVersion; repo = $TamperRepo; downloadSeconds = $null; download = $null; log = $null }
  [void]$script:Runs.Add($run)
  $have = Get-DisplayVersion
  if ($have -ne $FromVersion) { Add-Check "$L`: run" 'SKIP' "installed version is '$have', not $FromVersion"; return }
  $tail = New-LogTail $DesktopLog
  # INSTALL_WHEN_READY makes a broken check visible at once: the app would install the tampered build right away.
  $envs = @{ RZ_ENGINE = '0'; RZ_UPDATE_REPO = $TamperRepo; RZ_UPDATE_INSTALL_WHEN_READY = '1' }
  $sw = [Diagnostics.Stopwatch]::StartNew()
  $proc = Start-App $envs
  Add-Check "$L`: app started" 'INFO' ("pid {0}, RZ_UPDATE_REPO={1}" -f $proc.Id, $TamperRepo)
  # Only our own verdict counts: since the one check path (update-flow.ts) the check runs AFTER electron-updater's "has been
  # downloaded" line, so that line says nothing about acceptance any more.
  $r = Wait-LogEvents $tail @{ refused = (Expand-Pattern 'SignatureRefused') } @{ signatureOk = (Expand-Pattern 'SignatureOk') } $TimeoutSec $proc.Id
  $run.downloadSeconds = [Math]::Round($sw.Elapsed.TotalSeconds, 1)
  $av = Find-Line $tail.Lines (Expand-Pattern 'Available' $TamperVersion)
  [void](Test-That "$L`: log 'available' $TamperVersion" ($null -ne $av) ($(if ($av) { $av } else { 'not seen' })))
  $detail = 'not seen'
  if ($r.Found.ContainsKey('refused')) { $detail = $r.Found['refused'] }
  elseif ($r.Failed) { $detail = "ACCEPTED: $($r.FailedLine)" }
  elseif ($r.TimedOut) { $detail = "not seen within $TimeoutSec s" }
  elseif ($r.Exited) { $detail = 'app exited first' }
  [void](Test-That "$L`: log 'signature refused'" ($r.Found.ContainsKey('refused')) $detail $run.downloadSeconds)
  $run.download = Get-DeltaInfo $tail.Lines

  # Give a (broken) install-when-ready 20 s to show itself.
  $sw2 = [Diagnostics.Stopwatch]::StartNew()
  $installerSeen = $false
  while ($sw2.Elapsed.TotalSeconds -lt 20) {
    if (@(Get-InstallerProcesses).Count -gt 0) { $installerSeen = $true }
    Start-Sleep -Milliseconds 500
  }
  [void](Test-That "$L`: app keeps running, no installer started" ((-not $proc.HasExited) -and -not $installerSeen) ("app exited: {0}; installer seen: {1}" -f $proc.HasExited, $installerSeen))
  $s = Stop-AppGracefully $proc.Id 60
  [void](Test-That "$L`: app closes gracefully within 60 s" $s.Graceful $s.Detail $s.Seconds)
  # Nothing may install on quit either.
  $sw3 = [Diagnostics.Stopwatch]::StartNew()
  while ($sw3.Elapsed.TotalSeconds -lt 30) {
    if (@(Get-InstallerProcesses).Count -gt 0) { $installerSeen = $true }
    Start-Sleep -Milliseconds 500
  }
  [void](Wait-Until 120 { @(Get-InstallerProcesses).Count -eq 0 })
  [void](Test-That "$L`: no installer ran on quit" (-not $installerSeen) ("installer seen: $installerSeen"))
  [void](Test-That "$L`: DisplayVersion unchanged ($FromVersion)" ((Get-DisplayVersion) -eq $FromVersion -and (Test-ExeVersion (Get-ExeVersion $AppExe) $FromVersion)) ("DisplayVersion {0}, exe {1}" -f (Get-DisplayVersion), (Get-ExeVersion $AppExe)))
  $pend = Join-Path $UpdaterCache ('pending\' + ($InstallerName -f $TamperVersion))
  [void](Test-That "$L`: refused installer not kept in the cache" (-not (Test-Path -LiteralPath $pend)) $pend)
  $run.log = Save-LogSegment $tail 'tamper'
}

function Invoke-Preflight {
  $u = Get-UninstallInfo
  $script:Pre.installedVersion = $(if ($u) { [string]$u.DisplayVersion } else { $null })
  $script:Pre.state = Get-InstallState
  Add-Check 'preflight: existing install (will be replaced)' 'INFO' ($(if ($u) { "Rule Zero $($u.DisplayVersion) at $InstallDir" } else { 'none' }))
  $apps = Get-AppProcesses
  if (@($apps).Count -gt 0) {
    if (-not $Force) {
      Add-Check 'preflight: no Rule Zero running' 'FAIL' ((Format-Procs $apps) + ' (close it, or pass -Force)')
      return $false
    }
    Stop-AnyApp 'preflight'
  }
  Add-Check 'preflight: no Rule Zero running' 'PASS' (Format-Procs (Get-AppProcesses))
  if (@(Get-InstallerProcesses).Count -gt 0) { Add-Check 'preflight: no installer running' 'FAIL' (Format-Procs (Get-InstallerProcesses)); return $false }
  if (Test-Path -LiteralPath $ConfigJson) {
    $cj = Get-Content -LiteralPath $ConfigJson -Raw
    $off = $cj -match '"autoUpdate"\s*:\s*\{[^}]*"enabled"\s*:\s*false'
    [void](Test-That 'preflight: config.json does not switch auto-update off' (-not $off) ($cj -replace '\s+', ' '))
  }
  foreach ($e in @(Get-ChildItem Env: | Where-Object { $_.Name -like 'RZ_*' })) { Add-Check "preflight: $($e.Name) in this shell is not passed to the app" 'INFO' $e.Value }
  return $true
}

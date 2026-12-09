# Part of e2e-update.ps1 (dot-sourced; it shares the script scope: parameters, $P, the install facts, $script:*).
# App and installer actions: start, close, install, uninstall, install-state checks.
function Start-App([hashtable]$Env) {
  # Process environment is inherited: set ours, drop every other RZ_* (and so RZ_AUTO_UPDATE), restore afterwards.
  $saved = @{}
  foreach ($e in @(Get-ChildItem Env: | Where-Object { $_.Name -like 'RZ_*' })) { $saved[$e.Name] = $e.Value; Remove-Item -LiteralPath ("Env:" + $e.Name) }
  try {
    foreach ($k in $Env.Keys) { Set-Item -LiteralPath ("Env:" + $k) -Value $Env[$k] }
    $p = Start-Process -FilePath $AppExe -WorkingDirectory $InstallDir -WindowStyle $WindowStyle -PassThru
    $null = $p.Handle
    return $p
  } finally {
    foreach ($k in $Env.Keys) { Remove-Item -LiteralPath ("Env:" + $k) -ErrorAction SilentlyContinue }
    foreach ($k in $saved.Keys) { Set-Item -LiteralPath ("Env:" + $k) -Value $saved[$k] }
  }
}

# CloseMainWindow (WM_CLOSE, no focus change); after $TimeoutSec a hard kill of every app process.
function Stop-AppGracefully([int]$ProcessId, [int]$TimeoutSec = 60) {
  $sw = [Diagnostics.Stopwatch]::StartNew()
  $p = Get-Process -Id $ProcessId -ErrorAction SilentlyContinue
  if (-not $p) { return @{ Graceful = $true; Seconds = 0; Detail = 'already exited' } }
  $lastSend = -100.0
  $sent = 0
  while ($sw.Elapsed.TotalSeconds -lt $TimeoutSec) {
    $p.Refresh()
    if ($p.HasExited) { break }
    if (($sw.Elapsed.TotalSeconds - $lastSend) -ge 15 -and $p.MainWindowHandle -ne [IntPtr]::Zero) {
      if ($p.CloseMainWindow()) { $sent++ }
      $lastSend = $sw.Elapsed.TotalSeconds
    }
    Start-Sleep -Milliseconds 500
  }
  $p.Refresh()
  if ($p.HasExited) {
    [void](Wait-Until 20 { @(Get-AppProcesses).Count -eq 0 })
    return @{ Graceful = $true; Seconds = $sw.Elapsed.TotalSeconds; Detail = ("exited after {0:N1} s, {1} close message(s)" -f $sw.Elapsed.TotalSeconds, $sent) }
  }
  foreach ($x in (Get-AppProcesses)) { Stop-Process -Id $x.ProcessId -Force -ErrorAction SilentlyContinue }
  return @{ Graceful = $false; Seconds = $sw.Elapsed.TotalSeconds; Detail = ("still running after {0} s ({1} close message(s), window handle {2}); killed" -f $TimeoutSec, $sent, $p.MainWindowHandle) }
}

function Stop-AnyApp([string]$Label) {
  foreach ($m in (Get-AppMainProcesses)) {
    $s = Stop-AppGracefully $m.ProcessId 60
    Add-Check "$Label`: closed running app pid $($m.ProcessId)" $(if ($s.Graceful) { 'INFO' } else { 'FAIL' }) $s.Detail
  }
}

function Install-RZ([string]$Version, [string]$Label) {
  if (-not $script:Installer.ContainsKey($Version)) { Add-Check "$Label" 'SKIP' "no verified $Version installer"; return $false }
  $sw = [Diagnostics.Stopwatch]::StartNew()
  $script:Touched = $true
  $p = Start-Process -FilePath $script:Installer[$Version] -ArgumentList '/S' -PassThru
  $null = $p.Handle
  $exited = $p.WaitForExit($TimeoutSec * 1000)
  $code = $(if ($exited) { $p.ExitCode } else { 'still running' })
  [void](Test-That "$Label`: installer /S exits 0" ($exited -and $p.ExitCode -eq 0) ("exit code $code") $sw.Elapsed.TotalSeconds)
  $reg = Wait-Until 60 { (Get-DisplayVersion) -eq $Version -and @(Get-InstallerProcesses).Count -eq 0 }
  [void](Test-That "$Label`: registered as $Version" $reg ("DisplayVersion " + (Get-DisplayVersion)) $sw.Elapsed.TotalSeconds)
  # A silent install should not start the app (electron-builder runs it after a silent install only with --force-run).
  $started = Wait-Until 5 { @(Get-AppMainProcesses).Count -gt 0 }
  [void](Test-That "$Label`: silent install does not start the app" (-not $started) (Format-Procs (Get-AppMainProcesses)))
  if ($started) { Stop-AnyApp $Label }
  Test-InstallState $Version $Label
  return $reg
}

function Test-InstallState([string]$Version, [string]$Label) {
  $u = Get-UninstallInfo
  if (-not $u) { Add-Check "$Label`: uninstall key" 'FAIL' "missing: $UninstallKey"; return }
  [void](Test-That "$Label`: DisplayVersion = $Version" ($u.DisplayVersion -eq $Version) ([string]$u.DisplayVersion))
  # New builds say "Rule Zero"; 0.2.1 said "Rule Zero 0.2.1".
  [void](Test-That "$Label`: DisplayName" ($u.DisplayName -eq 'Rule Zero' -or $u.DisplayName -eq "Rule Zero $Version") ([string]$u.DisplayName))
  [void](Test-That "$Label`: Publisher = $ExpectedPublisher" ($u.Publisher -eq $ExpectedPublisher) ([string]$u.Publisher))
  [void](Test-That "$Label`: DisplayIcon = exe,0" ($u.DisplayIcon -ieq "$AppExe,0") ([string]$u.DisplayIcon))
  [void](Test-That "$Label`: NoModify 1, NoRepair 1, EstimatedSize" ($u.NoModify -eq 1 -and $u.NoRepair -eq 1 -and $null -ne $u.EstimatedSize) ("NoModify {0}, NoRepair {1}, EstimatedSize {2}" -f $u.NoModify, $u.NoRepair, $u.EstimatedSize))
  $q = [string]$u.QuietUninstallString
  $qs = Split-CommandLine $q
  $qok = $qs -and (Test-SamePath $qs.exe (Join-Path $InstallDir 'Uninstall Rule Zero.exe')) -and (Test-Path -LiteralPath $qs.exe) -and ($qs.args -eq '/currentuser /S')
  [void](Test-That "$Label`: QuietUninstallString = <inst>\Uninstall Rule Zero.exe /currentuser /S" $qok $q)
  $il = [string](Get-RegValue $AppKey 'InstallLocation')
  [void](Test-That "$Label`: HKCU\Software\<guid> InstallLocation = install dir" (Test-SamePath $il $InstallDir) $il)
  $ev = Get-ExeVersion $AppExe
  [void](Test-That "$Label`: $AppExeName in install dir, version $Version" (Test-ExeVersion $ev $Version) ("$AppExe product version $ev"))
  $sm = Get-ShortcutTarget $StartMenuLnk
  [void](Test-That "$Label`: Start menu shortcut -> exe" (Test-SamePath $sm $AppExe) ("$StartMenuLnk -> $sm"))
  $dl = Get-ShortcutTarget $DesktopLnk
  [void](Test-That "$Label`: desktop shortcut -> exe" (Test-SamePath $dl $AppExe) ("$DesktopLnk -> $dl"))
  $cmd = [string](Get-RegValue "$ProtocolKey\shell\open\command" '')
  $pdef = Get-RegValue $ProtocolKey ''
  $purl = Get-RegValue $ProtocolKey 'URL Protocol'
  $picon = [string](Get-RegValue "$ProtocolKey\DefaultIcon" '')
  $pok = ($pdef -eq 'URL:rulezero') -and ($null -ne $purl) -and ($cmd -ieq ('"{0}" "%1"' -f $AppExe))
  [void](Test-That "$Label`: rulezero:// protocol -> exe" $pok ("(Default) '$pdef', URL Protocol '$purl', command: $cmd"))
  [void](Test-That "$Label`: rulezero DefaultIcon = exe,0" ($picon -ieq "$AppExe,0") $picon)
  if (Test-Path -LiteralPath $AppUpdateYml) {
    $y = Get-Content -LiteralPath $AppUpdateYml -Raw
    $own = [regex]::Match($y, '(?m)^owner:\s*(\S+)').Groups[1].Value
    $rpo = [regex]::Match($y, '(?m)^repo:\s*(\S+)').Groups[1].Value
    [void](Test-That "$Label`: resources\app-update.yml names the build-time repo" ([bool]$own -and [bool]$rpo) ("$own/$rpo"))
  } else {
    Add-Check "$Label`: resources\app-update.yml names the build-time repo" 'FAIL' "missing: $AppUpdateYml"
  }
  $inst = Join-Path $UpdaterCache 'installer.exe'
  if (-not (Test-Path -LiteralPath $inst)) {
    Add-Check "$Label`: updater cache installer.exe (delta base)" 'FAIL' "missing: $inst"
  } elseif ($script:Sha.ContainsKey($Version)) {
    $h = Get-Sha256 $inst
    [void](Test-That "$Label`: updater cache installer.exe is the $Version installer (delta base)" ($h -eq $script:Sha[$Version]) ("sha256 $h, expected " + $script:Sha[$Version]))
  } else {
    Add-Check "$Label`: updater cache installer.exe (delta base)" 'PASS' ("{0} bytes, sha256 not known for $Version" -f (Get-Item -LiteralPath $inst).Length)
  }
}

function Uninstall-RZ([string]$Label) {
  $u = Get-UninstallInfo
  if (-not $u -or -not $u.QuietUninstallString) { Add-Check "$Label`: quiet uninstall" 'FAIL' 'no uninstall key / QuietUninstallString'; return }
  Stop-AnyApp $Label
  $cmd = Split-CommandLine ([string]$u.QuietUninstallString)
  $sw = [Diagnostics.Stopwatch]::StartNew()
  if ($cmd.args) { $p = Start-Process -FilePath $cmd.exe -ArgumentList $cmd.args -PassThru }
  else { $p = Start-Process -FilePath $cmd.exe -PassThru }
  $null = $p.Handle
  [void]$p.WaitForExit($TimeoutSec * 1000)
  # The NSIS uninstaller re-runs itself from %TEMP% and the first process exits at once: wait for the result instead.
  $done = Wait-Until 300 { -not (Test-Path -LiteralPath $UninstallKey) -and -not (Test-Path -LiteralPath $AppExe) -and @(Get-InstallerProcesses).Count -eq 0 }
  [void](Test-That "$Label`: quiet uninstall finished" $done ("{0} {1}; exit code {2}" -f $cmd.exe, $cmd.args, $(if ($p.HasExited) { $p.ExitCode } else { 'running' })) $sw.Elapsed.TotalSeconds)
  [void](Wait-Until 30 { -not (Test-Path -LiteralPath $InstallDir) })
}

function Test-Uninstalled([string]$Label) {
  [void](Test-That "$Label`: uninstall key gone" (-not (Test-Path -LiteralPath $UninstallKey)) $UninstallKey)
  [void](Test-That "$Label`: HKCU\Software\<guid> gone" (-not (Test-Path -LiteralPath $AppKey)) $AppKey)
  $left = ''
  if (Test-Path -LiteralPath $InstallDir) { $left = (@(Get-ChildItem -LiteralPath $InstallDir -Recurse -Force -ErrorAction SilentlyContinue | Select-Object -First 5 | ForEach-Object { $_.FullName }) -join '; ') }
  [void](Test-That "$Label`: install dir gone" (-not (Test-Path -LiteralPath $InstallDir)) ("$InstallDir $left"))
  [void](Test-That "$Label`: Start menu shortcut gone" (-not (Test-Path -LiteralPath $StartMenuLnk)) $StartMenuLnk)
  [void](Test-That "$Label`: desktop shortcut gone" (-not (Test-Path -LiteralPath $DesktopLnk)) $DesktopLnk)
  [void](Test-That "$Label`: rulezero protocol key gone" (-not (Test-Path -LiteralPath $ProtocolKey)) $ProtocolKey)
  [void](Test-That "$Label`: updater cache gone" (-not (Test-Path -LiteralPath $UpdaterCache)) $UpdaterCache)
  [void](Test-That "$Label`: %APPDATA%\Rule Zero kept" ((Test-Path -LiteralPath $UserData) -and (Test-Path -LiteralPath $DesktopLog)) $UserData)
  [void](Test-That "$Label`: no app or engine process left" (@(Get-AppProcesses).Count -eq 0 -and @(Get-EngineProcesses).Count -eq 0) ((Format-Procs (Get-AppProcesses)) + ' / ' + (Format-Procs (Get-EngineProcesses))))
}

function Save-LogSegment($Tail, [string]$Name) {
  [void](Update-LogTail $Tail)
  $f = Join-Path $WorkDir ("desktop-$Name.log")
  Set-Content -LiteralPath $f -Value @($Tail.Lines) -Encoding UTF8
  return $f
}

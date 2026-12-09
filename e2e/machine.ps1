# Part of e2e-update.ps1 (dot-sourced; it shares the script scope: parameters, $P, the install facts, $script:*).
# Machine state: the install in the registry, files, shortcuts and processes.
function Get-RegValue([string]$Path, [string]$Name) {
  if (-not (Test-Path -LiteralPath $Path)) { return $null }
  return (Get-Item -LiteralPath $Path).GetValue($Name, $null)
}

function Get-UninstallInfo {
  if (-not (Test-Path -LiteralPath $UninstallKey)) { return $null }
  $o = [ordered]@{}
  foreach ($n in 'DisplayName', 'DisplayVersion', 'Publisher', 'QuietUninstallString', 'UninstallString', 'DisplayIcon', 'EstimatedSize', 'NoModify', 'NoRepair') {
    $o[$n] = Get-RegValue $UninstallKey $n
  }
  return $o
}

function Get-DisplayVersion {
  return [string](Get-RegValue $UninstallKey 'DisplayVersion')
}

function Get-ShortcutTarget([string]$Lnk) {
  if (-not (Test-Path -LiteralPath $Lnk)) { return $null }
  # CreateShortcut on an existing .lnk only reads it (nothing is written without .Save()).
  $sh = New-Object -ComObject WScript.Shell
  try { return $sh.CreateShortcut($Lnk).TargetPath } finally { [void][Runtime.InteropServices.Marshal]::ReleaseComObject($sh) }
}

function Get-ExeVersion([string]$Path) {
  if (-not (Test-Path -LiteralPath $Path)) { return $null }
  return (Get-Item -LiteralPath $Path).VersionInfo.ProductVersion
}

# electron-builder writes the product version as x.y.z.0.
function Test-ExeVersion([string]$Actual, [string]$Version) {
  if (-not $Actual) { return $false }
  return ($Actual -eq $Version -or $Actual -eq "$Version.0" -or $Actual -eq ((ConvertTo-Ver $Version).ToString() + '.0'))
}

function Test-SamePath([string]$A, [string]$B) {
  if (-not $A -or -not $B) { return $false }
  return ([IO.Path]::GetFullPath($A.Trim('"')).TrimEnd('\') -ieq [IO.Path]::GetFullPath($B.Trim('"')).TrimEnd('\'))
}

function Test-UnderDir([string]$Path, [string]$Dir) {
  if (-not $Path) { return $false }
  return [IO.Path]::GetFullPath($Path).StartsWith(([IO.Path]::GetFullPath($Dir).TrimEnd('\') + '\'), [StringComparison]::OrdinalIgnoreCase)
}

# Every "Rule Zero.exe" process (main, GPU, renderers...), wherever it runs from.
function Get-AppProcesses {
  return @(Get-CimInstance Win32_Process -Filter "Name='$AppExeName'" -ErrorAction SilentlyContinue)
}

# Electron's main (browser) process: the one without --type= on its command line.
function Get-AppMainProcesses {
  return @(Get-AppProcesses | Where-Object { -not $_.CommandLine -or $_.CommandLine -notmatch '--type=' })
}

function Get-EngineProcesses {
  return @(Get-CimInstance Win32_Process -Filter "Name='java.exe' OR Name='javaw.exe'" -ErrorAction SilentlyContinue |
    Where-Object { Test-UnderDir $_.ExecutablePath $InstallDir })
}

# NSIS installer / uninstaller processes (the uninstaller re-runs itself from %TEMP% as Un_A.exe).
function Get-InstallerProcesses {
  return @(Get-CimInstance Win32_Process -Filter "Name LIKE 'RuleZero-Setup%' OR Name LIKE 'Uninstall Rule Zero%' OR Name='Un_A.exe' OR Name='Au_.exe'" -ErrorAction SilentlyContinue)
}

function Format-Procs($Procs) {
  $p = @($Procs | Where-Object { $null -ne $_ })
  if ($p.Count -eq 0) { return 'none' }
  return (($p | ForEach-Object { '{0} pid {1} {2}' -f $_.Name, $_.ProcessId, $_.ExecutablePath }) -join '; ')
}

function Get-InstallState {
  $u = Get-UninstallInfo
  $cacheFiles = @()
  if (Test-Path -LiteralPath $UpdaterCache) {
    $cacheFiles = @(Get-ChildItem -LiteralPath $UpdaterCache -Recurse -File -ErrorAction SilentlyContinue |
      ForEach-Object { '{0} ({1} bytes)' -f $_.FullName.Substring($UpdaterCache.Length + 1), $_.Length })
  }
  return [ordered]@{
    uninstallKey        = $(if ($u) { $u } else { $null })
    installDirExists    = (Test-Path -LiteralPath $InstallDir)
    exeVersion          = (Get-ExeVersion $AppExe)
    startMenuLnk        = (Get-ShortcutTarget $StartMenuLnk)
    desktopLnk          = (Get-ShortcutTarget $DesktopLnk)
    protocolKeyExists   = (Test-Path -LiteralPath $ProtocolKey)
    protocolCommand     = (Get-RegValue "$ProtocolKey\shell\open\command" '')
    protocolDefaultIcon = (Get-RegValue "$ProtocolKey\DefaultIcon" '')
    installLocation     = (Get-RegValue $AppKey 'InstallLocation')
    appUpdateYml        = $(if (Test-Path -LiteralPath $AppUpdateYml) { ((Get-Content -LiteralPath $AppUpdateYml) -join ' ; ') } else { $null })
    updaterCacheFiles   = $cacheFiles
    userDataExists      = (Test-Path -LiteralPath $UserData)
    desktopLogBytes     = $(if (Test-Path -LiteralPath $DesktopLog) { (Get-Item -LiteralPath $DesktopLog).Length } else { $null })
    configJson          = $(if (Test-Path -LiteralPath $ConfigJson) { (Get-Content -LiteralPath $ConfigJson -Raw) } else { $null })
    appProcesses        = (Format-Procs (Get-AppProcesses))
    engineProcesses     = (Format-Procs (Get-EngineProcesses))
    installerProcesses  = (Format-Procs (Get-InstallerProcesses))
  }
}

function Split-CommandLine([string]$Cmd) {
  $m = [regex]::Match($Cmd, '^\s*"(?<exe>[^"]+)"\s*(?<args>.*)$')
  if (-not $m.Success) { $m = [regex]::Match($Cmd, '^\s*(?<exe>\S+)\s*(?<args>.*)$') }
  if (-not $m.Success) { return $null }
  return @{ exe = $m.Groups['exe'].Value; args = $m.Groups['args'].Value.Trim() }
}

<#
.SYNOPSIS
  End-to-end test of the Rule Zero desktop app: silent install, self-update through GitHub Releases, quiet uninstall.
  This file and e2e\*.ps1 (its parts) are the only copy: Inre4lity/rule-zero desktop/scripts/e2e/feed-repo/, which is also
  what the test feed repo holds (with .github/workflows/e2e.yml).

.DESCRIPTION
  Contract: docs/plans/2026-11-26-desktop-self-update.md, "End-to-end test". Windows PowerShell 5.1, no modules.

  Parameter sets:
    Update   (default)  install FromVersion from -Repo, let it update itself to ToVersion
                         (-Mode OnQuit: close the app, the installer runs on quit, shows its progress and starts the
                          new version; -Mode WhenReady: RZ_UPDATE_INSTALL_WHEN_READY=1, the app installs and relaunches by itself;
                          -Mode Both: OnQuit, then uninstall + reinstall FromVersion, then WhenReady), then uninstall.
    Tamper              install FromVersion from -Repo, point the app at -TamperRepo whose latest release
                         (-TamperVersion, newer than FromVersion) carries a deliberately wrong .sig; the app must log
                         "signature refused" and must not install it. Then uninstall.
                         GitHub cannot serve a wrong .sig in place, and the app's github provider ignores pre-releases on
                         the "latest" channel, so the tampered release must be the LATEST normal release of -TamperRepo:
                         a separate repo (recommended, e.g. raiyuza/rule-zero-desktop-test-tamper), or -Repo itself only
                         while the tampered release is its newest release (delete it afterwards). The feed check below
                         refuses to start otherwise.
    SelfTest            read-only: prints what the detection functions find on this machine (uninstall key, install
                         dir, shortcuts, protocol, updater cache, processes, log) and runs the log/sums parsers against
                         sample lines. Installs nothing, starts nothing, changes nothing. With -Repo it also reads the feed.

  Every step records named checks (PASS / FAIL / SKIP / INFO) and carries on where it makes sense. WorkDir gets
  report.json, report.md, e2e.log, the downloads and the desktop.log segment of each run. Exit 0 only when no check failed.

  It REPLACES and then REMOVES an existing Rule Zero install of the current user (the report names the version it found);
  %APPDATA%\Rule Zero (settings, saves, logs) is kept. -KeepInstalled skips the final uninstall.

.EXAMPLE
  .\e2e-update.ps1 -SelfTest
.EXAMPLE
  .\e2e-update.ps1 -Repo raiyuza/rule-zero-desktop-test -FromVersion 0.2.2 -ToVersion 0.2.3 -Mode Both
.EXAMPLE
  .\e2e-update.ps1 -TamperTest -Repo raiyuza/rule-zero-desktop-test -FromVersion 0.2.3 `
      -TamperRepo raiyuza/rule-zero-desktop-test-tamper -TamperVersion 0.2.99
#>
[CmdletBinding(DefaultParameterSetName = 'Update')]
param(
  [Parameter(Mandatory = $true, ParameterSetName = 'Update')]
  [Parameter(Mandatory = $true, ParameterSetName = 'Tamper')]
  [Parameter(ParameterSetName = 'SelfTest')]
  [ValidatePattern('^[A-Za-z0-9-]+/[A-Za-z0-9._-]+$')]
  [string]$Repo,

  [Parameter(Mandatory = $true, ParameterSetName = 'Update')]
  [Parameter(Mandatory = $true, ParameterSetName = 'Tamper')]
  [ValidatePattern('^\d+\.\d+\.\d+(-[0-9A-Za-z.-]+)?$')]
  [string]$FromVersion,

  [Parameter(Mandatory = $true, ParameterSetName = 'Update')]
  [ValidatePattern('^\d+\.\d+\.\d+(-[0-9A-Za-z.-]+)?$')]
  [string]$ToVersion,

  [Parameter(ParameterSetName = 'Update')]
  [ValidateSet('OnQuit', 'WhenReady', 'Both')]
  [string]$Mode = 'Both',

  [Parameter(Mandatory = $true, ParameterSetName = 'Tamper')]
  [switch]$TamperTest,

  [Parameter(Mandatory = $true, ParameterSetName = 'Tamper')]
  [ValidatePattern('^\d+\.\d+\.\d+(-[0-9A-Za-z.-]+)?$')]
  [string]$TamperVersion,

  # Defaults to -Repo (see the description for when that works).
  [Parameter(ParameterSetName = 'Tamper')]
  [ValidatePattern('^[A-Za-z0-9-]+/[A-Za-z0-9._-]+$')]
  [string]$TamperRepo,

  [Parameter(Mandatory = $true, ParameterSetName = 'SelfTest')]
  [switch]$SelfTest,

  [string]$WorkDir,
  [switch]$KeepInstalled,
  # Upper bound for each long wait (an update download, an installer run).
  [ValidateRange(30, 7200)]
  [int]$TimeoutSec = 900,
  # Close a running Rule Zero instead of refusing to start.
  [switch]$Force,
  # Window style for the app the script starts (Minimized: someone may be using the PC; best effort, Electron may ignore it).
  [ValidateSet('Normal', 'Minimized')]
  [string]$WindowStyle = 'Minimized',
  [string]$ExpectedPublisher = 'Rule Zero',
  # Overrides for the log patterns below, e.g. @{ SignatureOk = '(?i)update: sig(nature)? ok' }.
  [hashtable]$Patterns = @{}
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

# ---------------------------------------------------------------------------------------------------------------------
# Log patterns (desktop.log). TENTATIVE: written against the plan's contract ("update: " lines from src/main/updater.ts)
# and electron-updater 6.8's own logger lines; both are matched loosely. {v} is replaced by the escaped version.
# Matching is case-insensitive (PowerShell -match).
# ---------------------------------------------------------------------------------------------------------------------
$DefaultPatterns = [ordered]@{
  # main.ts: "Rule Zero desktop <version> loading <server>"
  Started          = 'Rule Zero desktop {v} loading'
  # updater.ts "update: available <v>" or electron-updater "Found version <v> (url: ...)"
  Available        = '(update:.*\bavailable\b.*{v}|Found version {v}\b)'
  # updater.ts "update: downloaded <v> ..." or electron-updater "New version <v> has been downloaded to <path>"
  Downloaded       = '(update:.*\bdownloaded\b.*{v}|New version {v} has been downloaded)'
  SignatureOk      = 'update:.*signature\b.*\b(ok|verified|valid)\b'
  # updater.ts "update: signature refused <reason>" or electron-updater's error for a non-null verifySignature result
  SignatureRefused = '(update:.*signature\b.*\brefused\b|is not signed by the application owner|ERR_UPDATER_INVALID_SIGNATURE)'
  # update-flow.ts "update: installing ..." or electron-updater "Install: isSilent: ..."
  Installing       = '(update:.*\binstalling\b|Auto install update on quit|Install on explicit quitAndInstall|Install: isSilent)'
  # electron-updater DifferentialDownloader: "Full: 227,148.21 KB, To download: 3,312.5 KB (1%)"
  DeltaPlan        = 'Full:\s*(?<full>[\d,.]+)\s*KB,\s*To download:\s*(?<down>[\d,.]+)\s*KB'
  DeltaFallback    = '(Cannot download differentially|fallback to full download)'
  BlockMaps        = 'Download block maps'
  # updater.ts "update: downloaded ... <n> bytes ... delta|full" (the plan: "with the bytes fetched and whether it was a delta")
  AppBytes         = 'update:.*\bdownloaded\b.*?(?<bytes>\d[\d,]*(\.\d+)?)\s*(?<unit>bytes|B|KB|MB|GB)\b'
  AppDelta         = 'update:.*\bdownloaded\b.*\b(delta|differential)\b'
  AppFull          = 'update:.*\bdownloaded\b.*\bfull\b'
  # Anything that means the update cannot happen in this run (fail fast instead of waiting for the timeout).
  UpdateError      = '(update:.*\b(error|failed)\b|update check failed|ERR_UPDATER_|sha512 checksum mismatch(?! after differential download))'
}
foreach ($k in @($Patterns.Keys)) { $DefaultPatterns[$k] = [string]$Patterns[$k] }
$P = $DefaultPatterns

# ---------------------------------------------------------------------------------------------------------------------
# Facts about the install (electron-builder NSIS one-click, per user; appId net.rule-zero.desktop).
# ---------------------------------------------------------------------------------------------------------------------
$AppGuid       = '9515d6f7-2db3-5a8a-9025-dcbb26e3432c'
$UninstallKey  = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\$AppGuid"
$AppKey        = "HKCU:\Software\$AppGuid"    # InstallLocation
$ProtocolKey   = 'HKCU:\Software\Classes\rulezero'
$InstallDir    = Join-Path $env:LOCALAPPDATA 'Programs\rule-zero-desktop'
$AppExeName    = 'Rule Zero.exe'
$AppExe        = Join-Path $InstallDir $AppExeName
$UserData      = Join-Path $env:APPDATA 'Rule Zero'
$DesktopLog    = Join-Path $UserData 'logs\desktop.log'
$ConfigJson    = Join-Path $UserData 'config.json'
$UpdaterCache  = Join-Path $env:LOCALAPPDATA 'rule-zero-desktop-updater'
$AppUpdateYml  = Join-Path $InstallDir 'resources\app-update.yml'
$StartMenuLnk  = Join-Path ([Environment]::GetFolderPath('Programs')) 'Rule Zero.lnk'
$DesktopLnk    = Join-Path ([Environment]::GetFolderPath('Desktop')) 'Rule Zero.lnk'
$InstallerName = 'RuleZero-Setup-{0}.exe'

$SetName = $PSCmdlet.ParameterSetName
if (-not $TamperRepo -and $Repo) { $TamperRepo = $Repo }
if (-not $WorkDir) { $WorkDir = Join-Path $env:TEMP ('rz-e2e-' + (Get-Date -Format 'yyyyMMdd-HHmmss')) }

$script:T0 = Get-Date
$script:Checks = New-Object System.Collections.ArrayList
$script:Runs = New-Object System.Collections.ArrayList
$script:Pre = [ordered]@{}
$script:Final = [ordered]@{}
$script:Sha = @{}          # "<version>" -> sha256 of its installer (from SHA256SUMS.txt)
$script:Installer = @{}    # "<version>" -> local path of the downloaded installer
$script:LogFile = $null
$script:Touched = $false    # set once this run started an installer: only then may it uninstall

# ---------------------------------------------------------------------------------------------------------------------
# The parts (dot-sourced into this script's scope, so they see the parameters and the state above)
# ---------------------------------------------------------------------------------------------------------------------
foreach ($part in 'record', 'machine', 'log', 'feed', 'actions', 'runs', 'report', 'selftest') {
  . (Join-Path $PSScriptRoot "e2e\$part.ps1")
}

# ---------------------------------------------------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------------------------------------------------
if ($SetName -eq 'SelfTest') {
  if (Invoke-SelfTest) { exit 0 } else { exit 1 }
}

New-Item -ItemType Directory -Force -Path $WorkDir | Out-Null
$script:LogFile = Join-Path $WorkDir 'e2e.log'
Write-Note ("Rule Zero desktop E2E, set {0}, WorkDir {1}" -f $SetName, $WorkDir)
$allOk = $false
try {
  $go = $false
  [void](Invoke-Step 'preflight' { $script:go = Invoke-Preflight })
  $go = [bool]$script:go
  if ($go) {
    if ($SetName -eq 'Update') {
      if ((ConvertTo-Ver $ToVersion) -le (ConvertTo-Ver $FromVersion)) { Add-Check 'versions' 'FAIL' "ToVersion $ToVersion is not newer than $FromVersion" }
      [void](Invoke-Step "download $FromVersion" { Get-Installer $Repo $FromVersion })
      [void](Invoke-Step 'feed' {
        Test-Feed $Repo $ToVersion 'feed'
        # Only the sums of the target: the cache check after the update compares installer.exe with it.
        $sums = Read-Sha256Sums (Get-RemoteText (Get-ReleaseUrl $Repo $ToVersion 'SHA256SUMS.txt'))
        $f = $InstallerName -f $ToVersion
        if ($sums.ContainsKey($f)) { $script:Sha[$ToVersion] = $sums[$f] }
        [void](Test-That "feed: SHA256SUMS.txt of v$ToVersion names $f" ($sums.ContainsKey($f)) ([string]$script:Sha[$ToVersion]))
      })
      [void](Invoke-Step "install $FromVersion" { [void](Install-RZ $FromVersion "install $FromVersion") })
      if ($Mode -eq 'OnQuit' -or $Mode -eq 'Both') {
        [void](Invoke-Step 'update OnQuit' { Invoke-UpdateRun 'OnQuit' })
      }
      if ($Mode -eq 'WhenReady' -or $Mode -eq 'Both') {
        [void](Invoke-Step 'update WhenReady' {
          if ((Get-DisplayVersion) -ne $FromVersion -and $script:Touched -and $script:Installer.ContainsKey($FromVersion)) {
            # Back to FromVersion through a clean uninstall (installing an older build over a newer one is not what users do).
            Uninstall-RZ "reinstall $FromVersion"
            [void](Install-RZ $FromVersion "reinstall $FromVersion")
          }
          Invoke-UpdateRun 'WhenReady'
        })
      }
    } else {
      if ((ConvertTo-Ver $TamperVersion) -le (ConvertTo-Ver $FromVersion)) { Add-Check 'versions' 'FAIL' "TamperVersion $TamperVersion is not newer than $FromVersion" }
      [void](Invoke-Step "download $FromVersion" { Get-Installer $Repo $FromVersion })
      [void](Invoke-Step 'tamper feed' { Test-Feed $TamperRepo $TamperVersion 'tamper feed' })
      [void](Invoke-Step "install $FromVersion" { [void](Install-RZ $FromVersion "install $FromVersion") })
      [void](Invoke-Step 'tamper' { Invoke-TamperRun })
    }
    if ($KeepInstalled) {
      Add-Check 'uninstall' 'SKIP' '-KeepInstalled'
    } elseif (-not $script:Touched) {
      Add-Check 'uninstall' 'SKIP' 'this run installed nothing, so the existing install is left alone'
    } else {
      [void](Invoke-Step 'uninstall' { Uninstall-RZ 'uninstall'; Test-Uninstalled 'uninstall' })
    }
  }
} catch {
  Add-Check 'script' 'FAIL' ("unhandled: " + $_.Exception.Message)
} finally {
  try { $allOk = Write-Report } catch { Write-Note ("report failed: " + $_.Exception.Message); $allOk = $false }
}
if ($allOk) { exit 0 } else { exit 1 }

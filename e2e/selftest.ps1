# Part of e2e-update.ps1 (dot-sourced; it shares the script scope: parameters, $P, the install facts, $script:*).
# Self-test (read-only).
function Invoke-SelfTest {
  Write-Host '--- machine state (read-only) ---'
  $s = Get-InstallState
  foreach ($k in $s.Keys) {
    $v = $s[$k]
    if ($v -is [System.Collections.IDictionary]) {
      Write-Host ("{0}:" -f $k)
      foreach ($k2 in $v.Keys) { Write-Host ("    {0,-22} {1}" -f $k2, $v[$k2]) }
    } elseif ($v -is [array]) {
      Write-Host ("{0}: {1}" -f $k, $(if ($v.Count) { '' } else { 'none' }))
      foreach ($x in $v) { Write-Host "    $x" }
    } else {
      Write-Host ("{0,-26} {1}" -f $k, $v)
    }
  }
  Write-Host ('paths: install {0}; userData {1}; cache {2}; start menu {3}; desktop {4}' -f $InstallDir, $UserData, $UpdaterCache, $StartMenuLnk, $DesktopLnk)

  Write-Host '--- the install checks against what is installed now (informational: builds before the self-update differ) ---'
  $dv = Get-DisplayVersion
  if ($dv) {
    Test-InstallState $dv "installed $dv"
    $inst = Join-Path $UpdaterCache 'installer.exe'
    if (Test-Path -LiteralPath $inst) { Add-Check 'updater cache installer.exe sha256' 'INFO' (Get-Sha256 $inst) }
  } else {
    Add-Check 'installed version' 'INFO' 'none'
  }
  $installChecks = $script:Checks.Count
  $q = Get-RegValue $UninstallKey 'QuietUninstallString'
  if ($q) {
    $qs = Split-CommandLine ([string]$q)
    [void](Test-That 'parse QuietUninstallString' ($qs -and $qs.exe -like '*Uninstall Rule Zero.exe' -and $qs.args -eq '/currentuser /S') ("exe '{0}' args '{1}'" -f $qs.exe, $qs.args))
  }
  $lt = Get-LogTailLines 8
  Add-Check 'desktop.log last lines' 'INFO' ($lt -join ' || ')
  $tail = New-LogTail $DesktopLog
  [void](Test-That 'log tail starts at the current end' ((Update-LogTail $tail).Count -eq 0) ("offset $($tail.Offset)"))

  Write-Host '--- parsers against sample lines ---'
  $ts = '2026-11-26T01:00:00.000Z '
  $deltaLines = @(
    ($ts + 'update: available 0.2.3'),
    ($ts + 'Found version 0.2.3 (url: RuleZero-Setup-0.2.3.exe)'),
    ($ts + 'Download block maps (old: "https://github.com/raiyuza/rule-zero-desktop-test/releases/download/v0.2.2/RuleZero-Setup-0.2.2.exe.blockmap", new: https://github.com/raiyuza/rule-zero-desktop-test/releases/download/v0.2.3/RuleZero-Setup-0.2.3.exe.blockmap)'),
    ($ts + 'File has 57 changed blocks'),
    ($ts + 'Full: 227,148.21 KB, To download: 3,312.5 KB (1%)'),
    ($ts + 'update: signature ok RuleZero-Setup-0.2.3.exe key 715feb7a2810e479'),
    ($ts + 'New version 0.2.3 has been downloaded to C:\Users\x\AppData\Local\rule-zero-desktop-updater\pending\RuleZero-Setup-0.2.3.exe'),
    ($ts + 'update: downloaded 0.2.3 (3,392,000 bytes, delta)'),
    ($ts + 'Auto install update on quit'),
    ($ts + 'update: installing 0.2.3 on quit')
  )
  $d = Get-DeltaInfo $deltaLines
  [void](Test-That 'parse delta lines' ($d.delta -eq $true -and $d.downloadBytes -eq 3392000 -and $d.newFileBytes -eq 232599767 -and $d.appBytes -eq 3392000) ("delta {0}, {1} of {2} bytes ({3}%), app {4}" -f $d.delta, $d.downloadBytes, $d.newFileBytes, $d.percent, $d.appBytes))
  foreach ($pair in @(@('Available', '0.2.3'), @('Downloaded', '0.2.3'), @('SignatureOk', ''), @('Installing', ''))) {
    $hit = Find-Line $deltaLines (Expand-Pattern $pair[0] $pair[1])
    [void](Test-That ("pattern {0} matches the sample" -f $pair[0]) ($null -ne $hit) ([string]$hit))
  }
  [void](Test-That 'pattern Downloaded does not match another version' ($null -eq (Find-Line $deltaLines (Expand-Pattern 'Downloaded' '0.2.30'))))
  [void](Test-That 'pattern Started matches main.ts line' ('2026-11-19T18:27:17.089Z Rule Zero desktop 0.2.1 loading https://rule-zero.net/' -match (Expand-Pattern 'Started' '0.2.1')))
  $fb = Get-DeltaInfo @(($ts + 'Download block maps (old: "a", new: b)'), ($ts + 'Cannot download differentially, fallback to full download: Error: 404'), ($ts + 'update: downloaded 0.2.3 (232,599,767 bytes, full)'))
  $kb = Get-DeltaInfo @(($ts + 'update: downloaded 0.2.95 (delta, 842.8 KB fetched of 222.5 MB)'))
  [void](Test-That 'parse the app line in KB' ($kb.appBytes -eq 863027) ("app bytes {0}" -f $kb.appBytes))
  [void](Test-That 'parse fallback lines'($fb.delta -eq $false -and $fb.fallback -and $fb.appBytes -eq 232599767) ("delta {0}, app bytes {1}, source {2}" -f $fb.delta, $fb.appBytes, $fb.source))
  $ref = @(($ts + 'update: signature refused 0.2.99: signature does not verify'), ($ts + 'Error: Error: New version 0.2.99 is not signed by the application owner: sha512 mismatch'))
  [void](Test-That 'pattern SignatureRefused matches both forms' ((@($ref | Where-Object { $_ -match (Expand-Pattern 'SignatureRefused') })).Count -eq 2))
  [void](Test-That 'pattern SignatureOk does not match a refusal' ($null -eq (Find-Line $ref (Expand-Pattern 'SignatureOk'))))
  [void](Test-That 'pattern UpdateError ignores a normal run' ($null -eq (Find-Line $deltaLines (Expand-Pattern 'UpdateError'))))
  # a failed delta falls back to the full download (electron-updater warns first): the run goes on, only the delta check fails
  $fbWarn = @($ts + 'sha512 checksum mismatch after differential download (old blockmap was read from the local cache): cached "installer.exe" is likely out of sync')
  [void](Test-That 'pattern UpdateError lets a delta fallback go on' ($null -eq (Find-Line $fbWarn (Expand-Pattern 'UpdateError'))))
  $fullBad = @($ts + 'electron-updater: Error: sha512 checksum mismatch, expected abc, got def')
  [void](Test-That 'pattern UpdateError stops on a bad full download' ($null -ne (Find-Line $fullBad (Expand-Pattern 'UpdateError'))))
  $sums = Read-Sha256Sums ("{0}  RuleZero-Setup-0.2.3.exe`n{1} *RuleZero-Setup-0.2.3.exe.blockmap`r`n" -f ('a' * 64), ('B' * 64))
  [void](Test-That 'parse SHA256SUMS.txt' ($sums['RuleZero-Setup-0.2.3.exe'] -eq ('a' * 64) -and $sums['RuleZero-Setup-0.2.3.exe.blockmap'] -eq ('b' * 64)) ("{0} entries" -f $sums.Count))
  [void](Test-That 'parse latest.yml' ((Get-YmlVersion "version: 0.2.3`nfiles:`n  - url: RuleZero-Setup-0.2.3.exe`n") -eq '0.2.3'))
  # A rotated log (file shorter than the offset) restarts at 0; a half-written last line waits.
  $tmp = Join-Path $env:TEMP ('rz-e2e-selftest-' + [guid]::NewGuid().ToString('N') + '.log')
  try {
    [IO.File]::WriteAllText($tmp, "one`ntwo`nthr")
    $t = New-LogTail $tmp
    $t.Offset = 0
    $a = Update-LogTail $t
    [IO.File]::AppendAllText($tmp, "ee`n")
    $b = Update-LogTail $t
    [IO.File]::WriteAllText($tmp, "new`n")
    $c = Update-LogTail $t
    [void](Test-That 'log tail: partial line, rotation' (($a -join ',') -eq 'one,two' -and ($b -join ',') -eq 'three' -and ($c -join ',') -eq 'new') ("{0} | {1} | {2}" -f ($a -join ','), ($b -join ','), ($c -join ',')))
    [IO.File]::AppendAllText($tmp, ($ts + "Full: 1,000 KB, To download: 10 KB (1%)`n" + $ts + "update: signature refused bad sig`n"))
    $w = Wait-LogEvents $t @{ plan = $P.DeltaPlan; refused = (Expand-Pattern 'SignatureRefused') } @{} 5 0
    [void](Test-That 'Wait-LogEvents finds both lines' ($w.Found.Count -eq 2 -and -not $w.TimedOut) ("found: " + (@($w.Found.Keys) -join ',')))
    $w2 = Wait-LogEvents $t @{ never = 'no such line' } @{} 2 0
    [void](Test-That 'Wait-LogEvents times out' ($w2.TimedOut -and $w2.Found.Count -eq 0))
  } finally { Remove-Item -LiteralPath $tmp -ErrorAction SilentlyContinue }

  if ($Repo) {
    Write-Host "--- feed $Repo (read-only) ---"
    try {
      $yml = Get-RemoteText ('https://github.com/{0}/releases/latest/download/latest.yml' -f $Repo)
      Add-Check "feed: latest.yml of $Repo" 'INFO' ("version " + (Get-YmlVersion $yml))
    } catch {
      Add-Check "feed: latest.yml of $Repo" 'INFO' ("not readable (no release yet?): " + $_.Exception.Message)
    }
  }
  # The exit code covers the script's own machinery; the install checks above only show what an E2E run would see.
  $installFails = @($script:Checks | Select-Object -First $installChecks | Where-Object { $_.status -eq 'FAIL' }).Count
  $fails = @($script:Checks | Select-Object -Skip $installChecks | Where-Object { $_.status -eq 'FAIL' }).Count
  Write-Host ("--- self-test: {0} checks; script checks failed: {1}; install checks that would fail on this install: {2} ---" -f $script:Checks.Count, $fails, $installFails)
  return ($fails -eq 0)
}

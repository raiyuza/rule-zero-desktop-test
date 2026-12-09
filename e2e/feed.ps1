# Part of e2e-update.ps1 (dot-sourced; it shares the script scope: parameters, $P, the install facts, $script:*).
# The feed: release files, sums and installers.
function New-WebClient {
  [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
  $wc = New-Object Net.WebClient
  $wc.Headers.Add('User-Agent', 'rz-desktop-e2e')
  return $wc
}

function Get-ReleaseUrl([string]$R, [string]$Version, [string]$File) {
  return 'https://github.com/{0}/releases/download/v{1}/{2}' -f $R, $Version, $File
}

function Get-RemoteText([string]$Url) {
  $wc = New-WebClient
  try { return $wc.DownloadString($Url) }
  catch { throw ("GET {0}: {1}" -f $Url, $_.Exception.InnerException.Message) }
  finally { $wc.Dispose() }
}

function Save-RemoteFile([string]$Url, [string]$Dest) {
  New-Item -ItemType Directory -Force -Path (Split-Path -Parent $Dest) | Out-Null
  $wc = New-WebClient
  try { $wc.DownloadFile($Url, $Dest) }
  catch { throw ("GET {0}: {1}" -f $Url, $_.Exception.InnerException.Message) }
  finally { $wc.Dispose() }
}

function Read-Sha256Sums([string]$Text) {
  $h = @{}
  foreach ($l in ($Text -split "`r?`n")) {
    $m = [regex]::Match($l, '^\s*(?<h>[0-9a-fA-F]{64})\s+\*?(?<f>\S.*?)\s*$')
    if ($m.Success) { $h[$m.Groups['f'].Value] = $m.Groups['h'].Value.ToLowerInvariant() }
  }
  return $h
}

function Get-YmlVersion([string]$Text) {
  $m = [regex]::Match($Text, '(?m)^version:\s*["'']?(?<v>[^"''\s]+)')
  if ($m.Success) { return $m.Groups['v'].Value }
  return $null
}

function Get-Sha256([string]$Path) { return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant() }

# Downloads RuleZero-Setup-<v>.exe of a release and checks it against that release's SHA256SUMS.txt.
function Get-Installer([string]$R, [string]$Version) {
  $file = $InstallerName -f $Version
  $dir = Join-Path $WorkDir ("download\v$Version")
  $sums = Read-Sha256Sums (Get-RemoteText (Get-ReleaseUrl $R $Version 'SHA256SUMS.txt'))
  if (-not $sums.ContainsKey($file)) { throw "SHA256SUMS.txt of v$Version has no line for $file" }
  $script:Sha[$Version] = $sums[$file]
  $dest = Join-Path $dir $file
  $sw = [Diagnostics.Stopwatch]::StartNew()
  Save-RemoteFile (Get-ReleaseUrl $R $Version $file) $dest
  $len = (Get-Item -LiteralPath $dest).Length
  $actual = Get-Sha256 $dest
  $ok = Test-That "download $file matches SHA256SUMS.txt" ($actual -eq $sums[$file]) ("{0} bytes, sha256 {1}" -f $len, $actual) $sw.Elapsed.TotalSeconds
  if ($ok) { $script:Installer[$Version] = $dest }
}

# The update the app will see: the latest (non pre-release) release's latest.yml must name $Version.
function Test-Feed([string]$R, [string]$Version, [string]$Label) {
  $yml = Get-RemoteText ('https://github.com/{0}/releases/latest/download/latest.yml' -f $R)
  $v = Get-YmlVersion $yml
  [void](Test-That "$Label`: latest release of $R is v$Version" ($v -eq $Version) ("latest.yml says version $v"))
  $sig = Get-RemoteText (Get-ReleaseUrl $R $Version (($InstallerName -f $Version) + '.sig'))
  Add-Check "$Label`: .sig of v$Version" 'INFO' ($sig.Trim())
}

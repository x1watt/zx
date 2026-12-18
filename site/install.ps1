param(
  [string]$Version = $env:ZX_VERSION,
  [switch]$Uninstall,
  [switch]$Purge,
  [switch]$Help
)

# zx one-line installer for Windows: the command line tool and, on x64,
# zx-mount.exe, in the user's profile (no administrator rights).
#
#   irm https://x1watt.github.io/zx/install.ps1 | iex
#
# Options from PowerShell (not with iex):
#   -Version 1.2.3    install release v1.2.3 instead of the latest
#   -Uninstall        remove what this script installed
#   -Purge            with -Uninstall, also remove %APPDATA%\zx
#   -Help             this text
#
# Environment (works with irm ... | iex):
#   ZX_VERSION          release to install
#   ZX_UNINSTALL=1      remove what this script installed
#   ZX_PURGE=1          also remove %APPDATA%\zx (implies ZX_UNINSTALL)
#   ZX_BASE_URL         address of the release files (tests: http://127.0.0.1)
#   ZX_ALLOWED_SIGNERS  trusted signer line (tests only)

$ErrorActionPreference = 'Stop'
$allowedKeyDefault = 'release@zx ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIPRcDfKCR8Ldj+LQTaFk/RVAOGNazgdNkbvydg5Pr7x4'

function Write-Log([string]$Message) {
  Write-Host "zx installer: $Message"
}

function Write-Warn([string]$Message) {
  Write-Host "zx installer: warning: $Message"
}

function Show-Usage {
  @'
zx one-line installer for Windows (user install, no administrator rights)

Usage:
  irm https://x1watt.github.io/zx/install.ps1 | iex

Options (run directly, not through iex):
  -Version X        install release vX instead of the latest
  -Uninstall        remove what this script installed
  -Purge            with -Uninstall, also remove %APPDATA%\zx
  -Help             this text

Environment for irm ... | iex:
  ZX_VERSION        release to install
  ZX_UNINSTALL=1    remove what this script installed
  ZX_PURGE=1        also remove %APPDATA%\zx (implies ZX_UNINSTALL)
'@ | Write-Host
}

function Find-SshKeygen {
  $cmd = Get-Command ssh-keygen.exe -ErrorAction SilentlyContinue
  if (-not $cmd) {
    $cmd = Get-Command ssh-keygen -ErrorAction SilentlyContinue
  }
  if ($cmd) { return $cmd.Source }
  $paths = @()
  if ($env:SystemRoot) {
    $paths += (Join-Path $env:SystemRoot 'System32\OpenSSH\ssh-keygen.exe')
  }
  if ($env:ProgramFiles) {
    $paths += (Join-Path $env:ProgramFiles 'Git\usr\bin\ssh-keygen.exe')
  }
  foreach ($p in $paths) {
    if (Test-Path -LiteralPath $p) { return $p }
  }
  return $null
}

function Invoke-Download([string]$Url, [string]$OutFile) {
  $params = @{
    Uri = $Url
    OutFile = $OutFile
    ErrorAction = 'Stop'
  }
  if ($PSVersionTable.PSVersion.Major -le 5) {
    $params.UseBasicParsing = $true
  }
  Invoke-WebRequest @params | Out-Null
}

function Add-UserPath([string]$Dir, [bool]$IsWin) {
  if (-not $IsWin) { return }
  $old = [Environment]::GetEnvironmentVariable('Path', 'User')
  $parts = @()
  if ($old) {
    $parts = @($old.Split(';') | Where-Object { $_ -ne '' })
  }
  $already = $false
  foreach ($p in $parts) {
    if ($p.TrimEnd('\') -ieq $Dir.TrimEnd('\')) { $already = $true; break }
  }
  if (-not $already) {
    $new = (@($Dir) + $parts) -join ';'
    [Environment]::SetEnvironmentVariable('Path', $new, 'User')
    Write-Log "added $Dir to the user PATH (open a new terminal)"
  }
  $current = @($env:Path.Split(';'))
  $present = $false
  foreach ($p in $current) {
    if ($p.TrimEnd('\') -ieq $Dir.TrimEnd('\')) { $present = $true; break }
  }
  if (-not $present) {
    $env:Path = "$Dir;$env:Path"
  }
}

function Remove-UserPath([string]$Dir, [bool]$IsWin) {
  if (-not $IsWin) { return }
  $old = [Environment]::GetEnvironmentVariable('Path', 'User')
  if ($old) {
    $parts = @($old.Split(';') | Where-Object {
      $_ -ne '' -and ($_.TrimEnd('\') -ine $Dir.TrimEnd('\'))
    })
    [Environment]::SetEnvironmentVariable('Path', ($parts -join ';'), 'User')
  }
  $current = @($env:Path.Split(';') | Where-Object {
    $_ -ne '' -and ($_.TrimEnd('\') -ine $Dir.TrimEnd('\'))
  })
  $env:Path = $current -join ';'
}

function Invoke-Uninstall {
  param([string]$InstallDir, [string]$ConfigDir, [bool]$DoPurge, [bool]$IsWin)
  Write-Log "removing zx from $InstallDir"
  foreach ($name in @('zx.exe', 'zx-mount.exe', 'version.txt')) {
    $p = Join-Path $InstallDir $name
    if (Test-Path -LiteralPath $p) {
      Remove-Item -LiteralPath $p -Force
    }
  }
  Remove-UserPath $InstallDir $IsWin
  if ((Test-Path -LiteralPath $InstallDir) -and
      -not (Get-ChildItem -LiteralPath $InstallDir -Force | Select-Object -First 1)) {
    Remove-Item -LiteralPath $InstallDir -Force
  }
  if ($DoPurge) {
    if ($ConfigDir -and (Test-Path -LiteralPath $ConfigDir)) {
      Remove-Item -LiteralPath $ConfigDir -Recurse -Force
      Write-Log "removed $ConfigDir"
    }
  }
  Write-Log 'done'
}

if ($Help) {
  Show-Usage
  exit 0
}

if ($env:ZX_UNINSTALL -eq '1') { $Uninstall = $true }
if ($env:ZX_PURGE -eq '1') { $Purge = $true }
if ($Purge) { $Uninstall = $true }

$isWin = [Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT
$localAppData = $env:LOCALAPPDATA
if (-not $localAppData) {
  $localAppData = [Environment]::GetFolderPath('LocalApplicationData')
}
if (-not $localAppData) {
  throw 'LOCALAPPDATA is not set'
}
$installDir = Join-Path $localAppData 'Programs\zx'
$appData = $env:APPDATA
if (-not $appData) {
  $appData = [Environment]::GetFolderPath('ApplicationData')
}
$configDir = if ($appData) { Join-Path $appData 'zx' } else { '' }

if ($Uninstall) {
  Invoke-Uninstall -InstallDir $installDir -ConfigDir $configDir `
    -DoPurge ([bool]$Purge) -IsWin $isWin
  exit 0
}

if ($env:ZX_BASE_URL) {
  $rawBase = $env:ZX_BASE_URL.TrimEnd('/')
  if ($rawBase -notmatch '^(https://|http://127\.0\.0\.1:\d+$|http://localhost:\d+$)') {
    throw "refusing non-HTTPS address: $rawBase"
  }
} else {
  $rawBase = 'https://github.com/x1watt/zx/releases/latest/download'
}
if ($Version) {
  if ($Version -notmatch '^[0-9A-Za-z._-]+$') {
    throw "bad version: $Version"
  }
  $tag = 'v' + ($Version -replace '^v', '')
  if ($env:ZX_BASE_URL) {
    $baseUrl = "$rawBase/$tag"
  } else {
    $baseUrl = "https://github.com/x1watt/zx/releases/download/$tag"
  }
} else {
  $baseUrl = $rawBase
}

$rawArch = $env:PROCESSOR_ARCHITEW6432
if (-not $rawArch) { $rawArch = $env:PROCESSOR_ARCHITECTURE }
if (-not $rawArch) {
  $rawArch = [System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture.ToString()
}
if ($rawArch -match 'ARM64') {
  $arch = 'arm64'
} elseif ($rawArch -match 'AMD64|X64') {
  $arch = 'x64'
} else {
  throw "no zx build for $rawArch (x64 and arm64 have one)"
}

$sshKeygen = Find-SshKeygen
if (-not $sshKeygen) {
  throw 'ssh-keygen (OpenSSH Client) is needed to check the release signature; install OpenSSH Client or Git for Windows'
}

try {
  [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
} catch {
}

$tmp = Join-Path ([IO.Path]::GetTempPath()) ("zx-install-" + [guid]::NewGuid().ToString('N'))
$null = New-Item -ItemType Directory -Path $tmp -Force
try {
  Write-Log "zx for Windows $arch, release $($(if ($Version) { $Version } else { 'latest' }))"
  $sumsFile = Join-Path $tmp 'SHA256SUMS'
  $sigFile = Join-Path $tmp 'SHA256SUMS.sig'
  try {
    Invoke-Download "$baseUrl/SHA256SUMS" $sumsFile
    Invoke-Download "$baseUrl/SHA256SUMS.sig" $sigFile
  } catch {
    throw "could not download SHA256SUMS and its signature from $baseUrl"
  }

  $allowed = if ($env:ZX_ALLOWED_SIGNERS) { $env:ZX_ALLOWED_SIGNERS } else { $allowedKeyDefault }
  $allowedFile = Join-Path $tmp 'allowed_signers'
  [IO.File]::WriteAllText($allowedFile, $allowed + "`n", [Text.Encoding]::ASCII)

  $psi = New-Object System.Diagnostics.ProcessStartInfo
  $psi.FileName = $sshKeygen
  $psi.Arguments = '-Y verify -f "{0}" -I release@zx -n zx-release -s "{1}"' -f $allowedFile, $sigFile
  $psi.UseShellExecute = $false
  $psi.RedirectStandardInput = $true
  $psi.RedirectStandardOutput = $true
  $psi.RedirectStandardError = $true
  $proc = [System.Diagnostics.Process]::Start($psi)
  $sumBytes = [IO.File]::ReadAllBytes($sumsFile)
  $proc.StandardInput.BaseStream.Write($sumBytes, 0, $sumBytes.Length)
  $proc.StandardInput.BaseStream.Close()
  $verifyOut = $proc.StandardOutput.ReadToEnd()
  $verifyErr = $proc.StandardError.ReadToEnd()
  $proc.WaitForExit()
  if ($proc.ExitCode -ne 0) {
    if ($verifyErr) { Write-Host $verifyErr.TrimEnd() }
    throw 'SHA256SUMS signature is not valid'
  }
  Write-Log 'verified the release signature'

  $sums = @{}
  foreach ($line in (Get-Content -LiteralPath $sumsFile)) {
    if ($line -match '^([0-9a-fA-F]{64})\s+\*?(.+)$') {
      $sums[$Matches[2].Trim()] = $Matches[1].ToLowerInvariant()
    }
  }

  function Verify-Asset([string]$Asset, [string]$File) {
    if (-not $sums.ContainsKey($Asset)) {
      throw "no checksum for $Asset in SHA256SUMS"
    }
    $expected = $sums[$Asset]
    if ($expected.Length -ne 64) {
      throw "bad checksum for $Asset"
    }
    $actual = (Get-FileHash -LiteralPath $File -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($expected -ne $actual) {
      throw "checksum mismatch for $Asset"
    }
  }

  function Get-Asset([string]$Asset) {
    $path = Join-Path $tmp $Asset
    if (-not (Test-Path -LiteralPath $path)) {
      Write-Log "downloading $Asset"
      Invoke-Download "$baseUrl/$Asset" $path
    }
    Verify-Asset $Asset $path
    return $path
  }

  $cliAsset = "zx-windows-$arch.exe"
  if (-not $sums.ContainsKey($cliAsset)) {
    throw "release has no $cliAsset"
  }
  $cliPath = Get-Asset $cliAsset

  $mountPath = $null
  if ($arch -eq 'x64') {
    $mountAsset = 'zx-mount-windows-x64.exe'
    if ($sums.ContainsKey($mountAsset)) {
      $mountPath = Get-Asset $mountAsset
    }
  }

  $null = New-Item -ItemType Directory -Path $installDir -Force
  $zxTarget = Join-Path $installDir 'zx.exe'
  $zxNew = Join-Path $installDir '.zx.exe.new'
  try {
    Copy-Item -LiteralPath $cliPath -Destination $zxNew -Force
    Move-Item -LiteralPath $zxNew -Destination $zxTarget -Force
  } catch {
    Remove-Item -LiteralPath $zxNew -Force -ErrorAction SilentlyContinue
    throw "could not install zx.exe (is zx running?): $($_.Exception.Message)"
  }

  if ($mountPath) {
    $mountTarget = Join-Path $installDir 'zx-mount.exe'
    $mountNew = Join-Path $installDir '.zx-mount.exe.new'
    try {
      Copy-Item -LiteralPath $mountPath -Destination $mountNew -Force
      Move-Item -LiteralPath $mountNew -Destination $mountTarget -Force
    } catch {
      Remove-Item -LiteralPath $mountNew -Force -ErrorAction SilentlyContinue
      throw "could not install zx-mount.exe: $($_.Exception.Message)"
    }
  }

  $label = if ($Version) { $Version -replace '^v', '' } else { 'latest' }
  [IO.File]::WriteAllText((Join-Path $installDir 'version.txt'), "$label`n", [Text.Encoding]::ASCII)

  Add-UserPath $installDir $isWin

  $existing = Get-Command zx.exe -ErrorAction SilentlyContinue
  if ($existing -and ($existing.Source -ine $zxTarget)) {
    Write-Warn "zx currently resolves to $($existing.Source); put $installDir before it on PATH"
  }

  Write-Log "installed zx in $zxTarget"
  if ($mountPath) {
    Write-Log "installed zx-mount in $(Join-Path $installDir 'zx-mount.exe')"
  }
  if (-not $isWin) {
    Write-Log 'PATH was not changed (not running on Windows)'
  }
} finally {
  Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}

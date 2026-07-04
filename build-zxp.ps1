[CmdletBinding()]
param(
  [string]$CertificatePath = $env:WAVES_ZXP_CERTIFICATE,
  [string]$CertificatePassword = $env:WAVES_ZXP_PASSWORD,
  [string]$TimestampUrl = "http://timestamp.digicert.com",
  [string]$OutputDirectory = (Join-Path $PSScriptRoot "release"),
  [switch]$SkipDependencyDownload,
  [switch]$KeepBuildDirectory
)

$ErrorActionPreference = "Stop"
$root = $PSScriptRoot
$manifestPath = Join-Path $root "CSXS\manifest.xml"
$signerPath = Join-Path $root "ZXPSignCmd.exe"
$buildRoot = Join-Path ([IO.Path]::GetTempPath()) "WavesZxpBuild"
$stageRoot = Join-Path $buildRoot "Waves Media Downloader"
$toolchainRoot = Join-Path $stageRoot "Resources\toolchain\win-x64"
$downloadRoot = Join-Path $buildRoot "downloads"

# Release inputs are pinned. Update these deliberately, together with the toolchain version.
$toolchainVersion = "1.4.8.1"
$pythonVersion = "3.12.10"
$ytDlpVersion = "2026.06.09"
$spotifyDlpVersion = "2.6.0"
$ffmpegBuildName = "ffmpeg-release-essentials"
$pythonUrl = "https://www.python.org/ftp/python/$pythonVersion/python-$pythonVersion-embed-amd64.zip"
$ytDlpUrl = "https://github.com/yt-dlp/yt-dlp/releases/download/$ytDlpVersion/yt-dlp_win.zip"
$ytDlpChecksumUrl = "https://github.com/yt-dlp/yt-dlp/releases/download/$ytDlpVersion/SHA2-256SUMS"
$ffmpegUrl = "https://www.gyan.dev/ffmpeg/builds/$ffmpegBuildName.zip"
$ffmpegChecksumUrl = "$ffmpegUrl.sha256"

$runtimeItems = @(
  "CSXS",
  "css",
  "helpers",
  "js",
  "jsx",
  "index.html",
  "LICENSE",
  "README.md",
  "CHANGELOG.md",
  "THIRD-PARTY-NOTICES.txt"
)

function Get-ManifestVersion {
  [xml]$manifest = Get-Content -LiteralPath $manifestPath -Raw
  $bundleVersion = [string]$manifest.ExtensionManifest.ExtensionBundleVersion
  $extensionVersion = [string]$manifest.ExtensionManifest.ExtensionList.Extension.Version
  if (-not $bundleVersion -or $bundleVersion -ne $extensionVersion) {
    throw "The CEP bundle and extension versions do not match."
  }
  $hostSource = Get-Content -LiteralPath (Join-Path $root "jsx\host.jsx") -Raw
  $hostMatch = [regex]::Match($hostSource, 'EXTENSION_VERSION\s*=\s*"([^"]+)"')
  if (-not $hostMatch.Success -or $hostMatch.Groups[1].Value -ne $bundleVersion) {
    throw "The manifest and host.jsx versions do not match."
  }
  return $bundleVersion
}

function Get-PublishedHash {
  param(
    [string]$Uri,
    [string]$FileName
  )

  $response = Invoke-WebRequest -Uri $Uri -UseBasicParsing
  $content = $response.Content
  if ($content -is [byte[]]) {
    $text = [Text.Encoding]::UTF8.GetString($content)
  }
  else {
    $text = [string]$content
  }
  $escapedFileName = [regex]::Escape($FileName)
  $named = [regex]::Match($text, "(?im)^([0-9a-f]{64})\s+\*?$escapedFileName\s*$")
  if ($named.Success) {
    return $named.Groups[1].Value.ToLowerInvariant()
  }
  $single = [regex]::Match($text, '(?i)(?<![0-9a-f])[0-9a-f]{64}(?![0-9a-f])')
  if ($single.Success) {
    return $single.Value.ToLowerInvariant()
  }
  throw "No SHA-256 checksum was found for $FileName at $Uri"
}

function Save-VerifiedDownload {
  param(
    [string]$Uri,
    [string]$Destination,
    [string]$ChecksumUri
  )

  Invoke-WebRequest -Uri $Uri -OutFile $Destination -UseBasicParsing
  $expected = Get-PublishedHash -Uri $ChecksumUri -FileName ([IO.Path]::GetFileName($Destination))
  $actual = (Get-FileHash -LiteralPath $Destination -Algorithm SHA256).Hash.ToLowerInvariant()
  if ($actual -ne $expected) {
    Remove-Item -LiteralPath $Destination -Force -ErrorAction SilentlyContinue
    throw "SHA-256 verification failed for $Uri"
  }
}

function Add-ToolchainManifest {
  $files = Get-ChildItem -LiteralPath $toolchainRoot -Recurse -File |
    Where-Object { $_.Name -ne "toolchain-manifest.json" } |
    Sort-Object FullName |
    ForEach-Object {
      [ordered]@{
        path = $_.FullName.Substring($toolchainRoot.Length).TrimStart("\").Replace("\", "/")
        sha256 = (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
        size = $_.Length
      }
    }
  [ordered]@{
    schemaVersion = 1
    toolchainVersion = $toolchainVersion
    architecture = "win-x64"
    components = [ordered]@{
      ytDlp = $ytDlpVersion
      ffmpeg = "gyan-$ffmpegBuildName"
      python = $pythonVersion
      spotifyDlp = $spotifyDlpVersion
    }
    tools = [ordered]@{
      ytdlp = "yt-dlp.exe"
      ffmpeg = "ffmpeg/bin/ffmpeg.exe"
      ffprobe = "ffmpeg/bin/ffprobe.exe"
      spotifyDlp = "spotify-dlp.cmd"
      python = "python/python.exe"
    }
    files = @($files)
  } | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Join-Path $toolchainRoot "toolchain-manifest.json") -Encoding UTF8
}

function Build-Toolchain {
  New-Item -ItemType Directory -Force -Path $toolchainRoot, $downloadRoot | Out-Null
  if ($SkipDependencyDownload) {
    $existingManifest = Join-Path $root "Resources\toolchain\win-x64\toolchain-manifest.json"
    if (-not (Test-Path -LiteralPath $existingManifest)) {
      throw "-SkipDependencyDownload requires an existing Resources\toolchain\win-x64 toolchain."
    }
    Copy-Item -Path (Join-Path (Split-Path -Parent $existingManifest) "*") -Destination $toolchainRoot -Recurse -Force
    return
  }

  $ytDlpZip = Join-Path $downloadRoot "yt-dlp_win.zip"
  Save-VerifiedDownload -Uri $ytDlpUrl -Destination $ytDlpZip -ChecksumUri $ytDlpChecksumUrl
  $ytDlpExtract = Join-Path $buildRoot "yt-dlp-extract"
  Expand-Archive -LiteralPath $ytDlpZip -DestinationPath $ytDlpExtract -Force
  $ytDlpExe = Get-ChildItem -LiteralPath $ytDlpExtract -Recurse -Filter "yt-dlp.exe" -File | Select-Object -First 1
  if (-not $ytDlpExe) {
    throw "The verified yt-dlp archive did not contain yt-dlp.exe."
  }
  Copy-Item -LiteralPath $ytDlpExe.FullName -Destination (Join-Path $toolchainRoot "yt-dlp.exe")
  $ytDlpLicenseFiles = Get-ChildItem -LiteralPath $ytDlpExtract -Recurse -File |
    Where-Object { $_.Name -match '(?i)(license|copying)' }
  if ($ytDlpLicenseFiles.Count -lt 1) {
    throw "The verified yt-dlp archive did not contain its license notices."
  }
  $ytDlpLicenseRoot = Join-Path $toolchainRoot "licenses\yt-dlp"
  New-Item -ItemType Directory -Force -Path $ytDlpLicenseRoot | Out-Null
  foreach ($licenseFile in $ytDlpLicenseFiles) {
    Copy-Item -LiteralPath $licenseFile.FullName -Destination (Join-Path $ytDlpLicenseRoot $licenseFile.Name) -Force
  }

  $ffmpegZip = Join-Path $downloadRoot "$ffmpegBuildName.zip"
  Save-VerifiedDownload -Uri $ffmpegUrl -Destination $ffmpegZip -ChecksumUri $ffmpegChecksumUrl
  $ffmpegExtract = Join-Path $buildRoot "ffmpeg-extract"
  Expand-Archive -LiteralPath $ffmpegZip -DestinationPath $ffmpegExtract -Force
  $ffmpegExe = Get-ChildItem -LiteralPath $ffmpegExtract -Recurse -Filter "ffmpeg.exe" -File | Select-Object -First 1
  $ffprobeExe = Get-ChildItem -LiteralPath $ffmpegExtract -Recurse -Filter "ffprobe.exe" -File | Select-Object -First 1
  if (-not $ffmpegExe -or -not $ffprobeExe) {
    throw "The verified FFmpeg archive is incomplete."
  }
  $ffmpegBin = Join-Path $toolchainRoot "ffmpeg\bin"
  New-Item -ItemType Directory -Force -Path $ffmpegBin | Out-Null
  Copy-Item -LiteralPath $ffmpegExe.FullName -Destination (Join-Path $ffmpegBin "ffmpeg.exe")
  Copy-Item -LiteralPath $ffprobeExe.FullName -Destination (Join-Path $ffmpegBin "ffprobe.exe")
  $ffmpegLicense = Get-ChildItem -LiteralPath $ffmpegExtract -Recurse -File |
    Where-Object { $_.Name -match '^(LICENSE|COPYING)(\..*)?$' } |
    Select-Object -First 1
  if (-not $ffmpegLicense) {
    throw "The FFmpeg archive did not contain its license."
  }
  Copy-Item -LiteralPath $ffmpegLicense.FullName -Destination (Join-Path $toolchainRoot "ffmpeg\LICENSE.txt")

  $pythonZip = Join-Path $downloadRoot "python-embed.zip"
  # python.org currently publishes Sigstore metadata rather than a simple hash list.
  # Pinning is enforced by Authenticode below; the resulting artifact hash is recorded in the package manifest.
  Invoke-WebRequest -Uri $pythonUrl -OutFile $pythonZip -UseBasicParsing
  $pythonRoot = Join-Path $toolchainRoot "python"
  Expand-Archive -LiteralPath $pythonZip -DestinationPath $pythonRoot -Force
  $pythonExe = Join-Path $pythonRoot "python.exe"
  $signature = Get-AuthenticodeSignature -LiteralPath $pythonExe
  if ($signature.Status -ne "Valid" -or [string]$signature.SignerCertificate.Subject -notlike "*Python Software Foundation*") {
    throw "The embedded Python executable did not have the expected valid publisher signature."
  }

  $pthFile = Get-ChildItem -LiteralPath $pythonRoot -Filter "python*._pth" -File | Select-Object -First 1
  if (-not $pthFile) {
    throw "The embedded Python path configuration is missing."
  }
  @(
    "python312.zip",
    ".",
    "Lib\site-packages",
    "import site"
  ) | Set-Content -LiteralPath $pthFile.FullName -Encoding ASCII
  $sitePackages = Join-Path $pythonRoot "Lib\site-packages"
  New-Item -ItemType Directory -Force -Path $sitePackages | Out-Null

  $buildPython = Get-Command "py.exe" -ErrorAction SilentlyContinue
  if (-not $buildPython) {
    $buildPython = Get-Command "python.exe" -ErrorAction SilentlyContinue
  }
  if (-not $buildPython) {
    throw "Python is required on the build machine to assemble spotify-dlp."
  }
  & $buildPython.Source -m pip install --disable-pip-version-check --no-compile --target $sitePackages "pip" "spotify-dlp==$spotifyDlpVersion"
  if ($LASTEXITCODE -ne 0) {
    throw "pip failed to assemble the pinned spotify-dlp runtime."
  }

  @'
import importlib.metadata
import sys

matches = [ep for ep in importlib.metadata.entry_points(group="console_scripts") if ep.name == "spotify-dlp"]
if not matches:
    raise SystemExit("spotify-dlp console entry point is missing")
raise SystemExit(matches[0].load()())
'@ | Set-Content -LiteralPath (Join-Path $pythonRoot "spotify_dlp_launcher.py") -Encoding UTF8
  @'
@echo off
"%~dp0python\python.exe" "%~dp0python\spotify_dlp_launcher.py" %*
'@ | Set-Content -LiteralPath (Join-Path $toolchainRoot "spotify-dlp.cmd") -Encoding ASCII

  & $pythonExe (Join-Path $pythonRoot "spotify_dlp_launcher.py") --version
  if ($LASTEXITCODE -ne 0) {
    throw "The relocatable spotify-dlp launcher failed verification."
  }
  Add-ToolchainManifest
}

function Copy-Runtime {
  foreach ($item in $runtimeItems) {
    $source = Join-Path $root $item
    if (-not (Test-Path -LiteralPath $source)) {
      throw "Required release input is missing: $item"
    }
    Copy-Item -LiteralPath $source -Destination $stageRoot -Recurse -Force
  }
}

$version = Get-ManifestVersion
if (-not (Test-Path -LiteralPath $signerPath)) {
  throw "ZXPSignCmd.exe was not found at the repository root."
}
if (-not $CertificatePath -or -not (Test-Path -LiteralPath $CertificatePath)) {
  throw "Set WAVES_ZXP_CERTIFICATE or pass -CertificatePath."
}
if (-not $CertificatePassword) {
  throw "Set WAVES_ZXP_PASSWORD or pass -CertificatePassword."
}

$signerPath = (Resolve-Path -LiteralPath $signerPath).Path
$CertificatePath = (Resolve-Path -LiteralPath $CertificatePath).Path
$OutputDirectory = [IO.Path]::GetFullPath($OutputDirectory)
$secureCertificatePassword = ConvertTo-SecureString -String $CertificatePassword -AsPlainText -Force
try {
  Get-PfxData -FilePath $CertificatePath -Password $secureCertificatePassword -ErrorAction Stop | Out-Null
}
catch {
  throw "The P12 certificate could not be opened with the supplied password: $($_.Exception.Message)"
}

if (Test-Path -LiteralPath $buildRoot) {
  Remove-Item -LiteralPath $buildRoot -Recurse -Force
}
New-Item -ItemType Directory -Force -Path $stageRoot, $OutputDirectory | Out-Null

try {
  Copy-Runtime
  Build-Toolchain

  $zxpPath = Join-Path $OutputDirectory "Waves-Media-Downloader-$version-win-x64.zxp"
  if (Test-Path -LiteralPath $zxpPath) {
    Remove-Item -LiteralPath $zxpPath -Force
  }
  $longestStagePath = Get-ChildItem -LiteralPath $stageRoot -Recurse -Force |
    Sort-Object { $_.FullName.Length } -Descending |
    Select-Object -First 1
  if ($longestStagePath -and $longestStagePath.FullName.Length -ge 240) {
    throw "The staged package contains a path too long for ZXPSignCmd ($($longestStagePath.FullName.Length) characters): $($longestStagePath.FullName)"
  }
  $resolvedStageRoot = [IO.Path]::GetFullPath($stageRoot)
  $resolvedZxpPath = [IO.Path]::GetFullPath($zxpPath)
  & $signerPath -sign $resolvedStageRoot $resolvedZxpPath $CertificatePath $CertificatePassword -tsa $TimestampUrl
  if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $zxpPath)) {
    throw "ZXPSignCmd failed to produce the signed package."
  }
  & $signerPath -verify $zxpPath
  if ($LASTEXITCODE -ne 0) {
    throw "The generated ZXP failed signature verification."
  }
  $hash = (Get-FileHash -LiteralPath $zxpPath -Algorithm SHA256).Hash.ToLowerInvariant()
  "$hash  $([IO.Path]::GetFileName($zxpPath))" |
    Set-Content -LiteralPath ($zxpPath + ".sha256") -Encoding ASCII
  [ordered]@{
    package = [IO.Path]::GetFileName($zxpPath)
    packageVersion = $version
    platform = "win-x64"
    sha256 = $hash
    toolchainVersion = $toolchainVersion
    components = [ordered]@{
      ytDlp = $ytDlpVersion
      ffmpeg = "gyan-$ffmpegBuildName"
      python = $pythonVersion
      spotifyDlp = $spotifyDlpVersion
    }
  } | ConvertTo-Json -Depth 4 |
    Set-Content -LiteralPath ($zxpPath + ".build.json") -Encoding UTF8
  Write-Host "Created signed ZXP:"
  Write-Host "  $zxpPath"
  Write-Host "SHA-256:"
  Write-Host "  $hash"
}
finally {
  if (-not $KeepBuildDirectory -and (Test-Path -LiteralPath $buildRoot)) {
    Remove-Item -LiteralPath $buildRoot -Recurse -Force
  }
}

$ErrorActionPreference = "Stop"
$root = $PSScriptRoot

function Assert {
  param(
    [bool]$Condition,
    [string]$Message
  )
  if (-not $Condition) {
    throw $Message
  }
}

$required = @(
  "CSXS\manifest.xml",
  "index.html",
  "js\main.js",
  "jsx\host.jsx",
  "helpers\waves-runner.ps1",
  "helpers\provision-toolchain.ps1",
  "build-zxp.ps1",
  "THIRD-PARTY-NOTICES.txt"
)
foreach ($relativePath in $required) {
  Assert (Test-Path -LiteralPath (Join-Path $root $relativePath) -PathType Leaf) "Missing required file: $relativePath"
}

[xml]$manifest = Get-Content -LiteralPath (Join-Path $root "CSXS\manifest.xml") -Raw
$bundleVersion = [string]$manifest.ExtensionManifest.ExtensionBundleVersion
$extensionVersion = [string]$manifest.ExtensionManifest.ExtensionList.Extension.Version
Assert ($bundleVersion -eq $extensionVersion) "Manifest bundle and extension versions differ."

$hostText = Get-Content -LiteralPath (Join-Path $root "jsx\host.jsx") -Raw
$versionMatch = [regex]::Match($hostText, 'EXTENSION_VERSION\s*=\s*"([^"]+)"')
Assert ($versionMatch.Success -and $versionMatch.Groups[1].Value -eq $bundleVersion) "host.jsx and manifest versions differ."
Assert ($hostText -match 'provisionManagedToolchain') "Silent toolchain provisioning is not wired into host.jsx."
Assert ($hostText -match 'WAVES_EXTENSION_PATH') "CEP extension-root handoff is not wired into host.jsx."
Assert ($hostText -match 'migrateLegacyDefaultDownloadDir') "The legacy AE YouTube Imports default is not migrated."
Assert ($hostText -match 'AE YouTube Imports') "The exact legacy download folder is not identified for migration."
Assert ($hostText -match '!compatibility\.mediaInfo\.hasVideo && compatibility\.mediaInfo\.hasAudio') "Video presets can incorrectly fall back to audio without a confirmed audio-only probe."
$probeFailureVideoGuard = [regex]::Match($hostText, 'if \(info\.probeFailed\)[\s\S]{0,500}knownVideoExtension')
Assert ($probeFailureVideoGuard.Success) "Probe failures are not guarded against destructive video-to-audio fallback."
$mainText = Get-Content -LiteralPath (Join-Path $root "js\main.js") -Raw
Assert ($mainText -match 'getSystemPath\("extension"\)') "The panel does not pass CEP's installed extension root to the host."

$parseFiles = @(
  "build-zxp.ps1",
  "test-release.ps1",
  "helpers\waves-runner.ps1",
  "helpers\provision-toolchain.ps1"
)
foreach ($relativePath in $parseFiles) {
  $tokens = $null
  $errors = $null
  [Management.Automation.Language.Parser]::ParseFile(
    (Join-Path $root $relativePath),
    [ref]$tokens,
    [ref]$errors
  ) | Out-Null
  Assert ($errors.Count -eq 0) "PowerShell syntax errors found in $relativePath"
}

$testRoot = Join-Path ([IO.Path]::GetTempPath()) ("waves-toolchain-test-" + [guid]::NewGuid().ToString("N"))
$source = Join-Path $testRoot "source"
$install = Join-Path $testRoot "installed"
try {
  New-Item -ItemType Directory -Force -Path (Join-Path $source "ffmpeg\bin") | Out-Null
  Set-Content -LiteralPath (Join-Path $source "yt-dlp.exe") -Value "test-ytdlp" -Encoding ASCII
  Set-Content -LiteralPath (Join-Path $source "ffmpeg\bin\ffmpeg.exe") -Value "test-ffmpeg" -Encoding ASCII
  $files = @(
    [ordered]@{
      path = "yt-dlp.exe"
      sha256 = (Get-FileHash -LiteralPath (Join-Path $source "yt-dlp.exe") -Algorithm SHA256).Hash.ToLowerInvariant()
    },
    [ordered]@{
      path = "ffmpeg/bin/ffmpeg.exe"
      sha256 = (Get-FileHash -LiteralPath (Join-Path $source "ffmpeg\bin\ffmpeg.exe") -Algorithm SHA256).Hash.ToLowerInvariant()
    }
  )
  [ordered]@{
    schemaVersion = 1
    toolchainVersion = "test-1"
    tools = [ordered]@{
      ytdlp = "yt-dlp.exe"
      ffmpeg = "ffmpeg/bin/ffmpeg.exe"
    }
    files = $files
  } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $source "toolchain-manifest.json") -Encoding UTF8

  $provisioner = Join-Path $root "helpers\provision-toolchain.ps1"
  $first = & $provisioner -SourceRoot $source -InstallRoot $install | ConvertFrom-Json
  Assert ($first.ok -eq $true -and $first.provisioned -eq $true) "Initial toolchain provisioning failed."
  $second = & $provisioner -SourceRoot $source -InstallRoot $install | ConvertFrom-Json
  Assert ($second.ok -eq $true -and $second.provisioned -eq $false) "Healthy toolchain was unnecessarily replaced."

  Set-Content -LiteralPath $second.tools.ytdlp -Value "corrupt" -Encoding ASCII
  $repaired = & $provisioner -SourceRoot $source -InstallRoot $install | ConvertFrom-Json
  Assert ($repaired.ok -eq $true -and $repaired.provisioned -eq $true) "Corrupt toolchain was not repaired."
  $repairedHash = (Get-FileHash -LiteralPath $repaired.tools.ytdlp -Algorithm SHA256).Hash.ToLowerInvariant()
  Assert ($repairedHash -eq $files[0].sha256) "Repaired toolchain hash is incorrect."
}
finally {
  if (Test-Path -LiteralPath $testRoot) {
    Remove-Item -LiteralPath $testRoot -Recurse -Force
  }
}

Write-Host "Release verification passed for Waves Media Downloader $bundleVersion."

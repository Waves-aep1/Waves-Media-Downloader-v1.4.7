param(
  [Parameter(Mandatory = $true)]
  [string]$SourceRoot,

  [Parameter(Mandatory = $true)]
  [string]$InstallRoot,

  [string]$ResultPath = ""
)

$ErrorActionPreference = "Stop"

function Get-NormalizedRelativePath {
  param([string]$Path)

  $value = ([string]$Path).Replace("/", "\").TrimStart("\")
  if (-not $value -or [IO.Path]::IsPathRooted($value) -or $value -match '(^|\\)\.\.(\\|$)') {
    throw "Invalid toolchain path: $Path"
  }
  return $value
}

function Test-Toolchain {
  param(
    [string]$Root,
    [object[]]$Files
  )

  foreach ($entry in $Files) {
    $relativePath = Get-NormalizedRelativePath ([string]$entry.path)
    $path = Join-Path $Root $relativePath
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
      return $false
    }
    $actual = (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($actual -ne ([string]$entry.sha256).ToLowerInvariant()) {
      return $false
    }
  }
  return $true
}

try {
  $source = [IO.Path]::GetFullPath($SourceRoot)
  $manifestPath = Join-Path $source "toolchain-manifest.json"
  if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) {
    throw "Bundled toolchain manifest is missing."
  }

  $manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
  $version = ([string]$manifest.toolchainVersion).Trim()
  $files = @($manifest.files)
  if (-not $version -or $version -notmatch '^[A-Za-z0-9._-]+$' -or $files.Count -lt 1) {
    throw "Bundled toolchain manifest is invalid."
  }

  if (-not (Test-Toolchain -Root $source -Files $files)) {
    throw "Bundled toolchain failed integrity verification."
  }

  $toolsRoot = [IO.Path]::GetFullPath($InstallRoot)
  $target = Join-Path $toolsRoot $version
  $installed = Test-Toolchain -Root $target -Files $files

  if (-not $installed) {
    New-Item -ItemType Directory -Force -Path $toolsRoot | Out-Null
    $stage = Join-Path $toolsRoot (".stage-" + [guid]::NewGuid().ToString("N"))
    $backup = ""
    try {
      New-Item -ItemType Directory -Force -Path $stage | Out-Null
      foreach ($entry in $files) {
        $relativePath = Get-NormalizedRelativePath ([string]$entry.path)
        $sourceFile = Join-Path $source $relativePath
        $targetFile = Join-Path $stage $relativePath
        $targetFolder = Split-Path -Parent $targetFile
        New-Item -ItemType Directory -Force -Path $targetFolder | Out-Null
        Copy-Item -LiteralPath $sourceFile -Destination $targetFile -Force
      }
      Copy-Item -LiteralPath $manifestPath -Destination (Join-Path $stage "toolchain-manifest.json") -Force

      if (-not (Test-Toolchain -Root $stage -Files $files)) {
        throw "Staged toolchain failed integrity verification."
      }

      if (Test-Path -LiteralPath $target) {
        $backup = $target + ".backup-" + [guid]::NewGuid().ToString("N")
        Move-Item -LiteralPath $target -Destination $backup
      }
      Move-Item -LiteralPath $stage -Destination $target
      $stage = ""
      if ($backup -and (Test-Path -LiteralPath $backup)) {
        Remove-Item -LiteralPath $backup -Recurse -Force
        $backup = ""
      }
    }
    catch {
      if ($stage -and (Test-Path -LiteralPath $stage)) {
        Remove-Item -LiteralPath $stage -Recurse -Force -ErrorAction SilentlyContinue
      }
      if ($backup -and (Test-Path -LiteralPath $backup) -and -not (Test-Path -LiteralPath $target)) {
        Move-Item -LiteralPath $backup -Destination $target -Force
      }
      throw
    }
  }

  $toolPaths = [ordered]@{}
  foreach ($property in $manifest.tools.PSObject.Properties) {
    $relativePath = Get-NormalizedRelativePath ([string]$property.Value)
    $toolPath = Join-Path $target $relativePath
    if (-not (Test-Path -LiteralPath $toolPath -PathType Leaf)) {
      throw "Managed tool is missing: $($property.Name)"
    }
    $toolPaths[$property.Name] = $toolPath
  }

  $result = [ordered]@{
    ok = $true
    provisioned = (-not $installed)
    toolchainVersion = $version
    installRoot = $target
    tools = $toolPaths
  } | ConvertTo-Json -Compress -Depth 5
  if ($ResultPath) {
    Set-Content -LiteralPath $ResultPath -Value $result -Encoding UTF8
  }
  else {
    $result
  }
}
catch {
  $result = [ordered]@{
    ok = $false
    error = $_.Exception.Message
  } | ConvertTo-Json -Compress
  if ($ResultPath) {
    Set-Content -LiteralPath $ResultPath -Value $result -Encoding UTF8
  }
  else {
    $result
  }
  exit 1
}

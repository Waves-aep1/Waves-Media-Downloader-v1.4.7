# Waves Media Downloader Development

## Architecture

- `index.html`, `css/styles.css`, and `js/main.js`: CEP panel UI and state.
- `jsx/host.jsx`: After Effects bridge, validation, downloads, conversion, import, metadata, and history.
- `helpers/waves-runner.ps1`: fixed JSON/argument-array runner for external tools.
- `install-windows.ps1` and `uninstall-windows.ps1`: installation and cleanup.

The panel uses `yt-dlp`, `spotify-dlp`, FFmpeg, ffprobe, TikWM, and Song.link where required.

## Processing Flow

1. The panel validates input and sends a payload through `CSInterface.evalScript`.
2. `host.jsx` routes the request and calls external tools through `waves-runner.ps1`.
3. FFprobe classifies downloaded media; FFmpeg converts it when required.
4. After Effects imports the result and receives source metadata.
5. History stores the final file, source URL, and metadata sidecar.

## Security Rules

- Treat URLs, paths, templates, credentials, and search text as data, never shell syntax.
- Never log Spotify secrets, tokens, or unredacted personal paths.
- Delete only known history files contained by the configured download folder.
- Keep frontend and host validation aligned.
- Keep the Content Security Policy restrictive and do not load remote scripts.
- Preserve the intentional `@waves.aep1` TikTok credit.

## CEP Constraints

`system.callSystem()` blocks the host while external commands run. Reliable interactive pause and cancellation require a future asynchronous process architecture. The current CEP Node and mixed-context flags remain for progress-file access and possible migration to `child_process.spawn()`.

## Verification

Run:

```powershell
.\test-release.ps1
```

Then test in After Effects:

1. Panel launch, settings persistence, and Safe/Full Diagnostics.
2. YouTube, TikTok, Spotify, and another `yt-dlp` source.
3. Unicode and shell punctuation in URLs, searches, templates, and folders.
4. Auto, H.264, ProRes, WAV, custom presets, and GPU/CPU fallback.
5. Import, metadata, thumbnails, history, redownload, and guarded deletion.
6. Normal install, panel-only install, and uninstall.

Create the public archive with:

```powershell
.\build-release.ps1
```

The builder includes only runtime and user documentation files and verifies the ZIP contents.

Create the signed Windows ZXP with:

```powershell
$env:WAVES_ZXP_CERTIFICATE = "C:\secure\waves-release.p12"
$env:WAVES_ZXP_PASSWORD = "certificate password"
.\build-zxp.ps1
```

The ZXP builder downloads and verifies the pinned Windows toolchain, stages it
under `Resources/toolchain/win-x64`, signs the extension, verifies the
signature, and writes a SHA-256 file beside the package. Build products,
downloaded tools, and signing material must remain outside Git.


## Changelog Policy

- Record user-visible features, fixes, security, privacy, compatibility, and installation changes.
- Omit internal cleanup, test maintenance, debugging history, and wording-only changes.
- Keep `Unreleased` at the top and add a dated section when the version changes.

# Release Guide (Decaid Lab)

This document describes how to create releases for the **Decaid Lab** fork.

## Overview

Decaid Lab is a canary fork of upstream Decaid. Releases are artifact-only:
no Apple Developer ID / notarization, no TestFlight upload, and no Sparkle
auto-update feed. Android APKs are signed in CI; every artifact is published to
the `ChampionDesigns/Decaid-Lab` GitHub Release for manual download.

Signing exceptions:

- **Android:** `android/app/canary-release.keystore` is private and kept out of
  the repository. CI restores it from GitHub Actions secrets and signs release
  builds so the in-app auto-updater can install them. Keep a private backup; if
  the keystore is lost, existing installs can no longer be auto-updated.
- **macOS:** builds use Xcode's default ad-hoc signature only. No Developer ID,
  no notarization, no stapling. Users must right-click > Open the first time.
- **iOS:** the IPA is unsigned and must be signed with a profile of the user's
  choice before installation. There is no TestFlight/App Store upload.
- **Windows/Linux:** unsigned.

## 0.9.6 upgrade: De1App history imports emit one `shotsImported` batch

**Breaking change for plugins (#1388):** Onboarding and Data Management now
send one `shotsImported` event with the successfully stored De1App shot IDs
instead of one `shotStored` per shot. There is no event if nothing was stored.
Use `events.shots` and refresh derived views once per batch. Keep handling
`shotStored` for live shots, Settings JSON imports, backup restores and older
hosts. See [the plugin migration guide](Plugins.md) for the payload.

**Minimum compatible bundle:** [DYE2 v0.1.50](https://github.com/decentespresso/dye2/releases/tag/v0.1.50)
refreshes the index once per batch without decrementing bean inventory.
Upgrade before importing. DYE2 v0.1.49 ignores the batch, and upgrading
later may leave older shots missing from the index until a rescan. A
retry that only skips duplicates does not trigger a rescan.

Before shipping, name the bundled version in the release notes and verify
index recovery, older-host compatibility, the 2,000-shot benchmark and the
physical tablet scenarios in #1388.

## 0.9.3 upgrade: extension-management protection becomes opt-in

Decaid 0.9.2 gated plugin and skin management on an `extensions:manage` API
token for every caller. 0.9.3 reverses that default: the management API is open
again to any client that can reach the device, including other machines on the
LAN such as Home Assistant and MCP clients, and the token gate now sits behind a
native **Settings → Security → "Require authorization for extension
management"** switch that ships **OFF** for new installations **and** for
upgrades.

The 0.9.3 release notes have to lead with this, in this order:

1. **What changed.** Upgrading removes the always-on protection 0.9.2 shipped,
   in both new and existing installations.
2. **What it means while the switch is off.** Anyone who can reach the
   management API on the device's network, or a plugin allowed to call it, can
   install, modify, approve and remove extensions, approve permission
   escalations and change extension settings. It is an explicit compatibility
   tradeoff, not a security claim.
3. **What to do.** Open Settings → Security, turn the switch on for a shared or
   café device, and restrict network access to the device. The café hardening
   and provisioning guide is
   [github.com/decentespresso/decaid/issues/1192](https://github.com/decentespresso/decaid/issues/1192)
   and is forthcoming.
4. **What is separate.** The switch covers extension management only. Tokens
   travel over plain HTTP on port 8080, so they are readable on a hostile LAN;
   HTTPS is issue #925 and optional full REST/WS authentication is issue #1135.

`fastlane/metadata/en-US/release_notes.txt` carries the same points for the App
Store listing. The reference text is `doc/Api.md` ("Extension management
authorization") and `doc/Plugins.md` ("Authorization").

## Creating a Release

Decaid Lab uses git tags to trigger automatic releases. When you push a tag,
GitHub Actions will:

1. Build all supported platforms (Android signed; other platforms unsigned)
2. Package the macOS ZIP + DMG, Linux tarballs + AppImages, and the VC++-runtime
   bundle in the Windows ZIP
3. Generate release notes from merged pull requests using GitHub's release-notes
   generator
4. Attach every artifact plus a SHA-256 checksum manifest to a GitHub release

## Desktop Artifacts

Each tagged release attaches these files:

| Platform | Artifact | Install |
| --- | --- | --- |
| macOS (Intel + Apple Silicon) | `decaid-lab-macos-<tag>.dmg` | Open the DMG and drag Decaid Lab to Applications. Unsigned; right-click > Open on first launch. |
| macOS (portable) | `decaid-lab-macos-<tag>.zip` | Extract and run `Decaid Lab.app`. |
| Windows x64 | `decaid-lab-windows-x64-<tag>.zip` | Extract the whole ZIP and run `Decaid-Lab.exe`. Portable and unsigned; the VC++ runtime is bundled. |
| Linux x86_64 | `decaid-lab-linux-x86_64-<tag>.AppImage` | `chmod +x` and run. No installation needed. |
| Linux ARM64 | `decaid-lab-linux-aarch64-<tag>.AppImage` | `chmod +x` and run. No installation needed. |
| Linux portable | `decaid-lab-linux-x64-<tag>.tar.gz`, `decaid-lab-linux-arm64-<tag>.tar.gz` | Extract and run `decaid-lab` from the bundle directory. |
| Android | `decaid-lab-android-<tag>.apk` | Install directly; it is signed with the canary key. |
| iOS | `decaid-lab-ios-unsigned-<tag>.ipa` | Sign with your own provisioning profile before installing. |

`<tag>` is the full git tag, including its leading `v`: tag `v0.9.4` publishes
`decaid-lab-android-v0.9.4.apk`, `decaid-lab-macos-v0.9.4.zip`, `decaid-lab-macos-v0.9.4.dmg`,
`decaid-lab-windows-x64-v0.9.4.zip`, `decaid-lab-linux-x64-v0.9.4.tar.gz`,
`decaid-lab-linux-x86_64-v0.9.4.AppImage`, `decaid-lab-linux-arm64-v0.9.4.tar.gz`,
`decaid-lab-linux-aarch64-v0.9.4.AppImage` and `decaid-lab-ios-unsigned-v0.9.4.ipa`; a beta tag keeps
the whole tag, so `v0.9.4-beta.1` publishes `decaid-lab-macos-v0.9.4-beta.1.zip`. Only filenames carry
the tag: release titles, app versions and channel selection keep the bare `MAJOR.MINOR.PATCH`
version. Releases published before this change kept the bare version in their filenames; those assets
are not renamed and stay downloadable from their own tag.

All files are covered by `decaid-lab-<tag>-SHA256SUMS.txt` in the release.

Every file also ships as a `-latest` alias (`decaid-lab-android-latest.apk`,
`decaid-lab-macos-latest.dmg`, `decaid-lab-linux-x86_64-latest.AppImage`, ...), so
`https://github.com/ChampionDesigns/Decaid-Lab/releases/latest/download/decaid-lab-macos-latest.zip`
always points at the newest stable release. The aliases are covered by
`decaid-lab-latest-SHA256SUMS.txt`.

For the move from the old name, every alias also ships under the old
`decaid-canary-` prefix (`decaid-canary-macos-latest.zip`, ...), covered by
`decaid-canary-latest-SHA256SUMS.txt`, so the `/releases/latest/download/decaid-canary-*-latest.*`
links of the 0.8.31 README keep working. Keep the old names in every release up
to and including the first stable release after v0.8.31 that `release.yml`
publishes as Latest; that is the first such release to ship the old names
again, so users of the old links reach it. The next release after it may stop
them: remove `LEGACY_PREFIX` from
`scripts/create_release_aliases.sh`, the old manifest from `release.yml`, and
the old set from `scripts/test_release_aliases.sh`.

### Verifying checksums

```bash
# macOS / Linux
curl -sL -O https://github.com/ChampionDesigns/Decaid-Lab/releases/download/<tag>/decaid-lab-<tag>-SHA256SUMS.txt
shasum -a 256 -c decaid-lab-<tag>-SHA256SUMS.txt --ignore-missing
# download every artifact into the same directory first, or use --ignore-missing
```

```powershell
# Windows PowerShell
curl.exe -L -O https://github.com/ChampionDesigns/Decaid-Lab/releases/download/<tag>/decaid-lab-<tag>-SHA256SUMS.txt
Get-FileHash decaid-lab-windows-x64-<tag>.zip -Algorithm SHA256
# compare the hash against the manifest entry
```

### AppImage notes

- Optional desktop integration (menu entry, icon) is handled by AppImageLauncher or `appimaged` when installed; the AppImage itself always runs standalone.
- On systems without FUSE, run `./decaid-lab-linux-<arch>-<tag>.AppImage --appimage-extract-and-run` instead.
- Removal is deleting the file; the app stores its data under `~/.local/share` (or `$XDG_DATA_HOME`).
- The program file is `decaid-lab`. At its first start, it moves data from an old `~/.local/share/decaid-canary` folder to `~/.local/share/com.decentespresso.decaid-canary` when only the old folder holds data.

### Windows notes

The Windows build is unsigned, so a clean machine may show an unknown-publisher warning when `Decaid-Lab.exe` is first launched. There is no installer; the ZIP is portable. Decaid Lab stores user data and logs under `%APPDATA%\net.tadel\Decaid Lab`, not in the extraction folder, so deleting the extracted folder does not remove them. At its first start, Decaid Lab moves the data of an earlier Decide build from `%APPDATA%\net.tadel\Decide` to that folder; close Decide before you start Decaid Lab. The skin keeps its web storage (WebView2 user data folder) in `%APPDATA%\net.tadel\Decaid Lab\WebView2`. At the first start, Decaid Lab moves a `Decide.exe.WebView2` folder that it finds next to `Decaid-Lab.exe` into it, so extract Decaid Lab into the folder that holds `Decide.exe`, or move `Decide.exe.WebView2` next to `Decaid-Lab.exe` first. Delete the old `Decide.exe` only after the first start.

### macOS notes

macOS builds are not signed with a Developer ID and not notarized. On first
launch, right-click the app (or DMG) and choose **Open**, then confirm. The
in-app "Check for updates" flow opens the Releases page for manual download;
there is no Sparkle auto-update in the canary fork. Decaid Lab.app keeps the bundle id of the earlier Decide.app, so both read the same data; delete Decide.app after you install Decaid Lab.app.

### Native dependency check on the released DMG

The `Verify DMG contents and launch` step mounts the DMG, checks that it holds `Decaid Lab.app`
and the `Applications` link, and copies `Decaid Lab.app` **from the mount** into a fresh runner
temp directory. It requires the bundled serial framework
`Contents/Frameworks/flutter-libserialport.framework/flutter-libserialport` in that copy, because
`libserialport` falls back to a host library when no bundled framework is present. It then runs
`Decaid Lab --check-native-dependencies --print-storage-paths` on that copy. The app exits non-zero
when the native serial library or a symbol is missing, a native plugin admission is refused or the
port enumeration fails; zero serial ports passes. The step fails the job on a non-zero exit, and
also when the output has no `Native dependency check passed:` line.

The lab release is unsigned, so the step has no `verify_macos_signature.sh`, `spctl` or
`xcrun stapler validate` check, and it does not run `scripts/verify_macos_app_smoke.py`. That helper
expects `Contents/MacOS/Decaid`. Its deterministic cases run in the PR `tools` job through
`tool/ci/test_release_macos_smoke_helper.py`; the release-workflow cases of
`tool/ci/test_release_macos_smoke.py` describe the signed upstream step and do not run here.
`tool/ci/test_release_macos_lab_step.py` runs this step's own `run:` block against a stubbed
`hdiutil` and a fake `Decaid Lab.app`.

### Dry-run validation before tagging

`Create Release` also accepts `workflow_dispatch`, which builds every platform job and then stops: `create-release` is guarded by `if: github.event_name == 'push'`, so a dispatch never creates a release or uploads assets to one. This is the way to validate a change to the workflow itself, or a new action/runtime version, without cutting a tag.

Dispatch it on the branch that contains the workflow change and pass an optional `version` label (default `0.0.0-dryrun`). The job synthesizes the tag by prefixing `v` when the label does not already have one, so the dry run produces the same filenames a tag push would:

```bash
gh workflow run "Create Release" --ref <branch> -f version=0.0.0-dryrun
gh run watch "$(gh run list --workflow "Create Release" --limit 1 --json databaseId --jq '.[0].databaseId')"
```

The dry run exercises the build jobs, so it costs the same runner time as a real release. The tag push remains the only path that publishes.

### Windows CI on Windows Server 2025 (#1381)

Windows development (`.github/workflows/develop-builds.yml`), release (`.github/workflows/release.yml`) and
PR (`.github/workflows/pr-checks.yml`) jobs run on explicit `windows-2025`, never rolling `windows-latest`.
The previous `windows-2022` job configuration retained on `main` is the documented rollback if the Windows
2025 or Visual Studio toolchain regresses; do not switch to a rolling runner as a fallback.

The PR `windows-bootstrap` job is the cold full build and a merge gate. When Windows-related inputs change it
keeps the #1380 ZIP extraction bootstrap (`ensure-windows-unzip.sh --force`, the separate precedence
assertion with `cmp "$expected" scripts/ci/windows-unzip`, and `test-windows-unzip.sh`), runs
`python -m unittest -v tool/ci/test_windows.py` on a real Windows runner (including the Windows-native path
and `cmd.exe` `vcvarsall.bat` fixtures), installs Flutter `3.47.9` into a fresh per-run `cache-path` with
`cache: false` and `pub-cache: false`, fetches the external plugins, builds the native Windows app, verifies
the five fetched manifests and records the CMake-selected Visual Studio instance, toolset, compiler and CMake
metadata. The Ubuntu `tools` job runs the same Python suite cross-platform; Windows tests remain merge gates.
Ordinary validation uses the existing cached setup: the development workflow with `platform=windows` and the
build-only release dry run (`version`, default `0.0.0-dryrun`) exercise the packaging paths. There is no
separate cold dispatch or matrix.

Cached development and release logs record `BUILD_SHA` (the merge or tag checkout), `PR_HEAD_SHA` when
available for PR traceability, `RUNNER_IMAGE_OS`/`RUNNER_IMAGE_VERSION` (`ImageOS`/`ImageVersion`), the
observed Flutter version from `package_windows.py check-flutter`, and the real `CACHE_HIT`/`PUB_CACHE_HIT`
outputs. `FLUTTER_CACHE_STATE=warm-up` is logged until both caches are hit, then `FLUTTER_CACHE_STATE=hit`;
a handoff must record an observed `hit`, not assume a later dispatch hits. Locked dependencies use
`flutter pub get --enforce-lockfile`; `flutter pub deps --json` is written to a `RUNNER_TEMP` file and
`package_windows.py check-plugins` logs the resolved hosted versions of `flutter_inappwebview_windows` and
`permission_handler_windows` without duplicating lock versions as a second pin, and rejects absent or empty
resolved versions. DYE2, shot-upload and dcamp keep their existing fetch scripts; Auto Flow Calibration and
bundled skins are fetched by `flutter_with_commit.sh` during the build, and all five manifests are logged as
`FETCH_CHAIN=` before packaging. No production tag or release is published during validation.

`scripts/ci/package_windows.py prepare` reads the root `CMakeFiles/*/CMakeCXXCompiler.cmake` and
`CMakeCache.txt` under `build/windows/x64`, ignoring nested plugin or scratch CMake metadata, and requires a
nonempty numeric MSVC compiler version plus numeric `CMAKE_CACHE_MAJOR_VERSION`, `CMAKE_CACHE_MINOR_VERSION`
and `CMAKE_CACHE_PATCH_VERSION` entries from the same cache. If the Flutter Windows build fails after the
CMake cache exists, a failure-only `diagnose --build-dir` step re-logs that CMake metadata without
depending on generated solution/project metadata and without masking the build or packaging error. For the
x64 CRT it reads the Release|x64 `<PlatformToolset>` directly from the generated application project
`build/windows/x64/runner/Decaid.vcxproj` (`BINARY_NAME` `Decaid` in `windows/CMakeLists.txt`); sibling
utility projects such as `ALL_BUILD.vcxproj` or `ZERO_CHECK.vcxproj` are ignored, and that exact project must
exist (failing closed when it is absent, the Release|x64 toolset is missing, conflicting or not
`v<digits>`, or the MSBuild condition is unrecognized),
accepts an official x64 `cl.exe` host path (`Hostx64/x64` or `Hostx86/x64`), runs the selected VS instance's
`vcvarsall.bat` through `cmd.exe /d /s /c ""...vcvarsall.bat" x64 -vcvars_ver=<full toolset>` with inherited
`VCToolsInstallDir` and `VCToolsRedistDir` cleared, rejects unsafe path characters, requires
`VCToolsInstallDir` to match the recorded compiler, and requires `VCToolsRedistDir` to resolve to an
absolute immediate numeric version directory under the selected instance's `VC/Redist/MSVC` with matching
major/minor. The cache's `CMAKE_GENERATOR_TOOLSET` may be empty for the default generator toolset; selection
uses the generated project's Release|x64 platform toolset instead. That mapped redist directory is used even
when its patch differs from the compiler toolset patch, and vcvarsall failure output is retained in
diagnostics. It then requires exactly one x64 CRT directory whose name matches `Microsoft.VC<digits>.CRT`
for that platform toolset, with the required x64 DLLs. Missing, duplicate, outside-instance, wrong-minor,
wrong-family, mismatched, ambiguous or wrong-architecture data fails closed before archiving or uploading
anything. Development prepare only records metadata and needs no release directory; release copies only
app-local CRT DLLs.

The development and release Windows jobs archive the existing Windows ZIP filename, expand it into a fresh
never-reused `RUNNER_TEMP` directory, and run `scripts/ci/package_windows.py verify` for extracted x64 PE
checks, release runtime DLLs and a bounded `Decaid.exe --print-storage-paths` exit. Both log
`WINDOWS_ARCHIVE_SHA256` from `Get-FileHash -Algorithm SHA256`; release keeps the `windows-app` artifact
name, tag-based filename and `create-release` SHA-256 manifest, with publishing still gated on
`github.event_name == 'push'`.

Acceptance gates below are required before merge (maintainer acceptance), not before branch validation. The
cold evidence is a PR `windows-bootstrap` run (cache disabled, fresh SDK path, full native build); the
cached packaging evidence is a development `platform=windows` dispatch and a build-only release dry run.
Record the run URL, exact tested SHA (including the PR head where applicable), `ImageOS`/`ImageVersion`,
selected VS instance/toolset/CMake/compiler versions, resolved plugin versions, cache outputs and the
release dry-run ZIP SHA-256. Then test that exact unchanged release ZIP on clean Windows 10 x64 and Windows
11 x64 VMs or machines without a separately installed VC++ redistributable: verify the SHA-256, extract the
whole ZIP into a fresh directory, launch `Decaid.exe`, verify dashboard, embedded skin/WebView and
applicable Windows permission flow, then exit cleanly and relaunch. Record each OS build and result; record
Microsoft Edge WebView2 Runtime availability separately because it is not the bundled VC++ runtime. Do not
narrow the supported Windows 10 or Windows 11 x64 floor. VM evidence covers OS compatibility only, not
physical BLE/serial hardware. An invalid CRT selection or failed smoke test blocks migration; keep
`windows-2022` as the documented rollback until hosted and VM evidence is accepted.

## Step 1: Tag Your Release

```bash
# For a stable release
git tag v1.0.0
git push origin v1.0.0

# For a beta release (will be marked as pre-release)
git tag v1.0.0-beta.1
git push origin v1.0.0-beta.1

# For an alpha release (will be marked as pre-release)
git tag v1.0.0-alpha.1
git push origin v1.0.0-alpha.1
```

## Step 2: Monitor the Build

1. Go to https://github.com/ChampionDesigns/Decaid-Lab/actions
2. Watch the "Create Release" workflow
3. Wait for it to complete (usually 5-10 minutes)

## Step 3: Verify the Release

1. Go to https://github.com/ChampionDesigns/Decaid-Lab/releases
2. Your new release should appear with all platform artifacts attached
3. Download and test the relevant artifacts
4. On an Android or iOS device, run a bulk de1app import (a few hundred shots)
   and watch for dropped frames. The import parses on the UI isolate; host
   figures are in `test/import/de1app_parse_benchmark_test.dart`, but no device
   measurement has been taken. If frames drop, the parse loop is what to move
   to a worker isolate.

## Version Numbering

Decaid Lab follows [Semantic Versioning](https://semver.org/):

- **MAJOR.MINOR.PATCH** (e.g., `v1.2.3`)
  - **MAJOR**: Breaking changes or major new features
  - **MINOR**: New features, backwards compatible
  - **PATCH**: Bug fixes, backwards compatible

### Pre-release Versions

- **Beta**: `v1.0.0-beta.1` - Feature complete, testing phase
- **Alpha**: `v1.0.0-alpha.1` - Early testing, incomplete features
- **RC**: `v1.0.0-rc.1` - Release candidate, final testing

## Update Channels

The app's update system recognizes these channels:

- **Stable**: Only final releases (v1.0.0, v2.1.0, etc.)
- **Beta**: Pre-releases and beta tags (v1.0.0-beta.1, etc.)
- **Development**: All releases including alphas

Pre-releases are automatically detected by:
- Version suffix (beta, alpha, rc)
- GitHub's pre-release flag

Update checks query `ChampionDesigns/Decaid-Lab` releases. Android shows an
in-app download/install flow for canary-signed builds; all other platforms open
the Release page.

## Editing Release Notes

The workflow publishes GitHub's generated release notes. After the release is created, review them and edit the release when a shorter summary, screenshots, upgrade instructions, or corrections are needed.

## Workflow Files

- **`.github/workflows/release.yml`**: Builds and publishes releases on tag push
- **`.github/workflows/develop-builds.yml`**: Development builds on main branch

### Development Artifacts

Development builds use stable GitHub Actions artifact names, while the packaged filename includes the seven-character commit SHA:

| Platform | Actions artifact | Downloaded file |
| --- | --- | --- |
| Android | `decaid-lab-android-develop` | `decaid-lab-android-develop-<short-sha>.apk` |
| macOS | `decaid-lab-macos-develop` | `decaid-lab-macos-develop-<short-sha>.zip` |
| Linux x64 | `decaid-lab-linux-x64-develop` | `decaid-lab-linux-x64-develop-<short-sha>.tar.gz` |
| Linux ARM64 | `decaid-lab-linux-arm64-develop` | `decaid-lab-linux-arm64-develop-<short-sha>.tar.gz` |
| Windows x64 | `decaid-lab-windows-x64-develop` | `decaid-lab-windows-x64-develop-<short-sha>.zip` |
| iOS | `decaid-lab-ios-unsigned-develop` | `decaid-lab-ios-unsigned-develop-<short-sha>.ipa` |

## Distribution Signing

Android CI requires the `ANDROID_KEYSTORE_B64`, `ANDROID_KEYSTORE_PASSWORD`, and
`ANDROID_KEY_PASSWORD` GitHub Actions secrets. There is no Apple certificate,
provisioning profile, TestFlight/App Store Connect credential, or Sparkle EdDSA
key in CI.

## DE1 firmware validation scope (#1103)

Release validation notes must distinguish the managed firmware no-replay policy
from raw firmware writes, which may still reconnect and replay once after a BLE
timeout. The #1103 Android BLE/ESP32 emulator checks used synthetic faults after
successful real writes; physical DE1 firmware flashing and naturally lost
acknowledgements remain unverified. Do not describe emulator results as proof of
production bootloader safety. Physical DE1 checks require separate operator
authorisation. See the [policy rationale, proposed raw-write follow-up and
validation limits](plans/archive/1103-firmware-write-replay/README.md).

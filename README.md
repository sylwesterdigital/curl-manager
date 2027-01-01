# curl-manager

Native macOS transfer dashboard (Swift + SwiftUI), backed by the system's real `/usr/bin/curl`. macOS 14+; universal Apple silicon / Intel release.

## First installation (developer workflow)

Prerequisites: Xcode, Python 3.10+, Git, authenticated GitHub CLI (`gh auth login`), Apple Developer ID Application certificate in the login Keychain, and an Apple notarytool Keychain profile. A **public** GitHub repository is required for the Sparkle feed; the watcher checks this and will not change repository visibility.

From the existing clone at `~/Documents/works/curl-manager`, copy the standalone watcher to the repository root and the release ZIP into `updates/` (do not unzip the release manually):

```bash
cd ~/Documents/works/curl-manager
mkdir -p updates
cp ~/Downloads/watch-updates.sh .
chmod +x watch-updates.sh
cp ~/Downloads/CURL_MANAGER_RELEASE_v0.1.2.zip updates/
./watch-updates.sh --check-zip updates/CURL_MANAGER_RELEASE_v0.1.2.zip
./watch-updates.sh --configure --profile CurlManagerNotary
./watch-updates.sh --once
```

If the existing AirPunch notarization Keychain profile is accessible, substitute its name (for example `AirPunchNotary`) instead of creating another. The Developer ID identity is chosen from the local Keychain. If the profile doesn't exist, the watcher calls Apple's interactive credential-storage tool; supply the Apple ID, team and app-specific password directly to that prompt. Do not put them in this repo.

The watcher stages and validates the source archive, runs offline tests, builds arm64 + x86_64, runs the native tests (including live progress and verbose output before either concurrent transfer exits, destination override, stop and HTTP Range resume with a loopback fixture), signs, notarizes and staples the app and DMG, creates a signed Sparkle appcast and updates, commits verified sources, pushes main + tag and publishes a GitHub release. The DMG appears in `dist/` after publication. Install the app once by opening the DMG and dragging the app to Applications.

The watcher intentionally refuses unexpected repo/branch, uncommitted edits (except the matching initial watcher), stale local main, overwritten unmanaged files, non-increasing build/version, broken archive hashes and inconsistent release assets. A clean, tracked initial README is automatically backed up in `.curl-manager-release/backups/` and remains recoverable from Git history before the release replaces it. No manual rename or placeholder commit is required. Uncommitted edits are still protected and must be committed or stashed first.

## Future releases

```bash
./watch-updates.sh --watch
# Optional: run the release watcher as a login LaunchAgent.
./watch-updates.sh --install-agent
```

Drop the next `CURL_MANAGER_RELEASE_vX.Y.Z.zip` into `updates/`. After publication, use curl-manager → Check for Updates. Sparkle checks periodically and verifies the signed feed and update. Installation waits until active downloads finish. This is independent of the AirPunch app and its Sparkle signing identity.

Release ZIPs must be trusted: the watcher verifies their integrity but a manifest is not an independent code signature. A trusted local ZIP contains executable build code. Review unfamiliar releases before placing them in updates/.

Useful commands:

```bash
./watch-updates.sh --status
./watch-updates.sh --once --retry
./watch-updates.sh --clean-failed
./watch-updates.sh --uninstall-agent
```

A failed package and its build log are retained under `updates/` and `.curl-manager-release/jobs/`. Recovery never overwrites unrelated Git edits or already published assets.

## Using the app

Click **New transfer** (+), paste a command and choose the **Destination folder** by typing a path or using Browse. An explicit folder overrides the folder in -o (including absolute paths) but keeps the command filename. Leave the field empty to use the command destination or default working folder. The exact Save as path is visible before launch. The working directory remains independently configurable for relative input paths. The session group is the hostname plus first directory in the URL. Multiple commands with the same group appear together; each command launches an independent process. The app remains running when the window closes; reopen it from the Dock. Quitting stops active transfers. Current terminal-window downloads are not imported automatically.

Examples (replace the sample URLs):

```bash
curl -L -O 'https://example.org/assets/archive.zip'
curl -L -o 'archive 2.zip' 'https://example.org/assets/archive2.zip'
curl -L -C - -o 'archive 2.zip' 'https://example.org/assets/archive2.zip'
curl -L --retry 3 --limit-rate 10M -o dataset.tar.gz 'https://example.org/data/dataset.tar.gz'
```

A command can use quoted arguments and backslash-newline continuation. Relative output and input paths are interpreted in the selected working folder. If no -o is given, use the URL filename. The UI shows the actual destination before launch. It will not overwrite an existing regular file on initial start unless `-C -` is explicitly requested; use a different filename for a fresh transfer. Do not resume a file unless it belongs to the same unchanged resource and the server supports range requests. Restart from zero requires confirmation.

The 12 cURL meter fields show actual values from stderr. Output is read immediately from the process pipe and the live panel is visible by default. Verbose (-v) is enabled by default and can be switched off for each command. The process PID, time since last output, elapsed clock and on-disk bytes update during a connection or stall, independent of cURL meter parsing. If native speed is not yet available, the UI labels its filesystem throughput estimate as Disk rate, not network speed. On Disk is filesystem size. With unknown lengths the bar is indeterminate. In resumed downloads, the native meter represents the remaining range; the disk-size field shows accumulated bytes. The live terminal follows the newest records and can be collapsed per row. Verbose request details may be sensitive; they are retained in memory only.

## Scope

This release handles one HTTP(S) GET file per command, with commonly used cURL options for archive downloads. It supports -o, -O, -L, -C -, retry, speed limit, headers, cookies, referer, proxy and common connection options. It uses /usr/bin/curl even if the pasted command points at a Homebrew curl. It follows redirects, fails on HTTP errors, disables URL globbing and .curlrc, and forces the classic progress meter. The supported options are enumerated by the native parser. It does not run shell expressions, pipelines, arbitrary programs, multiple URLs per command, remote header filenames, upload/POST requests, --config, terminal-dependent prompts or curl's --parallel. The app can run multiple independent transfers concurrently instead.

History (destination, group, query-free source label, status, progress) is saved in a private local file at `~/Library/Application Support/curl-manager/history.json`; full commands, headers, cookies and raw output remain only in RAM (though cURL's process arguments are visible to local process inspection). Host/path metadata may itself be sensitive. After a full quit, re-paste the command with -C - to resume rather than using a saved secret URL. Stop/resume/restart buttons work while the app is open. Clear history does not delete any downloaded files.

No app-specific Apple passwords, download credentials, session history, or downloaded archives belong in the Git repo or public releases. Downloads should be placed outside this source repository.

## Development only (no publishing)

After source is extracted into an isolated development checkout, run:

```bash
app/scripts/build-release.sh --development --output "$HOME/Desktop/curl-manager-dev"
```

The development build is locally ad-hoc signed and not notarized; Sparkle is disabled in that build. The full release path includes Sparkle. The source package is not a prebuilt application.

For future release generation, bump `app/Version.xcconfig` marketing version and build number, update `app/RELEASE_NOTES.md`, then run `python3 app/scripts/package-update.py --output /path/to/releases`.


## Move & Resume (0.1.2)

Choose **Move & Resume** in a transfer row, select a destination folder (including external volumes), and confirm. The app pauses the cURL writer, copies and verifies partial bytes, retains the original on copy failure, switches the output path and resumes using HTTP Range. After verified copy and persisted new location the old copy is removed when safe. A remote server must support the same unchanged resource and ranges.

### One-time migration from versions 0.1.0 and 0.1.1

Build/publish 0.1.2 with the watcher while existing transfers continue. Once the release is published, run this command in the repository:

```bash
python3 app/scripts/migrate-active.py
```

Pick the portable folder and confirm. The helper reads the exact argv of this user's curl-manager child processes (not arbitrary terminal cURL processes), journals their commands in a private temporary file, pauses them, verifies the copied bytes, and queues resumption. It never overwrites an existing destination. Once it reports Migration ready, use **Check for Updates** in the old app. When 0.1.2 launches, it imports and resumes the transfers automatically and clears the handoff file after successful import. The selected folder becomes the default for future transfers. If the helper is interrupted, rerun the same command to continue; original data is preserved until a verified copy is published and journaled. If the portable volume is disconnected, reconnect it and retry the migration in the app. This bridge is not required for later Move & Resume actions. Temporary argv may contain credentials; the handoff is mode 0600 in Application Support, never included in source or logs. If macOS refuses process inspection, the helper stops without touching a transfer.

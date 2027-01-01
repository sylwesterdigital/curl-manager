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
cp ~/Downloads/CURL_MANAGER_RELEASE_v0.1.8.zip updates/
./watch-updates.sh --check-zip updates/CURL_MANAGER_RELEASE_v0.1.8.zip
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

Copy a curl command and press **Command-V** directly in the transfers window to open a prefilled creation dialog; or click **New transfer** (+) and paste the command. Review the command and choose the **Destination folder** by typing a path or using Browse. An explicit folder overrides the folder in -o (including absolute paths) but keeps the command filename. Leave the field empty to use the command destination or default working folder. The exact Save as path is visible before launch. The working directory remains independently configurable for relative input paths. The session group is the hostname plus first directory in the URL. Every command launches an independent process; the list is globally sorted across groups. The app remains running when the window closes; reopen it from the Dock. Quitting stops active transfers. Current terminal-window downloads are not imported automatically.

Examples (replace the sample URLs):

```bash
curl -L -O 'https://example.org/assets/archive.zip'
curl -L -o 'archive 2.zip' 'https://example.org/assets/archive2.zip'
curl -L -C - -o 'archive 2.zip' 'https://example.org/assets/archive2.zip'
curl -L --retry 3 --limit-rate 10M -o dataset.tar.gz 'https://example.org/data/dataset.tar.gz'
```

A command can use quoted arguments and backslash-newline continuation. Relative output and input paths are interpreted in the selected working folder. If no -o is given, use the URL filename. The UI shows the actual destination before launch. It will not overwrite an existing regular file on initial start unless `-C -` is explicitly requested; use a different filename for a fresh transfer. Do not resume a file unless it belongs to the same unchanged resource and the server supports range requests. Restart from zero requires confirmation.

Every transfer has a compact two-line row with a full-height tinted background showing progress, the file name, state, percentage, downloaded bytes, estimated total, speed, ETA and destination. Pause, Resume, Move & Resume, recovery and other actions are available in the three-dot menu. Paste only opens a draft; click Start to launch the transfer. Expand the details chevron for the 12 native cURL statistics and optional terminal output. Verbose output is opt-in. On resumed downloads, cURL reports the remaining request; overall file progress is estimated from the rounded transfer total plus the original byte offset and marked with ~. Unknown totals remain unknown. Logs remain in RAM.

### Search, sorting and compact mode

Use the search field (Command-F) to match filenames, paths, source/group metadata or status; the status picker filters All, Active, Paused, Finished or Failed. Sort by date added, progress, speed or natural filename order, and reverse the direction with the adjacent button. Unknown percentages and unmeasured or inactive speeds remain last in both directions. Choose **Compact** or Command-Shift-M to shrink the existing window into a resizable stack of 25-point progress strips with the same per-transfer menu. The expand icon or Command-Shift-M restores its previous full-size frame. Both layouts retain the same transfers and list settings. The appearance menu supports System, Light and Dark; sort, direction and appearance are saved for future launches. Search and status filters are kept only for the current session.

## Scope

This release handles one HTTP(S) GET file per command, with commonly used cURL options for archive downloads. It supports -o, -O, -L, -C -, retry, speed limit, headers, cookies, referer, proxy and common connection options. It uses /usr/bin/curl even if the pasted command points at a Homebrew curl. It follows redirects, fails on HTTP errors, disables URL globbing and .curlrc, and forces the classic progress meter. The supported options are enumerated by the native parser. It does not run shell expressions, pipelines, arbitrary programs, multiple URLs per command, remote header filenames, upload/POST requests, --config, terminal-dependent prompts or curl's --parallel. The app can run multiple independent transfers concurrently instead.

History (destination, group, query-free source label, status, progress) is stored in private local JSON at `~/Library/Application Support/curl-manager/history.json`. The full parsed command (including sensitive URL, cookies and headers, if any) is retained in macOS Keychain; raw logs remain in memory. Paused transfers created or recovered in 0.1.3 can resume after a full quit. Older rows without a saved command attempt automatic HTTPS source recovery, comparing every saved byte with a bounded response. The missing query string and credentials cannot be inferred; if automatic recovery fails, Reconnect lets the owner supply the original or renewed command. The partial file stays at its selected destination. Clear history removes only completed entries and does not delete downloaded files.

No app-specific Apple passwords, download credentials, session history, or downloaded archives belong in the Git repo or public releases. Downloads should be placed outside this source repository.

## Development only (no publishing)

After source is extracted into an isolated development checkout, run:

```bash
app/scripts/build-release.sh --development --output "$HOME/Desktop/curl-manager-dev"
```

The development build is locally ad-hoc signed and not notarized; Sparkle is disabled in that build. The full release path includes Sparkle. The source package is not a prebuilt application.

For future release generation, bump `app/Version.xcconfig` marketing version and build number, update `app/RELEASE_NOTES.md`, then run `python3 app/scripts/package-update.py --output /path/to/releases`.


## Move & Resume

Choose **Move & Resume** from the three-dot menu even on a legacy row whose original command was lost. Select the destination; the app journals the relocation and pauses the writer if needed. On the same mounted filesystem it uses an exclusive atomic rename with a recorded file identity. On different volumes, or when the filesystem cannot perform an exclusive rename, it copies and verifies all bytes, commits the new path, and releases the original copy when safe. Only then does it resume or try to recover the source automatically. If recovery cannot verify the saved URL and bytes, the download remains paused at the new location. The row menu also offers Move without resuming, Retry Move after an interrupted relocation, and Reconnect source. A recorded volume UUID and mounted-folder checks prevent a missing external drive from being silently replaced by an internal-drive path. Interrupted copies are replayed on launch; mismatched destination files are never overwritten.

### Upgrade from 0.1.2 and earlier with active downloads

Publish the new release with the watcher while downloads continue. Once published, run from the repository:

```bash
python3 app/scripts/migrate-active.py --stay
```

The helper saves exact arguments of active curl-manager child processes to a private temporary handoff, pauses them, and leaves all files in their existing destinations. Then choose **Check for Updates** in the old app. The updated app imports and resumes these transfers. A paused legacy row has no live process to inspect; the new app attempts automatic source verification after moving or resuming. Reconnect is a fallback only. For past versions whose active files still need to move, omit --stay to choose a new destination. Later updates can checkpoint the active commands saved in Keychain without this helper. If a server refuses Range requests or a signed URL expires, the partial file is retained; it cannot safely be completed until the source is available again.

# curl-manager 0.1.1

- New transfer dialog has a visible, editable Destination folder with a macOS folder browser, separate working directory and exact output-file preview. A chosen folder overrides the command's output directory, never its filename.
- Live cURL output is open by default, auto-following the latest records. Verbose mode is enabled by default and can be switched off per transfer.
- Pipe reads return promptly rather than waiting for a large block; progress lines are parsed without requiring a final newline and with verbose text appended.
- Transfer PID, elapsed time, last output age, filesystem size and fallback disk rate update while active, including when the server is stalled.
- Native integration tests now require live meter and verbose output while transfers are still in progress, and verify an explicit destination override.
- Watcher 1.2.1 automatically backs up a clean tracked initial README and retains it in Git history before installing the generated README. Local uncommitted changes remain protected.

Version 0.1.0 history files remain compatible. Full commands and verbose logs are not persisted.

# curl-manager 0.1.4

- Move & Resume no longer requires an original command before choosing a folder or moving the partial file. Move without resuming is also available.
- Automatic legacy recovery reconstructs a candidate HTTPS URL from the saved host/path and verifies every existing byte using a bounded Range response. Invalid, unauthorized, or mismatched sources never append bytes. Missing query parameters and credentials cannot be reconstructed; use Reconnect only when required.
- Store the verified source in Keychain before launching; retain an HTTP If-Range validator when available and check the resulting full size.
- Commit job metadata before launching a writer. The history path is authoritative even if a cached Keychain command has an older destination.
- Journal relocation intent before stopping/copying; replay interrupted copies without overwriting either file. Release the old file only after verification and committed destination.
- Verify destination folder/mount and recorded volume UUID before writing; do not recreate a missing external-volume folder on the laptop SSD.
- Native integration coverage: bounded byte-range verification, source mismatch without corrupting a partial, relocation without a command, interrupted-copy replay, existing concurrent downloads and update checkpoints.

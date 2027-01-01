# curl-manager 0.1.5

- Moving a file between directories on the same mounted filesystem uses an exclusive atomic rename, avoiding a full temporary duplicate, copy and checksum pass.
- Journal the source identity before rename and recover a committed rename if interrupted before updating transfer history.
- If the filesystem does not support the exclusive rename, or the target is on a different filesystem, fall back to a fully verified copy with fresh filesystem metadata.
- Report exact verification failures: source size/identity/mtime change, incomplete reads, destination size mismatch, SHA-256 mismatch, insufficient space or filesystem refusal.
- Preserve the existing destination on collision; original or renamed data is retained on failure.
- Added native tests for interrupted atomic rename, destination collision, and verified copy. Previous durable state and automatic legacy recovery remain unchanged.

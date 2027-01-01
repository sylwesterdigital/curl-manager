# curl-manager 0.1.2

- Move & Resume directly from an active transfer row. Pause the writer, copy and byte-verify partial data, switch destination and resume. Free the original space after verification.
- One-time migration helper for active 0.1.0/0.1.1 processes. Select a portable folder, migrate exact commands and partial files, then install the Sparkle update to resume automatically.
- Private handoff is consumed on launch; select Retry migration if the destination is unavailable. The target folder becomes the default for new jobs.
- Extended native tests cover live transfers, cross-folder Move & Resume, bridge import, and exact downloaded bytes.
- Release build uses distributable permissions for nested Sparkle binaries instead of inheriting the watcher's private umask. Older archives may still require a full Sparkle update.

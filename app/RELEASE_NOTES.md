# curl-manager 0.1.3

- Compact, always-visible transfer rows: file, progress, downloaded/total bytes, speed, ETA, destination and controls. Details and terminal output are optional.
- Paused rows always offer Resume and Move & Resume. A recovery dialog accepts the original command for older rows whose command was not retained; it does not replace the partial filename.
- Commands are stored in macOS Keychain, not history JSON; future paused transfers can resume after relaunch. Clear history preserves unfinished rows.
- Update checkpoint pauses and resumes active transfers through subsequent Sparkle updates. The one-time --stay helper preserves active downloads from 0.1.2 without moving their files.
- Native tests cover legacy recovery, retained commands, move and resume, and update checkpoint.

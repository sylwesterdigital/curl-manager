# curl-manager 0.1.6

- Copy a curl command and press Command-V directly in the transfers window. The existing creation dialog opens prefilled with the original command and current default working folder. Nothing launches without Start. Normal paste remains available in text editors, sheets and other windows.
- Compact two-line transfer rows use a full-height tinted progress fill behind the file details. Status and percentage remain prominent; unknown-length active transfers show an indeterminate spinner rather than a fake percentage.
- Pause, Resume, Move & Resume, Retry Move and source recovery are in the three-dot menu. The details chevron still expands native statistics and optional terminal output.
- Show actionable warnings in the compact row; preserve all existing diagnostics in details.
- Transfer filenames are percent-decoded for display only. Actual filenames and paths are unchanged.
- Native clipboard-classifier tests and offline UI wiring checks; durable command storage, verified relocation, and Sparkle update behavior are unchanged.

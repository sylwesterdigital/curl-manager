# curl-manager 0.1.7

- Global live search over displayed filenames, paths, source/group metadata and status, with case- and diacritic-insensitive matching. Combine search with All, Active, Paused, Finished and Failed filters.
- Reversible live sorting by date added, full-file progress, transfer speed and natural alphabetic filename order. Unknown progress or unmeasured/inactive speeds sort last in both directions. Numeric sort accounts for curl's abbreviated binary units and resumed byte offsets.
- Light, Dark and System appearance preferences apply to native controls, sheets and both windows.
- Open a separate resizable compact window with the toolbar button or Command-Shift-M. It shows the same filtered and sorted transfers as 25-point progress strips, with the same three-dot actions; the full dashboard can remain open or be closed.
- Command-F focuses the main search field. Pasting a curl command into either dashboard opens the existing creation sheet in the full window, without interfering with text-field paste.
- Sort, direction and appearance persist. Search text and status filters are shared in memory and reset on relaunch. Existing transfer state, migration and update behavior is unchanged.
- Native model tests for filtering, sorting, case/diacritic-insensitive search, unknown values and resumed metrics; offline UI wiring tests.

# Native sources

See the root README for release/bootstrap instructions. Open CurlManager.xcodeproj in Xcode, select the CurlManager scheme and an available Mac destination. The normal Debug target does not link Sparkle. The release script embeds, signs and configures the pinned official Sparkle framework.

- Core.swift: literal command lexer, supported curl options, URL and output derivation, meter parser.
- Store.swift: native concurrent Process lifecycle, partial files, Keychain-backed commands, in-memory stderr, private metadata history.
- Dashboard.swift: SwiftUI compact session rows, progress fields, actions, command entry.
- main.swift: AppKit application lifecycle, menus and optional Sparkle integration.
- NativeSmokeTest.swift: parser tests and loopback concurrent download/resume integration test.

The release watcher must validate and build the app before publishing.

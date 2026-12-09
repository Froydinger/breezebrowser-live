# Breeze Browser — agent rules (native 6.x)

**Breeze is a native macOS app** (Swift + AppKit + WKWebView), Apple Silicon only.
The Electron/Chromium build (2.x) is retired. All code lives in `native/`.

## Agent verification protocol — mandatory

- Before inspecting, editing, building, testing, committing, pushing, or releasing,
  every agent must read `AGENTS.md`, `CODEX.md`, and `CLAUDE.md` completely.
- Before each material step, re-check the relevant instructions in those files and
  verify that the planned action complies. If the files disagree, stop and tell the
  user before making that change or deployment.
- Preserve all uncommitted user work. Never expose any
  credential in commands, logs, patches, or messages.
- Every user-facing message in this project — progress updates, questions, warnings,
  and final responses — must begin with `✅`. A missing checkmark means the agent's
  process should be treated as unverified and brought back to these instructions.
- Never infer release permission from ordinary implementation work. Only run the full
  release pipeline when the user explicitly asks to push/run/ship it live or equivalent.

## "Push it live" / "Run it live" convention

When the user says **"push it live"**, **"run it live"**, **"ship it"**, or similar,
do the FULL release pipeline — not just `git push`. The complete steps:

1. **Bump version** in `native/build.sh` (`CFBundleVersion` + `CFBundleShortVersionString`).
2. **Add a What's New entry** to `ui/updates.html` (the `RELEASES` array, newest first;
   `major: true` for headline releases). This auto-opens after an update.
3. **Build** with the existing Breeze Cloud account configuration and `BREEZE_SIGNING_MODE=developer-id`, `BREEZE_SIGNING_IDENTITY="Developer ID Application: Jacob Freudinger (9228JV4RRX)"`.
   Run `native/notarize-release.sh dist/Breeze.app apple-notary-9228JV4RRX` with that identity to replace steps 4–6. It notarizes and staples the app before creating the updater ZIP, then signs, notarizes, staples and assesses the DMG. Publish only after every check succeeds.
4. **Create the auto-update ZIP** — `ditto -c -k --keepParent dist/Breeze.app dist/Breeze-X.Y.Z-arm64.zip`
5. **Generate the DMG background** — `cd native/dmg && swiftc makebg.swift -o /tmp/makebg && /tmp/makebg`
6. **Create the DMG** — `create-dmg --volname "Breeze" --background dmg/background.tiff --window-pos 240 120 --window-size 620 420 --icon-size 128 --icon "Breeze.app" 165 215 --app-drop-link 455 215 --hide-extension "Breeze.app" --no-internet-enable dist/Breeze-X.Y.Z-arm64.dmg dist/Breeze.app`
7. **Commit & push** — `git add -A && git commit -m "vX.Y.Z: ..." && git push origin native-swift-browser`
8. **Publish GitHub release as latest**:
   ```
   gh release create vX.Y.Z --repo Froydinger/breezebrowser-live \
     --target native-swift-browser --title "Breeze X.Y.Z — ..." \
     --latest --notes "..." \
     dist/Breeze-X.Y.Z-arm64.dmg dist/Breeze-X.Y.Z-arm64.zip
   ```
9. **Update the lander** (`Froydinger/breezebrowser`, `index.html`) so all three
   download links and schema `downloadUrl` target the new DMG, and bump
   `softwareVersion`. Commit and push the lander update. Always link the exact
   versioned asset (`Breeze-X.Y.Z-arm64.dmg`) — never `releases/latest/download`
   with `Breeze-arm64.dmg`; release assets are versioned and that URL 404s.

The lander repo is the only download page. This repo used to carry a
`site/index.html` fallback that nothing served; it was deleted in 5.5.7 after
sitting two major versions out of date (it still advertised 2.10.0 as
"Chromium-based" with a "private local AI") because each release only ever
refreshed its one download URL. Don't reintroduce a second copy.

Skip any step only if the user explicitly says so.

## Build & run

- **Build:** `cd native && ./build.sh` (uses `swiftc` directly, NOT SwiftPM)
- **Run:** `open native/dist/Breeze.app`
- **Test What's New:** `BREEZE_WHATSNEW_FROM=<old> open dist/Breeze.app`

## Native app and search

- `BrowserController.swift` owns the window, address bar, tabs, WebKit and PiP.
- `SearchProvider.swift` builds direct search URLs; Google is the default and the
  migration target for Spectra. ChatGPT is an optional website destination.
- `BreezeCloud.swift` handles optional account sign-in and selected browser
  sync categories. Keep the existing public project configuration and redirect
  URI; never add an AI client key, account secret, or legacy assistant build flags.
- `InternalPages.swift` bridges bundled local pages into the native app.
  `Store.swift` keeps browser state and preserves data during upgrades.
- The manual and automatic updater assets must point to the same release.
- Before release, verify fresh and upgrade profiles, Google and ChatGPT routing,
  settings and account sync, private browsing, restore, downloads, and WebKit
  video including fullscreen and PiP. Use a separate preview profile for QA.

## Invariants

- No perpetual CSS/timer animations on the main thread.
- Pages load at 100% zoom (`magnification = 1.0` reset in `didCommit`).
- Apple Silicon (arm64) only — no Rosetta.
- Direct releases use Apple Developer ID Application for team 9228JV4RRX, hardened runtime and notarization. Preserve the legacy "Breeze Signing" identity for old builds; do not recreate it.
- The updater accepts semantic `vX.Y.Z` releases with major ≥ 3 and a ZIP asset;
  the current product line is 6.x.
- Every release is marked GitHub latest; native 6.x is the only product.

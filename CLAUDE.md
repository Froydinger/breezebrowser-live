# Breeze Browser — build & release guide

**Breeze is now a native macOS app** (Swift + AppKit + WKWebView), Apple Silicon
only. As of **3.0**, the Electron/Chromium build is retired — the native app in
`native/` is the product. The native rewrite exists because Apple's WebKit gives
things Electron can't: FairPlay DRM video (Netflix), real system passkeys/
WebAuthn, lower RAM, and better battery.

The old Electron app (2.x) is **fully dead**: its source was deleted from the tree
(it survives in git history only) and there are no 2.x users left to support, so
native releases are now just normal GitHub "latest". Everything here is native.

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

## Native app layout (`native/`)

- **Build:** `swiftc` directly (NOT SwiftPM — `swift build` is broken in the
  standalone Command Line Tools: dyld can't load BuildServerProtocol.framework).
  No Xcode is required. `native/build.sh` compiles the Swift sources, bundles
  the internal pages, writes Info.plist and signs the app.
- Optional Breeze Cloud accounts use the existing public project configuration and
  callback URI. The account build key is `BREEZE_CLOUD_SUPABASE_ANON_KEY`.
  User sessions stay in Keychain. Do not add legacy assistant build flags.
- `BrowserController.swift` owns tabs, windows and WebKit media. `SearchProvider.swift`
  routes searches directly to the selected website. `BreezeCloud.swift` handles
  account sign-in and selected browser-data sync. No embedded assistant is shipped.
- Use a separate preview profile for fresh and upgrade QA; do not replace the
  installed daily-driver copy or test with private browsing data.

## Releasing a new native version (do it in this order)

The native updater finds releases by scanning for the newest native tag — **any
`vX.Y.Z` with major ≥ 3** (`Updater.nativeVersion`), currently the **6.x** line —
with a `.zip` asset (see `Updater.swift`). It does NOT read GitHub's "latest" flag,
so the release can (and now should) be marked latest normally.

1. Bump the version in **`native/build.sh`** (`CFBundleShortVersionString` +
   `CFBundleVersion`, e.g. 3.0.1 → 3.0.2).
2. **ALWAYS add a changelog entry** to `ui/updates.html` (the `RELEASES` array,
   newest first; `major: true` for headline releases). This is `breeze://updates`
   / Help → What's New, and it **auto-opens after an update**
   (`showWhatsNewIfUpdated` gates on `lastSeenVersion`;
   `BREEZE_WHATSNEW_FROM=<old> open dist/Breeze.app` forces it for testing).
3. Build with the existing Breeze Cloud account configuration and Developer ID
   signing. Use `native/notarize-release.sh` as documented in Code signing below
   to create the notarized app, updater ZIP, and DMG. Test the update path before
   making it latest. The ZIP is what auto-updater clients download.
4. Publish the release, tagged `vX.Y.Z`, **as GitHub latest**:
   ```
   gh release create vX.Y.Z --repo Froydinger/breezebrowser-live \
     --target native-swift-browser --title "Breeze X.Y.Z — …" --latest \
     --notes "…" dist/Breeze-X.Y.Z-arm64.dmg dist/Breeze-X.Y.Z-arm64.zip
   ```
   Electron 2.x is dead, so there's nothing to protect by pinning an old "latest" —
   native is the only product. See [[breeze-native-3.0-release.md]] in memory.
5. Update the **lander** (`Froydinger/breezebrowser` repo, `index.html`): point
   the 3 download links + schema `downloadUrl` at
   `releases/download/vX.Y.Z/Breeze-X.Y.Z-arm64.dmg` and bump `softwareVersion`.
   `gh repo clone Froydinger/breezebrowser /tmp/lander`, edit, commit, push.
   Always the exact versioned asset — never `releases/latest/download` with
   `Breeze-arm64.dmg`; release assets are versioned and that URL returns 404.

That lander is the only download page. This repo used to carry a
`site/index.html` fallback that nothing served — no Pages, no Netlify, no
workflow. It was deleted in 5.5.7 after sitting two major versions out of date
(still advertising 2.10.0 as "Chromium-based" with a "private local AI"),
because releases only ever refreshed its one download URL and never its copy.
Don't reintroduce a second copy.

### How auto-update works (`Updater.swift`)
On launch, every 4h, and via **Breeze → Check for Updates…**, it hits the GitHub
releases API, picks the newest native tag (**major ≥ 3**) that is
non-draft/non-prerelease and has a `.zip` asset, and if it's newer than the running
`CFBundleShortVersionString` (semantic compare, so 5.0.0 > 4.1.6)
it prompts, downloads the zip, `ditto -x`-unpacks it, strips quarantine, verifies
the code signature (`codesign --verify --deep --strict`), atomically swaps the app
bundle in place, and relaunches. **Verified end-to-end** (a 3.0.0 build pulled
3.0.1). First install is still manual — a freshly-installed version must already
contain this updater (3.0.1+) before it can self-update.

### Verify a release
```
gh release view vX.Y.Z --repo Froydinger/breezebrowser-live \
  --json isDraft,assets --jq '{draft:.isDraft, files:[.assets[].name]}'
gh api repos/Froydinger/breezebrowser-live/releases/latest --jq '.tag_name'  # should be vX.Y.Z
```
The release must include BOTH `Breeze-X.Y.Z-arm64.dmg` and `-arm64.zip`.

### DMG background (`native/dmg/makebg.swift`)
Emits a true **@2x retina TIFF** (`rep.size` 620×420, pixels 1240×840). A plain
PNG carries no point size → Finder paints it 1:1 → the art renders 2× too big and
clips. Regenerate: `cd native/dmg && swiftc makebg.swift -o /tmp/makebg && /tmp/makebg`.
The `.tiff`/`.png`/binary are gitignored; only `makebg.swift` is tracked.

## Code signing — CRITICAL

- Direct GitHub releases use `BREEZE_SIGNING_MODE=developer-id` and identity
  `Developer ID Application: Jacob Freudinger (9228JV4RRX)`.
- Embed the existing Breeze Cloud account configuration, then run `native/notarize-release.sh
  dist/Breeze.app apple-notary-9228JV4RRX` with that signing identity. This replaces
  the manual ZIP/DMG packaging above: Apple must accept the app, its ticket must
  be stapled before the ZIP is made, and the signed DMG must also be accepted,
  stapled and pass Gatekeeper. Never publish an unaccepted artifact.
- Authentication uses the approved Keychain profile alias only. Never retrieve,
  print or export its credentials. Keep the legacy Breeze Signing identity intact.
- Hardened runtime is enabled with minimal camera, microphone and location
  entitlements. No JIT or library validation exceptions are enabled.
- Website passkey support needs a separate organization-only Apple entitlement;
  do not advertise it on the current individual account.
- Apple Silicon (arm64) only. App Store work lives in the separate BREEZE MAC chat.

## Gotchas / invariants (native)

- **No perpetual CSS/timer animations**, no `setInterval` busy loops on the main
  thread — they spiked idle GPU/CPU in the Electron app; keep the rule. See
  [[breeze-no-perpetual-animations]].
- Pages always load at **100% zoom** — `magnification = 1.0` is reset in
  `didCommit` so a stray pinch/smart-zoom can't leave a site rendering oversized.
- Address fields truncate long URLs with an ellipsis (`usesSingleLineMode` +
  `.byTruncatingTail`), not a giant scrolling string.
- Internal `file://` pages talk to native via the `breezeInternal` bridge
  (`InternalPages.swift` JS + the `breezeMsg` handler in BrowserController). When
  adding a page capability, add the JS method AND the native `case`.
- Web Push (`PushManager.subscribe`) still won't work; local notifications +
  reminders do.

---

## Quick commands
- Native: `cd native && ./build.sh && open dist/Breeze.app`
- Regenerate DMG bg: `cd native/dmg && swiftc makebg.swift -o /tmp/makebg && /tmp/makebg`
- GitHub auth: `gh auth login`

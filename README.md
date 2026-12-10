# Breeze for Mac

Breeze is a free, lightweight Mac browser with no built-in AI and no usage telemetry. It uses Apple’s WebKit engine and runs on **Apple Silicon Macs with macOS 14 or later**. You don’t need a Breeze account to browse.

**No AI baked in. No telemetry. No phoning home for analytics.**

[Download Breeze 6.5.1 for Mac](https://github.com/Froydinger/breezebrowser-live/releases/download/v6.5.1/Breeze-6.5.1-arm64.dmg) · [All releases](https://github.com/Froydinger/breezebrowser-live/releases) · [Breeze website](https://breeze.froydinger.design/)

## What you get

- Built-in ad and tracker blocking.
- A sidebar with vertical tabs, tab groups, pinned sites, and bookmarks.
- Split view, picture-in-picture, and light and dark appearances.
- Google search by default, with a separate optional engine on Shift + Return. ChatGPT, Gemini, and Google AI Mode are optional web destinations, not built-in assistants. Third-party search results may include AI from the provider.

## What connects

Breeze for Mac doesn’t send its own crash reports. Apple’s system diagnostics are governed by your macOS settings.

- Breeze checks GitHub for updates shortly after launch and every four hours while open.
- Site icons may be fetched from DuckDuckGo or Google. Sites you visit and search providers receive ordinary web requests.
- Breeze Cloud is optional. Choose which categories to sync; they start off, and your password vault stays local. Cloud copies aren’t end-to-end encrypted.

[Read the Breeze privacy policy](https://breeze.froydinger.design/privacy.html).

## Other platforms and source

- [Android](https://breeze.froydinger.design/mobile/) is a separate beta with a different feature set.
- The Mac build uses Swift, AppKit, and WKWebView. See the [native Swift branch](https://github.com/Froydinger/breezebrowser-live/tree/native-swift-browser) for current source and build instructions. This default branch is not the current Mac build source.

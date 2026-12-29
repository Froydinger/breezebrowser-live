#!/bin/bash
# Build Breeze Native into a runnable .app. Uses swiftc directly (the SwiftPM
# `swift build` binary is broken in the standalone Command Line Tools — dyld
# can't load BuildServerProtocol.framework). Compiles every file in
# Sources/Breeze. Account sync is configured separately; there is no bundled
# AI runtime and no OpenAI key in the app.
set -e
cd "$(dirname "$0")"

# Variant support: build an isolated test app without touching the live install.
#   BREEZE_APP_NAME=BreezeTest BREEZE_BUNDLE_ID=com.jakefreudinger.breeze.native.test \
#   BREEZE_DIST=dist-test ./build.sh
# Defaults reproduce the shipping Breeze build exactly. Launch the test variant
# with its own data dir:  open -n dist-test/BreezeTest.app --args --profile BreezeTest
APP_NAME="${BREEZE_APP_NAME:-Breeze}"
BUNDLE_ID="${BREEZE_BUNDLE_ID:-com.jakefreudinger.breeze.native}"
AUTH_REDIRECT_URI="${BREEZE_CLOUD_REDIRECT_URI:-com.froydinger.breeze://auth-callback}"
AUTH_REDIRECT_SCHEME="${BREEZE_CLOUD_REDIRECT_SCHEME:-${AUTH_REDIRECT_URI%%:*}}"
OUT_DIR="${BREEZE_DIST:-dist}"
APP="$OUT_DIR/${APP_NAME}.app"
SDK="${BREEZE_SDK:-$(xcrun --show-sdk-path)}"
MODULE_CACHE="${BREEZE_MODULE_CACHE:-${TMPDIR:-/tmp}/breeze-swift-module-cache}"
# Explicit signing modes: keep local builds stable; opt in to Apple distribution.
SIGNING_MODE="${BREEZE_SIGNING_MODE:-local}"
SIGNING_ID="${BREEZE_SIGNING_IDENTITY:-Breeze Signing}"
SIGN_ARGS=()
case "$SIGNING_MODE" in
  local) ;;
  developer-id)
    case "$SIGNING_ID" in
      "Developer ID Application: "*" (9228JV4RRX)") ;;
      *) echo "Choose the approved Developer ID Application identity for team 9228JV4RRX." >&2; exit 1 ;;
    esac
    SIGN_ARGS=(--options runtime --timestamp --entitlements Breeze-DeveloperID.entitlements)
    ;;
  *) echo "Unknown Breeze signing mode." >&2; exit 1 ;;
esac
if ! security find-identity -v -p codesigning 2>/dev/null | grep -Fq "\"$SIGNING_ID\""; then
  echo "Required signing identity is unavailable. Unlock the signing keychain or finish the approved certificate setup." >&2
  exit 1
fi

mkdir -p "$MODULE_CACHE"

xml_escape() {
  printf '%s' "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' -e 's/"/\&quot;/g'
}

CLOUD_PLIST_KEYS="  <key>BreezeCloudRedirectURI</key><string>$(xml_escape "$AUTH_REDIRECT_URI")</string>
"
SUPABASE_ANON_KEY="${BREEZE_CLOUD_SUPABASE_ANON_KEY:-}"
if [[ -z "$SUPABASE_ANON_KEY" ]]; then
  for KEY_FILE in ".supabase-anon-key" "../.supabase-anon-key" "../../../BreezeMobile/.supabase-anon-key"; do
    if [[ -f "$KEY_FILE" ]]; then
      SUPABASE_ANON_KEY="$(<"$KEY_FILE")"
      SUPABASE_ANON_KEY="${SUPABASE_ANON_KEY//$'\n'/}"
      SUPABASE_ANON_KEY="${SUPABASE_ANON_KEY//$'\r'/}"
      break
    fi
  done
fi
if [[ -n "$SUPABASE_ANON_KEY" ]]; then
  if [[ ! "$SUPABASE_ANON_KEY" =~ ^[A-Za-z0-9._~-]+$ ]]; then
    echo "Invalid Breeze Cloud public key format" >&2
    exit 1
  fi
  CLOUD_PLIST_KEYS+="  <key>BreezeCloudSupabaseAnonKey</key><string>$(xml_escape "$SUPABASE_ANON_KEY")</string>
"
fi

rm -rf "$OUT_DIR"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

echo "Compiling… ($APP_NAME / $BUNDLE_ID)"
swiftc -O -whole-module-optimization Sources/Breeze/*.swift \
  -o "$APP/Contents/MacOS/$APP_NAME" \
  -target arm64-apple-macosx14.0 -sdk "$SDK" -module-cache-path "$MODULE_CACHE" \
  -framework Cocoa -framework WebKit -framework UserNotifications -framework AuthenticationServices -framework Security

# Bundle the app icon so breezeLogo() finds it via Bundle.main.image(forResource:"icon").
cp ../icon.png "$APP/Contents/Resources/icon.png" 2>/dev/null || true
cp Resources/BreezeDock.icns "$APP/Contents/Resources/BreezeDock.icns"
# Bundle the internal HTML pages (settings, updates, history, bookmarks, …).
mkdir -p "$APP/Contents/Resources/ui"
for page in settings updates history bookmarks downloads passwords onboarding reminders; do
  cp "../ui/$page.html" "$APP/Contents/Resources/ui/"
done
cp ../ui/icon.png ../ui/settings-breeze-mark.svg ../ui/page-theme.css "$APP/Contents/Resources/ui/"
cp Resources/BreezeDock.svg "$APP/Contents/Resources/ui/breeze-app-mark.svg"
cp ../ui/quick-start.mp4 ../ui/quick-start-poster.jpg ../ui/quick-start.vtt "$APP/Contents/Resources/ui/"
# Bundle Breeze-owned interface sounds. Notification variants live at the
# Resources root because UserNotifications resolves custom sounds there.
mkdir -p "$APP/Contents/Resources/Sounds"
cp Resources/Sounds/*.mp3 "$APP/Contents/Resources/Sounds/"
cp Resources/Sounds/BreezeNotification*.aiff "$APP/Contents/Resources/"
# Bundle the EasyList adblock rules
cp easylist.json "$APP/Contents/Resources/easylist.json" 2>/dev/null || true
cp "READ THIS FIRST.txt" "$OUT_DIR/READ THIS FIRST.txt" 2>/dev/null || true

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>$APP_NAME</string>
  <key>CFBundleDisplayName</key><string>$APP_NAME</string>
  <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
  <key>CFBundleVersion</key><string>6.5.10</string>
  <key>CFBundleShortVersionString</key><string>6.5.10</string>
  <key>CFBundleExecutable</key><string>$APP_NAME</string>
${CLOUD_PLIST_KEYS}  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleIconFile</key><string>BreezeDock</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSPrincipalClass</key><string>NSApplication</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>ASWebAuthenticationSessionWebBrowserSupportCapabilities</key>
  <dict>
    <key>IsSupported</key><true/>
    <key>EphemeralBrowserSessionIsSupported</key><true/>
    <key>CallbackURLMatchingIsSupported</key><true/>
  </dict>
  <!-- A browser has to be able to load the http sites its user asks for. Breeze
       still upgrades http to https on its own (see httpsUpgraded); this key only
       stops App Transport Security from hard-failing the pages that genuinely
       have no TLS - local/dev hosts, IP literals, http-only sites - which
       otherwise error out with "requires the use of a secure connection". Scoped
       to web content, so Breeze's own network calls stay ATS-protected. -->
  <key>NSAppTransportSecurity</key>
  <dict>
    <key>NSAllowsArbitraryLoadsInWebContent</key><true/>
  </dict>
  <key>NSCameraUsageDescription</key><string>Breeze needs camera access when a website you choose asks to use your camera.</string>
  <key>NSMicrophoneUsageDescription</key><string>Breeze needs microphone access when a website you choose asks to use your microphone.</string>
  <key>NSLocationWhenInUseUsageDescription</key><string>Breeze needs location access when a website you choose asks to use your location.</string>
  <key>NSLocationUsageDescription</key><string>Breeze needs location access when a website you choose asks to use your location.</string>
  <!-- The macOS Default web browser picker requires HTML and XHTML support
       in addition to HTTP and HTTPS. Keep both document types registered. -->
  <key>CFBundleDocumentTypes</key>
  <array>
    <dict>
      <key>CFBundleTypeName</key><string>HTML Document</string>
      <key>CFBundleTypeRole</key><string>Viewer</string>
      <key>LSHandlerRank</key><string>Alternate</string>
      <key>LSItemContentTypes</key><array><string>public.html</string><string>public.xhtml</string></array>
    </dict>
  </array>
  <key>CFBundleURLTypes</key>
  <array>
    <dict>
      <key>CFBundleURLName</key>
      <string>Breeze Web URLs</string>
      <key>CFBundleTypeRole</key>
      <string>Viewer</string>
      <key>LSHandlerRank</key>
      <string>Alternate</string>
      <key>CFBundleURLSchemes</key>
      <array>
        <string>http</string>
        <string>https</string>
      </array>
    </dict>
    <dict>
      <key>CFBundleURLName</key>
      <string>Breeze Internal Pages</string>
      <key>CFBundleTypeRole</key>
      <string>Viewer</string>
      <key>LSHandlerRank</key>
      <string>Owner</string>
      <key>CFBundleURLSchemes</key>
      <array>
        <string>breeze</string>
      </array>
    </dict>
    <dict>
      <key>CFBundleURLName</key>
      <string>Breeze Cloud Sign-in</string>
      <key>CFBundleTypeRole</key>
      <string>Viewer</string>
      <key>LSHandlerRank</key>
      <string>Owner</string>
      <key>CFBundleURLSchemes</key>
      <array>
        <string>$(xml_escape "$AUTH_REDIRECT_SCHEME")</string>
      </array>
    </dict>
  </array>
</dict></plist>
PLIST

# User-provided artwork often arrives with FinderInfo/MACL/provenance xattrs.
# Codesign rejects those inside a bundle, so strip them after all resources copy.
xattr -cr "$APP" 2>/dev/null || true

codesign --force --sign "$SIGNING_ID" "${SIGN_ARGS[@]}" "$APP" >/dev/null
echo "Signed with: $SIGNING_ID ($SIGNING_MODE)"
echo "Built: $APP"

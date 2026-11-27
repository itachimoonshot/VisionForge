# Installing the VisionForge App

The app is a client — it talks to a VisionForge backend. After installing, set
the **Backend URL** on the login screen to your server (LAN IP, NetBird/VPN IP,
or a hosted URL).

## Android — download & install (no account, no fee)

1. Go to the repo's **[Releases](../../releases)** page.
2. Download the latest **`app-release.apk`**.
3. Open it on your Android phone. When prompted, allow **"install from unknown
   sources"** for your browser/files app (one-time).
4. Open the app, set the **Backend URL**, and sign in.

> The APK is built automatically by GitHub Actions on each release (see
> [`.github/workflows/build-android.yml`](../.github/workflows/build-android.yml)) — no Android SDK or store account
> needed to produce or install it.

---

## iOS — install options

### A. AltStore / SideStore (recommended — free, auto-updating)

VisionForge publishes an official **AltStore Source** feed that is automatically
updated on every GitHub Release by [`.github/workflows/build-ios.yml`](../.github/workflows/build-ios.yml):

```text
https://raw.githubusercontent.com/dawarazhar11/VisionForge/master/altstore-source.json
```

#### Install with AltStore (free Apple ID, Mac or Windows)

1. Install **AltServer** on your Mac or Windows PC from [altstore.io](https://altstore.io) and install **AltStore** onto your iPhone.
2. Open **AltStore** on your iPhone → go to the **Sources** tab → tap **`+`** (top right).
3. Paste the VisionForge source URL above and tap **Add Source**.
4. Open **VisionForge** in AltStore and tap **FREE** to download and install.
5. Enable **Developer Mode** on iOS if prompted (*Settings → Privacy & Security → Developer Mode*) and trust your Apple ID profile (*Settings → General → VPN & Device Management*).

> Free Apple IDs require apps to refresh every 7 days. AltStore refreshes VisionForge automatically whenever your iPhone and computer are on the same Wi-Fi network.

#### Install with SideStore (no computer needed after setup)

**SideStore** uses the exact same `altstore-source.json` URL and refreshes apps
directly on your iPhone over WireGuard VPN without needing a PC/Mac on the same Wi-Fi.

1. Set up **SideStore** from [sidestore.io](https://sidestore.io).
2. Open **SideStore** → **Sources** → **`+`** → paste:
   ```text
   https://raw.githubusercontent.com/dawarazhar11/VisionForge/master/altstore-source.json
   ```
3. Install **VisionForge** from the added source.

#### Install with Sideloadly (direct IPA)

If you prefer manual sideloading without adding a source:

1. Download **`VisionForge-unsigned.ipa`** from the latest **[GitHub Release](../../releases)**.
2. Open **Sideloadly** on Mac or Windows, connect your iPhone, drag in the `.ipa`, sign in with your free Apple ID, and click **Start**.

---

### B. Build it yourself with Xcode (free, for developers)

For anyone with a Mac and Xcode who wants to build or debug locally using a
**free Apple ID**:

```bash
git clone https://github.com/dawarazhar11/VisionForge.git
cd VisionForge/flutter_app
flutter pub get
open ios/Runner.xcworkspace      # Xcode → Signing & Capabilities → select your team
flutter run --release            # installs on your connected iPhone
```

Free Apple ID builds expire after 7 days — re-run to refresh. **Full
step-by-step with troubleshooting: [IOS_TESTING.md](IOS_TESTING.md).**

---

### C. TestFlight (optional — paid Apple Developer Program, $99/yr)

For broad distribution without 7-day refreshes (up to 10,000 testers via a
simple TestFlight link):

- **Manual:** Archive in Xcode, upload to App Store Connect, and share a TestFlight link.
- **Automated via GitHub Actions:** Add the following repository secrets to enable signed `.ipa` generation (`VisionForge-signed.ipa`) and optional TestFlight upload in [`.github/workflows/build-ios.yml`](../.github/workflows/build-ios.yml):
  - Required for signed IPA: `IOS_CERTIFICATE_BASE64`, `IOS_CERTIFICATE_PASSWORD`, `IOS_PROVISIONING_PROFILE_BASE64`, `IOS_TEAM_ID`
  - Additional for automatic TestFlight upload: `ASC_KEY_ID`, `ASC_ISSUER_ID`, `ASC_KEY_BASE64`

---

## Maintainer Setup: Self-Hosted Mac Runner for iOS Releases

[`.github/workflows/build-ios.yml`](../.github/workflows/build-ios.yml) runs on
`[self-hosted, macOS]` by default so iOS builds are fast and do not consume
GitHub-hosted macOS minutes. (Manual runs via **Actions → Build iOS IPA → Run
workflow** also let you select `macos-latest` as a fallback.)

### One-time registration on your Mac

**Prerequisites:** Xcode (with command-line tools), Flutter (`flutter`),
CocoaPods (`pod`), and Python 3 (`python3`) installed on the Mac.

1. In GitHub, open **dawarazhar11/VisionForge → Settings → Actions → Runners → New self-hosted runner** and select **macOS (ARM64)**. Copy the registration token shown on that page.
2. Create a dedicated runner folder at `~/runner-visionforge` and configure it:

```bash
mkdir -p ~/runner-visionforge && cd ~/runner-visionforge

# Download the latest macOS ARM64 runner release (check version shown on the GitHub Runners page)
RUNNER_VERSION=$(curl -s https://api.github.com/repos/actions/runner/releases/latest | python3 -c "import sys,json; print(json.load(sys.stdin)['tag_name'].lstrip('v'))")
curl -o actions-runner-osx-arm64.tar.gz -L \
  "https://github.com/actions/runner/releases/download/v${RUNNER_VERSION}/actions-runner-osx-arm64-${RUNNER_VERSION}.tar.gz"
tar xzf actions-runner-osx-arm64.tar.gz
rm -f actions-runner-osx-arm64.tar.gz

# Register the runner to dawarazhar11/VisionForge
./config.sh \
  --url https://github.com/dawarazhar11/VisionForge \
  --token <PASTE_RUNNER_TOKEN> \
  --name mac-visionforge \
  --labels self-hosted,macOS

# Install and start as a background launchd service
./svc.sh install
./svc.sh start
./svc.sh status
```

3. Verify the runner appears as **Idle** under **Settings → Actions → Runners**.
4. Test with **Actions → Build iOS IPA → Run workflow** (runner: `self-hosted`), or publish a GitHub Release (e.g. `v1.0.0`) to automatically attach `VisionForge-unsigned.ipa` and update `altstore-source.json` on `master`.

---

## Quick Recommendation

- **Android (all users, free):** Download `app-release.apk` from [Releases](../../releases).
- **iOS (free, easy updates):** Add the `altstore-source.json` feed in **AltStore** or **SideStore**.
- **iOS (developers with a Mac):** Build locally with Xcode (`flutter run --release`).
- **iOS (non-technical external testers, zero sideload setup):** Distribute via **TestFlight** ($99/yr Apple Developer account).

# WeShare for iOS and macOS

Native client for the Home Fileshare server in this repository. One SwiftUI
code base builds for iPhone, iPad (iOS 17+) and Mac (macOS 14+).

```
apple/
  WeShare.xcodeproj   app project (single multiplatform target)
  WeShare/            app sources, Info.plist, entitlements, assets
  WeShareKit/         Swift package: API client, pinning, discovery, uploader, tests
```

## Build and run

1. Open `apple/WeShare.xcodeproj` in Xcode 16 or newer.
2. Select the `WeShare` target, Signing & Capabilities, and pick your team
   (the project does not commit a team ID). Change the bundle identifier if
   `com.weshare.client` collides with another app on your account.
3. Choose an iPhone, iPad or "My Mac" destination and run.

Command line equivalents:

```sh
cd apple/WeShareKit && swift test                       # unit tests
xcodebuild -project apple/WeShare.xcodeproj -scheme WeShare \
  -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=YES build
xcodebuild -project apple/WeShare.xcodeproj -scheme WeShare \
  -destination 'platform=macOS' CODE_SIGN_IDENTITY=- build
```

End-to-end test against a running server (any `data_root`, default admin):

```sh
WESHARE_TEST_URL=https://192.168.1.20:8443 WESHARE_TEST_USER=admin WESHARE_TEST_PASS=changeme \
  swift test --filter LiveServerTests
```

## First launch

1. Tap **Scan for servers** to list servers found with Bonjour
   (`_weshare._tcp`); the app does not scan automatically. You can also
   type `host:port`. The Windows PC needs UDP 5353 open for discovery
   (the admin app's **Open firewall** button adds it) and TCP 8443 for everything else.
2. The app fetches `/server-info` and shows the TLS certificate fingerprint.
   Compare it with the line in the admin app's Server Control log
   (`TLS certificate SHA-256 fingerprint: ...`; also printed by
   `weshare.exe --serve`) and tap **Trust & Continue**.
   From then on the app only talks to a server presenting that exact
   certificate; no profile has to be installed on the device.
3. Sign in. A refresh token is kept in the Keychain, so you stay signed in
   for `refresh_token_expire_days` (90 by default) without re-entering the password.

The bottom of this screen links to the Windows server app
(`weshare.exe`, <https://github.com/zhuyq79/weshare/tree/main/dist>) with a
Share button for sending the link to the PC.

On later launches the app opens on the same screen with your paired servers
listed at the top. It does not connect to any server until you tap one, so
nothing times out if the PC is off or you are on another network.

## What it does

- Browse shared folders as a grid (server-rendered thumbnails, HEIC included) or list.
- Preview photos (pinch to zoom) and play videos; swipe or use arrow keys between items.
- Save photos/videos to the Photos library; download other files to Files (iOS) or a chosen location (macOS).
- Upload from Photos (originals are sent, keeping HEIC/MOV and the original filename), from Files, or by dragging onto the window on macOS.
  Files larger than 4 MiB use the resumable multipart API with up to `max_parallel_parts` chunks in flight and a SHA-256 check on completion.
- New folder, rename, move, delete (when the grant allows writing).
- Overall progress bar at the bottom of the browser while anything is transferring: files uploaded out of the total, failures, estimated time left, and the percentage of a running download. Tap it for the Transfers sheet.
- Transfers sheet with the same summary, per-file progress, cancel and retry.
- Multiple servers can be paired; switch from the account menu.

## Info.plist / entitlements

| Key | Why |
|-----|-----|
| `NSBonjourServices` = `_weshare._tcp` | Required to browse the service type on iOS 14+ |
| `NSLocalNetworkUsageDescription` | Prompt text for local-network access |
| `NSPhotoLibraryUsageDescription` | Reading originals of picked photos |
| `NSPhotoLibraryAddUsageDescription` | Saving downloads to Photos |
| `NSAppTransportSecurity/NSAllowsLocalNetworking` | Servers configured with `use_https: false` |
| `com.apple.security.network.client`, `files.user-selected.read-write`, `personal-information.photos-library` | macOS sandbox |

## Not in v1

Automatic camera-roll backup, admin screens (users/grants), Live Photo
pairing when saving, streaming video without downloading first, share
extension and widgets. The server API already supports the first two
(`if_exists: skip` and `/files/stat` make backup idempotent; `/admin/*` is
documented in `docs/openapi.yaml`).

# Superdive Car (iOS & Apple CarPlay)

Native iOS and CarPlay companion app for [Superdive](../README.md). Talk in English, Estonian, or other languages from your iPhone or CarPlay display to steer your Mac's Superdive session or send prompts directly to a paired T3 Code server.

## Prerequisites

- macOS with Xcode 26.6 or later and an iOS 18.4+ Simulator runtime
- [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`)
- Optional: [Tailscale](https://tailscale.com) on both your Mac and iPhone so you can control your Mac and T3 Code from the road over cellular

## 1. Generate the Xcode Project

`SuperdiveCar.xcodeproj` is generated from [`project.yml`](project.yml) and links the parent repo's `SuperdiveCore` Swift package:

```sh
cd SuperdiveCar
xcodegen generate
open SuperdiveCar.xcodeproj
```

Re-run `xcodegen generate` whenever source files are added or removed under `SuperdiveCar/Sources` or `SuperdiveCar/Tests`.

## 2. Run in iOS Simulator + CarPlay Simulator

1. In Xcode, select the **SuperdiveCar** scheme and an iPhone Simulator (iOS 18.4 or later), then press **Run** (`⌘R`).
2. In the **Simulator** app menu bar, open the CarPlay display:
   **I/O → External Displays → CarPlay**
3. Superdive Car appears on the CarPlay home screen automatically because [`Resources/SuperdiveCar.entitlements`](Resources/SuperdiveCar.entitlements) includes `com.apple.developer.carplay-communication` and [`Resources/Info.plist`](Resources/Info.plist) registers `CPTemplateApplicationScene`.
4. To run unit tests from the command line:

```sh
xcodebuild test \
  -project SuperdiveCar/SuperdiveCar.xcodeproj \
  -scheme SuperdiveCar \
  -destination 'platform=iOS Simulator,name=iPhone 16 Pro'
```

## 3. Pair with Your Mac (Superdive Remote)

1. On your Mac, open **Superdive → Settings → CarPlay & iPhone Remote** and turn on **Allow CarPlay & iPhone remote control**.
2. Make sure your Mac and iPhone share either the same local Wi-Fi network or the same **Tailscale** tailnet (`100.x.y.z` / MagicDNS).
3. In **Superdive Car** on iPhone, scan the Mac pairing QR code (or open a `superdive://pair?...` link / paste the pairing URL).
4. Once paired, you can:
   - Issue Mac voice commands (for example `"open Safari"`, `"summarize this screen"`) from iPhone or CarPlay.
   - Check Mac status and decline a waiting review card hands-free (`"decline"`). Approving works only after you turn on **Allow approving review cards from the phone** in the Mac's settings, and only for the card the phone shows. In words, only `"approve"` or `"kinnita"` approves, not `"yes"` or `"go ahead"`. A payment, a card a coding agent asked for, and anything else that needs a click on the Mac needs a tap on the phone. A card that would show Superdive a hidden app is approved on the Mac.
   - What you say or type to a T3 Code thread goes to that thread, also while a card waits on the Mac.
   - Toggle spoken replies (`"turn off voice"`, `"hääl sisse"`) and adjust caption styling (`"yellow subtitles on black"`, `"suuremad subtiitrid"`) locally on the phone.

## 4. Pair Directly with T3 Code

You can pair directly with a T3 Code server without routing through your Mac app:

1. In T3 Code, open the pairing QR code or copy a `t3code://pair?...` / web pairing URL (`http://<host>:3773/pair#token=...`).
2. In **Superdive Car** on iPhone, scan the T3 Code QR code or paste the pairing link.
3. Say commands like `"list t3 threads"`, `"tell t3 code fix tests"`, or `"ütle t3 code'ile paranda testid"` to inspect and steer coding threads straight from the car.

## 5. Deploying to a Physical Car

Xcode's CarPlay Simulator works out of the box with the included entitlements file. To install **Superdive Car** on a physical iPhone and have it appear in a real vehicle's CarPlay head unit:

1. Sign in to the Apple Developer portal and submit a CarPlay entitlement request for your Apple Developer Team at <https://developer.apple.com/contact/request/carplay/>, requesting the **Communication** (`com.apple.developer.carplay-communication`) app category for bundle ID `com.haugas.superdive.car`.
2. After Apple approves the request, enable the **CarPlay Communication App** additional capability on your App ID in Certificates, Identifiers & Profiles and regenerate your provisioning profiles.
3. Select your Apple Developer Team under **Signing & Capabilities** for the `SuperdiveCar` target in Xcode and deploy to your iPhone.

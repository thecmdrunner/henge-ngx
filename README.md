<p align="center">
  <img src="docs/rove-start.png" width="760" alt="Rove on an iPad: an orange sun behind teal waves, the words Linux is ready, and a Start button">
</p>

<h1 align="center">Rove for iPad</h1>

<p align="center">One Linux on your iPad, running locally. No jailbreak, no remote desktop.</p>

This is the iPad app behind [Rove](https://github.com/thecmdrunner/rove), on the `rove` branch. It is a fork of
[hartlco's henge-ngx](https://github.com/hartlco/henge-ngx), which builds on [Leviidev's Henge](https://github.com/Leviidev/Henge).
They made the engine that runs Linux here. Their apps also run macOS; this one does not. For macOS, use theirs.

**There is no prebuilt app.** You need an Apple developer account and a Mac to build and sign it.

## What it does

- **One screen.** Install Linux, start it, shut it down. The sun rises as Linux starts, then opens onto the desktop.
- **Approve it once.** iPadOS lets an app run generated code only when a paired computer approves it. Rove pairs the iPad with
  itself, in three steps. [How that works](https://github.com/thecmdrunner/rove/blob/main/docs/without-the-mac.md).
- **Real touch, keyboard, mouse and trackpad**, sound, shared copied text, and a Shared folder in the Files app.
- **Developer mode**, in Settings, has the JIT method, engine options, memory figures and the log.

Install downloads [hartlco's Omarchy image](https://github.com/hartlco/henge-omarchy) (1.2 GB) and needs 10 GB free.
[Rove's own desktop](https://github.com/thecmdrunner/rove#set-it-up) is then set up inside it.

## Limits

- Linux pauses when you switch to another app. iPadOS allows nothing else.
- The app sets up its own local VPN to reach the iPad's debugging service. Only builds signed with a paid account can have it.
- macOS code remains in the engine and the restore library, unused. Most of `docs` describes the engine as Henge uses it.

## Building

Use Xcode 27 or later and `xcodegen`. The app takes StikJIT, on-device pairing, libslirp and glib from a built
[Husk](https://github.com/Leviidev/Husk) checkout. Set `HUSK` to its path.

First build Linux's display support, on an Apple silicon Mac with Docker and an arm64 Linux builder:

```sh
bash tools/arch/build.sh
```

Then prepare the dependencies and build:

```sh
ios/scripts/fetch_deps.sh
tools/build_ios_restore.sh
make ios-lib
cd ios
HENGE_TUNNEL=YES xcodegen generate
xcodebuild -project Henge.xcodeproj -scheme Henge -configuration Release -destination id=YOUR_IPAD \
    -allowProvisioningUpdates -allowProvisioningDeviceRegistration \
    DEVELOPMENT_TEAM=YOUR_TEAM HENGE_BUNDLE_IDENTIFIER=your.bundle.id \
    HENGE_ENTITLEMENTS=Henge/Henge.tunnel.entitlements build
```

`HENGE_TUNNEL=YES` and the tunnel entitlements add the local VPN. Leave both out for a free account.
See the [iOS build notes](ios/README.md) for signing.

`make test` tests the engine. The app's own checks are `make test-loopback-packet test-jit-advice test-tailscale-restore
test-arch-installer test-arch-resources test-arch-pointer test-omarchy-clipboard`.

## Licence

GPL-2.0-or-later. The app compiles in usbmuxd (GPLv2 or GPLv3) and code from Husk (GPL-2.0-or-later), so the shipped binary is a combined GPL work. It cannot go on the App Store. See [docs/licensing.md](docs/licensing.md).

The Schibsted Grotesk and Geist Mono fonts are under the SIL Open Font License. Their licences are in `ios/Henge/Fonts`.

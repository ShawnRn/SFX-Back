# SFX Back

[简体中文](README.md) · English

SFX Back is a macOS menu bar app that replaces sounds for screenshots, Finder operations, and the Trash with built-in original retro sounds or a pack you provide. You can also change the default macOS alert sound separately.

## Install and use

The current build targets **Apple silicon Macs** running **macOS 27.0 or later**. Local builds use Xcode 27.2.

Download the [v0.1.1 developer preview](https://github.com/ShawnRn/SFX-Back/releases/tag/v0.1.1). The download is ad-hoc signed and has not been notarized by Apple; macOS may refuse to run it. If so, we recommend building from source in Xcode.

1. Open `SFX-Back-0.1.1-arm64.dmg` and drag **SFX Back** to **Applications**.
2. Open the app and turn on **Automatic replacement (自动替换)** in **Overview (概览)**. No pack import is required. If you upgrade, any previously selected pack that is still accessible remains selected.
3. If macOS asks, allow system audio recording for SFX Back. Replacement continues in the menu bar after you close the window. You can stop it from Overview or the menu bar.
4. Expand **Supported events (支持的场景)** to see the mappings for your current pack. Use **Sound Library (音效库)** to preview files, set a system alert, or restore the previous alert.

SFX Back checks system audio recording permission when you start interface sound replacement or explicitly start audio diagnostics. Recognition runs in memory using Core Audio. The diagnostics panel displays audio levels and counts.

## Optional: Import your own sound pack

The [built-in retro pack](SFXBack/Resources/RetroSoundPack/PROVENANCE.md) is originally synthesized and does not contain Apple recordings. To use your own macOS Catalina sounds, copy the two directories below from a system volume you can access, then choose **Import (导入…)** and select the folder containing both. Keep the subdirectories and filenames inside `SystemSounds` so the built-in mappings can find them. Choose **Use built-in pack (使用内置包)** to switch back. Changes take effect the next time you enable automatic replacement.

| Source directory | Destination inside your sound pack |
| --- | --- |
| `/System/Library/Sounds/` | `Alerts/` |
| `/System/Library/Components/CoreAudio.component/Contents/SharedSupport/SystemSounds/` | `SystemSounds/` |

For the default alert alone, open an AIFF file in **Sound Library (音效库)** and choose **Set as system alert (设为系统提示音)**. See the [sound source inventory (Chinese)](SOUND-SOURCES.md) for the Catalina installer and other references.

## What it supports

| Event | Current support |
| --- | --- |
| Trash | Dragging items to the Trash and emptying it |
| Screenshots | The system screenshot sound |
| Finder and disks | The volume-mount cue. Paste, same-volume move, and undo used the same cue on the tested Mac |
| Siri | Start, short start, cancel, and confirmation samples. Sample matching has been tested. Live Siri audio routing remains to be verified |
| Default alert | Set a selected AIFF as the macOS alert and restore the previous alert at any time |

Unrecognized sounds continue to play. After an output device changes, the app lets native audio through until a compatible output is ready. If the system sound process is reclaimed, the audio line stalls or processing misses a playback deadline, the app releases and rebuilds the replacement automatically. Processing faults use progressively longer retry delays; if five consecutive retries fail, native audio is preserved and the app asks the user to enable replacement manually. **Advanced Tools (高级工具)** includes optional same-volume file-move playback and audio diagnostics. Rapid desktop operations and additional output devices are still being tested. See the [development plan (Chinese)](PLAN.md).

## Custom mappings

Add an optional `sfxback.json` at the root of a sound pack to override a default mapping or match another sound. Each entry uses a single reference source.

```json
{
  "version": 1,
  "replacements": [
    {
      "name": "Volume eject",
      "systemSample": "system/Volume Unmount.aif",
      "replacement": "Alerts/Funk.aiff"
    },
    {
      "name": "Media keys",
      "referenceSample": "User Samples/Modern Media Keys.aif",
      "replacement": "Alerts/Funk.aiff"
    }
  ]
}
```

`systemSample` is relative to the current system's Core Audio `SystemSounds` directory. `referenceSample` and `replacement` are relative to the sound pack root.

## Build and package

Open `SFXBack.xcodeproj` in Xcode, select the `SFXBack` scheme, and run it on **My Mac**. To keep a stable local signing identity, configure the Git-ignored `Config/Signing.local.xcconfig`.

Packaging uses the shell version of [create-dmg/create-dmg](https://github.com/create-dmg/create-dmg) and was verified with v1.3.0. The command builds an arm64 Release and writes the styled DMG to `dist/`.

```sh
brew install create-dmg
./scripts/package-dmg.sh
```

If your `create-dmg` command is the npm CLI, use `SFXBACK_CREATE_DMG` to point to the shell version. The script also accepts the path to an existing app bundle so you can package a previously signed build.

```sh
SFXBACK_CREATE_DMG=/path/to/create-dmg ./scripts/package-dmg.sh "/path/to/SFX Back.app"
```

The local DMG is a development build. For public distribution, sign with Developer ID and notarize your distribution with Apple. [Apple notarization documentation](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution)

## Regression tests

Run these commands from the repository root. The recognition suite uses a local Catalina pack, and the route recovery suite uses simulated devices.

```sh
test_dir="$(mktemp -d)"
xcrun swiftc -O -swift-version 6 \
  SFXBack/Diagnostics/InterfaceSoundRules.swift SFXBack/Diagnostics/InterfaceSoundRouter.swift \
  SFXBack/Diagnostics/InterfaceAudioPipeline.swift Tests/InterfaceAudioRegression.swift \
  -o "$test_dir/interface-audio-regression"
"$test_dir/interface-audio-regression" "LocalSoundPacks/Catalina 10.15.7 (19H15)"

xcrun swiftc -O -swift-version 6 SFXBack/Diagnostics/*.swift Tests/AudioRouteRecoveryRegression.swift \
  -o "$test_dir/route-recovery"
"$test_dir/route-recovery"
```

# Death Stranding Rumble

Unofficial runtime fixes for **Death Stranding Director’s Cut on macOS**.

## Features

- Restores controller rumble, with adjustable strength.
- Prevents idle screen dimming during cutscenes.
- Protects against startup profile resets caused by temporarily unavailable iCloud saves.
- Skips startup logos straight to the menu when an existing save is verified.

## Usage

Place `Death Stranding Rumble.app` beside the original `DeathStranding.app`, then open the launcher. If the game is elsewhere, select it when prompted.

Hold **Option** while double-clicking the launcher to open settings, then choose **Save & Launch**. Normal launching uses the saved settings automatically.

No installation scripts or developer tools are required.

## Compatibility

- Apple silicon: M1 or newer.
- Tested game version: **1.1.3**. Other builds are allowed; there is no version or executable-hash lock.
- Build target: **macOS 13.3+**, matching the game’s minimum. Older macOS versions have not been runtime-tested.
- Rumble tested with an Xbox Series controller over Bluetooth.

## Settings

The settings window and a commented XML plist share the same configuration:

```text
~/Library/Application Support/Death Stranding Rumble/Settings.plist
```

The file is created automatically and read on each launch. Restart the game after changing it manually.

| Setting | Default | Purpose |
| --- | --- | --- |
| `RumbleStrength` | `1.0` | Multiplier from `0.0` to `2.0`, applied alongside the game’s vibration setting. `1.0` preserves the default response. |
| `SkipIntros` | `true` | Skip startup logos to the menu. |
| `KeepDisplayAwake` | `true` | Prevent idle display dimming while playing. |
| `Experimental.ForceGenericRumble` | `false` | Apply rumble changes without game-specific checks when the targeted patch cannot be verified. May produce unintended vibration. |

Strength above 100% boosts weaker effects; output remains limited to the controller’s maximum intensity. Missing or invalid settings use defaults.

## How it works

The launcher starts the original executable with two bundled libraries through `DYLD_INSERT_LIBRARIES`. Changes affect process memory; the original game installation remains unchanged.

- **Core Haptics:** method swizzling at targeted game call sites corrects continuous-event base intensity, initializes patterns silently, and applies the tested intensity response curve and user multiplier. Experimental mode provides a broader fallback for unverified builds.
- **GameKit:** startup enumeration is withheld until the known save inventory and all returned payloads are validated. Cloud mutations remain blocked during recovery, with retries and explicit first-time-profile approval.
- **Startup:** a code- and vtable-checked splash-screen hook invokes the native logo-completion callback.
- **Display:** Apple’s `caffeinate` utility keeps the display awake for the game’s lifetime.

Unmatched private hooks are skipped without blocking game launch. The launcher exits after save validation. No persistent service or third-party runtime dependency is installed.

## Development

`build.py` compiles, packages, and locally signs the launcher using Apple’s command-line tools. `verify.py` runs isolated regression checks.

## Known limitations

- Very rare lingering vibration has been reported; the cause remains unresolved.
- No HDR calibration fix is included.
- Ad-hoc signed, not notarized; macOS may block downloaded copies on first opening.

# WukongDSX

WukongDSX adds short DualSense haptic pulses for Black Myth: Wukong gameplay
events. It consists of a UE4SS Lua mod and a small .NET bridge that sends
presets to DSX.

## Requirements

- Black Myth: Wukong on Windows
- RE-UE4SS installed for the game
- A DualSense connected to DSX over USB (Bluetooth haptics require DSX+)
- DSX v3 Beta 3 or later, with **Legacy Incoming UDP** enabled in
  **Settings > Networking > Mod system**
- .NET 8 runtime to run the bridge; .NET 8 SDK to build the mod package

The bridge uses DSX's documented Legacy UDP compatibility transport, not the
authenticated named-pipe transport. It sends only to `127.0.0.1`; Legacy UDP
is unauthenticated, so leave DSX's UDP address on loopback and enable it only
if you understand that tradeoff. DSX's named-pipe SDK is not directly
accessible from UE4SS Lua.

## Install

1. From the repository root, run `.\build-mod.ps1`. It publishes the bridge
   as a single-file executable and places it in `WukongDSX`.
2. Copy `WukongDSX` into
   `<Game>\b1\Binaries\Win64\ue4ss\Mods\`. Keep the included `queue` folder.
3. In DSX, enable Legacy Incoming UDP and **Let mods play haptics and rumble**.
   The controller must be selected in DSX.
4. Start DSX, then launch the game. UE4SS loads the mod through `enabled.txt`;
   the mod starts the bundled bridge automatically and it exits when the game
   closes. UE4SS reports startup issues in `UE4SS.log`; bridge output is in
   `WukongDSX\bridge.log`.

The bridge is built as a Windows GUI executable so its game auto-start does
not open an empty console window. To run it manually for troubleshooting and
capture its output, use
`dotnet run --project .\bridge\WukongDSX.Bridge.csproj -- "<path-to-mod>\queue" --log-file "<path-to-mod>\bridge.log"`.
Only one bridge instance may use a queue directory at a time.

The bridge reads DSX's local UDP port file when available and otherwise uses
port 6969. If DSX uses a different port, make sure
`%LOCALAPPDATA%\DSX\DSX_UDP_PortNumber.txt` contains that port.

## Event mapping

The mod watches the player's `Character:Jump`, montage play hooks, the player's
currently active montage (polled as a fallback for native animation calls),
health increases, and camera shakes with strong-impact names. Recognized events
are logged by UE4SS as `queued <action>` and by the bridge as
`Sent haptics preset: <action>`. Montage names are matched to common action
words. Damage feedback depends on the game playing a matching damage or
hit-reaction montage:

| Action | Montage-name hints |
| --- | --- |
| Healing/gourd use | `AM_Wukong_heyao_01`, `AM_wukong_heyao_01_continue`, `AM_Wukong_Heyao_02`, matching heal montage, or a rise in the player's health |
| Gourd pickup | Pickup/collect montage names containing `gourd` |
| Soul/spirit pickup | Pickup/collect montage names containing `soul` or `spirit` |
| Chest | `AM_wukong_open_chest_02/03`, or `_open` assets under `TreasureBox` (including `AM_open_coffin`) |
| Herb | `AM_Wukong_Caiji_slow_01`, `_02`, or `_02_jiu` |
| Other item pickup | `pickup`, `pick_up`, `collect`, `obtain`, `itemget`, `gather`, `loot` |
| Dodge | `dodge`, `evade`, `roll` |
| Taking damage | `hurt`, `hitreact`, `damage`, `behit`, `knockback` |
| Spell | `spell`, `immobil`, `cloudstep`, `plucks`, `transform` |
| Heavy-attack charge | Xuli `start_0/1/2/3` and loop montages; ComboC `q_start/q_loop` |
| Heavy attack/release | Xuli `attack_*`, ComboC `q_end`, `heavy`, `_z_`, `attack_4`, `comboc`, `specialend`, `smash`, `slam` |
| Staff spin | ComboA `z_*` |
| Light attack | ComboA `q1`-`q5` are individually identified; other asset names use `attack`, `combo`, `punch`, `strike`, `swing`, `slash`, or `kick` |
| Ground/impact shake | Camera-shake class names containing `ground`, `quake`, `tremor`, `stomp`, `impact`, `slam`, `explosion`, `shockwave`, or `crash` |
| Jump | Player `Character:Jump` |

Attack and camera-shake cues can occur in either regular gameplay or cutscenes.
The active player montage poll catches animation changes that bypass the Lua
play hooks. Camera shakes below 0.6 scale and unnamed/non-impact shakes are
ignored. These filters use animation and shake asset names, so unusual names
may need to be added after observing UE4SS logs.
Attack classification uses the montage's asset name, not its parent path, so
the `/Attack/` folder alone cannot cause a non-attack montage to be labeled as
a light attack.

Heavy charge has four numbered cues: stage 0 at charge start, then stages 1-3
as the charge loop remains active. Intermediate stages are separated by 0.9
seconds; explicitly named charge-stage montages take precedence. The release
montage uses the heavy-attack preset. ComboA light attacks q1-q5 each have a
distinct preset. ComboA z attacks use a staff-spin preset instead of heavy.
Health polling detects actual health restoration, including gourd healing when
the game does not play a recognized healing montage; it does not cue a gourd
used at full health when health does not rise.

The mod logs up to 250 unique animation names as `montage observed`. These
diagnostics help identify build-specific spell and Immobilize-break events;
the game's exact spell asset names have not yet been confirmed.

Game animation assets vary between game updates. If an action is not detected,
add a distinctive lowercase fragment from its montage name to the relevant
list in `WukongDSX\scripts\main.lua`. UE4SS hook availability and action
classification should be verified in game; this workspace does not contain
the game executable.

## Haptic mapping

In the default mode, the mod does **not** copy or analyze game audio. It
matches gameplay events to fixed DSX haptic presets. The waveform, frequency,
intensity, and duration are defined in `bridge/Program.cs`:

| Action | Waveform | Frequency | Intensity | Duration |
| --- | --- | ---: | ---: | ---: |
| Light attack | Sine | 100 Hz | 58/255 | 55 ms |
| Light attack q1 | Sine | 90 Hz | 38/255 | 45 ms |
| Light attack q2 | Sine | 105 Hz | 48/255 | 48 ms |
| Light attack q3 | Triangle | 115 Hz | 56/255 | 50 ms |
| Light attack q4 | Sine | 125 Hz | 64/255 | 55 ms |
| Light attack q5 | Triangle | 140 Hz | 74/255 | 60 ms |
| Heavy attack | White noise | 65 Hz | 128/255 | 115 ms |
| Heavy-charge stage 0 | Sine | 40 Hz | 20/255 | 50 ms |
| Heavy-charge stage 1 | Sine | 45 Hz | 28/255 | 70 ms |
| Heavy-charge stage 2 | Triangle | 58 Hz | 52/255 | 85 ms |
| Heavy-charge stage 3 | Triangle | 72 Hz | 82/255 | 100 ms |
| Staff spin | Triangle | 130 Hz | 60/255 | 75 ms |
| Dodge | Triangle | 95 Hz | 55/255 | 75 ms |
| Jump | Sine | 45 Hz | 38/255 | 60 ms |
| Spell | Triangle | 72 Hz | 96/255 | 145 ms |
| Attack within 15 seconds after Cloud Step | White noise | 78 Hz | 148/255 | 135 ms |
| Immobilized enemy break | White noise | 58 Hz | 170/255 | 175 ms |
| Healing | Triangle | 58 Hz | 72/255 | 120 ms |
| Other item pickup | Sine | 170 Hz | 52/255 | 70 ms |
| Gourd pickup | Triangle | 72 Hz | 64/255 | 90 ms |
| Soul/spirit pickup | Triangle | 105 Hz | 88/255 | 125 ms |
| Chest | White noise | 48 Hz | 132/255 | 180 ms |
| Herb | Sine | 195 Hz | 38/255 | 55 ms |
| Ground/impact shake | White noise | 42 Hz | 138/255 | 170 ms |
| Damage | White noise | 38 Hz | 175/255 | 190 ms |

The installed UE4SS log confirms the chest and herb montage names listed above.
The failed herb interaction `AM_Wukong_Caiji_slow_failed` is deliberately not
classified as a pickup. Pickup categories use the montage's name to choose a
distinct preset. No soul-specific pickup montage was present in that log, and
some pickups may not play a player montage, so the default event mode cannot
guarantee a pulse for every collected item.

## Sound and haptics

The bridge does not capture or route game audio. Haptics are sent only when a
gameplay event is detected, so dialogue, music, and ambient sounds do not
trigger vibrations. Gourd use, soul/spirit, chest, herb, and other item pickups
use different short presets. The pulses are presets rather than reproductions
of pickup sounds; detecting a pickup depends on the game playing a matching
animation.

Cloud Step follow-up attacks use a distinct pulse when a matching Cloud Step
montage was observed within the previous 15 seconds. This detects the attack
animation after casting, not whether the attack actually hit. Immobilize-break
feedback requires a matching montage name containing Immobilize/frozen and
break/shatter/crack; it is not based on a verified game buff event.

## Haptic intensity

DSX applies its own haptics strength limit and user settings.

To stop the bridge, press `Ctrl+C`. Haptic presets expire automatically after
their short duration.

To validate the bridge's DSX packet formats without a controller or DSX
running:

```powershell
dotnet run --project .\bridge\WukongDSX.Bridge.csproj -- --self-test
```

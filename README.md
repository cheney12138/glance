<p align="center">
  <img src="docs/assets/icon.png" alt="Glance logo" width="104" />
  <br>
  <img src="docs/assets/wordmark.png" alt="glance" width="240" />
</p>

<p align="center">
  A per-display macOS window switcher and replacement Dock.<br>
  Each screen gets its own switcher, and confirming focuses <strong>that specific window</strong> — not the whole app.
</p>

<p align="center">
  <a href="https://www.bilibili.com/video/BV1EZUDzjEhy">Watch Demo</a>
  &nbsp;·&nbsp;
  <a href="https://github.com/cheney12138/glance/releases">Releases</a>
  &nbsp;·&nbsp;
  <a href="https://github.com/cheney12138/glance/issues">Issues</a>
</p>

<p align="center">
  <img src="docs/assets/readme-hero.jpg" alt="Glance Liquid Glass window switcher with Chip Rail live preview" width="100%" />
</p>

## Install

With Homebrew:

```sh
brew trust cheney12138/tap
brew install --cask cheney12138/tap/glance
```

Without Homebrew: download the DMG from
[Releases](https://github.com/cheney12138/glance/releases), drag it into Applications,
then trust it once:

```sh
xattr -dr com.apple.quarantine "/Applications/Glance.app"
```

> **Why the extra step.** Glance is signed but not notarized, so macOS refuses to open it
> once. The command above clears that flag; if you prefer the UI, use
> **System Settings ▸ Privacy & Security ▸ Open Anyway**.
> After that Glance updates itself and never asks again.

Requires **macOS 14** or later · Apple Silicon and Intel · 100% local, native Swift.

## Highlights

### Per-Display Focus Isolation

Each display owns its own switcher, scoped strictly to the screen your pointer is on.
Selecting Chrome on Display A raises only that single window — secondary displays stay untouched.
Double-tap `⌥` to carry your pointer and keyboard focus across screens, or press `⌘⇧M` / `⌘⌥⇧M`
to send a single window or an entire app group to the other display.

<p align="center">
  <img src="docs/assets/readme-isolation.jpg" alt="Per-display focus isolation across dual monitors" width="100%" />
</p>

### Dual Preview Layouts & In-Panel Window Deck

Switch between **Card Row** (side-by-side cards with optical focus pull) and **Chip Rail**
(a single live preview paired with stacked window chips and 120Hz fluid aspect morphing),
or hit `` ⌘` `` for a window-only **2× focus** view on the current display.
Act on windows directly inside the panel with `⌘W`, `⌘M`, `⌘H`, `⌘Q`, and `⌘F` — the ring
stays open so you can tidy up without re-summoning.

<p align="center">
  <img src="docs/assets/readme-layouts.jpg" alt="Card Row optical focus and in-panel window commands" width="100%" />
</p>

### Optional Replacement Dock & Quick Settings

Enable Glance's Liquid Glass **Edge Dock** (`bottom`, `left`, or `right` · auto-hide or always-on)
for a phase-locked sliding preview tray, a 2×2 launch shelf with 3D page flip, and edge-peek
launch bounce. Adjust layout, hover haptics, and 7-stop live-preview FPS from the menu-bar
Quick Settings popover — or hide the menu-bar icon completely in Settings.

<p align="center">
  <img src="docs/assets/readme-dock.jpg" alt="Liquid Glass replacement Dock and menu-bar Quick Settings popover" width="100%" />
</p>

### Trackpad Gestures & Everyday Details

- **Multi-finger trackpad gestures** — 3-finger tap to summon and keep open, 3-finger double-tap to flip directly to your previous app, 4-finger tap for the unlaunched app ring, and 2-finger horizontal slide across the strip.
- **Windowless app policy** — choose how running apps with no visible windows behave (`Main Ring`, `Second Segment`, or `Hidden`), with optional sync to the Replacement Dock's `2×2` launch shelf.
- **Instant on entry** — thumbnails are pre-warmed in the background, and live preview streams run at your chosen frame rate (`0`–`30 fps`).
- **Visual craft** — adaptive dominant-color **Sheen** glow and compact **base-5 window tally** marks (`—` = 5, `•` = 1) under every icon.
- **Quiet cleanup** — automatically returns focus when an app closes its last visible window, and optionally auto-quits idle windowless viewers (Preview, QuickTime, TextEdit).

## Settings Panel

Glance separates quick daily toggles from deep configuration: flip **Keep Panel Open**, **Chip Rail / Card Row**, **Replacement Dock**, **Hover Haptics** (`Off` / `Light` / `Medium` / `Strong`), and **Live Preview FPS** (`0`–`30 fps`) from the menu-bar Quick Settings popover, or open the full **Settings** window to tune every rule across three tabs (`General` · `Shortcuts` · `About`). You can also hide the menu-bar icon completely — Glance stays reachable from Spotlight, Applications, or `?` inside the switcher, and automatically reappears if a required permission is missing.

<p align="center">
  <img src="docs/assets/readme-settings.jpg" alt="Glance Settings panel showing Apps & Panel, Windowless Apps three-mode policy, and Live Preview controls" width="100%" />
</p>

| Tab | Sections & Key Controls |
| :--- | :--- |
| **General** | **Appearance** (`Auto` / `Light` / `Dark`, Sheen glow, app spacing) · **Live Preview** (`Card Row` / `Chip Rail` layout, 7-stop `0`–`30 fps` stream rate) · **Apps & Panel** (launch at login, menu-bar icon toggle, switcher blacklist, minimized windows, **Windowless Apps** `Main Ring` / `Second Segment` / `Hidden` + optional Replacement Dock sync, auto-quit idle viewers, auto-return focus, keep panel open) · **Replacement Dock** (`bottom` / `left` / `right`, `Auto-Hide` vs `Always-On` with fullscreen auto-avoidance & event-driven window boundary reserve guard, icon size `36–96 pt`, preview scale `80–150%`, edge dwell `50–280 ms`, tray centering, attention micro-motion, one-click Restore Native Dock) · **Gestures** (3-finger tap, 3-finger double-tap, 4-finger tap, per-app gesture blacklist) · **Haptics** (hover toggle, 3 strength levels, optional per-device profiles for built-in vs external trackpads covering strength & tap sensitivity) · **Launch Ring** (Tab enters section, mutually exclusive whitelist/blacklist) · **Motion** (Reduce Motion readout, override toggle, summon fade-in) |
| **Shortcuts** | **Trigger** (rebindable trigger key, opt-in `⌘Tab` and `⌘\`` takeovers restored on quit, advance on open, slide from last app, `⌥⌥` display jump, scroll switching + speed `3–20 steps/s`, rebindable `⌘⇧M` / `⌘⌥⇧M` move-to-screen keys with configurable `0–100%` fill-screen threshold) · **Navigation** (`1`–`9` direct app pick, `` ` `` in-app window cycle) · **Window Actions** (`⌘W`, `⌘M`, `⌘H`, `⌘Q`, `⌘F`, and in-panel move-app-windows shortcut) |
| **About** | **Permissions** (live Accessibility & Screen Recording status badges) · **Diagnostics** (1-click **Copy JSON** / **Export…** sanitized dump with environment, frame stats, and hang/crash stack summaries — **no window titles, no usernames**) · **Help** (Shortcut Cheat Sheet and 3-step Onboarding Guide) |

## Performance & Memory Footprint

Glance is built in pure native Swift, AppKit, and CoreAnimation — no Electron, no WebView, and no background browser runtime.

| Process *(idle, Debug build)* | Phys Footprint | Peak | RSS | CPU |
| :--- | :--- | :--- | :--- | :--- |
| **`Glance`** (main process) | **~122 MB** | ~129 MB | ~200 MB | ~2.4% |
| **`Glance --multitouch-helper`** | **~3.0 MB** | ~3.0 MB | ~12.1 MB | 0.0% |

<sub>Measured locally on a **Debug build** while idle (panel hidden) with `live.previewTier = 15 fps`, Replacement Dock enabled (`autoHide`), `Chip Rail` layout, and 3-finger tap enabled. Main-process dirty breakdown: `MALLOC_SMALL` 52 MB, `CoreAnimation` 43 MB, `VM_ALLOCATE` 9.6 MB, `CG raster data` 5.4 MB, `__DATA` / `__DATA_DIRTY` ~5.0 MB, `MALLOC metadata` 1.4 MB, and **`IOSurface` 0 B dirty** (no active `SCStream`). Release builds are expected to be lighter but were not separately benchmarked here.</sub>

- **Zero idle video streams** — `SCStream` sessions stop as soon as the panel closes. In **Chip Rail**, only the active window displays a live preview; in **Card Row**, the active window runs at your chosen rate while background cards throttle down to **5 fps**.
- **Static `0 fps` mode** — drag **Live Preview** down to **`0 fps`** (7 stops: `0`, `5`, `10`, `15`, `20`, `25`, `30`) to disable `SCStream` entirely and render static snapshots for the lowest memory and energy draw.
- **Bounded LRU caches** — every image cache is capped and evicted least-recently-used: window snapshots **48 MB / 80 images** (`SCShareableContent` cached for 1 s), card images **64** (blur cache **48**), app icon `bundleCache` **96**, launch-ring icons **64**, and icon tint palettes **192**.
- **Lifecycle & memory-pressure reclamation** — quitting an app immediately clears its icon cache and debounces snapshot cleanup (`0.6 s`). System sleep/lock pauses background sweeps and trims snapshots (**24 MB / 32 images**). macOS memory pressure events trigger `.warning` hot-cache-preserving trims (snapshots **16 MB / 24 images**) and `.critical` full clears of rebuildable caches.
- **120Hz GPU rendering** — Chip Rail liquid aspect morphing and glass surfaces run on CoreAnimation's GPU Render-Server instead of triggering per-frame main-thread layout passes.

## Shortcuts

| Shortcut | Action |
| :--- | :--- |
| `⌥Tab` *(or opt-in `⌘Tab`)* | Summon switcher / next app (`⇧` reverses) |
| `←` / `→` | Jump to first / last app |
| `1`–`9` / `⇧1`–`⇧9` | Pick Nth app / pick Nth window of current app |
| `` ⌘` `` | Cycle windows of the active app on this display (2× view) |
| `↓` / `↑` | Enter / leave second segment (windowless apps + unlaunched app ring) |
| `⌘W` · `⌘M` · `⌘H` · `⌘Q` · `⌘F` | Close / minimize / hide / quit / fullscreen without dismissing |
| `⌥⌥` | Jump pointer and keyboard focus to the next display |
| `⌘⇧M` / `⌘⌥⇧M` | Send active window / all windows of active app to the next display |
| `?` or `/` | Open in-app shortcut cheat sheet (`Esc` cancels) |

## Updating

Glance updates itself: menu ▸ **Check for Updates…**, and once a day in the
background. Updates it installs are not quarantined, so the quarantine step above is a
one-time thing.

## Issues

[github.com/cheney12138/glance/issues](https://github.com/cheney12138/glance/issues)

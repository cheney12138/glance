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
- **Instant on entry** — thumbnails are pre-warmed in the background, and live preview streams run at your chosen frame rate (`0`–`30 fps`).
- **Visual craft** — adaptive dominant-color **Sheen** glow and compact **base-5 window tally** marks (`—` = 5, `•` = 1) under every icon.
- **Quiet cleanup** — automatically returns focus when an app closes its last visible window, and optionally auto-quits idle windowless viewers (Preview, QuickTime, TextEdit).

## Shortcuts

| Shortcut | Action |
| :--- | :--- |
| `⌥Tab` *(or opt-in `⌘Tab`)* | Summon switcher / next app (`⇧` reverses) |
| `←` / `→` | Jump to first / last app |
| `1`–`9` / `⇧1`–`⇧9` | Pick Nth app / pick Nth window of current app |
| `` ⌘` `` | Cycle windows of the active app on this display (2× view) |
| `↓` / `↑` | Enter / leave unlaunched app ring |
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

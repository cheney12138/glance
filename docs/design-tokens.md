# Glance 1:1 Design Token Specification

> **Source of Truth**: Extracted directly from Glance's native Swift sources (`Sources/Glance/` & `Packages/GlanceCore/`), synchronized through **v1.3.5.2**.
> - **Machine-readable JSON**: [design-tokens.json](design-tokens.json)
> - **CSS Custom Properties (Aqua Light + DarkAqua Dark)**: [design-tokens.css](design-tokens.css)
> - **Interactive 1:1 Visual Specimen Workbench**: [design-tokens-specimen.html](design-tokens-specimen.html) (open locally in a browser to switch Light/DarkAqua, hover any token to inspect Swift source, click Switcher/Dock/Stage/QuickSettings live, or append `?poster=1` / `?theme=dark`)
>
> **Rendering Scale Rule**: When rendering mockups, editorial shots, or video compositions at any canvas scale factor `S`, every element within the same composition **must** share the exact same `S` — never independently upscale preview cards or downscale the ring.

![Glance Design Tokens Visual Specimen](assets/design-tokens-specimen.jpg)

---

## 1. Switcher Ring & Preview Tray (`PanelMetrics` @ `fixedScale = 1.2`)

| Token / Element | Source | Value (`@1.2`) | Invariant / Notes |
| :--- | :--- | :--- | :--- |
| `art.fill` (icon optical fill compensation) | `AppIconProvider.swift` | **`1.242`** (`1 / 0.805`) | macOS 256px squircle artwork occupies ~80.5% of the icon canvas; multiply logical icon size by `art.fill` across Switcher, Dock, 2×2 folder, and peek chips |
| `icon` (logical cell side) | `PanelTokens.swift` | `105.6 pt` (`88 × 1.2`) | `1.00 × icon` |
| `iconScale` (selected magnification) | `PanelTokens.swift` | `1.14` | Single-side overflow `7.39 pt` |
| `iconClearance` (breathing gap) | `PanelTokens.swift` | Default `15.6 pt` (`13 × 1.2`), range `4…28 pt` base | `iconGap = iconClearance + selectionOverflow` (`23.0 pt` default) |
| `pitch` (center-to-center step) | `PanelTokens.swift` | `128.6 pt` (`icon + iconGap`) | Single source for layout, hit-testing, and puck travel |
| `rowPadX` / `rowPadY` | `PanelTokens.swift` | `31.2 pt` / `26.4 pt` | Ring total height = `rowPadY * 2 + icon = 158.4 pt` |
| `rPanel` (ring outer radius) | `PanelTokens.swift` | `40.8 pt` (`34 × 1.2`, `.continuous`) | Concentric with `rPuck` |
| `Puck` dimensions | `PanelTokens.swift` | **`105.6 × 132.0 pt`** (`icon × (icon + 26.4)`) | Tall vertical capsule (`1.25 : 1`), never square |
| `rPuck` (puck radius) | `PanelTokens.swift` | `28.8 pt` (`24 × 1.2`, `.continuous`) | — |
| `iconLift` (selected vertical lift) | `PanelTokens.swift` | `9.6 pt` (`8 × 1.2`) | — |
| `WindowTally` (base-5 window marks) | `PanelTokens.swift`, `WindowTally.swift` | Dot `4.8 pt`, gap `3.6 pt`, 5-window dash `12.0 × 2.88 pt`, bottom offset `dotBottom = 8.4 pt`, selected lift `2.2 pt` | `— = 5`, `• = 1` (e.g. 7 windows = `— • •`); sits inside puck belly above bottom edge |
| Tray outer glass shell | `PreviewPanelView.swift` | **None** | Cards and chips float directly over desktop with dual-layer elevation shadows |
| `shotH` (preview card height) | `PanelTokens.swift` | **`146.4 pt`** (`122 × 1.2`) | `0.924 × ringH` |
| Preview card width (`16:10`) | `PanelTokens.swift` | Standard `234.2 pt` (clamped `[115.2, 316.8]`); solo `soloWiden = 1.35` → **`316.2 pt`** | Adaptive by real window aspect ratio |
| `rThumb` (preview card radius) | `PanelTokens.swift` | `12.0 pt` (`10 × 1.2`, `.continuous`) | No outer glass border |
| `trayRingGap` (chip bottom → ring top) | `PanelTokens.swift` | **`15.0 pt`** (fixed) | Tight optical coupling (`0.095 × ringH`) |
| Solo window chip capsule | `PanelTokens.swift` | Height `28.8 pt`, gap `7.2 pt`, `Capsule`, icon `18 pt`, font `14.4 pt`, status dot `7.2 pt` | Centered beneath solo card |
| `WindowLayout.row` (Card Row) | `PreviewPanelView.swift` | Horizontal cards (`thumbGap = 16.8 pt`), non-selected cards dimmed/frosted, `160 ms` optical focus switch | Only active window runs high-FPS stream; background throttles to `5 fps` |
| `ChipRailList` (Chip Rail) | `PanelTokens.swift` | Multi-window only; gap `16.8 pt`, width **`196.8 pt`**, row **`196.8 × 28.8 pt`**, row gap `7.2 pt` (`step = 36 pt`) | No blue outer outline; selected uses `scale 0.964→1.0` + soft shadow + accent dot |
| `` ⌘` `` window-only zoom | `PanelTokens.swift` | `trayZoom = 2.0` → `shotH = 292.8 pt`, `16:10` card `468.5 × 292.8 pt`, rail `393.6 pt` | Active only when ring is hidden |

---

## 2. Replacement Dock, Trash, Context Bubble Menu & File Drop (`DockMetrics`)

Default strip scale: `56 pt / 88 pt ≈ 0.636` (`DockIconSizePolicy`: **`20…96 pt`**, default `56 pt`); preview tray scale independent (`80…150%`, default `120%`).

| Token / Element | Source | Value (at `56 pt` default) | Small-Size / Constraint Rules |
| :--- | :--- | :--- | :--- |
| Icon size range | `DockIconSizePolicy.swift` | **`20…96 pt`** (default `56 pt`, `baseIconSize = 88 pt`) | Scales down automatically when exceeding 88% width (bottom) or 82% height (side) |
| Strip thickness (`crossThickness`) | `DockMetrics.swift` | **`84.0 pt`** (`56 + 14.0 × 2`), `rPanel = 21.6 pt` | Clamped floors for small sizes: `rowPadX ≥ 10 pt`, `rowPadY ≥ 8 pt`, `rPanel ≥ 11 pt`, `rPuck ≥ 7.5 pt` |
| `pitch` / `iconGap` | `DockMetrics.swift` | `pitch ≈ 68.2 pt` (`iconGap ≈ 12.2 pt`, `iconClearance ≥ 5 pt`) | `iconScale = 1.14`, `iconLift ≥ 3 pt` |
| `WindowTally` (Dock small-size adaptation) | `DockMetrics.swift` | `dot = max(4×s, 3.0)` (`≥ 2.4` when `icon < 32`), `dotGap ≥ 1.1`, `dashHeight = 0.6×dot`, `dotBottom ≥ 3.4` | Keeps base-5 readability down to `20 pt` icon size |
| `DockPuck` | `DockStripView.swift`, `DockMetrics.swift` | Side: **`70 × 56 pt`** · Bottom: **`56 × 70 pt`** (`puckHeight = icon + max(22×s, 9.0)`) | Anchored flush to screen edge |
| `2×2` launch folder button | `DockMetrics.swift` | **`50.4 pt`** (`icon × 0.90`), radius `0.225 × icon`, divider `0.5 × (icon × 0.56)` | Optical parity with neighboring app icons |
| 3D segment flip (`DockSegmentFlipEffect`) | `DockStripView.swift` | `0° → 88°` (Y-axis on side / X-axis on bottom), `perspective = 0.35`, `scale 1 → 0.96` | Outer Liquid Glass shell remains static |
| **Trash tile (Option C bare glyph)** | `DockMetrics.swift`, `DockStripView.swift` | Vertical slot `0.82 × 0.72 × icon`, bottom slot `0.76 × 0.76 × icon`; corner radius `0.28 × shortSide`; vector `24×24` `DockTrashGlyph` (`side = clamp(0.57×shortSide, 17…32)`, or `0.72×shortSide` when `<24`) | Idle: zero background box; hover: soft tint + `scale 1.07` + lid tilt; drop: `scale 1.10` + accent border (`1.5 pt`, `0.70` alpha); external volumes switch to blue Eject symbol |
| **App Context Bubble Menu** | `DockContextMenuLayout.swift`, `DockContextMenuView.swift`, `DockController+ContextMenu.swift` | Container `RingGlassSurface`, `r = 14 pt`, `rowR = 7 pt`, width `204…264 pt`, `padX/Y = 6 pt`, `headerHeight = 24 pt` (`11 pt semibold`), `rowHeight = 28 pt` (`13 pt`), `rowGap = 2 pt`, `separatorHeight = 9 pt`, `stripGap = 10 pt`, `shadowPad = 36 pt` | Bubble expand spring: `scale 0.24 → 1.0` + `8 pt` anchor offset, `.spring(response: 0.30, dampingFraction: 0.68)` (`0.14 s` reduced motion); holding `⌥` swaps to cross-display / force-quit alternates with `⌥` pill badge |
| **File Drop onto App Icon** | `DockStripView.swift` | No hard blue box; icon lifts `1.15 × iconLift`, scales `min(iconScale × 1.05, 1.16)`, emits soft icon-tint optical glow behind icon (`opacity 0.42`, `blur max(8, 0.18 × icon)`, `0.92 × icon` squircle) | Driven by `PanelMotion.select`; hovering `2×2` button spring-loads into unlaunched apps |
| Floating preview tray | `DockMetrics.swift`, `DockTraySlideGeometry.swift` | Gap from strip **`14 pt`**, no outer glass shell; side chip width `clamp(cardW, 68×trayScale, 264×trayScale)` flush to strip edge | Single-window & multi-window share unified top-card + bottom-chip vertical stack on side edges |
| Edge-peek launch chip (`DockPeekIconView`) | `DockPeekChipView.swift`, `DockAttentionState.swift` | **Zero glass container** — bare icon (`54…60 pt`) + drop shadow `black(0.24, r=10, y=4)`; inward hop `14 pt` normal to screen edge, period `1.08 s` (`0.56 s` main hop + `0.24 s` rebound + `0.28 s` rest) + dual icon-tint ripples (`0.94 → 1.50`) | Never bounce vertically on left/right edges |

---

## 3. Stage Workbench & Enhanced App Exposé (`StageMetrics` & `StageColors`)

| Token / Element | Source | Value | Notes |
| :--- | :--- | :--- | :--- |
| Concentric corner radii (4 pt grid) | `StageMetrics.swift` | `topBarRadius = 14`, `topBarItemRadius = 8`, `controlRadius = 8`, `keycapRadius = 5`, `canvasRadius = 20`, `canvasInnerRadius = 12`, `slotRadius = 12`, `poolTrayRadius = 20`, `poolCardRadius = 10`, `toastRadius = 16`, `pillRadius = 999` | Outer radius − padding = inner radius |
| Layout & spacing | `StageMetrics.swift` | `screenEdgeMargin = 24 pt`, `stackSpacing = 12 pt`, `canvasBezelPadding = 8 pt`, `poolCard = 152 × 92 pt`, `poolCardSpacing = 8 pt`, `poolTrayPad = 12 × 10 pt` | Canvas target: `86%` width × `72%` height (min `480 × 280 pt`, `verticalChromeReserve = 264 pt`) |
| Split divider handle | `StageMetrics.swift` | Hit band `18 pt`; pill thickness `4 pt` (idle) → `5 pt` (active); length `34` (idle) → `42` (hover) → `50 pt` (drag) | `StageTemplateMiniGlyph`: `18 × 12 pt` |
| Desktop tile gap presets | `StageTypes.swift`, `StageMetrics.swift` | `.none = 0 pt` · `.cozy = 6 pt` · `.spacious = 10 pt` | Preview canvas maps real gap proportionally (`4…12 pt` clamped) |
| Stage Glass surfaces | `StageMetrics.swift` | Live bars/trays: `StageGlassSurface` (`.glassEffect(.regular)` on macOS 26+ / `.hudWindow` fallback) + `glassFillTop/Bottom` (light `white 0.64→0.52`, dark `slate 30@0.66→20@0.58`) + dedicated `StageColors.glassBorder` (`0.5 pt`, light `black 0.09` / dark `white 0.08`, zero dark live lip). Canvas frame: pure-GPU `StageFrostedFrameBackdrop` (`useLiveGlass: false`, dark `slate 26@0.78→18@0.72`, `0.65 pt` border) | Eliminates 4K overdraw and multi-layer dark-mode white wireframes (`slotCardBorder` dark `white 0.06`, `poolCardBorder` dark `white 0.07`) |
| Backdrop veil | `StageMetrics.swift` | Light radial `#EAEFF4@0.74 → #DAE0EA@0.85`; Dark `#101218@0.72 → #0A0C11@0.85` | Per-display scoped; secondary displays stay untouched |
| Stage semantic accents | `StageMetrics.swift` | Limit warning amber `#FF9F0A`, multi-select merge cyan `#32ADE6` | System accent blue `#007AFF` / `#0A84FF` for primary selection |
| Liquid sliding pill (`StageLiquidSlidingPill`) | `StageMetrics.swift` | `PreferenceKey`-driven single instance; neutral Liquid Glass puck (`liquidPillTop/Bottom`: light `white 0.92→0.78` / dark `white 0.15→0.09`, `0.6 pt` border `ink 0.09 / white 0.10`, volume-conserving stretch + top specular pulse) | Keeps template / gap / filter pills calm and native; reserves solid Accent Blue strictly for primary CTA (`Apply ⌘↩`) and selected canvas slot |
| Stage motion curves | `StageMetrics.swift` | `liquidMorphSpring = .spring(response: 0.34, dampingFraction: 0.78)`; `entranceMorphAnimation` (pure Z-depth pop, `response: 0.34, dampingFraction: 0.88`, `12 ms` stagger up to 6 slots); `hoverAnimation = .spring(0.18, 1.0)`; `depthExitAnimation = easeOut 0.14 s`; `quickFade = easeOut 0.16 s` | Top bar, canvas frame, and pool tray stay anchored; only center glyphs/windows emerge on Z-axis |
| App Exposé grid | `StageAppExposeView.swift` | Grid gap `20 pt` (`≤4` windows) / `16 pt` (`>4` windows), top bar `StageGlassSurface(r = 14)` with scope segmented pill & action cluster | Includes minimized windows, 1-click tile / fill-all / focus / close / move-to-display |

---

## 4. Menu-Bar Quick Settings Popover (`QuickSettingsPopover.swift`)

| Token / Element | Value |
| :--- | :--- |
| Popover width / radius / outer pad / section gap | `246 pt` / `16 pt` / `10 pt` / `6 pt` |
| Brand header | `20 × 20 pt` 16-bit downsampled koala icon + `12.5 pt semibold` title + `10 pt` version capsule |
| Top `3×1` toggle grid | Card radius `10 pt`, circular badge `24 pt` (`11 pt` SF Symbol), label `11 pt` |
| Hover haptics 4-stop pill | Segment `22 × 20 pt`, outer track `r = 7 pt`, active thumb `r = 5 pt` |
| Live preview FPS slider | Track `16 pt`, knob `12 pt`, 7 discrete stops (`0, 5, 10, 15, 20, 25, 30 fps`) with `2.5 pt` ticks |
| Bottom `1×4` utility bar | Cheat Sheet · Settings · Updates · Quit (`0.5 pt` hairline separator, red hover on Quit) |
| Surface material | `.glassEffect(.clear)` + light `white(0.72 → 0.58)` / dark `slate(32@0.72 → 20@0.64)` with `PopoverRevealGate` VSync gating |

---

## 5. Glass Surfaces, Palette & Core Motion Physics

| Token | Source | Specification |
| :--- | :--- | :--- |
| `RingGlassSurface` | `PanelTokens.swift` | Light: `white(0.30 → 0.16)`, top lip `white(0.82)`, border `black(0.09) 0.75 pt`, contact shadow `black(0.14, r=1.8, y=1)`, lift shadow `black(0.12, r=14, y=6)`. Dark: `slate(30@0.56 → 18@0.50)`, top lip `white(0.42)`, border `white(0.24)` |
| `PuckPalette.running` | `PanelTokens.swift` | Light (`gain = 0.75`): `white(0.54 → 0.39)`, top lip `white(0.92)`, border `white(0.46)`, contact shadow `black(0.16, r=1.8, y=1)`. Dark: `slate(108@0.64 → 80@0.58)` |
| `chipBg` / `chipFg` | `PanelTokens.swift` | Light `white(0.90)` / Dark `slate(18@0.90)`; active text `ink(0.86)` / `white(0.94)`, inactive `ink(0.52)` / `white(0.60)`; active shadow `black(0.14, r=4, y=2)` |
| `PanelMotion.select` | `PanelMotion.swift` | `.spring(response: 0.22, dampingFraction: 1.0)` (critically damped, zero overshoot) |
| `PanelMotion.slide` | `PanelMotion.swift` | `.spring(response: 0.26, dampingFraction: 1.0)` (critically damped, zero overshoot) |
| Summon reveal | `PanelController.swift` | VSync-gated **`35 ms` pure-alpha `easeOut`** (no scale pop) |
| `CardOpticalSwapPolicy` | `CardOpticalSwapPolicy.swift` | **`175 ms`** complementary curves (incoming `easeOutQuad` + `scale 0.965→1.0`; outgoing `easeInQuad` + `scale 1.0→0.97`; combined opacity `≥ 94%`; zero Gaussian blur) |
| `SheenOverlay` | `PanelView.swift` | Dual-slot static `SheenGlowDisc` (`r = 220 pt`, 4-stop Gaussian `[1.0, 0.62, 0.20, 0.0]` at `0.6`), GPU opacity cross-fade clipped to glass, phase-locked to `PanelMotion.slide` |
| `WindowTally` pulse | `PanelView.swift` | On selection: vertical lift `2.2 pt` + pulse `1.0 → 1.35 → 1.0` (`0.14/0.55` up, `0.30/0.45` down) |
| `LivePreviewPool` | `PreviewPanelView.swift` | Per-window `LiveFrameBox`; active window up to `30 fps`, background cards `5 fps`; `150 ms` hover debounce; zero idle `SCStream` |

---

## 6. Fluid Aperture & Core Animation Phase-Lock Pipeline

| Mechanism | Source | Specification |
| :--- | :--- | :--- |
| Unified `CASpringAnimation` | `PanelTokens.swift`, `PanelMotion.swift` | `mass = 1.0`, `ω = 2π / 0.26`, `stiffness = ω² ≈ 584.0`, `damping = 2ω ≈ 48.33` (critically damped, `initialVelocity = 0`) shared by preview `position`/`bounds`/`cornerRadius`/`shadowPath`/`imgBounds` and `FluidSlideHost` |
| Fixed envelope canvas | `PanelTokens.swift` | Single session-allocated envelope (`0` mid-animation `setFrame`), `(0.5, 0.5)` center anchor on `clipLayer` & `shadowLayer`, **`0.00 ms/frame`** main-thread layout during morphs |
| Opaque live/static handoff | `PanelTokens.swift` | Solid `thumbBg` under `clipLayer`; strict mutual exclusion between `shotLayer` and `liveLayer` (`.linear` filtering avoids 30 fps mipmap rebuilds) |
| Solo ↔ Multi rail morph (`RailSoloMorphPolicy`) | `RailSoloMorphPolicy.swift` | Solo centered `316.2 × 146.4 pt` → multi shifts left `-(railW + railGap)/2 = -106.8 pt` to `234.2 × 146.4 pt`; solo chip exits `y + 4.0 pt`; chip rail unfolds from `scaleX = 0.78`, `insetFactor = 0.25` |
| Side Dock Tier-2 vertical slide (`DockTraySlideGeometry`) | `DockTraySlideGeometry.swift`, `DockTrayView.swift` | Session-computed `EnvelopePlan` (`O(1)` hover, `canvasAnchorTop = true`); card (`visualScale = 1.02`) + chip stack glide together `14 pt` outside strip, phase-locked to `DockPuck` |

---

## 7. In-Panel `⌘` Commands & Traffic Lights (`PanelDestructiveKeys`)

> Glance never synthesizes fake floating HUDs or colored status pills on top of the ring — every destructive action uses native visual state transitions.

| Element / Action | Source | Visual & Motion Spec |
| :--- | :--- | :--- |
| `TrafficLights` capsule | `PanelTokens.swift`, `PreviewPanelView.swift` | Top-left `top: 8 pt, left: 9 pt`; three `11 pt` dots (`#FF5F57` / `#FEBC2E` / `#28C840`, `0.5 pt black(0.12)` stroke, `6 pt` gap) inside pill (`white(0.62)` + `ink(0.20) 1 pt` border + `black(0.24, r=2, y=1)` shadow, pad `4.5/8 pt`); disabled yellow dot `saturation(0) opacity(0.45)` |
| `⌘W` Close window | `PanelDestructiveKeys.swift`, `PanelView.swift` | 0 ms optimistic removal; exiting chip fades with `scale(0.90)` while remaining chips re-center via `.spring(response: 0.28, dampingFraction: 0.86)`; `WindowTally` replays card-deal stagger (`50 ms` pause, `36 ms` step, `cubic-bezier(0.3, 0.9, 0.35, 1.2)` `0.18 s`) |
| `⌘M` Minimize window | `PanelView.swift`, `PreviewPanelView.swift` | Ring icon desaturates (`0.18 s easeOut`, `saturation(0) brightness(-0.10)`) when all windows minimized; preview card keeps dimensions with solid `thumbBg` + centered muted app icon (`0.35 × min(w,h)`, `opacity 0.2975`) + top-right `minimizedBadge` (`black(0.55)`, `#FEBC2E minus.circle.fill 10 pt`); chip border turns dashed `[3.5, 2.5]` |
| `⌘H` Hide app | `PanelDestructiveKeys.swift`, `PanelView.swift` | Ring icon stays full-color; bottom-trailing `15 × 15 pt` circular badge (`chipBg`, `0.5 pt chipBorder`, `9 pt eye.slash`) enters via `scale(0.8→1.0) + opacity(0→1)` `0.18 s easeOut`; tray hides cleanly |
| `⌘Q` Quit app | `PanelController.swift`, `PanelView.swift` | After `12 ms` frame gate, slot width `pitch × p` and ring glass collapse on a single spring (`response: 0.24, dampingFraction: 0.94`) while icon exits `110 ms easeOut` (`scale 1.0→0.68`, `y + 10 pt`) |
| `⌘F` Toggle fullscreen | `PanelDestructiveKeys.swift`, `WindowFocuser.swift` | Zero overlay chrome; triggers `AXFullScreen` on the desktop window while panel remains pinned, then re-enumerates the Space after `0.18 s` |

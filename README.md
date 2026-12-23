<p align="center">
  <img src="MacManager/Resources/Assets.xcassets/AppIcon.appiconset/icon_128x128@2x.png" alt="Mac Manager app icon" width="104" height="104">
</p>

<h1 align="center">Mac Manager</h1>

<p align="center">
  <strong>Know your Mac. Keep your flow.</strong><br>
  Live system insights, an encrypted clipboard, a keyboard-first launcher,<br>
  a Liquid Glass island and mouse scroll reversal. One native Mac app.
</p>

<p align="center">
  <img src="https://img.shields.io/badge/macOS-26%2B-5EEAD4?style=flat-square&amp;logo=apple&amp;logoColor=111827" alt="macOS 26 or later">
  <img src="https://img.shields.io/badge/Apple_Silicon-arm64-5EEAD4?style=flat-square&amp;logo=apple&amp;logoColor=111827" alt="Apple Silicon only">
  <img src="https://img.shields.io/badge/Status-In_development-333333?style=flat-square" alt="In development; no public binary release yet">
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-AGPL--3.0--only-5EEAD4?style=flat-square&amp;logo=gnu&amp;logoColor=111827" alt="GNU AGPL version 3 only"></a>
</p>

<p align="center">
  <a href="#your-mac-at-a-glance">Overview</a> ·
  <a href="#less-searching-more-doing">Launcher</a> ·
  <a href="#copy-once-find-it-again">Clipboard</a> ·
  <a href="#a-little-space-at-the-top-a-lot-within-reach">Island</a> ·
  <a href="#your-mouse-your-way">Scroll</a> ·
  <a href="#private-by-design">Privacy</a> ·
  <a href="#build-and-run">Build</a>
</p>

<p align="center">
  <img src=".github/assets/screenshots/overview.jpg" alt="Mac Manager system overview with live readings and five-minute CPU history">
</p>

<p align="center"><sub>Actual Mac Manager interface on Apple Silicon. Captured from an isolated development build with live local hardware readings.</sub></p>

## Five everyday tools, one native app

| Surface | What it gives you |
| :--- | :--- |
| **System & Sensors** | Live CPU, GPU, RAM, power (`PSTR` / `PD0R`), M1–M6 temperatures, fan speeds and local/public IPv4 in the window and menu bar. |
| **Launcher & Calculator** | Press <kbd>⌥</kbd> <kbd>Q</kbd> to launch apps, find files, jump to settings, run local calculations and preview results with Quick Look (<kbd>⌘</kbd> <kbd>Y</kbd>). |
| **Encrypted Clipboard** | Shared history of text, images, RTF/HTML and hex color swatches across the window, launcher and island, encrypted locally with Secure Enclave. |
| **Liquid Glass Island** | Top-edge panel for recent clipboard items, Apple Music and Apple Podcasts without stealing focus from your current app. |
| **Scroll Reverser** | Independent vertical and horizontal mouse scroll reversal while keeping trackpad gestures natural. |

---

## Your Mac, at a glance

See what your Mac is doing without opening a collection of separate utilities.

- **Follow the load.** Live CPU, GPU and RAM readings, plus estimated system power and DC In Rail Power (`PD0R`) when supported.
- **See the trend.** CPU, GPU, RAM, power and fan speeds are sampled in the background while Mac Manager is running and the Mac is awake, including in Low Power Mode. Choose a 1, 2 or 5 second interval in Settings (default 2 seconds); five-minute charts preserve gaps when readings are missing.
- **Check the hardware.** CPU/GPU temperatures in °C or °F and read-only fan speeds. Temperature profiles cover M1 through M6 variants (M4 Pro verified against a local hardware inventory) and are sampled only when Sensors is visible or selected for the menu bar.
- **Keep essentials in sight.** Pick which readings appear in the menu bar and open the compact popover for a quick check.
- **Find your connection.** View and copy local and public IPv4 addresses, with automatic backoff on failed public lookups.

<details>
<summary><strong>Sensor availability &amp; sampling details</strong></summary>

Sensor support depends on the Mac model. Power readings are AppleSMC estimates, and unavailable sensors are clearly marked. CPU and GPU averages include readings above 0 °C up to and including 120 °C. Readings expire after three sampling intervals, including late arrivals, while historical points keep their original measurement time. Temperature-only requests on unsupported chips do not open an SMC connection.

</details>

---

## Less searching. More doing.

Press <kbd>⌥</kbd> <kbd>Q</kbd> and start typing. Open an app, find a file, jump to a macOS settings pane, calculate an answer or browse clipboard history from the same floating Liquid Glass panel.

| What you need | What you can do |
| :--- | :--- |
| An application | Fuzzy search, aliases, favorites and custom shortcuts. Opens the selected installation even when another copy with the same bundle ID is running. |
| A macOS setting | Find installed Network, Privacy & Security, and Login Items & Extensions panes by Polish or English names. |
| A file or folder | Search chosen folders by name through Spotlight. Up to 1,000 candidates are ranked by name match before limiting, and missing files are filtered out. |
| A quick answer | Calculate `20% of 500`, convert `10 km to mi` or `20c`, split bills (`120 split 4`) or evaluate dates (`tomorrow + 2 days`). |
| Something you copied | Press <kbd>Tab</kbd> to switch to shared clipboard history. |
| A quick preview | Press <kbd>⌘</kbd> <kbd>Y</kbd> (or use the row menu) to open Quick Look on file results and clipboard items. |

With the search field focused, arrow keys move selection and <kbd>↩</kbd> opens or copies the result. <kbd>⇧</kbd> <kbd>Tab</kbd> moves focus to mode controls, and <kbd>Esc</kbd> clears the query before closing. The launcher opens on the display under the pointer and adapts if displays change.

<details>
<summary><strong>Calculator syntax &amp; edge cases</strong></summary>

Calculator keywords use English syntax and all calculations run locally without fetching rates or saving history:

- **Units &amp; conversions:** units can follow division directly (`100 / s`), conversions work inside expressions (`10 m in cm / 2`) and functions (`round(10 m in cm)`), bare temperatures convert automatically (`20c`, `72f`, `20ºc`) while `5 k` stays an app search. Supports unit fractions (`5/16 inch in mm`), mixed outputs (`1.5 ft to feet+inches`), fuel economy (`30 mpg to l/100km`), pace (`10 km/h to min/km`), split amounts (`120 split 4`) and rounding (`1/3 to 2 dp`).
- **Dates &amp; time zones:** `in 3 days`, `end of month`, `week number`, `days between 2024-02-28 and 2024-03-01`, `between 2020-01-01 and 2022-04-01 to years and months`, and dated zone conversions (`2026-07-01 at 12pm et in utc`). Years 1–9999 are accepted; ambiguous repeated wall times use the first occurrence and nonexistent wall times are rejected.
- **Statistics, spoken math &amp; finance:** `median(1,3,2)`, `count(1,2)`, `stddev(...)` (population), `samplestddev(...)` (sample), spoken expressions (`what is 2 plus 3 times 4`, `convert 2 m into cm`), and local financial formulas (`compound 1000 at 5% for 2 years`, `present value of 1102.5 at 5% for 2 years`, `monthly loan payment 1200 at 0% for 1 year`, `loan interest 1200 at 5% for 1 year`, `return of 100 to 125`).
- **Locale &amp; session rules:** in Polish mode, use a decimal comma and semicolons between function arguments (`round(1,25;1)`, `max(1;2)`); copied numeric results keep a decimal point. Signed percentages retain relative addition/subtraction (`200 + -10%` → `180`). Closing the launcher, locking the session or sleeping cancels queued actions.

</details>

---

## Copy once. Find it again.

Keep useful text, images and color values within reach across the main window, launcher and top-edge island, all backed by one shared local history.

<p align="center">
  <img src=".github/assets/screenshots/clipboard.jpg" alt="Mac Manager clipboard history view with image and text entries">
</p>

- **Rich local capture.** Captures plain text, images, and offline RTF/HTML converted to plain text (HTML/RTF input capped at 256 KiB). Marked confidential entries are skipped.
- **Color swatches.** Recognizes CSS hex colors (`#rgb`, `#rgba`, `#rrggbb`, `#rrggbbaa`) and bare 6-digit hex values without `#`, rendering swatches while keeping the copied text verbatim.
- **Quick Look previews.** Press <kbd>⌘</kbd> <kbd>Y</kbd> in the launcher to preview clipboard text or images; temporary preview files live in a private `0700` directory (`0600` files) and are zero-overwritten and removed on close, switch, hide or session lock.
- **Keep it on your Mac.** Text, images and previews are encrypted locally with **AES-256-GCM**. The data key is wrapped by a **Secure Enclave ML-KEM-768** key, opens only on this Mac while unlocked, and never syncs to other devices.
- **Pick up where you left off.** Restore an entry (serialized so overlapping restores never race or recapture), then paste with <kbd>⌘</kbd> <kbd>V</kbd>.

<details>
<summary><strong>Encryption, upgrade &amp; retention details</strong></summary>

- **Defaults:** 50 items, 7 days and 200 MB. History starts enabled on a fresh install once macOS grants ongoing clipboard access, skipping whatever was already on the clipboard at startup.
- **Retention &amp; errors:** pausing capture does not pause retention; expired entries are removed and cannot be restored. Revoking access stops new captures while preserving saved entries. Invalid database metadata stops access with a storage error while preserving encrypted files.
- **Upgrading from older versions:** history from earlier versions is re-encrypted with the Secure Enclave-wrapped key one record at a time, removing each old copy only after the new ciphertext verifies. Once migrated, older builds cannot open the store.

</details>

---

## A little space at the top. A lot within reach.

Move to the notch area (or center of the top edge on screens without a notch) to open a native **Liquid Glass** island. Hovering leaves your current app's keyboard focus intact; keyboard shortcuts let you search and navigate directly.

- **Clipboard:** horizontal shelf of recent copies with search, previews and hex color swatches.
- **Apple Music:** artwork, track details, progress and playback controls (requires Automation permission).
- **Apple Podcasts:** episode details, play/pause, player skip intervals and artwork from its local cache. Requires an open Podcasts window and the system control permission (*Accessibility* on macOS 26, *Device Control and Data Access* on macOS 27.0-27.2, *System & App Protection Override* on macOS 27.3+).
- **Spotify:** placeholder tab without playback controls.

The island prefers the built-in display, respects **Reduce Motion**, stops background media reads when hidden, and supports opt-in full-screen display and its own keyboard shortcut.

---

## Your mouse, your way

Mouse scroll reversal starts off. Enabling it in **Scroll** reverses both axes by default while keeping trackpad gestures in their system direction. Each axis can be toggled independently without losing your preferences.

Mac Manager identifies local HID devices when available, preserves gesture identity through momentum scrolling, and falls back to touch/scroll patterns for mouse drivers and Universal Control. If the app binary is replaced or removed on disk while running, event taps stop safely and the app relaunches once after validation. Active reversal requires the same system control permission as Podcasts plus **Input Monitoring**.

---

## Private by design

> [!IMPORTANT]
> **No accounts. No ads. No telemetry. No application-managed cloud sync.**

Clipboard history, preferences and searches stay strictly on your Mac. Locking the session clears private previews and the shared **16 MB** clipboard data cache. Damaged settings are recovered field by field where possible, and diagnostics are shown locally before you choose to copy a report.

Public IPv4 discovery contacts **ipify**, and update checks contact **GitHub** (those services see the request's source IP). Both features can be toggled off; system metrics, clipboard contents and launcher queries are never sent over the network.

The interface supports **Polish and English** with instant switching, persistent menu bar access, optional Dock icon and launch at login.

---

## Build and run

> [!NOTE]
> **Requirements:** Apple Silicon Mac (`arm64`), **macOS 26+** to run the app, and **Xcode 27+** (`Xcode 27.3` used for current validation) to build from source.

The current development version is **0.8.12**. Source is available under AGPL-3.0-only; a public signed, notarized DMG has not been released yet.

```sh
git clone https://github.com/MrDeex1k/MacManager.git
cd MacManager
open MacManager.xcodeproj
```

Select the shared **MacManager** scheme and run on **My Mac**. Zero external Swift packages or project generators are required.

<details>
<summary><strong>Build from Terminal &amp; local signing notes</strong></summary>

```sh
xcodebuild -project MacManager.xcodeproj -scheme MacManager \
  -configuration Debug -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath /tmp/macmanager-app-build build

open /tmp/macmanager-app-build/Build/Products/Debug/MacManager.app
```

Both Debug and Release use the display name **Mac Manager Dev** and bundle identifier `dev.macmanager.MacManager.Development`. The project uses Xcode 27's JSON-based `MacManager.xcodeproj/project.xcproj` format and defaults to ad hoc signing. To replace an installed copy while preserving its clipboard key and permission identity, follow [CONTRIBUTING.md](CONTRIBUTING.md#replacing-a-signed-local-installation).

</details>

### Keyboard shortcuts

| Shortcut | Action |
| :--- | :--- |
| <kbd>⌥</kbd> <kbd>Q</kbd> | Open the launcher (configurable in Settings). |
| <kbd>Tab</kbd> | Switch between search and clipboard mode in the launcher. |
| <kbd>⇧</kbd> <kbd>Tab</kbd> | Move focus from the launcher search field to mode controls. |
| <kbd>⌘</kbd> <kbd>Y</kbd> | Toggle Quick Look preview for a selected file or clipboard entry. |
| <kbd>⌘</kbd> <kbd>1</kbd> / <kbd>⌘</kbd> <kbd>2</kbd> | Open Overview / Network. |
| <kbd>⌘</kbd> <kbd>,</kbd> | Open Settings. |
| <kbd>⌥</kbd> <kbd>1</kbd>…<kbd>4</kbd> | Select Clipboard, Music, Podcast or Spotify in the island. |

---

## Under the hood

**Swift 6, native UI and shared services.** SwiftUI and AppKit present the same application state across the main window, menu bar, launcher and island. A local Swift package (`MacManagerCore`) separates domain logic from platform adapters, using actors for hardware reads, storage, search and calculation.

| Area | Technology |
| :--- | :--- |
| Interface | SwiftUI, AppKit, Observation, Swift Charts, Liquid Glass, Quick Look |
| Hardware &amp; input | C adapters, Mach, IOKit, AppleSMC, Quartz event taps |
| Local data | SQLite, CryptoKit AES-GCM, Secure Enclave ML-KEM-768, Keychain |
| Search &amp; integration | Spotlight, LaunchServices, Apple Events, Accessibility, SMAppService |
| Verification | Swift Testing, XCTest UI, isolated fixtures and opt-in system integrations |

Selected launcher, calculator, clipboard and permission-naming mechanisms are adapted from Tinycast. Scroll Reverser, Stats and Unicode components retain their respective notices; see [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

---

## Make it yours

[Build Mac Manager](#build-and-run), pick your menu bar readings and configure the tools you use every day.

Have a bug report or feature idea? [Open an issue](https://github.com/MrDeex1k/MacManager/issues). External pull requests and code contributions are not accepted at this time (see [CONTRIBUTING.md](CONTRIBUTING.md)). Report security concerns privately through [SECURITY.md](SECURITY.md).

Mac Manager is licensed under [GNU AGPL v3.0 only](LICENSE). Official releases will always remain free.

<div align="center">

# NowThis

<img src="NowThis/Assets.xcassets/AppIcon.appiconset/AppIcon.png" width="128" height="128" alt="NowThis Logo" />

**Privacy-first, self-hosted CalDAV task manager for iOS.**

[![License: GPL v3](https://img.shields.io/badge/License-GPLv3-blue.svg)](LICENSE)
[![Platform: iOS](https://img.shields.io/badge/Platform-iOS-000000.svg?style=flat&logo=apple)](https://nowthis.app)

[Feature Highlights](#feature-highlights) • [Installation](#installation) • [Technical Details](#technical-details) • [Contributing](#contributing)

</div>

---

> [!IMPORTANT]  
> **NowThis is built natively in Swift, SwiftUI, and SwiftData.**

NowThis is a local-first iOS task manager with CalDAV sync for Nextcloud and Radicale. It supports tasks, geofence reminders, and linked journal entries.

## Feature Highlights

* 🔒 **Local & Synced Modes:** Use Vault Mode to store tasks on your device without an account, or connect to a CalDAV server such as Nextcloud to sync across devices.
* 📷 **Task Photos:** Add up to five photos to a task. Optimized previews sync with everyone who can access the list and stay available offline, with optional full-resolution sharing through Nextcloud Files.
* 🗣️ **Siri Voice Quick-Add:** Dictate one sentence — *"buy milk tomorrow at 5pm"* — and NowThis parses the title and due date/time. The same natural-language parser powers typed Quick Add.
* ⚡ **Fast Task Entry:** Single-tap to add on any list, an inline quick-add field everywhere, and smart new-task defaults (app-wide and per-list default due date and time).
* 📍 **Geofence Reminders:** Location-based task notifications (e.g., "Remind me when I get home").
* 🔄 **Reliable CalDAV Sync:** Robust background sync with ETag-based inbound change detection; server-side edits and reorders reach your device and widget, manual ordering round-trips with Nextcloud, and large imports show progress and resume after an interruption.
* ⌚ **Apple Watch:** Today's and overdue tasks pushed live from your iPhone, with complications for your watch face.
* 🌍 **[Supported Languages](https://opensource.nowthis.app/#supported-languages)**
* 📝 **Journal Links:** Attach journal entries to tasks for extended context.
* ⚡ **Native App:** Built with SwiftUI and SwiftData.

## Installation

### For Users
NowThis is available on the [App Store](https://apps.apple.com/us/app/nowthis-tasks-for-nextcloud/id6772790227) — a one-time $4.99 purchase with every iPhone feature included. The current App Store release is **26.12.1** (build 11). **26.12.2** (build 13) is being submitted as a language-only update. See [project.yml](project.yml) for the public source version and build number.

Optional **NowThis Supporter** (monthly, annual, or lifetime) adds Apple Watch task completion and voice quick-add, plus Supporter app icons. Browsing tasks and complications on the watch are always free. Earlier NowThis Pro purchases became Lifetime Supporter.

### For Developers

NowThis uses [XcodeGen](https://github.com/yonaskolb/XcodeGen) to manage its project structure.

1. Clone the repository:
   ```bash
   git clone https://github.com/asecretcompany/nowthis-source.git
   cd nowthis-source
   ```
2. Install XcodeGen if you don't have it:
   ```bash
   brew install xcodegen
   ```
3. Set your Apple Developer Team ID:
   ```bash
   cp Local.xcconfig.template Local.xcconfig
   # Edit Local.xcconfig and add your TEAM_ID
   ```
4. Generate the Xcode project:
   ```bash
   xcodegen generate
   ```
5. Open `NowThis.xcodeproj` and build!

*(Note: The bundle identifier defaults to `com.asecretcompany.nowthis`. If you are building for your own physical device, you may need to update the bundle identifier prefix in `project.yml`.)*

## Technical Details

* **Architecture:** The iOS client uses SwiftData for local persistence and an App Group container for widget/app data sharing. CalDAV sync connects directly to your chosen server. NowThis does not operate a sync service. Optional Apple Calendar sharing can also sync events through your calendar provider.
* **Sync Engine:** Custom-built `CalDAVClient` using `os.Logger` for observability and actor-based concurrency for safe data handling.
* **Security:** `KeychainManager` stores server credentials in the iOS Keychain with `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`, so they are never synced off-device and stay unreadable until the first unlock after boot.

### Versioning & Releases

NowThis uses calendar versioning on a monthly release cadence:

```
yy.mm[.v]     e.g. 26.8  →  August 2026
              e.g. 26.8.1 →  first mid-month fix on top of 26.8
```

* `yy.mm` — the year and month the release is cut. A new minor version ships each month.
* `.v` — appended only for a mid-month patch release.
* The build number (`CURRENT_PROJECT_VERSION`) is a single counter that increases across releases. TestFlight orders builds by it.

`1.0.5` was the last release under the old sequential scheme; `26.8` is the first under calendar versioning. The jump is deliberate, not a mis-tagged release.

### Updating the OSS page languages

When preparing release notes for an update that adds languages, pass the submission build’s app string catalog to the updater. Use the catalog from the release checkout so the page reflects the submitted app.

```sh
node scripts/update-supported-languages.mjs /path/to/release/NowThis/Localizable.xcstrings
```

Add `--check` to verify that the page matches that catalog. Commit the updated `index.html`.

## Contributing

We welcome contributions! Please check out our [GitHub Pages site](https://opensource.nowthis.app) for more detailed documentation.

NowThis code is licensed under the [GPLv3 License](LICENSE). The site stylesheet includes normalize.css under its [MIT license](assets/css/normalize.LICENSE.txt).

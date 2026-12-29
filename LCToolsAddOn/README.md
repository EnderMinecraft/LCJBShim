# LCToolsAddOn

Merged LiveContainer `UIAddOns` plugin that adds a single **Tools** tab to primary LiveContainer using `LCUITweakHelper`.

## Features
- **Diagnostics**
  - `LCCrashCatcher` crash log inbox with copy, share, swipe-to-delete, and clear all.
  - Live tab badge showing the number of saved crash logs (toggleable in **LiveContainer → Settings → Add-ons → LCToolsAddOn**).
  - `lcjbshim.log` viewer with copy, share, and clear.
- **LCJBShim Settings**
  - Reads/writes `Documents/Tweaks/SharedContainer/Library/Preferences/com.lcjbshim.prefs.plist` directly (`enabled`, `virtualRootFS`, `sharedPrefs`, `usrLibFallback`, `debugLog`).
- **Dylib Importer & Mach-O Patcher**
  - Imports `.dylib` files straight into `Documents/Tweaks/global/` or `Documents/Tweaks/UIAddOns/`.
  - Pure-C Mach-O patcher rewrites non-system `/usr/lib/` `LC_LOAD_DYLIB` entries to `@rpath/<name>` and adds `@loader_path` / `@loader_path/../../../..` `LC_RPATH` commands when header space allows.
- **Shared Preferences Viewer**
  - Browse, inspect, and share plist files from `Documents/Tweaks/SharedContainer/Library/Preferences/`.

## Install
1. Build `LCToolsAddOn.dylib` via GitHub Actions (`.github/workflows/build-lctools-addon.yml`).
2. Import `LCToolsAddOn.dylib` into **`Documents/Tweaks/UIAddOns/`** (via LiveContainer **Add-ons**).
3. **Sign** it in LiveContainer and fully relaunch.

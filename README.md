# LCJBShim

A lightweight, **JITLess-compatible** runtime compatibility shim and virtual RootFS layer for running jailbreak tweaks and **TweakSettings** inside [LiveContainer](https://www.google.com/search?q=https%3A%2F%2Fgithub.com%2FLiveContainer%2FLiveContainer) on non-jailbroken iOS devices (SideStore + LiveContainer).

## Introduction

LiveContainer already injects tweaks into guest apps via `TweakLoader.dylib` and bundles ElleKit (`CydiaSubstrate.framework`), which supports Objective-C method hooking (`MSHookMessageEx`) without JIT. However, most real-world `.deb` tweaks and preference managers expect a jailbroken filesystem layout, shared preference storage across apps, and helper libraries that do not exist inside an iOS app sandbox.

**LCJBShim** bridges those gaps at runtime without modifying LiveContainer itself:

* **Virtual RootFS Redirection**: Maps `/Library/PreferenceLoader`, `/Library/PreferenceBundles`, `/Library/Application Support`, `/Library/Themes`, `/Library/MobileSubstrate`, and rootless `/var/jb/*` paths into `Documents/Tweaks/RootFS/`.

* **Cross-App Shared Preferences**: Routes tweak preference domains into `Documents/Tweaks/SharedContainer/Library/Preferences/` so `TweakSettings` and target guest apps read and write the same `.plist` files.

* **TweakSettings Sandbox & iOS 18+ Fixes**: Prevents the `TSPrefsRootController` empty `UINavigationController` crash on iOS 18+ and replaces privileged root/respring actions with a sandbox-safe alert.

* **JITLess-Safe Hooking**: Uses Objective-C runtime swizzling and `fishhook` C/POSIX symbol rebinding (`open`, `fopen`, `stat`, `lstat`, `access`, `opendir`, `dlopen`), avoiding `MSHookFunction` inline C hooks.

* **Daemonless `libSandy` Stub**: Includes a minimal `libSandy.dylib` stub (`libSandy_applyProfile`, `libSandy_works`) so tweaks linking `libSandy` can load without the `sandyd` XPC daemon.

## Architecture & Directory Layout

### Repository Structure

```
.
├── .github/workflows/build.yml   # GitHub Actions CI (builds dylibs + TweakSettings.ipa)
├── LCJBShim/
│   ├── LCJBShim.m                # Path redirection, CFPrefs hook, TweakSettings fixes
│   ├── fishhook.c                # Mach-O symbol rebinding for POSIX/dyld APIs
│   └── fishhook.h
├── libSandy/
│   └── libSandy.c                # Stub exporting libSandy_applyProfile & libSandy_works
├── DemoTweak/                    # Minimal sample tweak + PreferenceBundle resources
├── Makefile                      # Builds arm64 dylibs (LCJBShim, libSandy, DemoTweak)
└── README.md

```

### LiveContainer On-Device Layout

When running inside LiveContainer, `LCJBShim` organizes files inside LiveContainer's `Documents/Tweaks/` directory (or the shared App Group `LiveContainer/Tweaks/` when applicable):

```
Documents/Tweaks/
├── LCJBShim.dylib
├── libSandy.dylib
├── <YourTweak>.dylib
├── <Dependency>.dylib                  # e.g., libskittycolor.dylib
├── RootFS/
│   └── Library/
│       ├── Application Support/
│       ├── PreferenceLoader/
│       │   └── Preferences/            # <Tweak>.plist entries for TweakSettings
│       └── PreferenceBundles/          # <Tweak>.bundle/ preference UI bundles
└── SharedContainer/
    └── Library/
        └── Preferences/                # Shared <domain>.plist files across apps

```

### How Path & Preference Routing Works

| Original Path / Domain | Redirected Target | Notes | 
| ----- | ----- | ----- | 
| `/var/jb/*` | `Tweaks/RootFS/*` | Strips `/var/jb` prefix for rootless tweaks | 
| `/Library/PreferenceLoader/*` | `Tweaks/RootFS/Library/PreferenceLoader/*` | Scanned by `TweakSettings` | 
| `/Library/PreferenceBundles/*` | `Tweaks/RootFS/Library/PreferenceBundles/*` | Loaded on demand by `Preferences.framework` | 
| `/Library/Application Support/*` | `Tweaks/RootFS/Library/Application Support/*` | Static tweak resources | 
| `/var/mobile/Library/Preferences/*` | `Tweaks/SharedContainer/Library/Preferences/*` | Hardcoded plist reads/writes | 
| `/var/mobile/Library/Application Support/*` | `<GuestAppHome>/Library/Application Support/*` | Per-app writable runtime data | 
| `CFPrefsPlistSource` (non-guest domain) | `Tweaks/SharedContainer` | Bypasses LiveContainer's per-app `NSUserDefaults` isolation | 

> **Why a `CFPrefsPlistSource` bypass is needed:** LiveContainer's `NSUserDefaults.m` swizzles `-[CFPrefsPlistSource initWithDomain:user:byHost:containerPath:containingPreferences:]` to force all non-Apple domains into the current guest app's private container. `LCJBShim` captures Apple's original `IMP` from LiveContainer's `hook_initWithDomain:` selector and invokes it directly with `SharedContainer` for tweak preference domains.

## Getting Started

### 1. Build via GitHub Actions (No Local Mac Required)

1. Push this repository to GitHub.

2. Open the **Actions** tab and run the build workflow (`.github/workflows/build.yml`).

3. Download the generated build artifact containing:

   * `LCJBShim.dylib`

   * `libSandy.dylib`

   * `TweakSettings.ipa`

   * `DemoTweak.dylib` *(optional sample)*

### 2. Install into LiveContainer

1. Import and install `TweakSettings.ipa` inside **LiveContainer** as a guest app.

2. Copy `LCJBShim.dylib` and `libSandy.dylib` into LiveContainer's `Documents/Tweaks/` folder.

3. Open **LiveContainer Settings** and tap **Sign Tweaks** (required in JITLess mode).

4. Launch **TweakSettings** from LiveContainer to verify the UI opens cleanly and initializes `Tweaks/RootFS/` and `Tweaks/SharedContainer/`.

## Installing Third-Party `.deb` Tweaks

### 1. Extract the `.deb` Package

On Windows, extract the `.deb` archive (using 7-Zip or `tar`) to inspect its contents:

* `Library/MobileSubstrate/DynamicLibraries/*.dylib` (or `/var/jb/...`) $\rightarrow$ main tweak `.dylib`

* `Library/PreferenceLoader/Preferences/*.plist` $\rightarrow$ TweakSettings menu entry

* `Library/PreferenceBundles/*.bundle` $\rightarrow$ preference UI bundle

### 2. Patch Hardcoded Jailbreak Dylib Paths (Windows)

Many tweaks link against rootful or rootless paths such as `/Library/Frameworks/CydiaSubstrate.framework/CydiaSubstrate` or `/usr/lib/libskittycolor.dylib`, which fail inside the sandbox with `Library not loaded`.

Use a Mach-O `LC_LOAD_DYLIB` patcher (such as `patch_jb.py`) on Windows before transferring files to your iPhone:

* Rewrites `/Library/Frameworks/...`, `/var/jb/...`, and tweak `/usr/lib/...` dependencies to `@rpath/...`.

* Injects `@loader_path` and `@loader_path/../../../..` `LC_RPATH` load commands into free header padding so binaries can locate dependency `.dylib`s placed in `Documents/Tweaks/` from both `Tweaks/` and `Tweaks/RootFS/Library/PreferenceBundles/*.bundle/`.

### 3. Deploy & Sign on iPhone

1. Place the patched main `<Tweak>.dylib` and any required dependency `.dylib`s (e.g., `libskittycolor.dylib`) directly at the top level of `Documents/Tweaks/`.

2. Place `<Tweak>.plist` in `Documents/Tweaks/RootFS/Library/PreferenceLoader/Preferences/`.

3. Place `<Tweak>.bundle` in `Documents/Tweaks/RootFS/Library/PreferenceBundles/`.

4. **Sign `.bundle` executables manually:** LiveContainer's **Sign Tweaks** only scans top-level `.dylib` and `.framework` items and skips `.bundle` folders. To sign a preference bundle:

   1. Temporarily move the extensionless executable inside `<Tweak>.bundle/<Binary>` to `Documents/Tweaks/<Binary>.dylib`.

   2. Tap **Sign Tweaks** in LiveContainer.

   3. Move and rename it back to `Documents/Tweaks/RootFS/Library/PreferenceBundles/<Tweak>.bundle/<Binary>`.

5. Open **TweakSettings** to configure the tweak, then force-close and relaunch the target guest app in LiveContainer to apply changes.

> **Tip:** If a tweak's preference bundle fails to load or you want to test quickly, you can create `<domain>.plist` directly inside `Documents/Tweaks/SharedContainer/Library/Preferences/` based on the keys in the bundle's `Root.plist`.

## Compatibility & Limitations

* **Supported:** UIKit / Foundation tweaks targeting in-process app UI, behavior, or resources using `MSHookMessageEx` (ObjC method hooking) or `fishhook`.

* **Not Supported:**

  * Tweaks targeting **SpringBoard**, system daemons, or out-of-process iOS 17+ extensions (e.g., `InputUI` keyboard dock process).

  * Tweaks relying on `MSHookFunction` (inline C/Swift function hooking) under **JITLess** mode.

  * Tweaks that strictly depend on active jailbreak XPC daemons (e.g., `AppList`, `RocketBootstrap`, `Alderis`/`sandyd` IPC beyond stubbing).
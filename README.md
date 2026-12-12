# ADB File Transfer
A lightweight native macOS GUI wrapper around `adb push` and `adb pull` for transferring files between an Android phone and a Mac.

## Features
- Browse Android device storage (`/storage/emulated/0` and subdirectories)
- Push files and folders from Mac to Android (`adb push`)
- Pull files and folders from Android to Mac (`adb pull`) with overwrite confirmation
- Create folders and delete files/folders on the Android device
- Multi-device selector (`adb devices -l`)
- Universal binary (`arm64` Apple Silicon + `x86_64` Intel) for macOS 12.0+

## Requirements
- **macOS 12.0** or later
- **Android Platform Tools (`adb`)** installed on your Mac:
  ```zsh
  brew install android-platform-tools
  ```
  *(Or install via Android Studio SDK Platform-Tools.)*
- **USB Debugging** enabled on your Android device (**Settings → Developer options → USB debugging**).

## Installation
1. Download `ADBFileTransfer-v1.0-universal.zip` (from this repository or Releases) and unzip it.
2. Move `ADBFileTransfer.app` into `/Applications`.
3. Because the app is ad-hoc signed (not notarized with an Apple Developer ID), macOS Gatekeeper will quarantine downloaded copies. Clear the quarantine attribute once before opening:
   ```zsh
   xattr -cr /Applications/ADBFileTransfer.app
   ```
   *(Alternatively, Right-click `ADBFileTransfer.app` → **Open**, then allow it in **System Settings → Privacy & Security**.)*

## Building from Source
If you prefer to compile `ADBFileTransfer.swift` yourself:
```zsh
swiftc -O -framework AppKit ADBFileTransfer.swift -o ADBFileTransfer
```

## AI Disclaimer
This application and its source code were generated and refined with the assistance of AI. While it has been reviewed and tested for common issues, it is provided "as is" without warranty—please review the included `ADBFileTransfer.swift` source code before use, especially when running file deletion or transfer operations on your device.


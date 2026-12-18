#!/bin/bash
# Run from any directory. Does not change signing, install apps or remove devices.
set -eu
cd "$(dirname "$0")/.."
if [ "$(uname -s)" != Darwin ]; then
    echo "Run this script on your Mac." >&2
    exit 1
fi
open -a Xcode ios/Hermes.xcodeproj
open -a "Android Studio" "$PWD/android"
echo "Select your iPhone in Xcode and your Android device in Android Studio."
echo "Keep the previous signing team and debug key. Cancel any uninstall prompt."

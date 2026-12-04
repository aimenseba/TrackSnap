#!/bin/bash
# Double-click this file in Finder to build TrackSnap, copy it to /Applications and start it.
cd "$(dirname "$0")"
LOG="$(pwd)/install.log"
exec > >(tee "$LOG") 2>&1
echo "=== TrackSnap installer $(date) ==="

if ! xcode-select -p >/dev/null 2>&1 || ! command -v swiftc >/dev/null 2>&1; then
  echo "Apple's Command Line Tools are needed to build TrackSnap."
  echo "A window will open to install them. Click Install, then double-click this file again."
  xcode-select --install
  echo "STATUS: NEED_CLT"
  exit 1
fi

xattr -cr . 2>/dev/null
if bash ./build.sh; then
  pkill -x TrackSnap 2>/dev/null; sleep 1
  # An older ad-hoc-signed copy leaves a stale Accessibility entry: clear it so macOS asks again.
  if [ -d /Applications/TrackSnap.app ] && codesign -d -r- /Applications/TrackSnap.app 2>&1 | grep -q cdhash; then
    tccutil reset Accessibility com.aimen.tracksnap >/dev/null 2>&1 && echo "Cleared old Accessibility entry."
  fi
  rm -rf /Applications/TrackSnap.app
  if mv TrackSnap.app /Applications/; then
    open /Applications/TrackSnap.app
    echo "STATUS: INSTALLED"
    echo ""
    echo "Next: allow TrackSnap in System Settings > Privacy & Security > Accessibility,"
    echo "then quit TrackSnap from its menu-bar icon and open it again."
  else
    open TrackSnap.app
    echo "STATUS: BUILT_NOT_MOVED (could not write to /Applications; running from this folder)"
  fi
else
  echo "STATUS: BUILD_FAILED"
fi

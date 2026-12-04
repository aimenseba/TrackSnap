# TrackSnap

**Free, open-source trackpad gestures for window management on macOS. A free alternative to [Swish](https://highlyopinionated.co/).**

Snap, maximize, minimize, close and full-screen windows with two-finger swipes and pinches, right on the title bar or on an app's Dock icon. No keyboard shortcuts to remember, no subscription, no price tag.

<p align="center">
  <img src="docs/demo.gif" alt="Animated illustration of TrackSnap's gestures: two-finger swipes on a window's title bar snap it to halves, quarters and full screen, and a swipe up on a Dock icon brings the app back maximized" width="820">
  <br><sub>Illustration of the gestures</sub>
</p>

TrackSnap is a single Swift file (~600 lines) that lives in your menu bar.

### Why TrackSnap?

If you like Swish's idea of controlling windows with trackpad gestures but don't want to pay for it, TrackSnap covers the gestures people use most (halves, quarters, maximize, restore, minimize, close, full screen, and Dock-icon gestures) for free, with code you can read and change.

## Gestures

Use **two fingers** with the pointer on a window's **title bar** (the top strip of the window):

| Gesture | Action |
|---|---|
| Swipe ← / → | Left / right half |
| Swipe ↑ | Maximize |
| Swipe ↓ | Restore previous size, or minimize |
| Swipe diagonally ↖ ↗ ↙ ↘ | Quarter of the screen |
| Pinch in | Close window |
| Pinch out | Toggle full screen |

The same gestures work with the pointer on an app's **Dock icon**:

| Gesture on a Dock icon | Action |
|---|---|
| Swipe ↑ | Open / bring forward the app and maximize its window (also un-minimizes and un-hides) |
| Swipe ↓ | Restore previous size, or minimize |
| Swipe ← / → / diagonal | Bring forward and snap to half / quarter |
| Pinch out | Bring forward and go full screen |
| Pinch in | Hide the app (never quits) |

## Requirements

- macOS 13 Ventura or later (Apple silicon or Intel)
- A built-in trackpad or Magic Trackpad
- Apple's Command Line Tools (free, ~5 minutes to install; the installer offers them if missing)

## Install

Open **Terminal** (Applications → Utilities → Terminal), paste this line and press Return:

```bash
curl -fsSL https://github.com/aimenseba/TrackSnap/archive/refs/heads/main.zip -o /tmp/TrackSnap.zip && cd /tmp && rm -rf TrackSnap-main && unzip -q TrackSnap.zip && bash "TrackSnap-main/Install TrackSnap.command"
```

It downloads the source, builds TrackSnap on your Mac, copies it to Applications and starts it.

- If it asks to install the **Command Line Tools**, click **Install**, wait for it to finish, then run the same line again.
- If it asks for your login password so `codesign` can use the "TrackSnap Signing" certificate, enter it and click **Always Allow**.

Then:

1. Open **System Settings → Privacy & Security → Accessibility** and switch on **TrackSnap** (add it with **+** if it isn't listed).
2. Quit TrackSnap from its menu-bar icon and open it again from Applications.

**Build it yourself instead:**

```bash
git clone https://github.com/aimenseba/TrackSnap.git
cd TrackSnap
bash build.sh
mv TrackSnap.app /Applications/ && open /Applications/TrackSnap.app
```

To update later, run the install line again. Your settings and the Accessibility permission are kept.

## Menu-bar options

- Enable / disable gestures
- On-screen feedback label and haptic feedback
- Swipe sensitivity (High / Medium / Low)
- Title-bar area height (how far down from the top of a window gestures are caught)
- Launch at login
- Restart trackpad listener (if gestures stop after connecting a new trackpad)

## How it works

- **Trackpad input** comes from Apple's private `MultitouchSupport` framework, loaded at runtime. It reads raw finger positions, so TrackSnap sees gestures even when apps don't. It doesn't block or replace macOS's own gestures.
- **Window control** uses the public Accessibility API (`AXUIElement`), which is why TrackSnap needs the Accessibility permission.
- **No network access, no analytics.** A small diagnostic log is written to `~/Library/Logs/TrackSnap.log`.

### About code signing

macOS links the Accessibility permission to an app's code signature. To keep the permission working across rebuilds, `build.sh` creates a self-signed certificate named **"TrackSnap Signing"** in your login keychain the first time you build, and signs with it from then on. The certificate is created on your Mac and stays there. You can delete it any time in Keychain Access.

## Troubleshooting

**Nothing happens when I swipe**
- Check the menu-bar menu: it should say *Accessibility: allowed ✓*.
- In Accessibility settings, select TrackSnap, remove it with **−**, add it again with **+**, then restart TrackSnap.
- Make sure the pointer is on the title bar (or raise *Title bar area* in the menu).
- Try *Restart trackpad listener* from the menu.

**Two-finger swipes also scroll the page or switch Spaces**
TrackSnap reacts only when the pointer is on a title bar or a Dock icon, where swipes normally do nothing. If you've set macOS's "Swipe between pages" or "Swipe between full-screen apps" to two fingers, set them to three fingers in System Settings → Trackpad → More Gestures.

**Diagnostic log:** `~/Library/Logs/TrackSnap.log`

## Uninstall

1. Quit TrackSnap from its menu-bar icon.
2. Delete `/Applications/TrackSnap.app`.
3. Optional: remove TrackSnap from Accessibility settings, and delete the "TrackSnap Signing" certificate in Keychain Access.

## Known limitations

- Relies on a private Apple framework, so a future macOS update could break trackpad input.
- Some apps limit how they can be resized (minimum sizes, fixed-size windows).
- Not notarized by Apple: you build it yourself from source, which is why the first launch needs the steps above.

## Contributing

Issues and pull requests are welcome. The whole app is in [`Sources/main.swift`](Sources/main.swift).

## License

[MIT](LICENSE) © 2026 Aimen

*TrackSnap is an independent project inspired by [Swish](https://highlyopinionated.co/), a paid gesture window manager. It is not affiliated with or endorsed by Swish or its developer. If you want the full feature set (30 gestures, grid snapping, Magic Mouse support, multi-monitor moves), Swish is worth a look.*

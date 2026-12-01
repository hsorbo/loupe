# Loupe

**A native macOS app for ToupTek USB microscope cameras.** Live 4K video,
snapshots, recording and every camera adjustment in one window, with no vendor
software, drivers or third-party code.

![Loupe showing a circuit board at 4K, with the adjustments sidebar open on the left and the focus popover on the right](docs/screenshot.png)

The camera works as a plain webcam on macOS, but its useful settings (focus,
white balance, color, flips, anti-flicker) were only reachable through
ToupTek's Windows software or the scope's own HDMI menu. Loupe talks to the
camera directly over USB, so those settings are available on the Mac. Loupe
also shows what the camera is actually set to, including changes made on the
scope itself.

## Features

- **Live video** at the camera's native modes: 3840×2160 @ 30 fps,
  2688×1512 @ 45 fps and 1920×1080 @ 60 fps. The video fills the window, which
  keeps the stream's aspect ratio as you resize it.
- **Autofocus** with the camera's One Push AF. The focus slider follows the
  sensor while it scans. Fine manual focus and a reset to the standard C-mount
  position are also available.
- **Snap** the next frame at full resolution as PNG, TIFF, JPEG or HEIC.
- **Record** HEVC or H.264 video.
- **Adjustments** in a floating glass sidebar, grouped like ToupTek's own
  software:

  | Group | Settings |
  |---|---|
  | Capture & Resolution | Live resolution, snap format, video codec, save folder |
  | Exposure & Gain | Auto exposure, exposure target, exposure time, gain |
  | Focus | Position, Autofocus Once, Reset to C-mount |
  | White Balance | Manual / Auto / ROI, red, green and blue gains |
  | Color Adjustment | Brightness, contrast, saturation, gamma, sharpness, denoise |
  | Power Frequency | Anti-flicker: 60 Hz, 50 Hz or DC lighting |
  | Color / Gray | Color or black and white |
  | Flip | Horizontal and vertical |
  | Bitrate | Camera stream bitrate |
  | Agents | MCP server switch, address and Claude Code setup command |

- **Read from the camera.** On connect, Loupe shows every setting's real value,
  not just the last value it wrote. Changing settings never interrupts the live
  video.

- **Agent access over MCP.** An optional built-in
  [Model Context Protocol](https://modelcontextprotocol.io) server lets AI
  agents on this Mac look through the microscope and adjust it, while you watch
  in Loupe. See [Agents](#agents-mcp).

Captures go to `~/Pictures/Loupe` by default.

### Keyboard shortcuts

| Shortcut | Action |
|---|---|
| ⌘T | Snap image |
| ⌘R | Start / stop recording |
| ⌘F | Autofocus once |
| ⌘[ / ⌘] | Focus out / in by one step |
| ⌃⌘S | Show / hide adjustments |
| ⇧⌘O | Show captures in Finder |

## Supported hardware

Tested with the **ToupTek X5FCAM4K8MPA** (USB `a547:000b`, firmware `0419`), a
4K microscope camera with a motorized focus sensor and HDMI output. The camera
offers USB or its HDMI menu, not both at once.

Loupe looks for that USB identity. Settings are enabled only for firmware
`0419`, the revision whose controls were reverse-engineered. Other ToupTek
models or firmware may stream video but are untested.

## Requirements

- macOS 26 or later
- Xcode 26 or later, and [XcodeGen](https://github.com/yonaskolb/XcodeGen), to
  build

## Build and run

```sh
git clone <this repository> loupe
cd loupe
xcodegen generate
open Loupe.xcodeproj
```

Or from the command line:

```sh
xcodebuild -project Loupe.xcodeproj -scheme Loupe -configuration Release \
  -derivedDataPath build build
open build/Build/Products/Release/Loupe.app
```

The first launch asks for camera permission. The app is ad-hoc signed,
unsandboxed and without hardened runtime, which is fine for local use but not
for distribution.

## Agents (MCP)

Turn on **MCP Server** in the sidebar's Agents group. Loupe then serves MCP
over Streamable HTTP at `http://127.0.0.1:7710/mcp`. To add it to Claude Code,
use the group's copy button, or run:

```sh
claude mcp add --transport http loupe http://127.0.0.1:7710/mcp
```

Other MCP clients take the same URL. Agents work through the running app, so
they share its live stream, and the window follows everything they change. A
notice in the viewer shows each change.

| Tool | Operation |
|---|---|
| `get_status` | Connection, camera identity, live resolution and frame rate, resolutions, recording state |
| `get_controls` | Every setting read from the camera, with ranges, defaults and value labels |
| `set_controls` | Change settings in order, each confirmed by readback; the batch is validated first |
| `reset_controls` | Camera defaults for direct controls, ToupTek's Defaults values for the rest |
| `capture_image` | The next live frame as a JPEG for the agent to look at, scaled to 1568 px by default; optionally saved at full resolution |
| `autofocus_once` | One Push AF, waiting until focus settles |
| `reset_focus` | Back to the C-mount position |
| `set_resolution` | Change the live and capture resolution |
| `start_recording`, `stop_recording` | Record video, optionally for a set duration |

**Security.** The server is off by default and listens only on the loopback
interface. It refuses requests from web pages: any request with an `Origin`
header, or a `Host` other than `127.0.0.1` or `localhost`. There is no
authentication, so while it is on, any program on this Mac can see through
the camera and change its settings, without macOS's camera permission. Turn it
off when you are not using it.

To use another port:

```sh
defaults write com.github.hsorbo.loupe mcp.port 7711
```

[touptek-mcp](https://github.com/hsorbo/touptek-bridge) is the standalone
alternative. It works without Loupe and also on Linux, but on macOS it cannot
capture while Loupe has the camera.

## How it works

Everything is Swift, using only Apple frameworks.

- **Video, snap and recording** use AVFoundation (`Loupe/Camera/`). The camera
  stays locked for configuration while streaming. Otherwise macOS drops it to
  1080p when recording starts.
- **MCP** is a small HTTP/1.1 server on Network.framework (`Loupe/MCP/`). Its
  tools call the same model as the window.
- **Controls** are USB class requests on the camera's control pipe, sent with
  Apple's IOUSBHost framework (`Loupe/Device/`). macOS's own UVC driver keeps
  the video interface, so the two coexist.
  - Six settings ride on standard UVC controls with misleading names: focus is
    "backlight compensation", exposure time is "brightness", and so on.
    Ranges and defaults are read from the camera.
  - The rest use a private command channel: select a command, then write or
    read its value.
  - Writes are validated, confirmed by readback and restored on failure. Focus
    readback is given time, since the sensor reports its old position until it
    arrives.

The protocol was reverse-engineered in
[touptek-bridge](https://github.com/hsorbo/touptek-bridge), an MCP server for
the same camera. Its `mcp/README.md` documents the mappings, and
`Loupe/Device/DeviceProfile.swift` mirrors them. Loupe takes the same advisory
lock as that server (`$TMPDIR/touptek-bridge.lock`), so the two never interleave
USB commands.

### Known limitations

- **ROI white balance** balances on the area last chosen in the scope's HDMI
  menu. Choosing the area over USB is not known yet.
- **Continuous autofocus and EDF** (extended depth of field) from the scope's
  menu are not available. In the menu they revert to Manual Focus, and their
  USB values are unknown.
- **Snapshots** are frames decoded by macOS, not the camera's original
  compressed bytes, which are not reachable without detaching Apple's driver.

## Disclaimer

Loupe is an independent project, not affiliated with or endorsed by ToupTek.
It sends only commands observed from ToupTek's own software or checked against
the camera.

## License

[GNU General Public License v2.0](LICENSE).

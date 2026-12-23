# IPTV_Player_MacOS

A native Mac player for IPTV services that use an Xtream Codes login (server address, username and password). It is made for watching together on FaceTime.

It contains no channels or movies. You need your own provider.

## Features

- Live TV with programme guide, movies and series, with search, favorites and Continue Watching
- FaceTime Mode: louder, clearer movie sound while people talk on a call
- Share Mode: a clean video window with no controls, for screen sharing
- Downloads that resume and play offline
- Subtitles: built-in tracks or your own files, with size and timing
- Full-screen picture: Fill Screen, Zoom In More, Whole Picture, Stretch
- Hide and reorder categories, start-together countdown, "What did they say?" replay
- Spaces out library requests and stops when the provider limits them

## Build

Needs an Apple silicon Mac with macOS 14 or later and Apple's Command Line Tools (`xcode-select --install`). Full Xcode is not needed.

```bash
./build.sh
```

This creates `IPTV Player.app` in this folder. Move it to Applications. The app is not notarized by Apple.

## Keys

| Key | Action |
|---|---|
| Space | Play or pause |
| ← → | Skip 10 seconds (Shift: 60) |
| ↑ ↓ | Volume |
| F / Esc | Full screen / leave it |
| Z | Full-screen picture |
| M | Mute |
| N / P | Next / previous |
| S | Share Mode |
| W | What did they say? |
| C | Start-together countdown |
| G / H | Subtitles earlier / later |
| B | Back to the library |

## Privacy

The login is stored in the Mac's Keychain. The library, history and favorites stay on the Mac in `~/Library/Application Support/IPTV Player`. Many providers use plain `http`, which means the login is sent to them unencrypted.

## Tests

`Tests/` holds a fake IPTV server and a test program, so nothing contacts a real provider. See the comments at the top of each file.

## Credits

Video playback uses Apple's AVFoundation and [VLCKit](https://code.videolan.org/videolan/VLCKit) 3.7.3 by VideoLAN, included in `Vendor/` under the LGPL 2.1 or later (see `Vendor/VLCKit-COPYING.txt`).

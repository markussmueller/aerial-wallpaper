# Aerial Wallpaper

Put your own video behind one of the aerial wallpapers in macOS. It plays on the lock screen and as the screen saver like Apple's own aerials. When you unlock, the video slows down and stops, and that frame stays as your desktop until you lock the Mac again.

```
aerial-encode my-video.mov my-aerial.mov     # make the video in the format macOS needs
aerial swap my-aerial.mov                     # put it behind the aerial chosen in System Settings
aerial guard install                          # keep it there when macOS purges or re-downloads the tile
aerial unlocks                                # did the video slow down into the desktop at each unlock?
aerial restore                                # put Apple's video back
```

It also shows how to get the Apple TV screen saver clips, including the «TV & Movies» ones that only an Apple TV shows, onto your Mac.

No sudo, no changes to System Integrity Protection, no extra app running. Everything runs as you.

> **Warning.** This replaces the video file behind one of Apple's built-in wallpaper tiles. Apple does not document these files or the processes that play them, so a macOS update can break it. It can always be undone: see [Undo](#undo).

## Tested on

macOS 27.2.1 on Apple silicon (M5 Max). Videos at 29.97 fps, encoded with `aerial-encode`, slow down into the desktop at unlock. Intel Macs and older macOS versions are not tested. macOS 26 keeps its aerials in the same place, so it may work there too.

## What macOS needs for the slow-down

macOS plays an aerial on the lock screen and slows it down when you unlock. The slow-down works only with a file built like Apple's own aerials:

- HEVC Main 10, 3840 × 2160, SDR (Rec. 709).
- About 240 frames per second. Apple takes 29.97 fps footage and shows every frame 8 times, which gives 239.76 fps.
- HEVC temporal layers, so the file carries the `tscl`, `tsas` and `sync` sample groups.
- B-frames, and no empty edit at the start.

What goes wrong without them:

- A normal 30 fps video gives a black lock screen.
- An ordinary HEVC export has no temporal layers (tested: ffmpeg's `hevc_videotoolbox`). The lock screen plays, but at every unlock macOS logs `VideoSampleReadingErrors Code=4` and the desktop does not follow the video.

`aerial-encode` talks to the Mac's HEVC encoder directly (VideoToolbox, 5 temporal layers, base layer at 15 fps) and writes the file in passthrough, so the sample groups end up in it.

## Install

You need a Mac with Apple silicon and the Xcode Command Line Tools (`xcode-select --install`), which bring `swiftc` and `/usr/bin/python3`.

```bash
git clone https://github.com/markussmueller/aerial-wallpaper.git
cd aerial-wallpaper
swiftc -O -o aerial-encode aerial-encode.swift
```

The build prints deprecation warnings on macOS 27. They are expected: the encoder keeps the older calls so it also builds on macOS 26.

Keep the folder where it is if you install the guard: its LaunchAgent points at this folder.

## Use

**1. Make the video.** Any 16:9 SDR video works. Smaller ones are scaled up to 3840 × 2160, other frame rates are sampled to 240 fps.

```bash
./aerial-encode my-video.mov my-aerial.mov
./aerial-encode my-video.mov my-aerial.mov --start 60 --duration 300   # a part of it
```

It checks its own result at the end. To check any file:

```bash
./aerial-encode --verify my-aerial.mov
# ok: HEVC 3840x2160, 239.76 fps, 400.8 s, sample groups: sync tsas tscl
```

Encoding takes a while: a 400-second 4K video took about 12 minutes on an M5 Max. The file is about 2 MB per second of video. A longer video loops less often.

**2. Pick a tile.** Open System Settings › Wallpaper, choose an aerial you can do without (its name stays on the tile) and turn on «Show as screen saver» if you want that too. Wait until it has downloaded.

**3. Swap.** Try it first with `--dry-run`, which only says what it would do:

```bash
./aerial swap my-aerial.mov --dry-run
./aerial swap my-aerial.mov
```

This keeps a copy of Apple's video and of yours in `~/Library/Application Support/aerial-wallpaper/`, puts yours in place and restarts the wallpaper agent. The copies are APFS clones, so they take no extra space.

The tile in System Settings still shows Apple's picture. To show yours:

```bash
./aerial-encode --thumbnail my-aerial.mov tile.png --at 30
./aerial swap my-aerial.mov --thumbnail tile.png
```

**4. Lock and unlock.** Press Ctrl-Cmd-Q, wait until the video plays, unlock, then:

```bash
./aerial unlocks --hours 1
# 2026-12-13 08:35:06  clean       slowed down, no sample error
```

- **clean**: the video slowed down into the desktop.
- **failed**: macOS could not read the video for the slow-down. The file has no temporal layers.
- **not playing**: the displays were asleep or the video was paused. That unlock proves nothing either way.

`aerial status` shows what is chosen, whether your video is in place and whether the wallpaper processes run.

## Keep it in place

macOS does not leave the file alone. It marks aerial videos as purgeable, so it may delete yours when the disk fills up, and it downloads Apple's video again when Apple changes the tile in its catalogue. Either way you get Apple's video back without notice.

`aerial swap` copies two attributes from Apple's file onto yours, `SourceURL` and `LastETag`. macOS compares them with its catalogue to decide whether its copy is current, so with Apple's values it leaves your video alone. They are read from your own Mac's file each time; nothing of Apple's is stored in this repository.

For the rest, install the guard:

```bash
./aerial guard install
```

It is a LaunchAgent (`~/Library/LaunchAgents/io.github.markussmueller.aerial-wallpaper.guard.plist`) that runs every 5 minutes, as you:

- While your tile is chosen, it puts your video and tile picture back if macOS deleted or replaced them, with the newest attributes from Apple's file.
- If the aerials extension is not running, or the wallpaper agent cannot reach it, it restarts the agent (at most every 15 minutes). That state means a black desktop.
- It reads each unlock from the log into `~/Library/Application Support/aerial-wallpaper/unlocks.md`.

When you choose another wallpaper, it leaves everything alone. Its log is `~/Library/Logs/aerial-wallpaper.log`. `aerial guard off` pauses it, `aerial guard on` resumes it, `aerial guard uninstall` removes it.

## Restart the agent, never the extension alone

Two processes draw the wallpaper: `WallpaperAgent` and the `WallpaperAerialsExtension` it starts. After a swap both have to start again to load the new file and redraw the desktop.

Stop them together (`aerial restart` does this). launchd starts the agent again at once, and the agent starts the extension.

If you stop only the extension, the agent does not start it again. Every wallpaper update then fails with `NSCocoaErrorDomain 4099`, and the desktop turns black at the next wake.

## Apple TV clips on your Mac

Apple TV has screen saver clips that macOS does not offer, among them the «TV & Movies» category with scenes from Apple TV shows. `tv-aerials` lists them and downloads one:

```bash
./tv-aerials list --category "TV & Movies"
./tv-aerials get Foundation_Synnax --out ~/Movies
./aerial-encode ~/Movies/Foundation_Synnax_*.mov foundation-aerial.mov
./aerial swap foundation-aerial.mov
```

How it finds them, with plain HTTPS requests to Apple's public servers:

1. Apple's configuration for the Apple TV screen saver (`bag.itunes.apple.com`, profile `TVIdleScreen`) names the folder of the «cinematic» catalogue. The request says in its query that it asks for the Apple TV catalogue.
2. That folder holds `cinematic.jetpack`: a short header, then a tar archive with `entries.json` (the clip list) and the clip names.
3. Each clip in `entries.json` links to its video files on `sylvan.apple.com`: 4K and 1080p, SDR and HDR. Take 4K SDR; Mac aerials are SDR.

No account, password, key or token is involved, and nothing is decrypted. The Foundation clip runs 6 minutes 41 seconds at 29.97 fps, which `aerial-encode` turns into 239.76 fps like Apple's Mac aerials.

The clips belong to Apple. This repository contains none of them, and no frames or pictures of them. Use them on your own Mac and do not share the files.

## Undo

```bash
./aerial restore              # Apple's video and tile picture back, the swap forgotten
./aerial guard uninstall      # the LaunchAgent removed
```

If the backup of Apple's video is gone, `aerial restore --redownload` deletes the file so macOS downloads Apple's video again. Choosing another wallpaper in System Settings also works at any time; the guard then does nothing.

## Things to know

- **macOS updates.** The file locations, the processes and the checks on the video are not documented. An update can move or change them. Run `aerial status` and `aerial unlocks` after an update.
- **The tile keeps Apple's name.** The names come from a sealed part of the system and cannot be changed. Only the picture can.
- **One tile at a time.** `aerial swap` refuses a second tile until you restore the first.
- **The desktop picture before the first unlock.** After a restart, macOS shows a still it made from the start of the video. Once the video has played and you unlock, the desktop keeps the frame where it stopped.
- **Your own videos.** Use videos you have the right to use.

## Tests

```bash
/usr/bin/python3 -m unittest discover -s tests
```

They run `aerial` against a fake home folder in a temp directory and against real log lines from macOS 27.2 (`tests/fixtures`). They never restart a process or touch your wallpaper.

## License

MIT. Not affiliated with Apple. Apple TV, macOS and the names of Apple's shows are Apple's trademarks, used here only to say what this works with.

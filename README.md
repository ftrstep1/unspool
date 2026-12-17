<p align="center"><img src="Resources/AppIcon-1024.png" width="160" alt="Unspool icon"></p>

# Unspool

A small personal Mac app with four tabs:

- **Convert**: turns a DVD's `VIDEO_TS` folder, an unencrypted Blu-ray/AVCHD `BDMV` folder (e.g. a MakeMKV backup), or old video files (AVI, MPG, WMV, MOV, FLV…), into a modern MKV or MP4.
- **Subtitles**: makes English subtitles for any video, whatever language is spoken, entirely on your Mac.
- **Tracks**: removes audio languages and subtitles you don't need from an MKV.
- **Merge**: joins several videos (MP4, MKV, AVI, MOV…), one after another, into a single MKV.

## Convert

- **Drop a VIDEO_TS or BDMV folder** (or the folder/disc containing it) on the window or the Dock icon. For a Blu-ray, the longest playlist (the main movie) is ticked; tick extras to convert them too.
- It reads the disc's index, lists every title with its length, chapters, audio and subtitle languages, and **selects the main (longest) title** for you. Tick more titles to convert them too; each becomes its own file.
- **MKV · Original quality** (default): copies the video and every audio and subtitle track without re-encoding, with chapters, language tags, the correct aspect ratio and the disc's subtitle colours. Fast, about as long as copying the files.
- **MP4 · H.264 / H.265**: re-encodes for phones and TVs, with deinterlacing (home video is usually interlaced) and an optional hardware encoder. DVD subtitles can't go in MP4, so they're left out.

- **Video files**: drop one or many. MKV keeps the original video and audio as they are (old DivX/Xvid AVIs are repaired on the way); MP4 re-encodes to H.264/H.265.

Made for home-made, unencrypted DVDs and Blu-ray backups. It doesn't decrypt commercial discs.

## Subtitles

Drop videos (MP4, MKV, AVI, …) on the Subtitles tab and click **Create Subtitles**.

- Uses OpenAI's **Whisper large-v3**, the most accurate Whisper model, via [whisper.cpp](https://github.com/ggml-org/whisper.cpp) with the GPU on Apple Silicon. The 3.1 GB model downloads once, on first use. Nothing leaves the Mac.
- The spoken language is detected from three 30-second samples spread through the video, so an opening credits song doesn't fool it. You can also pick the language yourself.
- English speech is transcribed. Any other language is translated straight to English by Whisper. Optionally it also saves the original-language subtitles (about twice as long).
- A voice-detection model (Silero VAD) skips music and silence, which is where Whisper tends to invent lines.
- Output: `Movie.en.srt` next to the video (VLC, IINA, Plex and Infuse pick it up automatically) and/or a copy of the video with an English subtitle track added.
- **Accuracy report**: for every video you get the detected language and how sure it was, the share of lines Whisper was confident about, and a list of timestamps worth checking (low confidence, or a line that may not have come out in English).

## Tracks

Drop an MKV on the Tracks tab. Every audio and subtitle track is listed with its language, format (Dolby Digital 5.1, DTS-HD Master Audio, PGS…), title and flags (Default, Forced, SDH, Commentary).

- Untick what you don't want, or use **Keep only** to keep one language in a click. Video, chapters, fonts and cover art are always kept.
- Choose which audio track **plays first** and which subtitles (if any) are **shown automatically**. If you remove the default audio track, the first one left becomes the default.
- **Save Copy** writes `Movie (edited).mkv` next to the original. Or tick **Replace the original**: the new file takes the original's name and the original goes to the Trash.
- Nothing is re-encoded, so saving takes about as long as copying the file and the quality is identical. It needs free space for one more copy of the file.

## Merge

Drop two or more videos (or a folder of them) on the Merge tab. Drag them into order, or use **Sort by Name**, then **Merge…** and pick where to save the MKV. Each video becomes a chapter named after its file.

- If the videos all have the same format (same picture size, video and audio settings, as with clips from one camera), they're **joined without re-encoding**: quick, and the quality is identical. Subtitles are kept when every video has the same subtitle tracks. It needs free space for about two copies of the videos while it works.
- If they differ, they're **re-encoded to match**: H.264 at the size of the largest video (smaller ones are centred on black bars), AAC sound (silence for videos without any), phone videos filmed upright turned the right way. Choose the quality, or the faster Apple hardware encoder. Only the main audio track of each video is kept, and subtitles are left out.

## Install

### Easiest: download a build

Open the [latest release](../../releases/tag/latest) and download **Unspool-arm64.zip** for Apple Silicon Macs (M1 and newer) or **Unspool-x86_64.zip** for Intel Macs. Unzip it and drag **Unspool** into Applications.

Because this is a personal app that isn't notarized by Apple, macOS blocks it the first time. Either:

- open **System Settings → Privacy & Security**, scroll down, and click **Open Anyway** next to the Unspool message, or
- run this once in Terminal: `xattr -dr com.apple.quarantine /Applications/Unspool.app`

### Or build it yourself

You need macOS 14 (Sonoma) or newer and Apple's free command line tools. Xcode itself isn't required.

```bash
xcode-select --install          # once, if you don't have the tools yet
git clone https://github.com/ftrstep1/unspool.git
cd unspool
./build.sh --install            # builds and copies Unspool.app to /Applications
```

`build.sh` downloads static ffmpeg and ffprobe builds for your Mac from [ffmpeg.martin-riedl.de](https://ffmpeg.martin-riedl.de) (once, cached in `vendor/`) and bundles them inside the app, so nothing else needs installing. Apps you build yourself aren't quarantined, so they open straight away.

You can also open `Package.swift` in Xcode to edit and run the app there. When run that way it uses ffmpeg from Homebrew (`brew install ffmpeg`) or from the folder in the `UNSPOOL_FFMPEG_DIR` environment variable.

## Updates

Unspool checks this repository's `latest` release when it opens. If there's a newer build, a **New Version Available** button appears. It opens the release page, where you download the zip and drag Unspool into Applications, choosing Replace. You can also check from **Unspool → Check for Updates…**.

The app doesn't install updates itself. macOS doesn't allow apps that aren't signed with a paid Apple Developer ID to replace apps in Applications.

## When something goes wrong

Click **Copy Diagnostics** (top right of the window, or Help → Copy Diagnostics, ⇧⌘D) and paste the result into a chat or email. It contains the app and macOS version, where ffmpeg is and whether macOS is blocking it, the disc's file list and structure, and every ffmpeg command Unspool ran with its full error output. It contains no video, just file names and paths. A failed title also offers the same button when you click **Failed**.

## Command line

The app includes a command-line version:

```bash
CLI=/Applications/Unspool.app/Contents/Resources/bin/unspool-cli
$CLI /Volumes/MY_DVD                         # list titles
$CLI ~/Movies/Wedding/VIDEO_TS --main Wedding.mkv
$CLI ~/Movies/Wedding/VIDEO_TS --title 3 Speech.mp4 --hevc --quality high
```

Tracks: `$CLI --tracks Movie.mkv` lists the tracks with their numbers; `$CLI --tracks Movie.mkv --keep 1,3,5 [--default-audio 1] [--default-sub 5|none] Out.mkv` keeps only those audio/subtitle tracks.

Merge: `$CLI --merge One.mp4 Two.mkv Three.avi Out.mkv [--reencode] [--hw] [--quality high|balanced|small]` joins the videos in that order.

Options: `--main`, `--title N`, `--diagnostics` (print the diagnostics report), `--hevc`, `--hw` (hardware encoder), `--no-subs`, `--quality high|balanced|small`, `--deinterlace auto|always|off`. The output's extension (`.mkv` or `.mp4`) picks the format.

## How it works

Unspool doesn't depend on libdvdread. It parses the IFO files itself (`Sources/UnspoolCore/IFOParser.swift`) to find each title's cells, chapters, audio/subtitle streams and subtitle palette. Then it streams exactly those sectors out of the VOB files, in play order, into ffmpeg (`TitleStream.swift`, `Converter.swift`). That handles titles split across several VOB files, timestamp resets between cells, multi-angle titles (angle 1 is kept) and DVD-recorder discs with lots of short titles. If a disc's IFO files are damaged, it tries the `.BUP` backups. If those fail too, it falls back to converting each title set's VOBs in order, without chapters.

- MKV remux: video and AC-3/DTS/MPEG audio copied as they are; LPCM audio converted to FLAC (lossless), since MKV can't hold DVD LPCM; subtitles re-encoded losslessly with the disc's palette so the colours are right.
- MP4: H.264 (x264, CRF 18/20/23) or H.265 (x265, CRF 20/23/26), or Apple VideoToolbox when "hardware encoder" is on; AAC audio; `bwdif` deinterlacing.

## Development

```bash
swift test                                   # unit tests (IFO parsing against a real authored disc)
./build.sh && scripts/e2e-test.sh build/Unspool.app   # needs: brew install dvdauthor
```

Every push to `main` is built and tested on GitHub's Macs (`.github/workflows/build.yml`), and the zips are published to the `latest` release.

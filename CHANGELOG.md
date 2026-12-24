# Changelog

All notable changes to TStreamKit are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the project
adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [1.3.0] - 2026-12-24

### Added
- Pausing and rewinding **live** streams. With a `TStreamTimeshiftConfiguration`
  attached, compressed access units are recorded to a ring on disk while they
  play, so a pause keeps recording and resuming continues from the frozen
  frame. `TStreamPlayerHandle.skipTimeshift(by:)` rewinds into what has already
  aired, `returnToLive()` rejoins the broadcast and `onTimeshiftStatus` reports
  the delay and how much further back it can go. An hour of HD costs about a
  gigabyte of disk. If the ring can't be created, or a write fails, the stream
  keeps playing without it.
- Subtitles from MPEG-TS: DVB subtitles and teletext subtitle pages, including
  teletext pages the broadcaster never announced. `onSubtitleTracks` reports
  the tracks, `selectSubtitleTrack(id:)` shows one. They follow the playback
  clock through pauses, rewinds and seeks. `subtitleInset(bottom:)` lifts them
  above the host's controls. They are drawn in the view and therefore missing
  from the Picture in Picture window; Matroska and MP4 report no subtitle
  tracks.
- Sound-track selection for MPEG-TS. `onAudioTracks` reports every audio stream
  the programme map lists, with language and audio type, so audio description
  and hard-of-hearing mixes can be labelled. `selectAudioTrack(id:)` switches
  while the picture keeps running. The automatic pick (Dolby over stereo) is
  unchanged. Containers demuxed by libavformat report no tracks.
- Picture in Picture, through `AVPictureInPictureController`'s sample-buffer
  content source. `pictureInPicture(_:automatically:)` enables it, the handle
  starts and stops it, `onPictureInPictureChange` reports the window, and
  `onSkipRequest` hands its skip buttons to the host.
- Background audio: `videoSuspended(_:)` turns the picture off while the sound
  keeps playing, for a host that holds the `audio` background mode.
- Streams without video, such as radio channels, now play. `onAudioOnly` tells
  the host.
- Playback of local files: a `file:` URL is read off disk through the same
  container detection and demuxers, and can be scrubbed.
- Recordings that are still being written: `followsGrowingFile(_:)` waits for
  more data at the end of the file instead of finishing, until
  `endGrowingFile()` is called.
- `recording(_:)` fetches a recording in parallel ranges, for servers that
  serve a file at about the pace of a single connection. A server that ignores
  `Range` falls back to one request.
- Seeking by time in MPEG-TS recordings: `onDuration` reports the length
  measured from the file's own timestamps and `seek(toSeconds:)` jumps to a
  position in it.
- `onBuffering` reports when a recording runs out of data and when it plays on;
  `onEnded` fires once the last frame has been shown.
- `credential(_:)` answers Basic and Digest authentication challenges.
- `TStreamAudioSession.activateForPlayback()` sets up the audio session off the
  main thread.

### Fixed
- Recordings no longer get the app killed for memory a few seconds in on a
  fast link or from a local file. The buffer ahead of playback is held
  compressed and decoded only 1.5 s ahead of the clock. A 1080i recording
  played from disk peaks at roughly half the memory it did.
- A recording no longer stops with "The request timed out" after a long pause.
  A recording whose connection breaks off now continues from the next byte with
  a `Range` request, and gives up only after three reconnects that bring no
  data or when the server answers without honouring the range.
- AAC Main, which the system decoder refuses, played in silence over MPEG-TS.
  tvheadend's `webtv-h264-aac-mpegts` profile labels its output that way.
- Programme maps longer than one transport packet were cut off after the first,
  which could hide sound tracks on channels with many of them.
- MP2 audio produced a noise burst and drifted early when packets were lost.
- Matroska, WebM and MP4 streams that arrive in bursts stuttered. They now
  buffer 3 s before the clock starts; MPEG-TS keeps its 1 s start.
- A playback error was reported to the host twice.

### Changed
- A stream that stops sending fails after 20 seconds instead of a minute.
- A request the server closes without sending anything is retried once.

## [1.2.0] - 2026-08-14

### Fixed
- Anamorphic WebM played squeezed towards square, while the same channel over
  MPEG-TS filled the frame correctly. VP8 cannot signal an aspect ratio at all,
  so for WebM the container's display size is the only record of the picture's
  shape, and it was never read. The container's pixel aspect now reaches the
  decoder and is only consulted when the bitstream is silent, so H.264, HEVC and
  MPEG-2 keep signalling their own, as does MPEG-TS.

### Added
- x86_64 support, so the package builds and runs on Intel Macs. The FFmpeg
  frameworks now carry arm64 and x86_64 slices for macOS and for the iOS and
  tvOS simulators. Devices stay arm64 only. The x86 slices are built with full
  SIMD, so software decode keeps its speed.
- `dSYM`s for the FFmpeg frameworks, shipped inside the `xcframework`s. An app
  embedding TStreamKit no longer gets "no debug symbol file" warnings from App
  Store Connect, and FFmpeg frames in crash reports resolve to function and
  line. The shipped binaries are unchanged in size, the debug info lives in the
  `dSYM`s.

## [1.1.0] - 2026-08-14

### Added
- Matroska, WebM and fragmented MP4 playback alongside MPEG-TS, so a channel
  plays whichever streaming profile a transcoding server serves it under. The
  container is recognised from the stream itself rather than from
  `Content-Type`, which servers mislabel, and detection runs on the live
  connection so no second request is made.
- VP8 video, plus Vorbis and Opus audio decoded to PCM.
- AAC profiles Core Audio has no decoder for, AAC Main among them, are decoded
  by libavcodec instead of playing silently. Which path a stream takes is
  decided by asking Core Audio, not from a fixed list, so it follows what the
  running OS and device support.

### Fixed
- AAC could play as video with no sound at all. The magic cookie has to be an
  MPEG-4 elementary stream descriptor rather than the bare AudioSpecificConfig
  a container stores, and the kind of AAC has to be read from that config
  instead of assumed to be AAC-LC. Creating the format description reports no
  error either way, so this only surfaced as silence. The MPEG-TS path was
  affected as well, for AAC and for transcoded MP2.
- Decoded audio clicked at the frame rate. Container timestamps are rounded to
  milliseconds while an audio frame lasts a fraction of one, and a PCM buffer is
  placed at exactly the time it is given, so the rounding left a gap or an
  overlap at every buffer edge. Decoded audio now runs on a timeline set by the
  sample count.

## [1.0.1] - 2026-07-19

### Fixed
- Intermittent audio dropouts during long HD playback. Audio refill and video
  decode shared one serial queue, so a slow libavcodec decode (worse under
  thermal throttling) could starve the audio renderer. Audio now drains on a
  dedicated queue, fully decoupled from video decode.

## [1.0.0]

Initial release.

- Self-contained MPEG-TS demuxer (PAT/PMT/PES) with ATSC **and** DVB signaling.
- libavcodec video decode (H.264, HEVC, MPEG-2) with error concealment and
  `bwdif` deinterlacing, zero-copy I420 into `AVSampleBufferDisplayLayer`.
- Audio: AAC (ADTS + LATM/LOAS), AC-3, E-AC-3, and MP2 → AAC.
- SwiftUI `TStreamPlayerView` (plus UIKit/AppKit hosting) with pause/resume,
  progress reporting, and approximate seeking for recordings.

[1.3.0]: https://github.com/arvedviehweger/TStreamKit/releases/tag/v1.3.0
[1.2.0]: https://github.com/arvedviehweger/TStreamKit/releases/tag/v1.2.0
[1.1.0]: https://github.com/arvedviehweger/TStreamKit/releases/tag/v1.1.0
[1.0.1]: https://github.com/arvedviehweger/TStreamKit/releases/tag/v1.0.1
[1.0.0]: https://github.com/arvedviehweger/TStreamKit/releases/tag/v1.0.0

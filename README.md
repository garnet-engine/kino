# Kino

Kino is the optional all-format facade. Its dependencies deliberately include
all supported codecs. Applications that need selected formats should depend
on the individual shards below, rather than on `kino`.

- `kino-alac`: ALAC packets; no shard dependencies.
- `kino-pcm`: PCM conversion and G.711; no shard dependencies.
- `kino-aac`: AAC packets and ADTS streams; no runtime shard dependencies.
- `kino-mp4`: MP4/M4A demuxing (including `tx3g`/`wvtt` subtitle tracks) and audio/video muxing; no codec dependencies.
- `kino-mov`: QuickTime `.mov` demuxing and muxing (including `tx3g` subtitle tracks); uses `kino-mp4`.
- `kino-mkv`: Matroska (`.mkv`, `.mka`) and WebM (`.webm`) demuxing and muxing; no shard dependencies.
- `kino-ts`: MPEG-TS (`.ts`, `.m2ts`) demuxing and muxing; no shard dependencies.
- `kino-flac`, `kino-mp3`, `kino-wav`, `kino-aiff`: their audio formats.
  WAV and AIFF share `kino-pcm`; AIFF also includes CAF.
- `kino-vorbis`, `kino-opus`: audio codecs using `kino-ogg`.
- `kino-h264`, `kino-hevc`, `kino-vp9`, `kino-vp8`, `kino-mpeg2`, `kino-prores`, `kino-av1`: video codecs using `kino-hw` for frame interchange and optional hardware acceleration. Pure-Crystal software decoding **and** encoding are supported across all formats: H.264 (Baseline/Main/High CABAC + B-frames decode, Constrained Baseline encode), HEVC (Main decode & CABAC intra encode), VP9 (Profile 0 decode & encode), AV1 (Profile 0 decode & encode), VP8 (decode & encode), MPEG-1/2 (decode & MPEG-2 Main Profile encode), and Apple ProRes (422 Proxy/LT/Standard/HQ and 4444/4444 XQ decode & encode). Hardware acceleration via `kino-hw` supports Apple VideoToolbox on macOS/iOS, Linux VA-API decode **and** encode for H.264, HEVC, VP9, and AV1 (live-verified on Intel Arc A310), and Windows Media Foundation via dynamic MFT bindings. `Kino::Video::Decoder` and `Kino::Video::Encoder` prioritize hardware acceleration (`hardware: true`) and fall back transparently to pure-Crystal software codecs wherever hardware support is unavailable.
- `kino-srt`, `kino-webvtt`, `kino-ass`, `kino-pgs`: standalone subtitle parsers/decoders (SubRip, WebVTT, ASS/SSA, Blu-ray PGS); no shard dependencies.
- `Kino::Subtitle` & `Kino::Subtitle::Renderer`: unified subtitle decoding (standalone or container-embedded) and RGBA8 texture generation (CoreText/CoreGraphics on macOS/iOS + pure-Crystal software rasterizer fallback + PGS bitmap compositing).

For example, an ALAC/M4A-only application declares just `kino-alac` and
`kino-mp4` in shard.yml, then composes them directly:

```crystal
require "kino-alac"
require "kino-mp4"

File.open("music.m4a") do |io|
  reader = Kino::MP4::Reader.new(io)
  track = reader.audio_tracks.find { |audio| audio.codec == "alac" } || raise "No ALAC track"
  decoder = Kino::ALAC::Decoder.new(track.codec_config)
  reader.each_sample(track.id) do |sample|
    pcm = decoder.decode(sample.data)
    # Consume interleaved Float32 PCM.
  end
end
```

AAC/ADTS needs only `require "kino-aac"` and
`Kino::AAC.encode_adts(io, pcm, sample_rate: 44100, channels: 2)`.
For audio-only M4A, encode AAC packets with `Kino::AAC::Encoder`, then
pass them and an `MP4::AudioTrackConfig` to `Kino::MP4.write_audio`.
Neither of these paths requires the umbrella facade.

The facade owns format detection, channel conversion/resampling, container/codec
coordination, and recording. Codec algorithms and container serialization live
in their individual shards.


## Audio resampling

`Kino::Audio::Decoder#seek` takes an output frame index. When resampling,
it restores the fractional position between source samples. The last sample
is held for its full source frame interval, even across block boundaries.
For a source of N frames the output length is ceil(N × output rate / input rate).

## Apple Lossless (ALAC)

M4A/MP4 audio tracks with the `alac` sample entry decode automatically through
`Kino::Audio.decode`, `Kino::Audio::Decoder`, and `MP4AudioDecoder`.
The decoder supports mono and stereo, compressed and escape (uncompressed)
packets, adaptive Rice residuals, linear prediction, stereo decorrelation,
and shifted low bytes. It accepts 16-, 20-, 24-, and 32-bit configurations
with residual widths up to 32 bits. Output is interleaved Float32 PCM; this
cannot preserve all integer precision of 32-bit source audio.

Seekable containers support frame-accurate ALAC seeking. Faststart M4A also
works over non-seekable IO. Multichannel ALAC, CAF-contained ALAC, and ALAC
encoding are not supported. Existing MP4 encoding continues to use AAC.

```crystal
require "kino"

File.open("music.m4a") do |io|
  pcm = Kino::Audio.decode(io)
  # pcm.samples: interleaved Float32 samples (stereo by default)
end
```

ALAC implementation, licensing, and packet API documentation live in the
[kino-alac](https://github.com/kino-player/kino-alac) shard.

## Scheduled audio playback

`Kino::Audio::Session` connects Kino decoders to the stereo mixer. Use one
thread to schedule and render. A path opens a file owned by the session,
an IO stays caller-owned, and a byte slice is copied before playback.

```crystal
require "kino"

session = Kino::Audio::Session.new
begin
  session.play_stream("intro.wav", at: 240_u64)
  block = Slice(Float32).new(1024)
  session.render(block)
ensure
  session.close
end
```

For interactive music, run `Kino::Audio.measure_stream(path, sample_rate)`
off the render thread. It scans to the end using a bounded buffer and returns
the length in frames at that rate. Pass the resulting streams by sound name
to `Kino::Audio::PlaylistSource.new(playlist, streams, sample_rate)`, then
play it with `session.play_source`. The source opens additional cursors for
overlapping sections before playback begins.

### Optional Melody Bay patches

With both `kino` and `melody-bay` installed, require `kino/melody_bay`.
`Kino::Audio::PatchSource.new(patch, clips, streams: streams)` accepts a map
of clip names to `Kino::Mixer::Sound` and a separate map of streaming names
to paths or `MelodyBay::PatchStream` objects. Pass the result to
`session.play_source`. The bridge exposes trigger scheduling, parameter
ramps, probes and peak stream buffer usage. To test this combination, run
`crystal spec integration/melody_bay_spec.cr`.

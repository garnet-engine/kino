# Kino

Kino is the optional all-format facade. Its dependencies deliberately include
all supported codecs. Applications that need selected formats should depend
on the individual shards below, rather than on `kino`.

- `kino-alac`: ALAC packets; no shard dependencies.
- `kino-pcm`: PCM conversion and G.711; no shard dependencies.
- `kino-aac`: AAC packets and ADTS streams; no runtime shard dependencies.
- `kino-mp4`: MP4/M4A demuxing and muxing; no codec dependencies.
- `kino-flac`, `kino-mp3`, `kino-wav`, `kino-aiff`: their audio formats.
  WAV and AIFF share `kino-pcm`; AIFF also includes CAF.
- `kino-vorbis`, `kino-opus`: audio codecs using `kino-ogg`.
- `kino-h264`: H.264 using `kino-hw` for frame interchange/hardware support.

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
[kino-alac](https://github.com/garnet-engine/kino-alac) shard.

# Kino

Pure Crystal audio and video encoding and decoding.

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

The ALAC algorithm was implemented with reference to Apple's Apache-2.0
licensed ALAC decoder (Copyright 2011 Apple Inc.):
https://github.com/macosforge/alac/tree/master/codec
See [licenses/Apache-2.0.txt](licenses/Apache-2.0.txt).

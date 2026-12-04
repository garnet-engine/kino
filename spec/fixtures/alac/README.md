# ALAC interoperability fixtures

Generated locally with FFmpeg 8.1. Tests need no external codec.
The .f32 files are the matching FFmpeg-decoded interleaved little-endian
Float32 PCM, compared sample by sample.

1-16, 2-16, 1-24, 2-24: 5003 frames at 44100 Hz; each channel is a
0.6-amplitude sine, phase = frame * 0.07 + channel, quantized to the
indicated integer depth. Two packets exercise full and partial frames.
noise: deterministic Ruby srand(17) signed 16-bit stereo noise, 5003 frames,
exercises escape packets. silence: stereo zeros exercises Rice zero runs.

Encode raw PCM with:
ffmpeg -f s32le -ar 44100 -ac CHANNELS -i input.pcm -c:a alac   -sample_fmt s16p -movflags +faststart output.m4a
Use s32p instead of s16p for 24-bit fixtures.
Decode with:
ffmpeg -i output.m4a -f f32le output.f32

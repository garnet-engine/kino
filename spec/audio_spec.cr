require "spec"
require "../src/kino"

private class NonSeekableIO < IO
  def initialize(@inner : IO)
  end

  def read(slice : Bytes) : Int32
    @inner.read(slice)
  end

  def write(slice : Bytes) : Nil
    @inner.write(slice)
  end
end

private def peak_correlation(a : Slice(Float32), b : Slice(Float32), channels : Int32, max_lag : Int32 = 2500) : Float64
  frames_a = a.size // channels
  frames_b = b.size // channels
  win = Math.min(3000, Math.min(frames_a, frames_b) - max_lag - 100)
  return 0.0 if win <= 200
  start = 1000
  best = 0.0
  (-max_lag..max_lag).each do |lag|
    next if start + lag < 0 || start + lag + win >= frames_b
    next if start + win >= frames_a
    dot = 0.0
    ea = 0.0
    eb = 0.0
    win.times do |idx|
      va = a[(start + idx) * channels].to_f64
      vb = b[(start + idx + lag) * channels].to_f64
      dot += va * vb
      ea += va * va
      eb += vb * vb
    end
    if ea > 1e-6 && eb > 1e-6
      corr = dot / Math.sqrt(ea * eb)
      best = corr if corr > best
    end
  end
  best
end

describe Kino::Audio do
  it "auto-sniffs and round-trips all 9 supported audio formats over seekable and non-seekable IOs" do
    sr = 48_000
    frames = 12_000
    stereo = Slice(Float32).new(frames * 2) do |idx|
      channel = idx % 2
      frame = idx // 2
      freq = channel == 0 ? 440.0 : 660.0
      (Math.sin(2.0 * Math::PI * freq * frame / sr) * 0.55).to_f32
    end

    formats = [
      Kino::Audio::Format::WAV,
      Kino::Audio::Format::AIFF,
      Kino::Audio::Format::CAF,
      Kino::Audio::Format::FLAC,
      Kino::Audio::Format::MP3,
      Kino::Audio::Format::OggVorbis,
      Kino::Audio::Format::OggOpus,
      Kino::Audio::Format::AAC,
      Kino::Audio::Format::MP4,
    ]

    formats.each do |fmt|
      encoded = Kino::Audio.encode(fmt, stereo, sample_rate: sr, channels: 2, bitrate: 192_000)

      # Seekable auto-sniff decode
      dec = Kino::Audio::Decoder.new(IO::Memory.new(encoded, writeable: false))
      dec.format.should eq(fmt)
      dec.sample_rate.should eq(sr)
      dec.channels.should eq(2)

      pcm = Kino::Audio.decode(encoded)
      pcm.sample_rate.should eq(sr)
      pcm.channels.should eq(2)
      pcm.frames.should be >= (frames - 2048)
      peak_correlation(stereo, pcm.samples, 2).should be > 0.97

      # Non-seekable IO auto-sniff decode
      ns_pcm = Kino::Audio.decode(NonSeekableIO.new(IO::Memory.new(encoded, writeable: false)))
      ns_pcm.sample_rate.should eq(sr)
      ns_pcm.channels.should eq(2)
      peak_correlation(stereo, ns_pcm.samples, 2).should be > 0.97
    end
  end

  it "resamples, upmixes mono to stereo, downmixes stereo to mono, and seeks" do
    sr_in = 24_000
    frames = 4800
    mono = Slice(Float32).new(frames) do |frame|
      (Math.sin(2.0 * Math::PI * 440.0 * frame / sr_in) * 0.6).to_f32
    end
    wav = Kino::Audio.encode(Kino::Audio::Format::WAV, mono, sample_rate: sr_in, channels: 1)

    # Resample 24k mono -> 48k stereo over non-seekable IO
    pcm = Kino::Audio.decode(NonSeekableIO.new(IO::Memory.new(wav, writeable: false)), sample_rate: 48_000, channels: 2)
    pcm.sample_rate.should eq(48_000)
    pcm.channels.should eq(2)
    pcm.frames.should be_close(frames * 2, 8)
    (pcm.samples[200] - pcm.samples[201]).abs.should be < 1e-6_f32

    # Seek in seekable stream
    dec = Kino::Audio::Decoder.new(IO::Memory.new(wav, writeable: false), sample_rate: 48_000, channels: 2)
    dec.seek(1000_i64)
    chunk = Slice(Float32).new(64)
    dec.read(chunk).should eq(32)
    (chunk[0] - pcm.samples[1000 * 2]).abs.should be < 1e-3_f32
  end

  it "auto-sniffs and decodes real ffmpeg-generated MP4/M4A (AAC, FLAC, Opus) and ADTS AAC streams" do
    ffmpeg = Process.find_executable("ffmpeg")
    next unless ffmpeg

    sr = 48_000
    frames = 14_400
    stereo = Slice(Float32).new(frames * 2) do |idx|
      channel = idx % 2
      frame = idx // 2
      freq = channel == 0 ? 330.0 : 495.0
      (Math.sin(2.0 * Math::PI * freq * frame / sr) * 0.5).to_f32
    end

    src_wav = File.tempfile("kino-audio-src", ".wav")
    begin
      File.open(src_wav.path, "wb") { |io| Kino::WAV.encode(io, stereo, sample_rate: sr, channels: 2) }

      cases = [
        {".m4a", ["-c:a", "aac", "-b:a", "192k"], Kino::Audio::Format::MP4},
        {".m4a", ["-c:a", "flac"], Kino::Audio::Format::MP4},
        {".m4a", ["-c:a", "libopus", "-b:a", "128k"], Kino::Audio::Format::MP4},
        {".aac", ["-c:a", "aac", "-b:a", "192k"], Kino::Audio::Format::AAC},
        {".opus", ["-c:a", "libopus", "-b:a", "128k"], Kino::Audio::Format::OggOpus},
      ]

      cases.each do |ext, codec_args, expected_fmt|
        out_file = File.tempfile("kino-audio-ff", ext)
        begin
          status = Process.run(
            ffmpeg,
            ["-y", "-v", "error", "-i", src_wav.path, *codec_args, out_file.path],
            output: Process::Redirect::Close,
            error: Process::Redirect::Close,
          )
          next unless status.success?

          File.open(out_file.path, "rb") do |io|
            dec = Kino::Audio::Decoder.new(io)
            dec.format.should eq(expected_fmt)
          end

          pcm = File.open(out_file.path, "rb") { |io| Kino::Audio.decode(io) }
          pcm.sample_rate.should eq(sr)
          pcm.channels.should eq(2)
          peak_correlation(stereo, pcm.samples, 2).should be > 0.97
        ensure
          out_file.delete
        end
      end
    ensure
      src_wav.delete
    end
  end
end

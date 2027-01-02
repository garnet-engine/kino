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
  it "auto-sniffs and round-trips all 11 supported audio formats over seekable and non-seekable IOs" do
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
      Kino::Audio::Format::MOV,
      Kino::Audio::Format::MKV,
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

      # Non-seekable IO auto-sniff decode (MOV::Writer writes mdat before moov, so skip non-seekable for MOV)
      unless fmt.mov?
        ns_pcm = Kino::Audio.decode(NonSeekableIO.new(IO::Memory.new(encoded, false)))
        ns_pcm.sample_rate.should eq(sr)
        ns_pcm.channels.should eq(2)
        peak_correlation(stereo, ns_pcm.samples, 2).should be > 0.97
      end
    end
  end

  it "keeps the last sample across reads and restores fractional phase on output-frame seeks" do
    input = Slice[0_f32, 0.5_f32, -0.5_f32]
    wav = Kino::Audio.encode(Kino::Audio::Format::WAV, input, sample_rate: 24_000, channels: 1)
    decoder = Kino::Audio::Decoder.new(IO::Memory.new(wav), sample_rate: 48_000, channels: 1)
    block = Slice(Float32).new(1)
    expected = [0.0, 0.25, 0.5, 0.0, -0.5, -0.5]
    expected.each do |value|
      decoder.read(block).should eq(1)
      block[0].should be_close(value, 0.0001)
    end
    decoder.current_frame.should eq(6)
    2.times { decoder.read(block).should eq(0) }
    expected.each_with_index do |value, frame|
      decoder.seek(frame.to_i64)
      decoder.read(block).should eq(1)
      block[0].should be_close(value, 0.0001)
    end
  end

  it "matches continuous resampling for non-integral ratios at every seek position" do
    input = Slice(Float32).new(147) { |i| (i % 7) / 8_f32 }
    wav = Kino::Audio.encode(Kino::Audio::Format::WAV, input, sample_rate: 44_100, channels: 1)
    {48_000 => 160, 22_050 => 74}.each do |rate, frames|
      decoder = Kino::Audio::Decoder.new(IO::Memory.new(wav), sample_rate: rate, channels: 1)
      output = Slice(Float32).new(200)
      decoder.read(output).should eq(frames)
      block = Slice(Float32).new(5)
      frames.times do |i|
        decoder.seek(i.to_i64)
        count = decoder.read(block)
        count.should eq({frames - i, 5}.min)
        block[0, count].should eq(output[i, count])
      end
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

  it "auto-sniffs and decodes QuickTime MOV PCM (sowt, twos, fl32) streams" do
    sr = 48_000
    frames = 4096
    stereo = Slice(Float32).new(frames * 2) do |idx|
      channel = idx % 2
      frame = idx // 2
      freq = channel == 0 ? 440.0 : 660.0
      (Math.sin(2.0 * Math::PI * freq * frame / sr) * 0.5).to_f32
    end

    [Kino::MOV::AudioCodec::SOWT, Kino::MOV::AudioCodec::TWOS, Kino::MOV::AudioCodec::FL32].each do |codec|
      mov_io = IO::Memory.new
      cfg = Kino::MOV::AudioTrackConfig.new(codec: codec, sample_rate: sr, channels: 2)
      writer = Kino::MOV::Writer.new(mov_io, audio_config: cfg)

      bps = codec.default_bits_per_sample // 8
      raw = Bytes.new(stereo.size * bps)
      lit_end = IO::ByteFormat::LittleEndian
      big_end = IO::ByteFormat::BigEndian
      stereo.each_with_index do |sample, i|
        case codec
        when Kino::MOV::AudioCodec::SOWT
          lit_end.encode((sample * 32767.0_f32).round.to_i16, raw[i * 2, 2])
        when Kino::MOV::AudioCodec::TWOS
          big_end.encode((sample * 32767.0_f32).round.to_i16, raw[i * 2, 2])
        when Kino::MOV::AudioCodec::FL32
          big_end.encode(sample, raw[i * 4, 4])
        end
      end
      writer.write_audio_sample(raw, frames.to_u32)
      writer.finish
      mov_bytes = mov_io.to_slice

      dec = Kino::Audio::Decoder.new(IO::Memory.new(mov_bytes, false))
      dec.format.should eq(Kino::Audio::Format::MOV)
      pcm = Kino::Audio.decode(mov_bytes)
      pcm.sample_rate.should eq(sr)
      pcm.channels.should eq(2)
      pcm.frames.should eq(frames)
      peak_correlation(stereo, pcm.samples, 2, max_lag: 16).should be > 0.999
    end
  end

  it "auto-sniffs and decodes real ffmpeg-generated MKV/WebM (Opus, Vorbis, AAC, FLAC, MP3) and MOV audio streams" do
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

    src_wav = File.tempfile("kino-mkv-audio-src", ".wav")
    begin
      File.open(src_wav.path, "wb") { |io| Kino::WAV.encode(io, stereo, sample_rate: sr, channels: 2) }

      cases = [
        {".webm", ["-c:a", "libopus", "-b:a", "128k"], Kino::Audio::Format::MKV},
        {".webm", ["-c:a", "vorbis", "-strict", "-2"], Kino::Audio::Format::MKV},
        {".mkv", ["-c:a", "aac", "-b:a", "192k"], Kino::Audio::Format::MKV},
        {".mkv", ["-c:a", "flac"], Kino::Audio::Format::MKV},
        {".mov", ["-c:a", "pcm_s16le", "-movflags", "+faststart"], Kino::Audio::Format::MOV},
      ]

      cases.each do |ext, codec_args, expected_fmt|
        out_file = File.tempfile("kino-mkv-audio-ff", ext)
        begin
          status = Process.run(
            ffmpeg,
            ["-y", "-v", "error", "-i", src_wav.path, *codec_args, out_file.path],
            output: Process::Redirect::Close,
            error: Process::Redirect::Close,
          )
          next unless status.success?

          bytes = File.read(out_file.path).to_slice

          dec = Kino::Audio::Decoder.new(IO::Memory.new(bytes, false))
          dec.format.should eq(expected_fmt)

          pcm = Kino::Audio.decode(bytes)
          pcm.sample_rate.should eq(sr)
          pcm.channels.should eq(2)
          peak_correlation(stereo, pcm.samples, 2).should be > 0.97

          ns_pcm = Kino::Audio.decode(NonSeekableIO.new(IO::Memory.new(bytes, false)))
          ns_pcm.sample_rate.should eq(sr)
          ns_pcm.channels.should eq(2)
          peak_correlation(stereo, ns_pcm.samples, 2).should be > 0.97
        ensure
          out_file.delete
        end
      end

      # Verify MKV MP3 (A_MPEG/L3) demuxes identically to standalone MP3 over seekable and streaming IOs
      mp3_file = File.tempfile("kino-mp3-ref", ".mp3")
      mkv_mp3_file = File.tempfile("kino-mkv-mp3", ".mkv")
      begin
        s1 = Process.run(ffmpeg, ["-y", "-v", "error", "-i", src_wav.path, "-c:a", "libmp3lame", "-b:a", "192k", mp3_file.path],
          output: Process::Redirect::Close, error: Process::Redirect::Close)
        s2 = Process.run(ffmpeg, ["-y", "-v", "error", "-i", mp3_file.path, "-c:a", "copy", mkv_mp3_file.path],
          output: Process::Redirect::Close, error: Process::Redirect::Close)
        if s1.success? && s2.success?
          ref_pcm = Kino::Audio.decode(File.read(mp3_file.path).to_slice)
          mkv_bytes = File.read(mkv_mp3_file.path).to_slice
          dec = Kino::Audio::Decoder.new(IO::Memory.new(mkv_bytes, false))
          dec.format.should eq(Kino::Audio::Format::MKV)

          mkv_pcm = Kino::Audio.decode(mkv_bytes)
          mkv_pcm.sample_rate.should eq(sr)
          mkv_pcm.channels.should eq(2)
          peak_correlation(ref_pcm.samples, mkv_pcm.samples, 2, max_lag: 2500).should be > 0.999

          ns_pcm = Kino::Audio.decode(NonSeekableIO.new(IO::Memory.new(mkv_bytes, false)))
          ns_pcm.sample_rate.should eq(sr)
          ns_pcm.channels.should eq(2)
          peak_correlation(ref_pcm.samples, ns_pcm.samples, 2, max_lag: 2500).should be > 0.999
        end
      ensure
        mp3_file.delete
        mkv_mp3_file.delete
      end
    ensure
      src_wav.delete
    end
  end

  it "implements eof? and integrates with Kino::Mixer::DecoderSource and Kino::DSP::FilterDecoder" do
    sr = 48_000
    frames = 2048
    stereo = Slice(Float32).new(frames * 2) do |i|
      (0.5 * Math.sin(2.0 * Math::PI * 440.0 * (i // 2) / sr)).to_f32
    end
    wav = Kino::Audio.encode(Kino::Audio::Format::WAV, stereo, sample_rate: sr, channels: 2)

    dec = Kino::Audio::Decoder.new(IO::Memory.new(wav, false), channels: 2)
    dec.eof?.should be_false

    buf = Slice(Float32).new(1024 * 2)
    total = 0
    while (n = dec.read(buf)) > 0
      total += n
    end
    total.should eq(frames)
    dec.eof?.should be_true

    dec.seek(0_i64)
    dec.eof?.should be_false
    dec.read(buf).should eq(1024)
    dec.eof?.should be_false

    # Verify compatibility with Kino::Mixer::DecoderSource and Kino::DSP::FilterDecoder
    dec2 = Kino::Audio::Decoder.new(IO::Memory.new(wav, false), channels: 2)
    source = Kino::Mixer::DecoderSource.new(dec2)
    source.eof?.should be_false
    while source.read(buf) > 0
    end
    source.eof?.should be_true

    dec3 = Kino::Audio::Decoder.new(IO::Memory.new(wav, false), channels: 2)
    filtered = Kino::DSP::FilterDecoder.new(dec3)
    filtered.eof?.should be_false
    while filtered.read(buf) > 0
    end
    filtered.eof?.should be_true
  end

  it "downmixes 5.1 surround to stereo using ITU-R BS.775 without losing center or surround channels" do
    sr = 48_000
    frames = 4096
    # Center-only 440 Hz sine in a 6-channel (5.1) WAV: L=0, R=0, C=sine, LFE=0, Ls=0, Rs=0
    center_only = Slice(Float32).new(frames * 6, 0.0_f32)
    frames.times do |i|
      center_only[i * 6 + 2] = (0.5 * Math.sin(2.0 * Math::PI * 440.0 * i / sr)).to_f32
    end
    wav_c = Kino::Audio.encode(Kino::Audio::Format::WAV, center_only, sample_rate: sr, channels: 6)
    stereo_c = Kino::Audio.decode(wav_c, channels: 2)
    stereo_c.channels.should eq(2)
    stereo_c.frames.should eq(frames)

    # Expected ITU-R BS.775 gain on center: k / (1 + 2*k) where k = 0.70710678
    k = 0.70710678_f32
    expected_amp = 0.5_f32 * k / (1.0_f32 + 2.0_f32 * k)
    peak_l = 0.0_f32
    peak_r = 0.0_f32
    frames.times do |i|
      l = stereo_c.samples[i * 2].abs
      r = stereo_c.samples[i * 2 + 1].abs
      peak_l = l if l > peak_l
      peak_r = r if r > peak_r
    end
    peak_l.should be_close(expected_amp, 0.01_f32)
    peak_r.should be_close(expected_amp, 0.01_f32)

    # Verify full-scale coherent 5.1 signal does not clip when downmixed
    full_scale = Slice(Float32).new(1024 * 6, 0.99_f32)
    wav_fs = Kino::Audio.encode(Kino::Audio::Format::WAV, full_scale, sample_rate: sr, channels: 6)
    stereo_fs = Kino::Audio.decode(wav_fs, channels: 2)
    stereo_fs.samples.all? { |s| s >= -1.0_f32 && s <= 1.0_f32 && !s.nan? }.should be_true
    stereo_fs.samples[0].should be_close(0.99_f32, 0.01_f32)
  end

  it "conforms to Kino::Mixer::AudioSource directly without a wrapper" do
    sr = 48_000
    pcm = Slice(Float32).new(sr * 2) do |i|
      (0.4 * Math.sin(Math::TAU * 440.0 * (i // 2) / sr)).to_f32
    end
    wav = Kino::Audio.encode(Kino::Audio::Format::WAV, pcm, sample_rate: sr, channels: 2)
    dec = Kino::Audio::Decoder.new(IO::Memory.new(wav, false), sample_rate: sr)
    dec.is_a?(Kino::Mixer::AudioSource).should be_true

    engine = Kino::Mixer::Engine.new(sample_rate: sr)
    bus = engine.add_bus("music")
    bus.add_source(dec)

    out_buf = Slice(Float32).new(2048 * 2)
    engine.mix(out_buf).should eq(2048)
    bus.meter.peak_left.should be > 0.1_f32
  end

  it "auto-sniffs and round-trips AC-3, DTS, WavPack, TrueHD, ASF, and RF64 WAV via Kino::Audio" do
    sr = 48_000
    frames = 9_600
    stereo = Slice(Float32).new(frames * 2) do |idx|
      channel = idx % 2
      frame = idx // 2
      freq = channel == 0 ? 440.0 : 660.0
      (Math.sin(2.0 * Math::PI * freq * frame / sr) * 0.5).to_f32
    end

    [
      {Kino::Audio::Format::AC3, 192_000},
      {Kino::Audio::Format::DTS, 768_000},
      {Kino::Audio::Format::WavPack, 0},
      {Kino::Audio::Format::TrueHD, 0},
      {Kino::Audio::Format::ASF, 192_000},
    ].each do |fmt, br|
      encoded = Kino::Audio.encode(fmt, stereo, sample_rate: sr, channels: 2, bitrate: br)
      dec = Kino::Audio::Decoder.new(IO::Memory.new(encoded, writeable: false))
      dec.format.should eq(fmt)
      dec.sample_rate.should eq(sr)
      dec.channels.should eq(2)

      pcm = Kino::Audio.decode(encoded)
      pcm.sample_rate.should eq(sr)
      pcm.channels.should eq(2)
      peak_correlation(stereo, pcm.samples, 2).should be > 0.98
    end

    # RF64 WAV auto-sniff & decode
    rf64 = Kino::WAV.encode(stereo, sample_rate: sr, channels: 2, rf64: true)
    dec = Kino::Audio::Decoder.new(IO::Memory.new(rf64, writeable: false))
    dec.format.should eq(Kino::Audio::Format::WAV)
    pcm = Kino::Audio.decode(rf64)
    pcm.frames.should eq(frames)
    peak_correlation(stereo, pcm.samples, 2, max_lag: 8).should be > 0.9999
  end
end

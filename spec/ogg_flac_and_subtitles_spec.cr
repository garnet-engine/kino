require "spec"
require "../src/kino"

describe "Ogg-FLAC audio and extended subtitle glyphs" do
  it "encodes, decodes, and seeks Ogg-FLAC and matches ffmpeg" do
    rate = 48_000
    frames = 12_000
    src = Slice(Float32).new(frames * 2) do |i|
      t = (i // 2).to_f64 / rate
      (0.45 * Math.sin(2.0 * Math::PI * 440.0 * t)).to_f32
    end

    ogg_bytes = Kino::Audio.encode(Kino::Audio::Format::OggFLAC, src, sample_rate: rate, channels: 2, bits_per_sample: 16)
    String.new(ogg_bytes[0, 4]).should eq("OggS")

    dec = Kino::Audio::Decoder.new(IO::Memory.new(ogg_bytes))
    dec.format.should eq(Kino::Audio::Format::OggFLAC)
    dec.source_sample_rate.should eq(rate)
    dec.source_channels.should eq(2)

    decoded = Slice(Float32).new(frames * 2)
    got = 0
    while (n = dec.read(decoded[got * 2..])) > 0
      got += n
    end
    got.should eq(frames)
    max_err = 0.0_f32
    (frames * 2).times do |i|
      err = (decoded[i] - src[i]).abs
      max_err = err if err > max_err
    end
    max_err.should be < 0.001_f32

    # Seek support
    dec.seek(4000_i64)
    seek_buf = Slice(Float32).new(1024 * 2)
    dec.read(seek_buf).should eq(1024)
    (seek_buf[0] - src[4000 * 2]).abs.should be < 0.001_f32

    if ffmpeg = Process.find_executable("ffmpeg")
      ogg_tmp = File.tempfile("kino-ogg-flac-out", ".oga")
      ff_ogg = File.tempfile("kino-ogg-flac-ff", ".oga")
      begin
        File.write(ogg_tmp.path, ogg_bytes)
        err_io = IO::Memory.new
        st = Process.run(ffmpeg, ["-v", "error", "-i", ogg_tmp.path, "-f", "null", "-"], output: Process::Redirect::Close, error: err_io)
        st.success?.should be_true
        err_io.to_s.strip.should eq("")

        # Decode ffmpeg-generated Ogg-FLAC stream
        st2 = Process.run(
          ffmpeg,
          ["-y", "-v", "error", "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=44100:duration=0.2", "-c:a", "flac", "-f", "ogg", ff_ogg.path],
          output: Process::Redirect::Close,
          error: Process::Redirect::Close,
        )
        if st2.success?
          pcm = File.open(ff_ogg.path, "rb") { |io| Kino::Audio.decode(io) }
          pcm.sample_rate.should eq(44_100)
          pcm.frames.should be > 8000
          pcm.samples.max_of(&.abs).should be > 0.1_f32
        end
      ensure
        ogg_tmp.delete
        ff_ogg.delete
      end
    end
  end

  it "renders Latin-1 accented letters and Unicode punctuation in software subtitle renderer" do
    cue = Kino::Subtitle::Cue.new(
      0.0,
      5.0,
      "Café — naïve résumé! ¿Sí? ♪ 10€",
    )
    renderer = Kino::Subtitle::Renderer.new(backend: Kino::Subtitle::Renderer::Backend::Software)
    accented = renderer.render([cue], 320, 80, time: 0.5).not_nil!

    q_cue = Kino::Subtitle::Cue.new(
      0.0,
      5.0,
      "Caf? ? na?ve r?sum?! ?S?? ? 10?",
    )
    fallback_q = renderer.render([q_cue], 320, 80, time: 0.5).not_nil!

    accented.rgba.should_not eq(fallback_q.rgba)
    accented.rgba.any? { |b| b != 0_u8 }.should be_true
  end

  it "round-trips 64-bit float WAV and ALAC-in-M4A through Kino::Audio, and decodes MPEG-2 from MP4" do
    rate = 44_100
    src = Slice(Float32).new(4096 * 2) do |i|
      t = (i // 2).to_f64 / rate
      (0.4 * Math.sin(2.0 * Math::PI * 440.0 * t)).to_f32
    end

    # 64-bit float WAV
    wav64 = Kino::Audio.encode(Kino::Audio::Format::WAV, src, sample_rate: rate, channels: 2, bits_per_sample: 64)
    pcm64 = Kino::Audio.decode(wav64)
    pcm64.frames.should eq(4096)
    (pcm64.samples[100] - src[100]).abs.should be < 1e-5_f32

    # ALAC encode -> M4A -> Kino::Audio.decode
    alac = Kino::ALAC::Encoder.new(sample_rate: rate, channels: 2, bit_depth: 16)
    pkts = alac.encode(src)
    m4a_io = IO::Memory.new
    cfg = Kino::MP4::AudioTrackConfig.alac(rate, 2, alac.magic_cookie)
    Kino::MP4.write_audio(m4a_io, pkts, cfg)
    alac_pcm = Kino::Audio.decode(m4a_io.to_slice)
    alac_pcm.frames.should eq(4096)
    (alac_pcm.samples[100] - src[100]).abs.should be < 0.001_f32

    # MPEG-2 inside MP4 via ffmpeg
    if ffmpeg = Process.find_executable("ffmpeg")
      mp4_tmp = File.tempfile("kino-mp4-mpeg2", ".mp4")
      begin
        st = Process.run(
          ffmpeg,
          ["-y", "-v", "error", "-f", "lavfi", "-i", "testsrc2=size=128x96:rate=25:duration=0.2", "-c:v", "mpeg2video", "-pix_fmt", "yuv420p", mp4_tmp.path],
          output: Process::Redirect::Close,
          error: Process::Redirect::Close,
        )
        if st.success?
          frames = File.open(mp4_tmp.path, "rb") { |io| Kino::Video.decode(io, hardware: false) }
          frames.size.should be >= 4
          frames.first.width.should eq(128)
          frames.first.height.should eq(96)
        end
      ensure
        mp4_tmp.delete
      end
    end
  end
end

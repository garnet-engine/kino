require "spec"
require "../src/kino"

private def session_wav
  Kino::Audio.encode(Kino::Audio::Format::WAV, Slice[0.25_f32, 0.5_f32, -0.25_f32, -0.5_f32], sample_rate: 48_000, channels: 1)
end

describe Kino::Audio::Session do
  it "keeps borrowed IO open and owns the bytes for a delayed stream" do
    session = Kino::Audio::Session.new
    bytes = session_wav
    io = IO::Memory.new(bytes.dup, false)
    session.play_stream(io, gain: 0.5, buffer_frames: 1)
    session.play_stream(bytes, at: 4_u64, region: Kino::Mixer::StreamRegion.new(1, 3))
    bytes.fill(0_u8)
    pcm = Slice(Float32).new(16)
    session.render(pcm)
    [0.125, 0.25, -0.125, -0.25, 0.5, -0.25, 0.0, 0.0].each_with_index do |value, i|
      pcm[i * 2].should be_close(value, 0.0001)
      pcm[i * 2 + 1].should eq(pcm[i * 2])
    end
    session.drain_events.map(&.sample_frame).should eq([4_u64, 6_u64])
    session.close
    io.closed?.should be_false
  end

  it "measures the resampled length and reuses a file for consecutive sections" do
    File.tempfile("score", ".wav") do |file|
      file.write(session_wav)
      file.close
      stream = Kino::Audio.measure_stream(file.path, 24_000)
      stream.frames.should eq(2)
      stream.sample_rate.should eq(24_000)
      sections = [Kino::Mixer::MusicSection.new("A", "theme", 120.0),
                  Kino::Mixer::MusicSection.new("B", "theme", 120.0)]
      source = Kino::Audio::PlaylistSource.new(Kino::Mixer::MusicPlaylist.new(sections), {"theme" => stream}, 24_000)
      pcm = Slice(Float32).new(10)
      source.render(pcm, 24_000).should eq(4)
      pcm[0, 4].should eq(pcm[4, 4])
      source.finished?.should be_true
      source.close
    end
  end

  it "does not lose a pending voice when a replacement cannot open" do
    session = Kino::Audio::Session.new(max_voices: 1)
    voice = session.play_stream(session_wav, at: 4_u64)
    expect_raises(Kino::Mixer::PlaybackError) do
      session.replace_music_stream(voice, File.tempname, session.master, 5_u64)
    end
    session.active?(voice).should be_true
    session.close
  end

  it "supports block-scoped .open on Session and DecodedStream returning block value and closing on exit or exception" do
    val = Kino::Audio::Session.open do |session|
      session.play_stream(session_wav)
      :session_ok
    end
    val.should eq(:session_ok)

    io = IO::Memory.new(session_wav, false)
    stream_val = Kino::Audio::Session::DecodedStream.open(io, 48_000, 0, 0_u64, 1_f32, 0_f32, false, 64, owns_io: true) do |_stream|
      io.closed?.should be_false
      :stream_ok
    end
    stream_val.should eq(:stream_ok)
    io.closed?.should be_true

    io_err = IO::Memory.new(session_wav, false)
    expect_raises(Exception, "stream boom") do
      Kino::Audio::Session::DecodedStream.open(io_err, 48_000, 0, 0_u64, 1_f32, 0_f32, false, 64, owns_io: true) do |_stream|
        raise "stream boom"
      end
    end
    io_err.closed?.should be_true
  end
end

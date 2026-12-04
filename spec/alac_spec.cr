require "spec"
require "../src/kino"

describe "ALAC in M4A" do
  [1, 2].each do |channels|
    [16, 24].each do |depth|
      it "decodes #{channels} channels at #{depth} bits exactly like FFmpeg" do
        base = "#{__DIR__}/fixtures/alac/#{channels}-#{depth}"
        pcm = Kino::Audio.decode(File.read("#{base}.m4a").to_slice, channels: channels)
        expected = File.read("#{base}.f32").to_slice
        pcm.sample_rate.should eq(44100)
        pcm.frames.should eq(5003)
        pcm.samples.size.times do |i|
          pcm.samples[i].should eq(IO::ByteFormat::LittleEndian.decode(Float32, expected[i * 4, 4]))
        end
      end
    end
  end
end

private class ALACPipe < IO
  def initialize(@io : IO)
  end

  def read(slice : Bytes) : Int32
    @io.read(slice[0, Math.min(7, slice.size)])
  end

  def write(slice : Bytes) : Nil
    raise IO::Error.new("read only")
  end
end

describe Kino::Audio::ALACDecoder do
  ["noise", "silence"].each do |name|
    it "decodes #{name} over short non-seekable reads" do
      base = "#{__DIR__}/fixtures/alac/#{name}"
      pcm = Kino::Audio.decode(ALACPipe.new(IO::Memory.new(File.read("#{base}.m4a"))))
      expected = File.read("#{base}.f32").to_slice
      pcm.frames.should eq(5003)
      pcm.samples.size.times do |i|
        pcm.samples[i].should eq(IO::ByteFormat::LittleEndian.decode(Float32, expected[i * 4, 4]))
      end
    end
  end

  it "rejects invalid configuration and truncated packets with an audio error" do
    expect_raises(Kino::Audio::Error) { Kino::Audio::ALACDecoder.new(Bytes.empty) }
    File.open("#{__DIR__}/fixtures/alac/2-24.m4a") do |io|
      reader = Kino::MP4::Reader.new(io)
      track = (reader.first_audio_track || raise "missing test track")
      decoder = Kino::Audio::ALACDecoder.new(track.codec_config)
      sample = (reader.read_sample(track.id) || raise "missing test packet")
      expect_raises(Kino::Audio::Error, "Truncated ALAC") { decoder.decode(sample.data[0, 10]) }
    end
  end

  it "seeks to the requested frame within an ALAC packet" do
    File.open("#{__DIR__}/fixtures/alac/2-24.m4a") do |io|
      decoder = Kino::Audio::MP4AudioDecoder.new(io)
      decoder.seek(4321)
      buffer = Slice(Float32).new(40)
      decoder.read(buffer).should eq(20)
      expected = File.read("#{__DIR__}/fixtures/alac/2-24.f32").to_slice
      buffer.size.times do |i|
        buffer[i].should eq(IO::ByteFormat::LittleEndian.decode(Float32, expected[(4321 * 2 + i) * 4, 4]))
      end
    end
  end
end

require "spec"
require "../src/kino/melody_bay"

describe Kino::Audio::PatchSource do
  it "plays the same patch from resident and streamed samples with no game engine" do
    patch = MelodyBay::SoundPatch.from_json(<<-JSON)
      {"format":"garnet-sound-patch-v1","version":1,"duration":0,"nodes":{
        "clip":{"type":"clip","properties":{"clip":"tap","loop":1}},
        "out":{"type":"output","properties":{"gain":0.5}}
      },"edges":[{"from":["clip","out"],"to":["out","signal"]}]}
      JSON
    samples = Slice[0.5_f32, 0.25_f32, -0.5_f32, -0.25_f32]
    File.tempfile("patch", ".wav") do |file|
      file.write(Kino::Audio.encode(Kino::Audio::Format::WAV, samples, sample_rate: 48_000, channels: 2))
      file.close
      resident = Kino::Audio::PatchSource.new(patch, {"tap" => Kino::Mixer::Sound.new(samples)})
      streamed = Kino::Audio::PatchSource.new(patch, streams: {"tap" => file.path})
      outputs = [resident, streamed].map do |source|
        session = Kino::Audio::Session.new
        session.play_source(source)
        block = Slice(Float32).new(64)
        session.render(block)
        session.close
        block
      end
      outputs.first.first.should be_close(0.25, 0.0001)
      outputs.first.each_with_index { |sample, i| outputs.last[i].should be_close(sample, 0.0001) }
      streamed.peak_stream_buffer_bytes.should be > 0
      streamed.stream_buffer_bytes.should eq(0)
    end
  end
end

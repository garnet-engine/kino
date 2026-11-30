require "spec"
require "file_utils"
require "json"
require "../src/kino"

private def ffprobe_streams(path : String) : Array(JSON::Any)
  ffprobe = Process.find_executable("ffprobe") || "/opt/homebrew/bin/ffprobe"
  stdout = IO::Memory.new
  status = Process.run(ffprobe, args: ["-v", "error", "-show_streams", "-of", "json", path],
    output: stdout, error: Process::Redirect::Close)
  status.success?.should be_true
  JSON.parse(stdout.to_s)["streams"].as_a
end

describe Kino::Recorder do
  it "streams fragmented MP4 with both H.264 video and AAC-LC audio directly to an IO" do
    dir = File.tempname("kino-umbrella-spec")
    Dir.mkdir_p(dir)
    mp4 = File.join(dir, "live.mp4")
    begin
      io = IO::Memory.new
      rec = Kino::Recorder.new(io, width: 96, height: 54, fps: 30, qp: 22, gop_size: 10,
        audio_sample_rate: 48_000, fragmented: true)

      rgb = Bytes.new(128 * 96 * 3)
      region = Kino::H264::Region.new(16, 12, 96, 54)
      pcm = Slice(Float32).new(3200) # 1600 stereo samples per 30fps frame

      20.times do |f|
        rgb.fill(((f * 11 + 40) % 256).to_u8)
        1600.times do |i|
          s = (Math.sin(2.0 * Math::PI * 440.0 * (f * 1600 + i) / 48_000.0) * 0.35).to_f32
          pcm[i * 2] = s
          pcm[i * 2 + 1] = s
        end
        rec.write_rgb(rgb, 128, 96, region: region)
        rec.write_audio(pcm, 48_000)
      end
      rec.finish
      rec.fragments_written.should eq(2)

      File.write(mp4, io.to_slice)
      streams = ffprobe_streams(mp4)
      v = streams.find { |s| s["codec_type"] == "video" }.not_nil!
      a = streams.find { |s| s["codec_type"] == "audio" }.not_nil!
      v["codec_name"].should eq("h264")
      v["width"].as_i.should eq(96)
      v["height"].as_i.should eq(54)
      a["codec_name"].should eq("aac")
      a["sample_rate"].as_s.should eq("48000")
      a["channels"].as_i.should eq(2)
    ensure
      FileUtils.rm_rf(dir)
    end
  end
end

require "spec"
require "../src/kino"

private class NonSeekableVideoIO < IO
  def initialize(@inner : IO)
  end

  def read(slice : Bytes) : Int32
    @inner.read(slice)
  end

  def write(slice : Bytes) : Nil
    @inner.write(slice)
  end
end

describe Kino::Video do
  it "round-trips Kino::Recorder H.264 MP4 through Kino::Video::Decoder (HW and pure-Crystal SW)" do
    width = 64
    height = 48
    fps = 15
    mp4_io = IO::Memory.new
    rec = Kino::Recorder.new(mp4_io, width: width, height: height, fps: fps, gop_size: 5, accept_audio: false, fragmented: false)
    rgb = Bytes.new(width * height * 3)
    6.times do |frame_idx|
      height.times do |row|
        width.times do |col|
          off = (row * width + col) * 3
          rgb[off] = ((col * 4 + frame_idx * 25) & 0xFF).to_u8
          rgb[off + 1] = ((row * 5) & 0xFF).to_u8
          rgb[off + 2] = 120_u8
        end
      end
      rec.write_rgb(rgb, width, height)
    end
    rec.finish
    mp4_bytes = mp4_io.to_slice

    [false, true].each do |use_hw|
      dec = Kino::Video::Decoder.new(IO::Memory.new(mp4_bytes, writeable: false), hardware: use_hw)
      begin
        dec.width.should eq(width)
        dec.height.should eq(height)
        dec.codec.should eq("avc1")
        frames = [] of Kino::Video::Frame
        dec.each_frame { |frame| frames << frame }
        frames.size.should eq(6)
        frames.each do |frame|
          frame.width.should eq(width)
          frame.height.should eq(height)
          rgba = frame.to_rgba
          rgba.size.should eq(width * height * 4)
        end
      ensure
        dec.close
      end
    end
  end

  it "decodes real ffmpeg H.264 MP4 (+faststart over NonSeekableIO and seeking)" do
    ffmpeg = Process.find_executable("ffmpeg")
    next unless ffmpeg

    mp4_file = File.tempfile("kino-video-spec", ".mp4")
    begin
      status = Process.run(
        ffmpeg,
        [
          "-y", "-v", "error",
          "-f", "lavfi", "-i", "testsrc2=size=128x96:rate=25:duration=0.4",
          "-c:v", "libx264", "-profile:v", "baseline", "-g", "5",
          "-pix_fmt", "yuv420p", "-movflags", "+faststart",
          mp4_file.path,
        ],
        output: Process::Redirect::Close,
        error: Process::Redirect::Close,
      )
      next unless status.success?

      mp4_bytes = File.read(mp4_file.path).to_slice

      # Streaming decode over NonSeekableIO (software path works identically on all OSes)
      ns_frames = Kino::Video.decode(NonSeekableVideoIO.new(IO::Memory.new(mp4_bytes, writeable: false)), hardware: false)
      ns_frames.size.should eq(10)
      ns_frames.first.width.should eq(128)
      ns_frames.first.height.should eq(96)
      ns_frames.first.pixel_format.should eq(Kino::Video::PixelFormat::I420)

      # Hardware-preferred decode + seeking on seekable IO
      File.open(mp4_file.path, "rb") do |io|
        dec = Kino::Video::Decoder.new(io, hardware: true)
        begin
          dec.width.should eq(128)
          dec.height.should eq(96)
          dec.frame_count.should eq(10)
          dec.seek(0.24).should be_true
          seek_frame = dec.read_frame
          seek_frame.should_not be_nil
          if frame = seek_frame
            frame.pts.should be_close(0.24, 0.05)
            frame.to_rgba.size.should eq(128 * 96 * 4)
          end
        ensure
          dec.close
        end
      end
    ensure
      mp4_file.delete
    end
  end
end

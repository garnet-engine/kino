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

  it "auto-detects and decodes H.264 in MKV, MPEG-TS (Annex-B), and QuickTime MOV over seekable and streaming IOs" do
    width = 64
    height = 48
    fps = 15
    enc = Kino::H264::Encoder.new(width, height, fps: fps, gop_size: 4)
    rgb = Bytes.new(width * height * 3)
    encoded_frames = Array(Kino::H264::EncodedFrame).new(6) do |frame_idx|
      height.times do |row|
        width.times do |col|
          off = (row * width + col) * 3
          rgb[off] = ((col * 4 + frame_idx * 25) & 0xFF).to_u8
          rgb[off + 1] = ((row * 5) & 0xFF).to_u8
          rgb[off + 2] = 140_u8
        end
      end
      enc.encode_rgb(rgb, width, height)
    end

    # Build avcC config record from SPS/PPS
    avcc_io = IO::Memory.new
    be = IO::ByteFormat::BigEndian
    avcc_io.write_byte(1_u8)
    avcc_io.write_byte(enc.sps[1])
    avcc_io.write_byte(enc.sps[2])
    avcc_io.write_byte(enc.sps[3])
    avcc_io.write_byte(0xFF_u8)
    avcc_io.write_byte(0xE1_u8)
    avcc_io.write_bytes(enc.sps.size.to_u16, be)
    avcc_io.write(enc.sps)
    avcc_io.write_byte(1_u8)
    avcc_io.write_bytes(enc.pps.size.to_u16, be)
    avcc_io.write(enc.pps)
    avcc = avcc_io.to_slice

    # 1. MKV (V_MPEG4/ISO/AVC)
    mkv_io = IO::Memory.new
    mkv_writer = Kino::MKV::Writer.new(mkv_io, doc_type: "matroska")
    frame_ns = (1_000_000_000_i64 // fps)
    vtrack = mkv_writer.add_video_track(
      codec_id: "V_MPEG4/ISO/AVC",
      width: width,
      height: height,
      codec_private: avcc,
      default_duration: frame_ns.to_u64,
    )
    encoded_frames.each_with_index do |ef, idx|
      avcc_sample = Bytes.new(4 + ef.nal.size)
      be.encode(ef.nal.size.to_u32, avcc_sample[0, 4])
      avcc_sample[4, ef.nal.size].copy_from(ef.nal)
      mkv_writer.write_packet(vtrack, avcc_sample, pts_ns: idx.to_i64 * frame_ns, keyframe: ef.keyframe, duration_ns: frame_ns)
    end
    mkv_writer.finish
    mkv_bytes = mkv_io.to_slice

    [false, true].each do |use_hw|
      dec = Kino::Video::Decoder.new(IO::Memory.new(mkv_bytes, false), hardware: use_hw)
      begin
        dec.codec.should eq("V_MPEG4/ISO/AVC")
        dec.width.should eq(width)
        dec.height.should eq(height)
        frames = [] of Kino::Video::Frame
        dec.each_frame { |f| frames << f }
        frames.size.should eq(6)
        frames.first.to_rgba.size.should eq(width * height * 4)
        dec.seek(0.2).should be_true
        dec.read_frame.should_not be_nil
      ensure
        dec.close
      end
    end
    Kino::Video.decode(NonSeekableVideoIO.new(IO::Memory.new(mkv_bytes, false)), hardware: false).size.should eq(6)

    # 2. MPEG-TS (H.264 Annex-B)
    ts_io = IO::Memory.new
    ts_writer = Kino::TS::Writer.new(ts_io)
    vpid = ts_writer.add_track(Kino::TS::StreamType::H264)
    start_code = Bytes[0, 0, 0, 1]
    pts_step = (Kino::TS::CLOCK_RATE // fps)
    encoded_frames.each_with_index do |ef, idx|
      au = IO::Memory.new
      if ef.keyframe
        au.write(start_code)
        au.write(enc.sps)
        au.write(start_code)
        au.write(enc.pps)
      end
      au.write(start_code)
      au.write(ef.nal)
      ts_writer.write_packet(vpid, au.to_slice, pts: idx.to_i64 * pts_step, keyframe: ef.keyframe)
    end
    ts_bytes = ts_io.to_slice

    [false, true].each do |use_hw|
      dec = Kino::Video::Decoder.new(IO::Memory.new(ts_bytes, false), hardware: use_hw)
      begin
        dec.codec.should eq("h264")
        frames = [] of Kino::Video::Frame
        dec.each_frame { |f| frames << f }
        frames.size.should eq(6)
        dec.width.should eq(width)
        dec.height.should eq(height)
        frames.first.to_rgba.size.should eq(width * height * 4)
      ensure
        dec.close
      end
    end
    Kino::Video.decode(NonSeekableVideoIO.new(IO::Memory.new(ts_bytes, false)), hardware: false).size.should eq(6)

    # 3. QuickTime MOV (avc1)
    mov_io = IO::Memory.new
    vcfg = Kino::MOV::VideoTrackConfig.new(width, height, fps.to_u32, enc.sps, enc.pps)
    mov_writer = Kino::MOV::Writer.new(mov_io, video_config: vcfg)
    encoded_frames.each do |ef|
      avcc_sample = Bytes.new(4 + ef.nal.size)
      be.encode(ef.nal.size.to_u32, avcc_sample[0, 4])
      avcc_sample[4, ef.nal.size].copy_from(ef.nal)
      mov_writer.write_video_sample(avcc_sample, 1_u32, keyframe: ef.keyframe)
    end
    mov_writer.finish
    mov_bytes = mov_io.to_slice

    mov_frames = Kino::Video.decode(mov_bytes, hardware: false)
    mov_frames.size.should eq(6)
    mov_frames.first.width.should eq(width)
    mov_frames.first.height.should eq(height)
  end

  it "decodes ffmpeg-generated HEVC (MP4/MKV/TS), VP9 (WebM/MP4), AV1 (MKV/MP4), and MOV streams when HW is supported" do
    ffmpeg = Process.find_executable("ffmpeg")
    next unless ffmpeg

    cases = [] of Tuple(String, Array(String), String)
    if Kino::HW.decode_supported?("hvc1")
      cases << {".mp4", ["-c:v", "libx265", "-tag:v", "hvc1", "-pix_fmt", "yuv420p", "-movflags", "+faststart"], "hvc1"}
      cases << {".mkv", ["-c:v", "libx265", "-pix_fmt", "yuv420p"], "V_MPEGH/ISO/HEVC"}
      cases << {".ts", ["-c:v", "libx265", "-pix_fmt", "yuv420p", "-f", "mpegts"], "hevc"}
    end
    if Kino::HW.decode_supported?("vp09")
      cases << {".webm", ["-c:v", "libvpx-vp9", "-pix_fmt", "yuv420p", "-deadline", "realtime", "-cpu-used", "8"], "V_VP9"}
      cases << {".mp4", ["-c:v", "libvpx-vp9", "-pix_fmt", "yuv420p", "-deadline", "realtime", "-cpu-used", "8", "-movflags", "+faststart"], "vp09"}
    end
    if Kino::HW.decode_supported?("av01")
      cases << {".mkv", ["-c:v", "libsvtav1", "-pix_fmt", "yuv420p", "-preset", "12"], "V_AV1"}
      cases << {".mp4", ["-c:v", "libsvtav1", "-pix_fmt", "yuv420p", "-preset", "12", "-movflags", "+faststart"], "av01"}
    end
    cases << {".mov", ["-c:v", "libx264", "-profile:v", "baseline", "-pix_fmt", "yuv420p", "-movflags", "+faststart"], "avc1"}

    cases.each do |ext, codec_args, expected_codec|
      out_file = File.tempfile("kino-vid-ff", ext)
      begin
        status = Process.run(
          ffmpeg,
          [
            "-y", "-v", "error",
            "-f", "lavfi", "-i", "testsrc2=size=128x96:rate=15:duration=0.4",
            *codec_args,
            out_file.path,
          ],
          output: Process::Redirect::Close,
          error: Process::Redirect::Close,
        )
        next unless status.success?

        File.open(out_file.path, "rb") do |io|
          dec = Kino::Video::Decoder.new(io, hardware: true)
          begin
            dec.codec.should eq(expected_codec)
            frames = [] of Kino::Video::Frame
            dec.each_frame { |f| frames << f }
            frames.size.should be >= 5
            frames.first.width.should eq(128)
            frames.first.height.should eq(96)
            frames.first.to_rgba.size.should eq(128 * 96 * 4)
          ensure
            dec.close
          end
        end
      ensure
        out_file.delete
      end
    end
  end

  it "reorders B-frame streams to presentation order and decodes ASF H.264, AVI VP8, FLV AV1, and MKV ProRes with high PSNR" do
    ffmpeg = Process.find_executable("ffmpeg")
    next unless ffmpeg

    width = 160
    height = 128
    ysize = width * height
    frame_bytes = ysize * 3 // 2

    cases = [] of Tuple(String, Array(String), Bool)
    cases << {".mp4", ["-c:v", "libx264", "-profile:v", "high", "-bf", "3", "-pix_fmt", "yuv420p", "-movflags", "+faststart"], true}
    cases << {".asf", ["-c:v", "libx264", "-profile:v", "baseline", "-pix_fmt", "yuv420p", "-f", "asf"], true}
    cases << {".avi", ["-c:v", "libvpx", "-pix_fmt", "yuv420p", "-deadline", "realtime", "-cpu-used", "8"], false}
    cases << {".mkv", ["-c:v", "prores_ks", "-profile:v", "2", "-pix_fmt", "yuv422p10le"], false}
    if Kino::HW.decode_supported?("av01")
      cases << {".flv", ["-c:v", "libsvtav1", "-pix_fmt", "yuv420p", "-preset", "12", "-f", "flv"], true}
    end

    cases.each do |ext, codec_args, use_hw|
      vid_file = File.tempfile("kino-vid-fix", ext)
      ref_file = File.tempfile("kino-vid-ref", ".raw")
      begin
        enc = Process.run(
          ffmpeg,
          [
            "-y", "-v", "error",
            "-f", "lavfi", "-i", "testsrc2=size=#{width}x#{height}:rate=25:duration=0.6",
            *codec_args,
            vid_file.path,
          ],
          output: Process::Redirect::Close,
          error: Process::Redirect::Close,
        )
        next unless enc.success?

        ref_dec = Process.run(
          ffmpeg,
          [
            "-y", "-v", "error",
            "-i", vid_file.path,
            "-f", "rawvideo", "-pix_fmt", "yuv420p",
            ref_file.path,
          ],
          output: Process::Redirect::Close,
          error: Process::Redirect::Close,
        )
        ref_dec.success?.should be_true
        ref = File.read(ref_file.path).to_slice

        File.open(vid_file.path, "rb") do |io|
          dec = Kino::Video::Decoder.new(io, hardware: use_hw)
          begin
            pts_list = [] of Float64
            y_buf = Bytes.new(ysize)
            u_buf = Bytes.new(ysize // 4)
            v_buf = Bytes.new(ysize // 4)
            n = 0
            dec.each_frame do |frame|
              pts_list << frame.pts
              frame.to_i420(y_buf, u_buf, v_buf)
              if (n + 1) * frame_bytes <= ref.size
                ref_y = ref[n * frame_bytes, ysize]
                mse = 0.0
                ysize.times do |i|
                  d = y_buf[i].to_f64 - ref_y[i].to_f64
                  mse += d * d
                end
                mse /= ysize.to_f64
                psnr = mse < 1e-6 ? 99.0 : 10.0 * Math.log10(65025.0 / mse)
                psnr.should be > 45.0
              end
              n += 1
            end

            n.should be >= 10
            pts_list.should eq(pts_list.sort)

            # Verify seek clears reorder buffer and resumes in presentation order
            if ext == ".mp4"
              dec.seek(0.2).should be_true
              seek_pts = [] of Float64
              dec.each_frame { |f| seek_pts << f.pts }
              seek_pts.empty?.should be_false
              seek_pts.should eq(seek_pts.sort)
            end
          ensure
            dec.close
          end
        end
      ensure
        vid_file.delete
        ref_file.delete
      end
    end
  end

  it "supports block-scoped Kino::Video::Decoder.open returning the block value and closing on exit or exception" do
    mp4_io = IO::Memory.new
    Kino::Recorder.open(mp4_io, width: 32, height: 32, fps: 15, accept_audio: false, fragmented: false) do |rec|
      rec.write_rgb(Bytes.new(32 * 32 * 3, 0x80_u8))
    end
    mp4_bytes = mp4_io.to_slice

    captured : Kino::Video::Decoder? = nil
    count = Kino::Video::Decoder.open(IO::Memory.new(mp4_bytes, false), hardware: false) do |dec|
      captured = dec
      n = 0
      dec.each_frame { n += 1 }
      n
    end
    count.should eq(1)
    captured.not_nil!.closed?.should be_true

    errored : Kino::Video::Decoder? = nil
    expect_raises(Exception, "decode failed") do
      Kino::Video::Decoder.open(IO::Memory.new(mp4_bytes, false), hardware: false) do |dec|
        errored = dec
        raise "decode failed"
      end
    end
    errored.not_nil!.closed?.should be_true
  end
end

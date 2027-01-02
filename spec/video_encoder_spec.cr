require "spec"
require "../src/kino"

private def make_video_encoder_frame(width : Int32, height : Int32, shift : Int32, index : Int32) : Kino::Video::Frame
  rgba = Bytes.new(width * height * 4)
  height.times do |row|
    width.times do |col|
      off = (row * width + col) * 4
      rgba[off] = ((col * 255 // Math.max(1, width - 1) + shift) & 0xFF).to_u8
      rgba[off + 1] = ((row * 255 // Math.max(1, height - 1)) & 0xFF).to_u8
      rgba[off + 2] = (((col + row) * 128 // Math.max(1, width + height) + shift) & 0xFF).to_u8
      rgba[off + 3] = 255_u8
    end
  end
  Kino::Video::Frame.from_rgba(rgba, width, height, index: index, pts: index / 30.0, duration: 1.0 / 30.0)
end

private def encoder_rgb_psnr(a : Bytes, b : Bytes, width : Int32, height : Int32) : Float64
  mse = 0.0
  pixels = width * height
  pixels.times do |idx|
    base = idx * 4
    3.times do |ch|
      diff = a[base + ch].to_f64 - b[base + ch].to_f64
      mse += diff * diff
    end
  end
  mse /= (pixels * 3).to_f64
  return 99.0 if mse < 1e-6
  10.0 * Math.log10((255.0 * 255.0) / mse)
end

private def decode_samples_for_codec(
  codec : String,
  cfg : Bytes,
  samples : Array(Kino::Video::Encoder::EncodedSample),
  width : Int32,
  height : Int32,
  *,
  hardware : Bool,
) : Array(Kino::Video::Frame)
  frames = [] of Kino::Video::Frame
  case codec
  when "avc1"
    dec = Kino::H264::Decoder.from_avcc(cfg, hardware: hardware)
    begin
      samples.each_with_index do |s, i|
        if f = dec.decode_avcc_video_frame(s.data, index: i, keyframe: s.keyframe)
          frames << f
        end
      end
    ensure
      dec.close
    end
  when "hvc1"
    dec = Kino::HEVC::Decoder.from_hvcc(cfg, hardware: hardware)
    begin
      samples.each_with_index do |s, i|
        if f = dec.decode_hvcc_frame(s.data, index: i, keyframe: s.keyframe)
          frames << f
        end
      end
      frames.concat(dec.flush)
    ensure
      dec.close
    end
  when "vp09"
    dec = Kino::VP9::Decoder.new(cfg, width: width, height: height, hardware: hardware)
    begin
      samples.each_with_index do |s, i|
        if f = dec.decode_packet(s.data, index: i, keyframe: s.keyframe)
          frames << f
        end
      end
    ensure
      dec.close
    end
  when "av01"
    dec = Kino::AV1::Decoder.new(cfg, width: width, height: height, hardware: hardware)
    begin
      samples.each_with_index do |s, i|
        if f = dec.decode_packet(s.data, index: i, keyframe: s.keyframe)
          frames << f
        end
      end
    ensure
      dec.close
    end
  when "vp08"
    dec = Kino::VP8::Decoder.new
    samples.each_with_index do |s, i|
      if f = dec.decode_frame(s.data, index: i)
        frames << f
      end
    end
  when "apco", "apcs", "apcn", "apch", "ap4h", "ap4x"
    dec = Kino::ProRes::Decoder.new
    samples.each_with_index do |s, i|
      frames << dec.decode_frame(s.data, index: i)
    end
  when "mp2v"
    dec = Kino::MPEG2::Decoder.new
    samples.each do |s|
      dec.feed(s.data) { |f| frames << f }
    end
    dec.flush { |f| frames << f }
  when "raw "
    samples.each_with_index do |s, i|
      frames << Kino::Video::Frame.from_rgba(s.data, width, height, index: i, keyframe: true)
    end
  else
    raise "Unexpected codec #{codec}"
  end
  frames
end

describe Kino::Video::Encoder do
  it "validates dimensions, codec names, and closed state" do
    expect_raises(ArgumentError) { Kino::Video::Encoder.new(0, 120) }
    expect_raises(ArgumentError) { Kino::Video::Encoder.new(128, -1) }
    expect_raises(ArgumentError) { Kino::Video::Encoder.new(128, 96, fps: 0) }
    expect_raises(Kino::Video::Error) { Kino::Video::Encoder.new(128, 96, codec: "no_such_codec") }

    enc = Kino::Video::Encoder.new(128, 96, codec: "vp8", hardware: false)
    enc.codec.should eq("vp08")
    enc.hardware_accelerated?.should be_false
    enc.backend_name.should eq("Software")
    enc.closed?.should be_false
    enc.close
    enc.closed?.should be_true
    expect_raises(Kino::Video::Error) { enc.encode_frame(make_video_encoder_frame(128, 96, 0, 0)) }
  end

  it "prioritizes hardware encoding when supported and falls back to software otherwise" do
    %w[avc1 hvc1 vp09 av01 vp08 apcn apch ap4h mp2v raw].each do |codec|
      enc = Kino::Video::Encoder.new(128, 96, codec: codec, hardware: true)
      begin
        expected_hw = Kino::Video::Encoder.hardware_supported?(codec)
        enc.hardware_accelerated?.should eq(expected_hw)
        if expected_hw
          enc.backend_name.should eq(Kino::HW.backend_name)
        else
          enc.backend_name.should eq("Software")
        end
      ensure
        enc.close
      end
    end
  end

  it "round-trips every supported video codec in explicit software mode (hardware: false)" do
    width = 128
    height = 96
    src_frames = Array(Kino::Video::Frame).new(3) { |i| make_video_encoder_frame(width, height, i * 16, i) }

    [
      {"h264", "avc1"},
      {"hevc", "hvc1"},
      {"vp9", "vp09"},
      {"av1", "av01"},
      {"vp8", "vp08"},
      {"prores", "apcn"},
      {"ap4h", "ap4h"},
      {"mpeg2", "mp2v"},
      {"rgba", "raw "},
    ].each do |alias_name, canonical|
      samples = [] of Kino::Video::Encoder::EncodedSample
      cfg = Bytes.empty
      enc = Kino::Video::Encoder.new(width, height, codec: alias_name, fps: 30, hardware: false)
      begin
        enc.codec.should eq(canonical)
        enc.hardware_accelerated?.should be_false
        src_frames.each do |frame|
          samples.concat(enc.encode_frame(frame))
        end
        cfg = enc.codec_config
      ensure
        enc.close
      end

      samples.size.should eq(src_frames.size)
      samples[0].keyframe.should be_true

      decoded = decode_samples_for_codec(canonical, cfg, samples, width, height, hardware: false)
      decoded.size.should eq(src_frames.size)
      decoded.each_with_index do |dec_frame, idx|
        dec_frame.width.should eq(width)
        dec_frame.height.should eq(height)
        psnr = encoder_rgb_psnr(src_frames[idx].to_rgba, dec_frame.to_rgba, width, height)
        psnr.should be > 28.0
      end
    end
  end

  it "round-trips every supported video codec with hardware priority (hardware: true) and fallback" do
    width = 128
    height = 96
    src_frames = Array(Kino::Video::Frame).new(3) { |i| make_video_encoder_frame(width, height, i * 16, i) }

    %w[avc1 hvc1 vp09 av01 vp08 apcn mp2v].each do |codec|
      samples, cfg = Kino::Video.encode(src_frames, codec: codec, fps: 30, bitrate: 1_500_000, hardware: true)
      samples.size.should eq(src_frames.size)
      samples[0].keyframe.should be_true

      decoded = decode_samples_for_codec(codec, cfg, samples, width, height, hardware: true)
      decoded.size.should eq(src_frames.size)
      decoded.each_with_index do |dec_frame, idx|
        dec_frame.width.should eq(width)
        dec_frame.height.should eq(height)
        psnr = encoder_rgb_psnr(src_frames[idx].to_rgba, dec_frame.to_rgba, width, height)
        psnr.should be > 28.0
      end
    end
  end
end

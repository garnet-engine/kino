require "spec"
require "../src/kino"

private def sine_pcm_s16le(sample_rate : Int32, channels : Int32, frames : Int32, freq : Float64 = 440.0) : Bytes
  io = IO::Memory.new(frames * channels * 2)
  le = IO::ByteFormat::LittleEndian
  frames.times do |i|
    val = (Math.sin(2.0 * Math::PI * freq * i / sample_rate) * 0.5 * 32767.0).round.to_i16
    channels.times { le.encode(val, io) }
  end
  io.to_slice
end

private def build_minimal_midi : Bytes
  io = IO::Memory.new
  be = IO::ByteFormat::BigEndian
  # MThd: format 0, 1 track, 480 ticks/quarter
  io.write("MThd".to_slice)
  be.encode(6_u32, io)
  be.encode(0_u16, io)
  be.encode(1_u16, io)
  be.encode(480_u16, io)
  # MTrk: Note On C4, delta 120, Note Off C4, End of Track
  trk = Bytes[
    0x00, 0x90, 0x3C, 0x64,
    0x78, 0x80, 0x3C, 0x00,
    0x00, 0xFF, 0x2F, 0x00,
  ]
  io.write("MTrk".to_slice)
  be.encode(trk.size.to_u32, io)
  io.write(trk)
  io.to_slice
end

private def build_minimal_vobsub_spu : Bytes
  # 4x2 solid white bitmap at (10, 20)
  even_rle = Bytes[0x11, 0x00] # 4 pixels of color 1, EOL
  odd_rle = Bytes[0x11, 0x00]
  even_offset = 4
  odd_offset = even_offset + even_rle.size
  ctrl_offset = odd_offset + odd_rle.size

  be = IO::ByteFormat::BigEndian
  seq1 = IO::Memory.new
  seq1.write_byte(0x01_u8) # STA_DSP
  seq1.write_byte(0x03_u8) # SET_COLOR
  seq1.write_byte(0x32_u8)
  seq1.write_byte(0x10_u8)
  seq1.write_byte(0x04_u8) # SET_CONTR
  seq1.write_byte(0xFF_u8)
  seq1.write_byte(0xF0_u8)
  # SET_DAREA: x1=10, x2=13, y1=20, y2=21
  seq1.write_byte(0x05_u8)
  seq1.write_byte(0x00_u8)
  seq1.write_byte(0xA0_u8)
  seq1.write_byte(0x0D_u8)
  seq1.write_byte(0x01_u8)
  seq1.write_byte(0x40_u8)
  seq1.write_byte(0x15_u8)
  # SET_DSPXA
  seq1.write_byte(0x06_u8)
  be.encode(even_offset.to_u16, seq1)
  be.encode(odd_offset.to_u16, seq1)
  seq1.write_byte(0xFF_u8)
  seq1_bytes = seq1.to_slice

  seq2_offset = ctrl_offset + 4 + seq1_bytes.size
  ctrl = IO::Memory.new
  be.encode(0_u16, ctrl)
  be.encode(seq2_offset.to_u16, ctrl)
  ctrl.write(seq1_bytes)
  be.encode(180_u16, ctrl) # ~2.0s stop delay
  be.encode(seq2_offset.to_u16, ctrl)
  ctrl.write_byte(0x02_u8) # STP_DSP
  ctrl.write_byte(0xFF_u8)
  ctrl_bytes = ctrl.to_slice

  total = ctrl_offset + ctrl_bytes.size
  pkt = IO::Memory.new(total)
  be.encode(total.to_u16, pkt)
  be.encode(ctrl_offset.to_u16, pkt)
  pkt.write(even_rle)
  pkt.write(odd_rle)
  pkt.write(ctrl_bytes)
  pkt.to_slice
end

describe "Kino full shard integration" do
  it "exposes Kino::ID3, Kino::DSP, Kino::Mixer, and Kino::HLS via require kino" do
    Kino::DSP.db_to_linear(0.0).should be_close(1.0, 1e-6)
    mixer = Kino::Mixer.new(sample_rate: 48_000, channels: 2)
    mixer.sample_rate.should eq(48_000)

    playlist = Kino::HLS.parse_media("#EXTM3U\n#EXT-X-TARGETDURATION:6\n#EXTINF:6.0,\nseg0.ts\n#EXT-X-ENDLIST\n")
    playlist.segments.size.should eq(1)
  end

  it "auto-detects and decodes CAF (via kino-caf), AVI, FLV, and MPEG-TS audio" do
    # CAF via kino-caf Muxer
    caf_io = IO::Memory.new
    caf_mux = Kino::CAF::Muxer.new(caf_io, Kino::CAF::AudioDescription.pcm(48_000.0, 2_u32, 16_u32, little_endian: true))
    caf_mux.write_packet(sine_pcm_s16le(48_000, 2, 1024))
    caf_mux.finish
    caf_dec = Kino::Audio::Decoder.new(IO::Memory.new(caf_io.to_slice, writable: false))
    caf_dec.format.should eq(Kino::Audio::Format::CAF)
    caf_pcm = Kino::Audio.decode(caf_io.to_slice)
    caf_pcm.frames.should eq(1024)

    # AVI PCM audio via kino-avi Muxer
    avi_io = IO::Memory.new
    avi_mux = Kino::AVI::Muxer.new(avi_io)
    avi_mux.add_audio_track(Kino::AVI::WAVE_FORMAT_PCM, 2_u16, 44_100_u32, 16_u16)
    avi_mux.write_packet(0, sine_pcm_s16le(44_100, 2, 1024))
    avi_mux.finish
    avi_dec = Kino::Audio::Decoder.new(IO::Memory.new(avi_io.to_slice, writable: false))
    avi_dec.format.should eq(Kino::Audio::Format::AVI)
    avi_pcm = Kino::Audio.decode(avi_io.to_slice)
    avi_pcm.frames.should eq(1024)

    # FLV AAC audio via kino-flv Muxer
    aac_samples = Slice(Float32).new(2048 * 2) { |i| Math.sin(2.0 * Math::PI * 440.0 * (i // 2) / 44_100.0).to_f32 * 0.4_f32 }
    aac_enc = Kino::AAC::Encoder.new(sample_rate: 44_100, channels: 2, bitrate: 128_000)
    aac_frames = aac_enc.encode_interleaved(aac_samples)
    aac_frames.concat(aac_enc.flush)
    flv_io = IO::Memory.new
    flv_mux = Kino::FLV::Muxer.new(flv_io, has_video: false, has_audio: true)
    flv_mux.write_aac_sequence_header(aac_enc.audio_specific_config, 0_i64)
    aac_frames.each_with_index { |f, idx| flv_mux.write_aac_packet(f, idx.to_i64 * 23_i64) }
    flv_mux.finish
    flv_dec = Kino::Audio::Decoder.new(IO::Memory.new(flv_io.to_slice, writable: false))
    flv_dec.format.should eq(Kino::Audio::Format::FLV)
    flv_pcm = Kino::Audio.decode(flv_io.to_slice)
    flv_pcm.frames.should be > 0

    # MPEG-TS AAC audio via kino-ts Writer
    adts_bytes = Kino::Audio.encode(Kino::Audio::Format::AAC, aac_samples, sample_rate: 44_100, channels: 2)
    ts_io = IO::Memory.new
    ts_writer = Kino::TS::Writer.new(ts_io)
    audio_pid = ts_writer.add_track(Kino::TS::StreamType::AAC)
    ts_writer.write_packet(audio_pid, adts_bytes, pts: 0_i64, keyframe: true)
    ts_dec = Kino::Audio::Decoder.new(IO::Memory.new(ts_io.to_slice, writable: false))
    ts_dec.format.should eq(Kino::Audio::Format::TS)
    ts_pcm = Kino::Audio.decode(ts_io.to_slice)
    ts_pcm.frames.should be > 0
  end

  it "auto-detects and decodes MIDI and SID audio via Kino::Audio::Decoder" do
    midi = build_minimal_midi
    midi_dec = Kino::Audio::Decoder.new(IO::Memory.new(midi, writable: false))
    midi_dec.format.should eq(Kino::Audio::Format::MIDI)
    buf = Slice(Float32).new(512 * 2, 0.0_f32)
    midi_dec.read(buf).should be > 0

    # Minimal PSID with RTS ($60) at init & play
    sid = Bytes.new(0x7C + 2, 0_u8)
    sid[0, 4].copy_from("PSID".to_slice)
    IO::ByteFormat::BigEndian.encode(2_u16, sid[4, 2])
    IO::ByteFormat::BigEndian.encode(0x7C_u16, sid[6, 2])
    IO::ByteFormat::BigEndian.encode(0x1000_u16, sid[8, 2])
    IO::ByteFormat::BigEndian.encode(0x1000_u16, sid[10, 2])
    IO::ByteFormat::BigEndian.encode(0x1001_u16, sid[12, 2])
    IO::ByteFormat::BigEndian.encode(1_u16, sid[14, 2])
    IO::ByteFormat::BigEndian.encode(1_u16, sid[16, 2])
    sid[0x7C] = 0x60_u8 # RTS
    sid[0x7D] = 0x60_u8 # RTS
    sid_dec = Kino::Audio::Decoder.new(IO::Memory.new(sid, writable: false))
    sid_dec.format.should eq(Kino::Audio::Format::SID)
    sid_dec.read(buf).should be > 0
  end

  it "decodes VobSub subtitles from MKV S_VOBSUB and renders RGBA textures" do
    idx_header = "size: 720x480\npalette: 000000, ffffff, 808080, ffff00, 000000, ffffff, 808080, ffff00, 000000, ffffff, 808080, ffff00, 000000, ffffff, 808080, ffff00\n"
    Kino::Subtitle.detect(idx_header.to_slice).should eq(Kino::Subtitle::Format::VobSub)

    spu = build_minimal_vobsub_spu
    mkv_io = IO::Memory.new
    writer = Kino::MKV::Writer.new(mkv_io, doc_type: "matroska")
    sub_track = writer.add_subtitle_track(codec_id: "S_VOBSUB", codec_private: idx_header.to_slice, language: "eng", name: "DVD Subs")
    writer.write_packet(sub_track, spu, pts_ns: 1_000_000_000_i64, keyframe: true, duration_ns: 2_000_000_000_i64)
    writer.finish

    mkv_bytes = mkv_io.to_slice
    Kino::Subtitle.detect(mkv_bytes).should eq(Kino::Subtitle::Format::VobSub)

    track = Kino::Subtitle.decode(mkv_bytes)
    track.format.should eq(Kino::Subtitle::Format::VobSub)
    track.language.should eq("eng")
    track.cues.size.should eq(1)
    track.cues[0].bitmap.should_not be_nil

    tex = track.render_at(1.5, 720, 480)
    tex.should_not be_nil
    if t = tex
      t.width.should be > 0
      t.height.should be > 0
      t.rgba.size.should eq(t.width * t.height * 4)
    end
  end

  it "decodes VP8 (MKV), MPEG-2 (TS), and ProRes (MOV) via Kino::Video::Decoder" do
    ffmpeg = Process.find_executable("ffmpeg")
    next unless ffmpeg

    # 1. VP8 in MKV
    vp8_tmp = File.tempfile("kino-int-vp8", ".webm")
    begin
      res = Process.run(ffmpeg, [
        "-y", "-v", "error",
        "-f", "lavfi", "-i", "testsrc2=size=64x48:rate=25:duration=0.08",
        "-c:v", "libvpx", "-g", "1", "-pix_fmt", "yuv420p",
        vp8_tmp.path,
      ], output: Process::Redirect::Close, error: Process::Redirect::Close)
      res.success?.should be_true

      frames = Kino::Video.decode(File.read(vp8_tmp.path).to_slice, hardware: false)
      frames.size.should be >= 2
      frames[0].width.should eq(64)
      frames[0].height.should eq(48)
    ensure
      vp8_tmp.delete
    end

    # 2. MPEG-2 in MPEG-TS
    m2v_tmp = File.tempfile("kino-int-mpeg2", ".ts")
    begin
      res = Process.run(ffmpeg, [
        "-y", "-v", "error",
        "-f", "lavfi", "-i", "testsrc2=size=64x48:rate=25:duration=0.08",
        "-c:v", "mpeg2video", "-g", "1", "-bf", "0", "-pix_fmt", "yuv420p",
        "-f", "mpegts", m2v_tmp.path,
      ], output: Process::Redirect::Close, error: Process::Redirect::Close)
      res.success?.should be_true

      frames = Kino::Video.decode(File.read(m2v_tmp.path).to_slice, hardware: false)
      frames.size.should be >= 2
      frames[0].width.should eq(64)
      frames[0].height.should eq(48)
    ensure
      m2v_tmp.delete
    end

    # 3. ProRes in MOV (software + hardware)
    prores_tmp = File.tempfile("kino-int-prores", ".mov")
    begin
      res = Process.run(ffmpeg, [
        "-y", "-v", "error",
        "-f", "lavfi", "-i", "testsrc2=size=64x48:rate=25:duration=0.08",
        "-c:v", "prores_ks", "-profile:v", "2", "-pix_fmt", "yuv422p10le",
        prores_tmp.path,
      ], output: Process::Redirect::Close, error: Process::Redirect::Close)
      res.success?.should be_true

      mov_bytes = File.read(prores_tmp.path).to_slice
      sw_frames = Kino::Video.decode(mov_bytes, hardware: false)
      sw_frames.size.should be >= 2
      sw_frames[0].width.should eq(64)
      sw_frames[0].height.should eq(48)

      hw_frames = Kino::Video.decode(mov_bytes, hardware: true)
      hw_frames.size.should be >= 2
      hw_frames[0].width.should eq(64)
      hw_frames[0].height.should eq(48)
    ensure
      prores_tmp.delete
    end
  end
end

require "spec"
require "../src/kino/subtitle"
require "../src/kino/subtitle_renderer"

private def build_pgs_segment(pts_sec : Float64, type : UInt8, payload : Bytes) : Bytes
  pts_ticks = (pts_sec * 90_000.0).round.to_u32
  io = IO::Memory.new
  io.write(Bytes[0x50, 0x47]) # "PG"
  IO::ByteFormat::BigEndian.encode(pts_ticks, io)
  IO::ByteFormat::BigEndian.encode(0_u32, io)
  io.write_byte(type)
  IO::ByteFormat::BigEndian.encode(payload.size.to_u16, io)
  io.write(payload)
  io.to_slice
end

private def build_test_pgs_sup : Bytes
  io = IO::Memory.new

  # Display set 1 at t = 1.0s: 1920x1080, 1 object at (100, 800), 4x4 opaque red square
  pcs1 = IO::Memory.new
  IO::ByteFormat::BigEndian.encode(1920_u16, pcs1) # video_width
  IO::ByteFormat::BigEndian.encode(1080_u16, pcs1) # video_height
  pcs1.write_byte(0x10_u8)                         # frame_rate
  IO::ByteFormat::BigEndian.encode(1_u16, pcs1)    # composition_number
  pcs1.write_byte(0x80_u8)                         # EpochStart
  pcs1.write_byte(0x00_u8)                         # palette_update = false
  pcs1.write_byte(0x00_u8)                         # palette_id = 0
  pcs1.write_byte(1_u8)                            # num_objects = 1
  IO::ByteFormat::BigEndian.encode(0_u16, pcs1)    # object_id = 0
  pcs1.write_byte(0_u8)                            # window_id = 0
  pcs1.write_byte(0_u8)                            # flags (not cropped, not forced)
  IO::ByteFormat::BigEndian.encode(100_u16, pcs1)  # x = 100
  IO::ByteFormat::BigEndian.encode(800_u16, pcs1)  # y = 800
  io.write(build_pgs_segment(1.0, 0x16_u8, pcs1.to_slice))

  # PDS: palette 0, entry 1 = bright white (Y=235, Cr=128, Cb=128, A=255)
  pds = Bytes[0x00, 0x00, 0x01, 235_u8, 128_u8, 128_u8, 255_u8]
  io.write(build_pgs_segment(1.0, 0x14_u8, pds))

  # ODS: object 0, 4x4 filled with palette index 1
  # RLE: 4 rows of [0x01, 0x01, 0x01, 0x01, 0x00, 0x00]
  rle = IO::Memory.new
  4.times do
    rle.write(Bytes[0x01, 0x01, 0x01, 0x01, 0x00, 0x00])
  end
  rle_bytes = rle.to_slice
  data_len = rle_bytes.size + 4

  ods = IO::Memory.new
  IO::ByteFormat::BigEndian.encode(0_u16, ods) # object_id
  ods.write_byte(0_u8)                         # version
  ods.write_byte(0xC0_u8)                      # first & last
  ods.write_byte(((data_len >> 16) & 0xFF).to_u8)
  ods.write_byte(((data_len >> 8) & 0xFF).to_u8)
  ods.write_byte((data_len & 0xFF).to_u8)
  IO::ByteFormat::BigEndian.encode(4_u16, ods) # width = 4
  IO::ByteFormat::BigEndian.encode(4_u16, ods) # height = 4
  ods.write(rle_bytes)
  io.write(build_pgs_segment(1.0, 0x15_u8, ods.to_slice))

  # END for display set 1
  io.write(build_pgs_segment(1.0, 0x80_u8, Bytes.empty))

  # Display set 2 at t = 3.5s: clear screen (0 objects)
  pcs2 = IO::Memory.new
  IO::ByteFormat::BigEndian.encode(1920_u16, pcs2)
  IO::ByteFormat::BigEndian.encode(1080_u16, pcs2)
  pcs2.write_byte(0x10_u8)
  IO::ByteFormat::BigEndian.encode(2_u16, pcs2)
  pcs2.write_byte(0x00_u8) # Normal
  pcs2.write_byte(0x00_u8)
  pcs2.write_byte(0x00_u8)
  pcs2.write_byte(0_u8) # 0 objects -> clear
  io.write(build_pgs_segment(3.5, 0x16_u8, pcs2.to_slice))
  io.write(build_pgs_segment(3.5, 0x80_u8, Bytes.empty))

  io.to_slice
end

private def max_alpha(tex : Kino::Subtitle::Texture) : UInt8
  max_a = 0_u8
  (tex.width * tex.height).times do |i|
    a = tex.rgba[i * 4 + 3]
    max_a = a if a > max_a
  end
  max_a
end

private def non_transparent_pixels(tex : Kino::Subtitle::Texture) : Int32
  count = 0
  (tex.width * tex.height).times do |i|
    count += 1 if tex.rgba[i * 4 + 3] > 0_u8
  end
  count
end

describe Kino::Subtitle do
  describe "Color and Cue helpers" do
    it "constructs colors with from_rgb and from_rgba" do
      c1 = Kino::Subtitle::Color.from_rgb(255, 128, 0)
      c1.r.should eq(255_u8)
      c1.g.should eq(128_u8)
      c1.b.should eq(0_u8)
      c1.a.should eq(255_u8)

      c2 = Kino::Subtitle::Color.from_rgba(10, 20, 30, 128)
      c2.a.should eq(128_u8)

      c3 = Kino::Subtitle::Color.from_rgb(0x112233_u32)
      {c3.r, c3.g, c3.b, c3.a}.should eq({0x11_u8, 0x22_u8, 0x33_u8, 255_u8})

      c4 = Kino::Subtitle::Color.from_rgba(0x11223380_u32)
      {c4.r, c4.g, c4.b, c4.a}.should eq({0x11_u8, 0x22_u8, 0x33_u8, 0x80_u8})
    end

    it "computes active_at?, alpha_at (\\fad), and position_at (\\move)" do
      cue = Kino::Subtitle::Cue.new(
        start_time: 1.0,
        end_time: 5.0,
        plain_text: "Moving",
        fade: {1000, 1000},
        move: {100.0, 200.0, 500.0, 400.0, 0, 4000},
      )

      cue.active_at?(0.99).should be_false
      cue.active_at?(1.0).should be_true
      cue.active_at?(4.99).should be_true
      cue.active_at?(5.0).should be_false

      cue.alpha_at(1.0).should be_close(0.0, 1e-6)
      cue.alpha_at(1.5).should be_close(0.5, 1e-6)
      cue.alpha_at(3.0).should be_close(1.0, 1e-6)
      cue.alpha_at(4.5).should be_close(0.5, 1e-6)

      pos_start = cue.position_at(1.0).not_nil!
      pos_start[0].should be_close(100.0, 1e-6)
      pos_start[1].should be_close(200.0, 1e-6)

      pos_mid = cue.position_at(3.0).not_nil!
      pos_mid[0].should be_close(300.0, 1e-6)
      pos_mid[1].should be_close(300.0, 1e-6)

      pos_end = cue.position_at(5.0).not_nil!
      pos_end[0].should be_close(500.0, 1e-6)
      pos_end[1].should be_close(400.0, 1e-6)
    end
  end

  describe "standalone format detection and decoding" do
    it "detects and decodes SRT with inline formatting" do
      srt = <<-SRT
        1
        00:00:01,000 --> 00:00:03,500
        <b>Hello</b> <font color="#FF0000">World</font>

        2
        00:00:04,000 --> 00:00:06,000
        <i>Second line</i>
        SRT

      Kino::Subtitle.detect(srt.to_slice).should eq(Kino::Subtitle::Format::SRT)
      track = Kino::Subtitle.decode(srt)
      track.format.should eq(Kino::Subtitle::Format::SRT)
      track.cues.size.should eq(2)
      track.cues[0].plain_text.should eq("Hello World")
      track.cues[0].start_time.should be_close(1.0, 1e-6)
      track.cues[0].end_time.should be_close(3.5, 1e-6)

      bold_span = track.cues[0].spans.find! { |span| span.text == "Hello" }
      bold_span.style.bold?.should be_true

      red_span = track.cues[0].spans.find! { |span| span.text == "World" }
      red_span.style.primary_color.r.should eq(255_u8)
      red_span.style.primary_color.g.should eq(0_u8)
      red_span.style.primary_color.b.should eq(0_u8)
    end

    it "detects and decodes WebVTT" do
      vtt = <<-VTT
        WEBVTT

        00:00:01.000 --> 00:00:04.000 align:center line:0%
        <b>Top</b> caption
        VTT

      Kino::Subtitle.detect(vtt.to_slice).should eq(Kino::Subtitle::Format::WebVTT)
      track = Kino::Subtitle.decode(vtt)
      track.format.should eq(Kino::Subtitle::Format::WebVTT)
      track.cues.size.should eq(1)
      track.cues[0].plain_text.should eq("Top caption")
      track.cues[0].alignment.should eq(8)
    end

    it "detects and decodes ASS with styles, colors, \\pos, \\an, and \\fad" do
      ass = <<-'ASS'
        [Script Info]
        ScriptType: v4.00+
        PlayResX: 1280
        PlayResY: 720

        [V4+ Styles]
        Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
        Style: Default,Helvetica,36,&H00FFFFFF,&H000000FF,&H00000000,&H80000000,0,0,0,0,100,100,0,0,1,2,1,2,20,20,20,1

        [Events]
        Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
        Dialogue: 1,0:00:01.00,0:00:04.00,Default,,0,0,0,,{\an8\fad(500,500)\c&H0000FF&}Top Red
        Dialogue: 0,0:00:01.00,0:00:04.00,Default,,0,0,0,,{\pos(640,360)}Centered
        ASS

      Kino::Subtitle.detect(ass.to_slice).should eq(Kino::Subtitle::Format::ASS)
      track = Kino::Subtitle.decode(ass)
      track.format.should eq(Kino::Subtitle::Format::ASS)
      track.play_res_x.should eq(1280)
      track.play_res_y.should eq(720)
      track.cues.size.should eq(2)

      # cues_at sorts by layer (0 before 1)
      active = track.cues_at(2.0)
      active.size.should eq(2)
      active[0].layer.should eq(0)
      active[0].plain_text.should eq("Centered")
      active[0].position.should eq({640.0, 360.0})

      active[1].layer.should eq(1)
      active[1].plain_text.should eq("Top Red")
      active[1].alignment.should eq(8)
      active[1].fade.should eq({500, 500})
      active[1].spans.first.style.primary_color.r.should eq(255_u8)
      active[1].spans.first.style.primary_color.g.should eq(0_u8)
      active[1].spans.first.style.primary_color.b.should eq(0_u8)
    end

    it "detects and decodes PGS .sup files" do
      sup = build_test_pgs_sup
      Kino::Subtitle.detect(sup).should eq(Kino::Subtitle::Format::PGS)

      track = Kino::Subtitle.decode(sup)
      track.format.should eq(Kino::Subtitle::Format::PGS)
      track.play_res_x.should eq(1920)
      track.play_res_y.should eq(1080)
      track.cues.size.should eq(1)

      cue = track.cues.first
      cue.start_time.should be_close(1.0, 1e-3)
      cue.end_time.should be_close(3.5, 1e-3)
      bm = cue.bitmap.not_nil!
      bm.x.should eq(100)
      bm.y.should eq(800)
      bm.width.should eq(4)
      bm.height.should eq(4)
      bm.rgba.size.should eq(4 * 4 * 4)
    end
  end

  describe "container-embedded subtitles" do
    it "decodes MKV-embedded SRT (S_TEXT/UTF8)" do
      io = IO::Memory.new
      writer = Kino::MKV::Writer.new(io)
      tn = writer.add_subtitle_track("S_TEXT/UTF8", language: "eng", name: "English")
      writer.write_packet(tn, "<i>Hello MKV</i>".to_slice, pts_ns: 1_000_000_000_i64, duration_ns: 2_000_000_000_i64, keyframe: true)
      writer.finish

      mkv_bytes = io.to_slice
      Kino::Subtitle.detect(mkv_bytes).should eq(Kino::Subtitle::Format::SRT)

      track = Kino::Subtitle.decode(mkv_bytes)
      track.format.should eq(Kino::Subtitle::Format::SRT)
      track.language.should eq("eng")
      track.name.should eq("English")
      track.cues.size.should eq(1)
      track.cues[0].plain_text.should eq("Hello MKV")
      track.cues[0].spans.first.style.italic?.should be_true
      track.cues[0].start_time.should be_close(1.0, 1e-6)
      track.cues[0].end_time.should be_close(3.0, 1e-6)
    end

    it "decodes MKV-embedded ASS (S_TEXT/ASS) via from_mkv" do
      ass_header = <<-ASS
        [Script Info]
        ScriptType: v4.00+
        PlayResX: 1920
        PlayResY: 1080

        [V4+ Styles]
        Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
        Style: Default,Arial,48,&H0000FFFF,&H000000FF,&H00000000,&H80000000,-1,0,0,0,100,100,0,0,1,2,2,2,40,40,40,1
        ASS

      io = IO::Memory.new
      writer = Kino::MKV::Writer.new(io)
      tn = writer.add_subtitle_track("S_TEXT/ASS", codec_private: ass_header.to_slice, language: "jpn", name: "Fansub")
      writer.write_packet(tn, "0,0,Default,,0,0,0,,{\\an8}MKV ASS Line".to_slice, pts_ns: 2_000_000_000_i64, duration_ns: 3_000_000_000_i64, keyframe: true)
      writer.finish

      reader = Kino::MKV::Reader.new(IO::Memory.new(io.to_slice, writable: false))
      track = Kino::Subtitle.from_mkv(reader, tn)
      track.format.should eq(Kino::Subtitle::Format::ASS)
      track.play_res_x.should eq(1920)
      track.play_res_y.should eq(1080)
      track.language.should eq("jpn")
      track.cues.size.should eq(1)
      track.cues[0].plain_text.should eq("MKV ASS Line")
      track.cues[0].alignment.should eq(8)
      track.cues[0].spans.first.style.bold?.should be_true
    end

    it "decodes MP4/MOV-embedded tx3g subtitles" do
      io = IO::Memory.new
      writer = Kino::MOV::Writer.new(
        io,
        subtitle_config: Kino::MOV::SubtitleTrackConfig.new(timescale: 1000_u32, language: "eng", width: 1280, height: 720),
      )
      writer.write_subtitle_sample("Hello TX3G", 2000_u32)
      writer.write_subtitle_sample("", 500_u32)
      writer.write_subtitle_sample("Second TX3G", 1500_u32)
      writer.finish

      mov_bytes = io.to_slice
      Kino::Subtitle.detect(mov_bytes).should eq(Kino::Subtitle::Format::TX3G)

      track = Kino::Subtitle.decode(mov_bytes)
      track.format.should eq(Kino::Subtitle::Format::TX3G)
      track.language.should eq("eng")
      track.cues.size.should eq(2)
      track.cues[0].plain_text.should eq("Hello TX3G")
      track.cues[0].start_time.should be_close(0.0, 1e-6)
      track.cues[0].end_time.should be_close(2.0, 1e-6)
      track.cues[1].plain_text.should eq("Second TX3G")
      track.cues[1].start_time.should be_close(2.5, 1e-6)
      track.cues[1].end_time.should be_close(4.0, 1e-6)
    end
  end

  describe Kino::Subtitle::Renderer do
    backends = {% if flag?(:darwin) %}
                 [Kino::Subtitle::Renderer::Backend::CoreText, Kino::Subtitle::Renderer::Backend::Software]
               {% else %}
                 [Kino::Subtitle::Renderer::Backend::Software]
               {% end %}

    backends.each do |backend|
      describe "with #{backend} backend" do
        it "renders non-empty RGBA8 textures and respects \\an8 vs \\an2 positioning" do
          renderer = Kino::Subtitle::Renderer.new(backend: backend)

          top_cue = Kino::Subtitle::Cue.new(
            start_time: 0.0,
            end_time: 5.0,
            plain_text: "Top Subtitle",
            spans: [Kino::Subtitle::Span.new("Top Subtitle", Kino::Subtitle::Style.new(font_size: 32.0, alignment: 8))],
            alignment: 8,
            play_res_x: 640,
            play_res_y: 360,
          )
          bot_cue = Kino::Subtitle::Cue.new(
            start_time: 0.0,
            end_time: 5.0,
            plain_text: "Bottom Subtitle",
            spans: [Kino::Subtitle::Span.new("Bottom Subtitle", Kino::Subtitle::Style.new(font_size: 32.0, alignment: 2))],
            alignment: 2,
            play_res_x: 640,
            play_res_y: 360,
          )

          top_tex = renderer.render([top_cue], 640, 360, time: 1.0).not_nil!
          bot_tex = renderer.render([bot_cue], 640, 360, time: 1.0).not_nil!

          top_tex.empty?.should be_false
          bot_tex.empty?.should be_false
          non_transparent_pixels(top_tex).should be > 50
          non_transparent_pixels(bot_tex).should be > 50

          # Top-aligned cue must be near the top; bottom-aligned cue near the bottom
          top_tex.y.should be < 100
          bot_tex.y.should be > 250
          top_tex.y.should be < bot_tex.y

          # Full-frame mode returns exact frame dimensions
          full_tex = renderer.render([bot_cue], 640, 360, time: 1.0, full_frame: true).not_nil!
          full_tex.x.should eq(0)
          full_tex.y.should eq(0)
          full_tex.width.should eq(640)
          full_tex.height.should eq(360)
          full_tex.rgba.size.should eq(640 * 360 * 4)
        end

        it "scales alpha during \\fad fade-in" do
          renderer = Kino::Subtitle::Renderer.new(backend: backend)

          cue = Kino::Subtitle::Cue.new(
            start_time: 0.0,
            end_time: 4.0,
            plain_text: "Fading",
            spans: [Kino::Subtitle::Span.new("Fading", Kino::Subtitle::Style.new(font_size: 32.0))],
            fade: {1000, 1000},
            play_res_x: 640,
            play_res_y: 360,
          )

          tex_half = renderer.render([cue], 640, 360, time: 0.5).not_nil!
          tex_full = renderer.render([cue], 640, 360, time: 2.0).not_nil!

          max_a_half = max_alpha(tex_half)
          max_a_full = max_alpha(tex_full)

          max_a_half.should be > 80_u8
          max_a_half.should be < 180_u8
          max_a_full.should eq(255_u8)
        end

        it "renders PGS bitmap overlays with scaling" do
          renderer = Kino::Subtitle::Renderer.new(backend: backend)
          track = Kino::Subtitle.decode(build_test_pgs_sup)

          # Target is half resolution (960x540 vs 1920x1080) -> overlay (100,800,4x4) scales to (50,400,2x2)
          tex = track.render_at(2.0, 960, 540, renderer: renderer).not_nil!
          tex.x.should eq(50)
          tex.y.should eq(400)
          tex.width.should eq(2)
          tex.height.should eq(2)
          non_transparent_pixels(tex).should eq(4)
        end

        it "composites rendered texture onto Kino::Video::Frame" do
          renderer = Kino::Subtitle::Renderer.new(backend: backend)

          # Solid blue 320x180 video frame
          bg = Bytes.new(320 * 180 * 4)
          (320 * 180).times do |i|
            bg[i * 4] = 0_u8
            bg[i * 4 + 1] = 0_u8
            bg[i * 4 + 2] = 200_u8
            bg[i * 4 + 3] = 255_u8
          end
          frame = Kino::Video::Frame.from_rgba(bg, 320, 180, pts: 1.5)

          cue = Kino::Subtitle::Cue.new(
            start_time: 0.0,
            end_time: 3.0,
            plain_text: "HELLO",
            spans: [Kino::Subtitle::Span.new("HELLO", Kino::Subtitle::Style.new(
              font_size: 28.0,
              primary_color: Kino::Subtitle::Color::WHITE,
              outline: 0.0,
              shadow: 0.0,
            ))],
            play_res_x: 320,
            play_res_y: 180,
          )

          tex = renderer.render([cue], 320, 180, time: 1.5).not_nil!
          sub_frame = tex.to_frame(pts: 1.5)
          sub_frame.width.should eq(tex.width)
          sub_frame.height.should eq(tex.height)

          composited = tex.composite_onto(frame)
          composited.width.should eq(320)
          composited.height.should eq(180)
          composited.pts.should eq(1.5)

          out_rgba = composited.to_rgba
          bright_pixels = 0
          (320 * 180).times do |i|
            if out_rgba[i * 4] > 180_u8 && out_rgba[i * 4 + 1] > 180_u8
              bright_pixels += 1
            end
          end
          bright_pixels.should be > 30
        end
      end
    end
  end
end

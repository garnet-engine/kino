require "kino-srt"
require "kino-webvtt"
require "kino-ass"
require "kino-pgs"
require "kino-vobsub"
require "kino-mkv"
require "kino-mp4"
require "kino-mov"
require "kino-hw"

module Kino::Subtitle
  class Error < Exception
  end

  enum Format
    SRT
    WebVTT
    ASS
    PGS
    VobSub
    TX3G
  end

  struct Color
    WHITE       = new(255_u8, 255_u8, 255_u8, 255_u8)
    BLACK       = new(0_u8, 0_u8, 0_u8, 255_u8)
    TRANSPARENT = new(0_u8, 0_u8, 0_u8, 0_u8)

    getter r : UInt8
    getter g : UInt8
    getter b : UInt8
    getter a : UInt8

    def initialize(@r : UInt8 = 255_u8, @g : UInt8 = 255_u8, @b : UInt8 = 255_u8, @a : UInt8 = 255_u8)
    end

    def self.from_rgb(r : Int, g : Int, b : Int) : Color
      new(r.clamp(0, 255).to_u8, g.clamp(0, 255).to_u8, b.clamp(0, 255).to_u8, 255_u8)
    end

    def self.from_rgb(hex : UInt32) : Color
      new(
        ((hex >> 16) & 0xFF_u32).to_u8,
        ((hex >> 8) & 0xFF_u32).to_u8,
        (hex & 0xFF_u32).to_u8,
        255_u8,
      )
    end

    def self.from_rgba(r : Int, g : Int, b : Int, a : Int) : Color
      new(
        r.clamp(0, 255).to_u8,
        g.clamp(0, 255).to_u8,
        b.clamp(0, 255).to_u8,
        a.clamp(0, 255).to_u8,
      )
    end

    def self.from_rgba(hex : UInt32) : Color
      new(
        ((hex >> 24) & 0xFF_u32).to_u8,
        ((hex >> 16) & 0xFF_u32).to_u8,
        ((hex >> 8) & 0xFF_u32).to_u8,
        (hex & 0xFF_u32).to_u8,
      )
    end

    def with_alpha(alpha : UInt8) : Color
      Color.new(@r, @g, @b, alpha)
    end
  end

  struct Style
    getter font_name : String
    getter font_size : Float64
    getter primary_color : Color
    getter outline_color : Color
    getter back_color : Color
    getter? bold : Bool
    getter? italic : Bool
    getter? underline : Bool
    getter? strikeout : Bool
    getter outline : Float64
    getter shadow : Float64
    getter alignment : Int32
    getter margin_l : Int32
    getter margin_r : Int32
    getter margin_v : Int32
    getter border_style : Int32

    def initialize(
      @font_name : String = "Helvetica",
      @font_size : Float64 = 24.0,
      @primary_color : Color = Color::WHITE,
      @outline_color : Color = Color::BLACK,
      @back_color : Color = Color.new(0_u8, 0_u8, 0_u8, 128_u8),
      @bold : Bool = false,
      @italic : Bool = false,
      @underline : Bool = false,
      @strikeout : Bool = false,
      @outline : Float64 = 1.5,
      @shadow : Float64 = 1.0,
      @alignment : Int32 = 2,
      @margin_l : Int32 = 20,
      @margin_r : Int32 = 20,
      @margin_v : Int32 = 20,
      @border_style : Int32 = 1,
    )
    end

    def bold? : Bool
      @bold
    end

    def italic? : Bool
      @italic
    end

    def underline? : Bool
      @underline
    end

    def strikeout? : Bool
      @strikeout
    end
  end

  struct Span
    getter text : String
    getter style : Style

    def initialize(@text : String, @style : Style = Style.new)
    end
  end

  struct BitmapOverlay
    getter x : Int32
    getter y : Int32
    getter width : Int32
    getter height : Int32
    getter rgba : Bytes

    def initialize(@x : Int32, @y : Int32, @width : Int32, @height : Int32, @rgba : Bytes)
    end
  end

  struct Cue
    getter start_time : Float64
    getter end_time : Float64
    getter plain_text : String
    getter spans : Array(Span)
    getter layer : Int32
    getter alignment : Int32
    getter position : {Float64, Float64}?
    getter move : {Float64, Float64, Float64, Float64, Int32?, Int32?}?
    getter fade : {Int32, Int32}?
    getter play_res_x : Int32?
    getter play_res_y : Int32?
    getter bitmap : BitmapOverlay?

    def initialize(
      @start_time : Float64,
      @end_time : Float64,
      @plain_text : String = "",
      @spans : Array(Span) = [] of Span,
      *,
      @layer : Int32 = 0,
      @alignment : Int32 = 2,
      @position : {Float64, Float64}? = nil,
      @move : {Float64, Float64, Float64, Float64, Int32?, Int32?}? = nil,
      @fade : {Int32, Int32}? = nil,
      @play_res_x : Int32? = nil,
      @play_res_y : Int32? = nil,
      @bitmap : BitmapOverlay? = nil,
    )
    end

    def duration : Float64
      @end_time - @start_time
    end

    def active_at?(time : Float64) : Bool
      time >= @start_time && time < @end_time
    end

    # Applies `\fad(t1, t2)` fade-in / fade-out in milliseconds, returning `[0.0, 1.0]`.
    def alpha_at(time : Float64) : Float64
      fad = @fade
      return 1.0 unless fad

      fade_in_ms, fade_out_ms = fad
      elapsed_ms = (time - @start_time) * 1000.0
      remaining_ms = (@end_time - time) * 1000.0

      alpha = 1.0
      if fade_in_ms > 0 && elapsed_ms < fade_in_ms
        alpha *= (elapsed_ms / fade_in_ms.to_f64).clamp(0.0, 1.0)
      end
      if fade_out_ms > 0 && remaining_ms < fade_out_ms
        alpha *= (remaining_ms / fade_out_ms.to_f64).clamp(0.0, 1.0)
      end

      alpha.clamp(0.0, 1.0)
    end

    # Interpolates `\move(x1, y1, x2, y2[, t1, t2])`, or returns `\pos(x, y)` if set.
    def position_at(time : Float64) : {Float64, Float64}?
      if mv = @move
        x1, y1, x2, y2, t1_opt, t2_opt = mv
        duration_ms = (@end_time - @start_time) * 1000.0
        t1 = (t1_opt || 0).to_f64
        t2 = t2_opt ? t2_opt.to_f64 : duration_ms
        elapsed_ms = (time - @start_time) * 1000.0

        return {x1, y1} if elapsed_ms <= t1 || t2 <= t1
        return {x2, y2} if elapsed_ms >= t2

        frac = (elapsed_ms - t1) / (t2 - t1)
        {x1 + (x2 - x1) * frac, y1 + (y2 - y1) * frac}
      else
        @position
      end
    end
  end

  class Track
    getter format : Format
    getter cues : Array(Cue)
    getter play_res_x : Int32
    getter play_res_y : Int32
    getter language : String
    getter name : String

    def initialize(
      @format : Format,
      @cues : Array(Cue) = [] of Cue,
      *,
      @play_res_x : Int32 = 1280,
      @play_res_y : Int32 = 720,
      @language : String = "und",
      @name : String = "",
    )
    end

    def cues_at(time : Float64) : Array(Cue)
      indexed = [] of {Cue, Int32}
      @cues.each_with_index do |cue, idx|
        indexed << {cue, idx} if cue.active_at?(time)
      end
      indexed.sort_by! { |pair| {pair[0].layer, pair[1]} }
      indexed.map(&.[0])
    end

    def render_at(
      time : Float64,
      width : Int32,
      height : Int32,
      *,
      renderer : Renderer? = nil,
      full_frame : Bool = false,
    ) : Texture?
      active = cues_at(time)
      return if active.empty?

      r = renderer || Renderer.new
      r.render(
        active,
        width,
        height,
        time: time,
        play_res_x: @play_res_x,
        play_res_y: @play_res_y,
        full_frame: full_frame,
      )
    end
  end

  # Detects the subtitle format of standalone subtitle bytes or container-embedded
  # subtitle tracks (`.mkv`/`.webm`, `.mp4`/`.mov`).
  def self.detect(bytes : Bytes) : Format?
    return if bytes.empty?

    return Format::PGS if Kino::PGS.detect?(bytes)
    return Format::VobSub if Kino::VobSub.detect_idx?(bytes) || Kino::VobSub.detect_sub?(bytes)
    return Format::WebVTT if Kino::WebVTT.detect?(bytes)
    return Format::ASS if Kino::ASS.detect?(bytes)
    return Format::SRT if Kino::SRT.detect?(bytes)

    if mkv_container?(bytes)
      return detect_mkv_format(bytes)
    end

    if mp4_or_mov_container?(bytes)
      return detect_mp4_format(bytes)
    end

    nil
  end

  # Auto-detects and decodes standalone `.srt`, `.vtt`, `.ass`/`.ssa`, `.sup` (PGS),
  # or container-embedded subtitle tracks from `.mkv`/`.webm` and `.mp4`/`.mov`.
  def self.decode(input : IO | String | Bytes, *, format : Format? = nil) : Track
    bytes = case input
            in Bytes  then input
            in String then input.to_slice
            in IO     then input.getb_to_end
            end

    if format.nil?
      if mkv_container?(bytes)
        reader = Kino::MKV::Reader.new(IO::Memory.new(bytes, false))
        return from_mkv(reader)
      end

      if mp4_or_mov_container?(bytes)
        reader = Kino::MP4::Reader.new(IO::Memory.new(bytes, false))
        return from_mp4(reader)
      end
    end

    fmt = format || detect(bytes) || raise Error.new("Unable to detect subtitle format")

    case fmt
    in .srt?     then decode_srt(bytes)
    in .web_vtt? then decode_webvtt(bytes)
    in .ass?     then decode_ass(bytes)
    in .pgs?     then decode_pgs(bytes)
    in .vob_sub? then decode_vobsub_bytes(bytes)
    in .tx3_g?
      if mp4_or_mov_container?(bytes)
        reader = Kino::MP4::Reader.new(IO::Memory.new(bytes, false))
        from_mp4(reader)
      else
        raise Error.new("TX3G subtitles require an MP4/MOV container")
      end
    end
  end

  # Extracts and decodes a subtitle track from an open `Kino::MKV::Reader`.
  def self.from_mkv(reader : Kino::MKV::Reader, track_number : UInt64? = nil) : Track
    track_info = if tn = track_number
                   reader.track(tn) || raise Error.new("MKV track ##{tn} not found")
                 else
                   reader.first_subtitle_track || raise Error.new("MKV stream contains no subtitle track")
                 end

    default_w, default_h = mkv_video_dimensions(reader)
    lang = track_info.language.empty? ? "und" : track_info.language
    name = track_info.name || ""

    case track_info.codec_id
    when "S_TEXT/UTF8", "S_TEXT/ASCII"
      mkv_srt_track(reader, track_info, default_w, default_h, lang, name)
    when "S_TEXT/ASS", "S_TEXT/SSA"
      mkv_ass_track(reader, track_info, default_w, default_h, lang, name)
    when "S_TEXT/WEBVTT"
      mkv_vtt_track(reader, track_info, default_w, default_h, lang, name)
    when "S_HDMV/PGS"
      mkv_pgs_track(reader, track_info, default_w, default_h, lang, name)
    when "S_VOBSUB"
      mkv_vobsub_track(reader, track_info, default_w, default_h, lang, name)
    else
      raise Error.new("Unsupported MKV subtitle codec: #{track_info.codec_id}")
    end
  end

  private def self.mkv_video_dimensions(reader : Kino::MKV::Reader) : {Int32, Int32}
    if video_track = reader.first_video_track
      width = video_track.width > 0 ? video_track.width : 1280
      height = video_track.height > 0 ? video_track.height : 720
      {width, height}
    else
      {1280, 720}
    end
  end

  private def self.mkv_srt_track(
    reader : Kino::MKV::Reader,
    track_info : Kino::MKV::TrackInfo,
    default_w : Int32,
    default_h : Int32,
    lang : String,
    name : String,
  ) : Track
    cues = [] of Cue
    reader.each_packet(track_info.track_number) do |pkt|
      raw = String.new(pkt.data).rstrip("\0\r\n")
      next if raw.empty?
      start_time = pkt.pts_seconds
      dur = pkt.duration_seconds
      end_time = dur > 0.0 ? start_time + dur : start_time + 3.0
      srt_spans = Kino::SRT::Markup.parse(raw)
      spans = convert_srt_spans(srt_spans)
      plain = srt_spans.join(&.text)
      cues << Cue.new(
        start_time: start_time,
        end_time: end_time,
        plain_text: plain,
        spans: spans,
        play_res_x: default_w,
        play_res_y: default_h,
      )
    end
    Track.new(Format::SRT, cues, play_res_x: default_w, play_res_y: default_h, language: lang, name: name)
  end

  private def self.mkv_ass_track(
    reader : Kino::MKV::Reader,
    track_info : Kino::MKV::TrackInfo,
    default_w : Int32,
    default_h : Int32,
    lang : String,
    name : String,
  ) : Track
    decoder = Kino::ASS::PacketDecoder.new(track_info.codec_private)
    res_x = decoder.info.play_res_x > 0 ? decoder.info.play_res_x : default_w
    res_y = decoder.info.play_res_y > 0 ? decoder.info.play_res_y : default_h
    cues = [] of Cue
    reader.each_packet(track_info.track_number) do |pkt|
      start_time = pkt.pts_seconds
      dur = pkt.duration_seconds
      end_time = dur > 0.0 ? start_time + dur : start_time + 3.0
      if ev = decoder.decode_packet(pkt.data, start_time, end_time)
        cues << convert_ass_event(ev, decoder.script, res_x, res_y)
      end
    end
    Track.new(Format::ASS, cues, play_res_x: res_x, play_res_y: res_y, language: lang, name: name)
  end

  private def self.mkv_vtt_track(
    reader : Kino::MKV::Reader,
    track_info : Kino::MKV::TrackInfo,
    default_w : Int32,
    default_h : Int32,
    lang : String,
    name : String,
  ) : Track
    cues = [] of Cue
    reader.each_packet(track_info.track_number) do |pkt|
      raw = String.new(pkt.data).rstrip("\0\r\n")
      next if raw.empty?
      start_time = pkt.pts_seconds
      dur = pkt.duration_seconds
      end_time = dur > 0.0 ? start_time + dur : start_time + 3.0
      settings = Kino::WebVTT::CueSettings.new
      if extra = pkt.block_additional
        extra_str = String.new(extra)
        first_line = extra_str.split('\n', 2)[0]?.try(&.strip)
        settings = Kino::WebVTT::CueSettings.parse(first_line) if first_line && !first_line.empty?
      end
      vtt_cue = Kino::WebVTT::Cue.new(
        start_time: start_time,
        end_time: end_time,
        text: raw,
        settings: settings,
      )
      cues << convert_vtt_cue(vtt_cue, default_w, default_h)
    end
    Track.new(Format::WebVTT, cues, play_res_x: default_w, play_res_y: default_h, language: lang, name: name)
  end

  private def self.mkv_pgs_track(
    reader : Kino::MKV::Reader,
    track_info : Kino::MKV::TrackInfo,
    default_w : Int32,
    default_h : Int32,
    lang : String,
    name : String,
  ) : Track
    decoder = Kino::PGS::Decoder.new
    display_sets = [] of Kino::PGS::DisplaySet
    reader.each_packet(track_info.track_number) do |pkt|
      decoder.feed_packet(pkt.data, pkt.pts_seconds) do |display_set|
        display_sets << display_set
      end
    end
    build_pgs_track(display_sets, default_w, default_h, lang, name)
  end

  private def self.mkv_vobsub_track(
    reader : Kino::MKV::Reader,
    track_info : Kino::MKV::TrackInfo,
    default_w : Int32,
    default_h : Int32,
    lang : String,
    name : String,
  ) : Track
    decoder = Kino::VobSub::Decoder.from_codec_private(track_info.codec_private)
    res_x = decoder.video_width > 0 ? decoder.video_width : default_w
    res_y = decoder.video_height > 0 ? decoder.video_height : default_h

    vob_cues = [] of {Kino::VobSub::Cue, Float64}
    reader.each_packet(track_info.track_number) do |pkt|
      if vc = decoder.feed_spu(pkt.data, pkt.pts_seconds)
        vob_cues << {vc, pkt.duration_seconds}
      end
    end

    cues = [] of Cue
    vob_cues.each_with_index do |(vob_cue, pkt_dur), idx|
      end_time = vob_cue.end_pts || (pkt_dur > 0.0 ? vob_cue.pts + pkt_dur : nil)
      if end_time.nil?
        end_time = if idx + 1 < vob_cues.size
                     vob_cues[idx + 1][0].pts
                   else
                     vob_cue.pts + 5.0
                   end
      end
      end_time = vob_cue.pts + 5.0 if end_time <= vob_cue.pts

      ov = vob_cue.overlay
      bm = BitmapOverlay.new(ov.x, ov.y, ov.width, ov.height, ov.rgba)
      cues << Cue.new(
        start_time: vob_cue.pts,
        end_time: end_time,
        plain_text: "",
        spans: [] of Span,
        play_res_x: vob_cue.video_width > 0 ? vob_cue.video_width : res_x,
        play_res_y: vob_cue.video_height > 0 ? vob_cue.video_height : res_y,
        bitmap: bm,
      )
    end

    Track.new(Format::VobSub, cues, play_res_x: res_x, play_res_y: res_y, language: lang, name: name)
  end

  # Decodes a standalone DVD VobSub `.idx` + `.sub` subtitle pair into a `Track`
  # with `BitmapOverlay` cues ready for RGBA texture rendering.
  def self.decode_vobsub(
    idx : IO | String | Bytes,
    sub : IO | Bytes,
    *,
    track_index : Int32? = nil,
    language : String = "und",
    name : String = "",
  ) : Track
    idx_text = case idx
               in String then idx
               in Bytes  then String.new(idx)
               in IO     then idx.gets_to_end
               end
    sub_bytes = case sub
                in Bytes then sub
                in IO    then sub.getb_to_end
                end

    parsed_idx = Kino::VobSub::IdxFile.parse(idx_text)
    decoder = Kino::VobSub::Decoder.new(parsed_idx)
    vob_cues = decoder.decode_sub(sub_bytes, track_index: track_index)

    res_x = decoder.video_width > 0 ? decoder.video_width : 720
    res_y = decoder.video_height > 0 ? decoder.video_height : 480
    resolved_lang = if language != "und"
                      language
                    elsif (ti = track_index) && (t = parsed_idx.tracks.find { |track| track.index == ti })
                      t.id
                    elsif t = parsed_idx.tracks.find { |track| track.index == parsed_idx.lang_index } || parsed_idx.tracks.first?
                      t.id
                    else
                      "und"
                    end

    build_vobsub_track(vob_cues, res_x, res_y, resolved_lang, name)
  end

  # Extracts and decodes a subtitle track from an open `Kino::MP4::Reader`.
  def self.from_mp4(reader : Kino::MP4::Reader, track_id : UInt32? = nil) : Track
    track_info = if tid = track_id
                   reader.track(tid) || raise Error.new("MP4 track ##{tid} not found")
                 else
                   reader.first_subtitle_track || raise Error.new("MP4 stream contains no subtitle track")
                 end

    default_w, default_h = mp4_subtitle_dimensions(reader, track_info)
    ts = track_info.timescale > 0 ? track_info.timescale.to_f64 : 1000.0
    lang = track_info.language.empty? ? "und" : track_info.language
    name = track_info.handler_name

    case track_info.codec
    when "tx3g", "text"
      mp4_tx3g_track(reader, track_info, ts, default_w, default_h, lang, name)
    when "wvtt"
      mp4_wvtt_track(reader, track_info, ts, default_w, default_h, lang, name)
    else
      raise Error.new("Unsupported MP4 subtitle codec: #{track_info.codec}")
    end
  end

  private def self.mp4_subtitle_dimensions(reader : Kino::MP4::Reader, track_info : Kino::MP4::TrackInfo) : {Int32, Int32}
    if video_track = reader.first_video_track
      width = video_track.width > 0 ? video_track.width : 1280
      height = video_track.height > 0 ? video_track.height : 720
      {width, height}
    elsif track_info.width > 0 && track_info.height > 0
      {track_info.width, track_info.height}
    else
      {1280, 720}
    end
  end

  private def self.mp4_tx3g_track(
    reader : Kino::MP4::Reader,
    track_info : Kino::MP4::TrackInfo,
    timescale : Float64,
    default_w : Int32,
    default_h : Int32,
    lang : String,
    name : String,
  ) : Track
    cues = [] of Cue
    reader.each_sample(track_info.id) do |sample|
      text = Kino::MOV.decode_text_sample(sample.data)
      next if text.empty?
      start_time = sample.pts.to_f64 / timescale
      end_time = (sample.pts + sample.duration.to_i64).to_f64 / timescale
      end_time = start_time + 3.0 if end_time <= start_time
      cues << Cue.new(
        start_time: start_time,
        end_time: end_time,
        plain_text: text,
        spans: [Span.new(text, Style.new)],
        play_res_x: default_w,
        play_res_y: default_h,
      )
    end
    Track.new(Format::TX3G, cues, play_res_x: default_w, play_res_y: default_h, language: lang, name: name)
  end

  private def self.mp4_wvtt_track(
    reader : Kino::MP4::Reader,
    track_info : Kino::MP4::TrackInfo,
    timescale : Float64,
    default_w : Int32,
    default_h : Int32,
    lang : String,
    name : String,
  ) : Track
    cues = [] of Cue
    reader.each_sample(track_info.id) do |sample|
      start_time = sample.pts.to_f64 / timescale
      end_time = (sample.pts + sample.duration.to_i64).to_f64 / timescale
      end_time = start_time + 3.0 if end_time <= start_time
      vtt_cues = Kino::WebVTT.decode_mp4_sample(sample.data, start_time, end_time)
      vtt_cues.each do |vtt_cue|
        cues << convert_vtt_cue(vtt_cue, default_w, default_h)
      end
    end
    Track.new(Format::WebVTT, cues, play_res_x: default_w, play_res_y: default_h, language: lang, name: name)
  end

  private def self.mkv_container?(bytes : Bytes) : Bool
    bytes.size >= 4 &&
      bytes[0] == 0x1A_u8 &&
      bytes[1] == 0x45_u8 &&
      bytes[2] == 0xDF_u8 &&
      bytes[3] == 0xA3_u8
  end

  private def self.mp4_or_mov_container?(bytes : Bytes) : Bool
    return true if Kino::MOV.detect?(bytes)
    return false if bytes.size < 12
    box_type = String.new(bytes[4, 4])
    box_type == "ftyp" || box_type == "moov" || box_type == "mdat" || box_type == "styp"
  end

  private def self.detect_mkv_format(bytes : Bytes) : Format?
    reader = Kino::MKV::Reader.new(IO::Memory.new(bytes, false))
    track = reader.first_subtitle_track
    return unless track

    case track.codec_id
    when "S_TEXT/UTF8", "S_TEXT/ASCII" then Format::SRT
    when "S_TEXT/ASS", "S_TEXT/SSA"    then Format::ASS
    when "S_TEXT/WEBVTT"               then Format::WebVTT
    when "S_HDMV/PGS"                  then Format::PGS
    when "S_VOBSUB"                    then Format::VobSub
    end
  rescue
    nil
  end

  private def self.detect_mp4_format(bytes : Bytes) : Format?
    reader = Kino::MP4::Reader.new(IO::Memory.new(bytes, false))
    track = reader.first_subtitle_track
    return unless track

    case track.codec
    when "tx3g", "text" then Format::TX3G
    when "wvtt"         then Format::WebVTT
    end
  rescue
    nil
  end

  private def self.decode_srt(bytes : Bytes) : Track
    srt_cues = Kino::SRT.parse(String.new(bytes))
    cues = srt_cues.map do |srt_cue|
      Cue.new(
        start_time: srt_cue.start_time,
        end_time: srt_cue.end_time,
        plain_text: srt_cue.plain_text,
        spans: convert_srt_spans(srt_cue.spans),
        play_res_x: 1280,
        play_res_y: 720,
      )
    end
    Track.new(Format::SRT, cues, play_res_x: 1280, play_res_y: 720)
  end

  private def self.decode_webvtt(bytes : Bytes) : Track
    doc = Kino::WebVTT.parse(String.new(bytes))
    cues = doc.cues.map { |vtt_cue| convert_vtt_cue(vtt_cue, 1280, 720) }
    Track.new(Format::WebVTT, cues, play_res_x: 1280, play_res_y: 720)
  end

  private def self.decode_ass(bytes : Bytes) : Track
    script = Kino::ASS.parse(String.new(bytes))
    res_x = script.info.play_res_x > 0 ? script.info.play_res_x : 384
    res_y = script.info.play_res_y > 0 ? script.info.play_res_y : 288

    cues = [] of Cue
    script.events.each do |event|
      next unless event.dialogue?
      cues << convert_ass_event(event, script, res_x, res_y)
    end

    Track.new(Format::ASS, cues, play_res_x: res_x, play_res_y: res_y)
  end

  private def self.decode_pgs(bytes : Bytes) : Track
    display_sets = Kino::PGS.decode_sup(bytes)
    build_pgs_track(display_sets, 1920, 1080, "und", "")
  end

  private def self.decode_vobsub_bytes(bytes : Bytes) : Track
    if Kino::VobSub.detect_idx?(bytes)
      raise Error.new("VobSub .idx files require a paired .sub stream; use Kino::Subtitle.decode_vobsub(idx, sub)")
    end
    decoder = Kino::VobSub::Decoder.new
    vob_cues = decoder.decode_sub(bytes)
    build_vobsub_track(vob_cues, decoder.video_width, decoder.video_height, "und", "")
  end

  private def self.build_vobsub_track(
    vob_cues : Array(Kino::VobSub::Cue),
    default_w : Int32,
    default_h : Int32,
    language : String,
    name : String,
  ) : Track
    cues = [] of Cue
    vob_cues.each_with_index do |vob_cue, idx|
      end_time = vob_cue.end_pts
      if end_time.nil?
        end_time = if idx + 1 < vob_cues.size
                     vob_cues[idx + 1].pts
                   else
                     vob_cue.pts + 5.0
                   end
      end
      end_time = vob_cue.pts + 5.0 if end_time <= vob_cue.pts

      ov = vob_cue.overlay
      bm = BitmapOverlay.new(ov.x, ov.y, ov.width, ov.height, ov.rgba)
      cues << Cue.new(
        start_time: vob_cue.pts,
        end_time: end_time,
        plain_text: "",
        spans: [] of Span,
        play_res_x: vob_cue.video_width > 0 ? vob_cue.video_width : default_w,
        play_res_y: vob_cue.video_height > 0 ? vob_cue.video_height : default_h,
        bitmap: bm,
      )
    end

    Track.new(Format::VobSub, cues, play_res_x: default_w, play_res_y: default_h, language: language, name: name)
  end

  private def self.convert_srt_spans(srt_spans : Array(Kino::SRT::Span)) : Array(Span)
    srt_spans.map do |span|
      color = if color_val = span.color
                color_val > 0xFFFFFF_u32 ? Color.from_rgba(color_val) : Color.from_rgb(color_val)
              else
                Color::WHITE
              end
      style = Style.new(
        primary_color: color,
        bold: span.bold?,
        italic: span.italic?,
        underline: span.underline?,
        strikeout: span.strikeout?,
      )
      Span.new(span.text, style)
    end
  end

  private def self.convert_vtt_cue(vtt_cue : Kino::WebVTT::Cue, res_x : Int32, res_y : Int32) : Cue
    alignment = vtt_settings_alignment(vtt_cue.settings)
    spans = vtt_cue.spans.map do |span|
      style = Style.new(
        bold: span.bold?,
        italic: span.italic?,
        underline: span.underline?,
        alignment: alignment,
      )
      Span.new(span.text, style)
    end

    Cue.new(
      start_time: vtt_cue.start_time,
      end_time: vtt_cue.end_time,
      plain_text: vtt_cue.plain_text,
      spans: spans,
      alignment: alignment,
      play_res_x: res_x,
      play_res_y: res_y,
    )
  end

  private def self.vtt_settings_alignment(settings : Kino::WebVTT::CueSettings) : Int32
    horiz = case settings.align
            when "start", "left" then 1
            when "end", "right"  then 3
            else                      2
            end
    horiz + vtt_vertical_offset(settings.line)
  end

  private def self.vtt_vertical_offset(line : String?) : Int32
    return 0 unless line
    clean = line.split(',', 2)[0]
    if clean.ends_with?('%')
      pct = clean.rchop('%').to_f64?
      return 0 unless pct
      pct < 25.0 ? 6 : (pct < 75.0 ? 3 : 0)
    elsif num = clean.to_f64?
      (num >= 0.0 && num <= 3.0) ? 6 : 0
    else
      0
    end
  end

  private def self.convert_ass_event(
    ev : Kino::ASS::Event,
    script : Kino::ASS::Script,
    res_x : Int32,
    res_y : Int32,
  ) : Cue
    base = script.style_for(ev.style_name)
    alignment = ev.alignment || base.alignment
    margin_l = ev.margin_l > 0 ? ev.margin_l : base.margin_l
    margin_r = ev.margin_r > 0 ? ev.margin_r : base.margin_r
    margin_v = ev.margin_v > 0 ? ev.margin_v : base.margin_v

    ass_spans = ev.spans(base, script.styles)
    spans = [] of Span
    ass_spans.each do |span|
      next if span.drawing_mode != 0
      style = Style.new(
        font_name: span.font_name,
        font_size: span.font_size,
        primary_color: Color.new(span.primary_color.r, span.primary_color.g, span.primary_color.b, span.primary_color.a),
        outline_color: Color.new(span.outline_color.r, span.outline_color.g, span.outline_color.b, span.outline_color.a),
        back_color: Color.new(span.back_color.r, span.back_color.g, span.back_color.b, span.back_color.a),
        bold: span.bold,
        italic: span.italic,
        underline: span.underline,
        strikeout: span.strikeout,
        outline: span.outline,
        shadow: span.shadow,
        alignment: alignment,
        margin_l: margin_l,
        margin_r: margin_r,
        margin_v: margin_v,
        border_style: base.border_style,
      )
      spans << Span.new(span.text, style)
    end

    Cue.new(
      start_time: ev.start_time,
      end_time: ev.end_time,
      plain_text: ev.plain_text,
      spans: spans,
      layer: ev.layer,
      alignment: alignment,
      position: ev.pos,
      move: ev.move,
      fade: ev.fade,
      play_res_x: res_x,
      play_res_y: res_y,
    )
  end

  private def self.build_pgs_track(
    display_sets : Array(Kino::PGS::DisplaySet),
    default_w : Int32,
    default_h : Int32,
    language : String,
    name : String,
  ) : Track
    res_x = default_w
    res_y = default_h
    display_sets.each do |display_set|
      if display_set.video_width > 0 && display_set.video_height > 0
        res_x = display_set.video_width
        res_y = display_set.video_height
        break
      end
    end

    cues = [] of Cue
    display_sets.each_with_index do |display_set, idx|
      next if display_set.clear?

      end_time = if idx + 1 < display_sets.size
                   display_sets[idx + 1].pts
                 else
                   display_set.pts + 5.0
                 end
      end_time = display_set.pts + 5.0 if end_time <= display_set.pts

      ds_w = display_set.video_width > 0 ? display_set.video_width : res_x
      ds_h = display_set.video_height > 0 ? display_set.video_height : res_y

      display_set.overlays.each do |overlay|
        bm = BitmapOverlay.new(overlay.x, overlay.y, overlay.width, overlay.height, overlay.rgba)
        cues << Cue.new(
          start_time: display_set.pts,
          end_time: end_time,
          plain_text: "",
          spans: [] of Span,
          play_res_x: ds_w,
          play_res_y: ds_h,
          bitmap: bm,
        )
      end
    end

    Track.new(Format::PGS, cues, play_res_x: res_x, play_res_y: res_y, language: language, name: name)
  end
end

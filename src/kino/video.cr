require "deque"

module Kino::Video
  # Unified streaming video decoder operating on any Crystal `IO`.
  #
  # Automatically detects and demuxes MP4 / M4V / fMP4 / QuickTime MOV
  # (`Kino::MP4::Reader`), Matroska / WebM (`Kino::MKV::Reader`), and
  # MPEG-TS / M2TS (`Kino::TS::Reader`) containers, decoding H.264, HEVC,
  # VP9, AV1, and raw RGBA8 video tracks to universal `Kino::Video::Frame`s.
  # Video-only — audio and subtitle tracks are ignored.
  #
  # Codec selection seamlessly prefers `Kino::HW` hardware acceleration when
  # `hardware: true` and the platform supports the codec, falling back
  # transparently to pure-Crystal software decoding (`Kino::H264::Decoder`)
  # where available.
  class Decoder
    private enum Container
      MP4
      MKV
      TS
      AVI
      FLV
      ASF
    end

    private enum Mode
      H264
      HEVC
      VP8
      VP9
      AV1
      MPEG2
      ProRes
      RawRGBA
    end

    private class PrefixedIO < IO
      @io : IO
      @prefix : Bytes
      @prefix_pos : Int32 = 0

      def initialize(@io : IO, @prefix : Bytes)
      end

      def read(slice : Bytes) : Int32
        return 0 if slice.empty?
        if @prefix_pos < @prefix.size
          avail = @prefix.size - @prefix_pos
          take = slice.size < avail ? slice.size : avail
          slice[0, take].copy_from(@prefix[@prefix_pos, take])
          @prefix_pos += take
          return take
        end
        @io.read(slice)
      end

      def write(slice : Bytes) : Nil
        raise IO::Error.new("PrefixedIO is read-only")
      end
    end

    alias BackingError = MP4::Error | MOV::Error | MKV::Error | TS::Error |
                         AVI::Error | FLV::Error | ASF::Error |
                         H264::Error | HEVC::Error | VP8::Error | VP9::Error | AV1::Error |
                         MPEG2::Error | ProRes::Error

    getter width : Int32 = 0
    getter height : Int32 = 0
    getter duration : Float64 = 0.0
    getter frame_count : Int32 = 0
    getter timescale : UInt32 = 1000_u32
    getter codec : String = ""
    getter? closed : Bool = false

    @container : Container = Container::MP4
    @mp4_reader : MP4::Reader? = nil
    @mp4_track : MP4::TrackInfo? = nil
    @mkv_reader : MKV::Reader? = nil
    @mkv_track : MKV::TrackInfo? = nil
    @ts_reader : TS::Reader? = nil
    @ts_track : TS::Track? = nil
    @avi_demuxer : AVI::Demuxer? = nil
    @avi_track : AVI::Track? = nil
    @flv_demuxer : FLV::Demuxer? = nil
    @flv_track : FLV::Track? = nil
    @asf_demuxer : ASF::Demuxer? = nil
    @asf_track : ASF::Track? = nil

    @mode : Mode = Mode::H264
    @annex_b : Bool = false
    @h264 : H264::Decoder? = nil
    @hevc : HEVC::Decoder? = nil
    @vp8 : VP8::Decoder? = nil
    @vp9 : VP9::Decoder? = nil
    @av1 : AV1::Decoder? = nil
    @mpeg2 : MPEG2::Decoder? = nil
    @mpeg2_flushed : Bool = false
    @prores : ProRes::Decoder? = nil
    @prores_hw : HW::VideoDecoder? = nil
    @frame_index : Int32 = 0
    @buffered_frames : Deque(Frame) = Deque(Frame).new

    def initialize(io : IO, *, hardware : Bool = true, zero_copy : Bool = false)
      @container, stream = detect_container(io)
      codec_config = open_container!(stream)
      @mode = setup_codec!(@codec, codec_config, hardware)
      self.zero_copy = zero_copy if zero_copy
    rescue ex : BackingError
      raise Error.new(ex.message, cause: ex)
    end

    def zero_copy=(value : Bool) : Bool
      @h264.try(&.zero_copy=(value))
      value
    end

    def hardware_active? : Bool
      if h264 = @h264
        h264.hardware_active?
      elsif hevc = @hevc
        hevc.hardware_active?
      elsif vp9 = @vp9
        vp9.hardware_active?
      elsif av1 = @av1
        av1.hardware_active?
      elsif !@prores_hw.nil?
        true
      else
        false
      end
    end

    def backend_name : String
      if hardware_active?
        HW.backend_name
      elsif @mode.h264?
        "Software (Kino::H264)"
      elsif @mode.vp8?
        "Software (Kino::VP8)"
      elsif @mode.mpeg2?
        "Software (Kino::MPEG2)"
      elsif @mode.pro_res?
        "Software (Kino::ProRes)"
      elsif @mode.hevc? || @mode.vp9? || @mode.av1?
        HW.backend_name
      else
        "Raw RGBA8"
      end
    end

    # Decodes and returns the next video frame in presentation order, or `nil` at EOF.
    def read_frame : Frame?
      raise Error.new("Video decoder is closed") if @closed
      return @buffered_frames.shift unless @buffered_frames.empty?
      decode_next_sample
    rescue ex : BackingError
      raise Error.new(ex.message, cause: ex)
    end

    # Seeks to *seconds* on seekable `IO` streams (seeking to the nearest keyframe
    # at or before *seconds* and decoding forward to the target frame).
    def seek(seconds : Float64) : Bool
      raise Error.new("Video decoder is closed") if @closed
      target = seconds < 0.0 ? 0.0 : seconds
      sought = case @container
               in .mp4?
                 reader = @mp4_reader
                 track = @mp4_track
                 return false unless reader && track
                 target_ts = (target * @timescale.to_f64).round.to_i64
                 reader.seek(track.id, target_ts)
               in .mkv?
                 reader = @mkv_reader
                 return false unless reader
                 reader.seek(target)
               in .ts?
                 reader = @ts_reader
                 return false unless reader
                 reader.seek(target)
               in .avi?
                 demuxer = @avi_demuxer
                 return false unless demuxer && demuxer.seekable?
                 demuxer.seek(target, keyframe: true)
                 true
               in .flv?
                 demuxer = @flv_demuxer
                 return false unless demuxer && demuxer.seekable?
                 demuxer.seek(target)
                 true
               in .asf?
                 demuxer = @asf_demuxer
                 return false unless demuxer && demuxer.seekable?
                 demuxer.seek(target)
                 true
               end
      return false unless sought

      @buffered_frames.clear
      @h264.try(&.reset)
      @hevc.try(&.reset)
      @vp8.try(&.reset)
      @vp9.try(&.reset)
      @av1.try(&.reset)
      @mpeg2.try(&.reset)
      @mpeg2_flushed = false
      advance_to_target(target)
      true
    rescue ex : BackingError
      raise Error.new(ex.message, cause: ex)
    end

    def each_frame(& : Frame ->) : Nil
      while frame = read_frame
        yield frame
      end
    end

    def close : Nil
      return if @closed
      @closed = true
      @h264.try(&.close)
      @hevc.try(&.close)
      @vp9.try(&.close)
      @av1.try(&.close)
      @prores_hw.try(&.close)
    end

    private def detect_container(io : IO) : {Container, IO}
      base_pos = begin
        io.pos.to_i64
      rescue IO::Error
        nil
      end

      probe = Bytes.new(204)
      got = read_up_to(io, probe)
      prefix = probe[0, got]

      container = if ebml_magic?(prefix)
                    Container::MKV
                  elsif avi_magic?(prefix)
                    Container::AVI
                  elsif flv_magic?(prefix)
                    Container::FLV
                  elsif asf_magic?(prefix)
                    Container::ASF
                  elsif mpeg_ts_magic?(prefix)
                    Container::TS
                  else
                    Container::MP4
                  end

      stream : IO = if base_pos
        begin
          io.pos = base_pos
          io
        rescue IO::Error
          PrefixedIO.new(io, prefix)
        end
      else
        PrefixedIO.new(io, prefix)
      end
      {container, stream}
    end

    private def ebml_magic?(bytes : Bytes) : Bool
      bytes.size >= 4 &&
        bytes[0] == 0x1A_u8 &&
        bytes[1] == 0x45_u8 &&
        bytes[2] == 0xDF_u8 &&
        bytes[3] == 0xA3_u8
    end

    private def mpeg_ts_magic?(bytes : Bytes) : Bool
      (bytes.size >= 189 && bytes[0] == 0x47_u8 && bytes[188] == 0x47_u8) ||
        (bytes.size >= 197 && bytes[4] == 0x47_u8 && bytes[196] == 0x47_u8)
    end

    private def avi_magic?(bytes : Bytes) : Bool
      bytes.size >= 12 && String.new(bytes[0, 4]) == "RIFF" && String.new(bytes[8, 4]) == "AVI "
    end

    private def flv_magic?(bytes : Bytes) : Bool
      bytes.size >= 9 && bytes[0] == 0x46_u8 && bytes[1] == 0x4C_u8 && bytes[2] == 0x56_u8 && bytes[3] == 0x01_u8
    end

    private def asf_magic?(bytes : Bytes) : Bool
      bytes.size >= 16 && ASF::GUID.from_slice(bytes[0, 16]) == ASF::GUID::HEADER_OBJECT
    end

    private def read_up_to(io : IO, buf : Bytes) : Int32
      total = 0
      while total < buf.size
        n = io.read(buf[total, buf.size - total])
        break if n == 0
        total += n
      end
      total
    end

    private def open_container!(stream : IO) : Bytes
      case @container
      in .mp4?
        reader = MP4::Reader.new(stream)
        track = reader.first_video_track
        raise Error.new("Video stream contains no video track") unless track
        @mp4_reader = reader
        @mp4_track = track
        @width = track.width
        @height = track.height
        @timescale = track.timescale > 0 ? track.timescale : 1000_u32
        @duration = track.duration_seconds
        @frame_count = track.sample_count
        @codec = track.codec
        @annex_b = false
        track.codec_config
      in .mkv?
        reader = MKV::Reader.new(stream)
        track = reader.first_video_track
        raise Error.new("MKV stream contains no video track") unless track
        @mkv_reader = reader
        @mkv_track = track
        @width = track.width
        @height = track.height
        @timescale = 1_000_000_000_u32
        @duration = reader.duration_seconds
        @frame_count = 0
        @codec = track.codec_id
        @annex_b = false
        track.codec_private
      in .ts?
        reader = TS::Reader.new(stream)
        track = reader.first_video_track
        raise Error.new("MPEG-TS stream contains no video track") unless track
        @ts_reader = reader
        @ts_track = track
        @width = 0
        @height = 0
        @timescale = TS::CLOCK_RATE.to_u32
        @duration = 0.0
        @frame_count = 0
        @codec = track.codec
        @annex_b = true
        Bytes.empty
      in .avi?
        demuxer = AVI::Demuxer.new(stream)
        track = demuxer.first_video_track
        raise Error.new("AVI stream contains no video track") unless track
        @avi_demuxer = demuxer
        @avi_track = track
        @width = track.width
        @height = track.height
        @timescale = 1_000_000_000_u32
        @duration = demuxer.duration_seconds
        @frame_count = demuxer.main_header.total_frames.to_i32
        @codec = track.codec
        @annex_b = track.codec_private.empty?
        track.codec_private
      in .flv?
        demuxer = FLV::Demuxer.new(stream)
        track = demuxer.video_track
        raise Error.new("FLV stream contains no video track") unless track
        @flv_demuxer = demuxer
        @flv_track = track
        @width = track.width
        @height = track.height
        @timescale = 1000_u32
        @duration = demuxer.duration_seconds
        @frame_count = 0
        @codec = track.codec
        @annex_b = false
        track.codec_private
      in .asf?
        demuxer = ASF::Demuxer.new(stream)
        track = demuxer.first_video_track
        raise Error.new("ASF stream contains no video track") unless track
        @asf_demuxer = demuxer
        @asf_track = track
        @width = track.width
        @height = track.height
        @timescale = 1000_u32
        @duration = demuxer.duration_seconds
        @frame_count = 0
        @codec = track.codec
        @annex_b = track.codec_private.empty?
        track.codec_private
      end
    end

    private def setup_codec!(codec : String, codec_config : Bytes, hardware : Bool) : Mode
      case codec
      when "avc1", "avc3", "V_MPEG4/ISO/AVC", "h264", "H264", "X264", "AVC1"
        @h264 = if codec_config.empty? || @annex_b
                  H264::Decoder.new(hardware: hardware)
                else
                  H264::Decoder.from_avcc(codec_config, hardware: hardware)
                end
        Mode::H264
      when "hvc1", "hev1", "V_MPEGH/ISO/HEVC", "hevc", "HEVC", "H265"
        setup_hevc_codec!(codec_config, hardware)
      when "vp08", "vp8", "VP80", "V_VP8"
        @vp8 = VP8::Decoder.new
        Mode::VP8
      when "vp09", "vp9", "VP90", "V_VP9"
        setup_vp9_codec!(codec_config, hardware)
      when "av01", "av1", "AV01", "V_AV1"
        setup_av1_codec!(codec_config, hardware)
      when "mp2v", "mpg2", "MPEG", "mpeg2video", "mpeg1video", "V_MPEG2", "V_MPEG1", "m2v1"
        @mpeg2 = MPEG2::Decoder.new
        Mode::MPEG2
      when "apch", "apcn", "apcs", "apco", "ap4h", "ap4x", "V_PRORES", "prores"
        setup_prores_codec!(codec, hardware)
      when "raw "
        Mode::RawRGBA
      else
        raise Error.new("Unsupported video codec: #{codec.inspect}")
      end
    end

    private def setup_prores_codec!(codec : String, hardware : Bool) : Mode
      hw_fourcc = {"apch", "apcn", "apcs", "apco", "ap4h", "ap4x"}.includes?(codec) ? codec : "apcn"
      if hardware && @width > 0 && @height > 0 && HW.decode_supported?(hw_fourcc)
        begin
          @prores_hw = HW::VideoDecoder.new(hw_fourcc, Bytes.empty, width: @width, height: @height)
          return Mode::ProRes
        rescue HW::Error
          @prores_hw = nil
        end
      end
      @prores = ProRes::Decoder.new
      Mode::ProRes
    end

    private def setup_hevc_codec!(codec_config : Bytes, hardware : Bool) : Mode
      unless hardware && HW.decode_supported?("hvc1")
        raise Error.new("HEVC video decoding requires platform hardware acceleration (#{HW.backend_name})")
      end
      @hevc = if codec_config.empty? || @annex_b
                HEVC::Decoder.new(hardware: hardware)
              else
                HEVC::Decoder.from_hvcc(codec_config, hardware: hardware)
              end
      Mode::HEVC
    end

    private def setup_vp9_codec!(codec_config : Bytes, hardware : Bool) : Mode
      unless hardware && HW.decode_supported?("vp09")
        raise Error.new("VP9 video decoding requires platform hardware acceleration (#{HW.backend_name})")
      end
      # Matroska V_VP9 CodecPrivate uses TLV format rather than ISO vpcC;
      # pass empty config for MKV so Kino::VP9::Decoder synthesizes vpcC from the keyframe.
      vp9_cfg = @container.mp4? ? codec_config : Bytes.empty
      @vp9 = VP9::Decoder.new(vp9_cfg, width: @width, height: @height, hardware: hardware)
      Mode::VP9
    end

    private def setup_av1_codec!(codec_config : Bytes, hardware : Bool) : Mode
      unless hardware && HW.decode_supported?("av01")
        raise Error.new("AV1 video decoding requires platform hardware acceleration (#{HW.backend_name})")
      end
      @av1 = AV1::Decoder.new(codec_config, width: @width, height: @height, hardware: hardware)
      Mode::AV1
    end

    private def advance_to_target(target : Float64) : Nil
      last_frame : Frame? = nil
      while frame = decode_next_sample
        last_frame = frame
        reached = if frame.duration > 0.0
                    frame.pts + frame.duration > target
                  else
                    frame.pts >= target
                  end
        if reached || target <= 0.0
          @buffered_frames.push(frame)
          return
        end
      end
      @buffered_frames.push(last_frame) if last_frame
    end

    private def decode_next_sample : Frame?
      frame = case @container
              in .mp4? then decode_next_mp4_sample
              in .mkv? then decode_next_mkv_sample
              in .ts?  then decode_next_ts_sample
              in .avi? then decode_next_avi_sample
              in .flv? then decode_next_flv_sample
              in .asf? then decode_next_asf_sample
              end
      return frame if frame

      if @mode.mpeg2? && !@mpeg2_flushed
        @mpeg2_flushed = true
        if mpeg2 = @mpeg2
          mpeg2.flush { |f| @buffered_frames.push(update_dimensions(f)) }
          return @buffered_frames.shift?
        end
      end
      nil
    end

    private def decode_next_mp4_sample : Frame?
      reader = @mp4_reader
      track = @mp4_track
      return unless reader && track
      ts = @timescale.to_f64
      while sample = reader.read_sample(track.id)
        pts = sample.pts.to_f64 / ts
        dur = sample.duration.to_f64 / ts
        idx = sample.index
        @frame_index = idx + 1

        frame = decode_sample_payload(sample.data, pts, dur, idx, sample.keyframe?)
        return update_dimensions(frame) if frame
      end
    end

    private def decode_next_mkv_sample : Frame?
      reader = @mkv_reader
      track = @mkv_track
      return unless reader && track
      default_dur = track.default_duration > 0 ? track.default_duration.to_f64 / 1_000_000_000.0 : 0.0
      while pkt = reader.read_packet(track.track_number)
        pts = pkt.pts_seconds
        dur = pkt.duration > 0 ? pkt.duration_seconds : default_dur
        idx = @frame_index
        @frame_index += 1

        frame = decode_sample_payload(pkt.data, pts, dur, idx, pkt.keyframe?)
        return update_dimensions(frame) if frame
      end
    end

    private def decode_next_ts_sample : Frame?
      reader = @ts_reader
      track = @ts_track
      return unless reader && track
      while pkt = reader.read_packet
        next unless pkt.pid == track.pid
        pts = pkt.has_pts? ? pkt.pts_seconds : 0.0
        idx = @frame_index
        @frame_index += 1

        frame = decode_sample_payload(pkt.data, pts, 0.0, idx, pkt.keyframe?)
        return update_dimensions(frame) if frame
      end
    end

    private def decode_next_avi_sample : Frame?
      demuxer = @avi_demuxer
      track = @avi_track
      return unless demuxer && track
      while pkt = demuxer.next_packet
        next unless pkt.track_index == track.index
        pts = pkt.pts_seconds
        dur = pkt.duration_seconds
        idx = @frame_index
        @frame_index += 1

        frame = decode_sample_payload(pkt.data, pts, dur, idx, pkt.keyframe?)
        return update_dimensions(frame) if frame
      end
    end

    private def decode_next_flv_sample : Frame?
      demuxer = @flv_demuxer
      return unless demuxer
      while pkt = demuxer.next_packet
        next unless pkt.video?
        pts = pkt.pts_seconds
        idx = @frame_index
        @frame_index += 1

        frame = decode_sample_payload(pkt.data, pts, 0.0, idx, pkt.keyframe?)
        return update_dimensions(frame) if frame
      end
    end

    private def decode_next_asf_sample : Frame?
      demuxer = @asf_demuxer
      track = @asf_track
      return unless demuxer && track
      while pkt = demuxer.next_packet
        next unless pkt.stream_number == track.stream_number
        pts = pkt.pts_seconds
        idx = @frame_index
        @frame_index += 1

        frame = decode_sample_payload(pkt.data, pts, 0.0, idx, pkt.keyframe?)
        return update_dimensions(frame) if frame
      end
    end

    private def update_dimensions(frame : Frame) : Frame
      if @width <= 0 || @height <= 0
        @width = frame.width
        @height = frame.height
      end
      frame
    end

    private def decode_sample_payload(
      data : Bytes,
      pts : Float64,
      duration : Float64,
      index : Int32,
      keyframe : Bool,
    ) : Frame?
      case @mode
      in .h264?
        h264 = @h264
        return unless h264
        if @annex_b
          decode_h264_annex_b(h264, data, pts, duration, index)
        else
          h264.decode_avcc_video_frame(data, pts: pts, duration: duration, index: index, keyframe: keyframe)
        end
      in .hevc?
        hevc = @hevc
        return unless hevc
        if @annex_b
          hevc.decode_annex_b(data, pts: pts, duration: duration, index: index)
        else
          hevc.decode_hvcc_frame(data, pts: pts, duration: duration, index: index, keyframe: keyframe)
        end
      in .vp8?
        vp8 = @vp8
        return unless vp8
        vp8.decode_frame(data, pts: pts, duration: duration, index: index)
      in .vp9?
        vp9 = @vp9
        return unless vp9
        vp9.decode_packet(data, pts: pts, duration: duration, index: index, keyframe: keyframe)
      in .av1?
        av1 = @av1
        return unless av1
        av1.decode_packet(data, pts: pts, duration: duration, index: index, keyframe: keyframe)
      in .mpeg2?
        mpeg2 = @mpeg2
        return unless mpeg2
        first_frame : Frame? = nil
        mpeg2.feed(data) do |f|
          if first_frame.nil?
            first_frame = f
          else
            @buffered_frames.push(f)
          end
        end
        first_frame
      in .pro_res?
        if hw = @prores_hw
          hw.decode_sample(data, pts: pts, duration: duration, index: index, keyframe: true)
        elsif sw = @prores
          sw.decode_frame(data, pts: pts, duration: duration, index: index)
        end
      in .raw_rgba?
        expected = @width * @height * 4
        return if data.size < expected
        Frame.from_rgba(data[0, expected], @width, @height, pts: pts, duration: duration, index: index, keyframe: true)
      end
    end

    private def decode_h264_annex_b(
      h264 : H264::Decoder,
      data : Bytes,
      pts : Float64,
      duration : Float64,
      index : Int32,
    ) : Frame?
      first_frame : Frame? = nil
      Kino::HW::AnnexB.split_nals(data).each do |nal|
        if frame = h264.decode_video_frame(nal, pts: pts, duration: duration, index: index)
          if first_frame.nil?
            first_frame = frame
          else
            @buffered_frames.push(frame)
          end
        end
      end
      first_frame
    end
  end

  # Convenience helper decoding all video frames from an `IO` stream.
  def self.decode(io : IO, *, hardware : Bool = true) : Array(Frame)
    frames = [] of Frame
    dec = Decoder.new(io, hardware: hardware)
    begin
      dec.each_frame { |frame| frames << frame }
    ensure
      dec.close
    end
    frames
  end

  def self.decode(bytes : Bytes, *, hardware : Bool = true) : Array(Frame)
    decode(IO::Memory.new(bytes, false), hardware: hardware)
  end
end

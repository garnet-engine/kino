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

    private class H264PocTracker
      @nal_len_size : Int32 = 4
      @log2_max_frame_num : Int32 = 4
      @poc_type : Int32 = 0
      @log2_max_poc_lsb : Int32 = 4
      @frame_mbs_only : Bool = true
      @separate_colour_plane : Bool = false
      @sps_ready : Bool = false
      @prev_poc_lsb : Int32 = 0
      @prev_poc_msb : Int32 = 0
      @idr_base : Int64 = 0_i64
      @max_poc_in_gop : Int64 = 0_i64
      @seq_counter : Int64 = 0_i64

      def initialize(codec_config : Bytes, annex_b : Bool)
        parse_config(codec_config, annex_b)
      end

      def reset : Nil
        @prev_poc_lsb = 0
        @prev_poc_msb = 0
        @idr_base = 0_i64
        @max_poc_in_gop = 0_i64
        @seq_counter = 0_i64
      end

      def next_order_key(data : Bytes, annex_b : Bool) : Float64
        if annex_b
          Kino::HW::AnnexB.split_nals(data).each do |nal|
            if key = process_nal(nal)
              return key
            end
          end
        else
          pos = 0
          while pos + @nal_len_size <= data.size
            len = 0
            @nal_len_size.times { |i| len = (len << 8) | data[pos + i].to_i32 }
            pos += @nal_len_size
            break if len <= 0 || pos + len > data.size
            if key = process_nal(data[pos, len])
              return key
            end
            pos += len
          end
        end
        @seq_counter += 1
        @idr_base.to_f64 + @seq_counter.to_f64
      end

      private def parse_config(cfg : Bytes, annex_b : Bool) : Nil
        return if cfg.empty?
        if annex_b
          Kino::HW::AnnexB.split_nals(cfg).each { |nal| parse_sps(nal) if !nal.empty? && (nal[0] & 0x1F_u8) == 7_u8 }
        elsif cfg.size >= 7 && cfg[0] == 1_u8
          @nal_len_size = (cfg[4] & 0x03_u8).to_i32 + 1
          num_sps = (cfg[5] & 0x1F_u8).to_i32
          pos = 6
          num_sps.times do
            break if pos + 2 > cfg.size
            len = (cfg[pos].to_i32 << 8) | cfg[pos + 1].to_i32
            pos += 2
            break if pos + len > cfg.size
            parse_sps(cfg[pos, len])
            pos += len
          end
        end
      end

      private def process_nal(nal : Bytes) : Float64?
        return nil if nal.size < 2
        nal_type = nal[0] & 0x1F_u8
        if nal_type == 7_u8
          parse_sps(nal)
          return nil
        end
        return nil unless nal_type == 1_u8 || nal_type == 5_u8
        return nil unless @sps_ready && @poc_type == 0

        rbsp = strip_emulation_prevention(nal[1..])
        br = BitStream.new(rbsp)
        _first_mb = br.ue
        _slice_type = br.ue
        _pps_id = br.ue
        br.skip(2) if @separate_colour_plane
        _frame_num = br.read(@log2_max_frame_num)
        unless @frame_mbs_only
          field_pic = br.read(1)
          br.skip(1) if field_pic == 1
        end
        if nal_type == 5_u8
          _idr_pic_id = br.ue
          @idr_base = @max_poc_in_gop + 1024_i64 if @seq_counter > 0
          @prev_poc_lsb = 0
          @prev_poc_msb = 0
        end
        poc_lsb = br.read(@log2_max_poc_lsb)
        max_poc_lsb = 1 << @log2_max_poc_lsb
        poc_msb = if poc_lsb < @prev_poc_lsb && (@prev_poc_lsb - poc_lsb) >= (max_poc_lsb >> 1)
                    @prev_poc_msb + max_poc_lsb
                  elsif poc_lsb > @prev_poc_lsb && (poc_lsb - @prev_poc_lsb) > (max_poc_lsb >> 1)
                    @prev_poc_msb - max_poc_lsb
                  else
                    @prev_poc_msb
                  end
        @prev_poc_lsb = poc_lsb
        @prev_poc_msb = poc_msb
        poc = @idr_base + (poc_msb + poc_lsb).to_i64
        @max_poc_in_gop = poc if poc > @max_poc_in_gop
        @seq_counter += 1
        poc.to_f64
      rescue
        nil
      end

      private def parse_sps(nal : Bytes) : Nil
        return if nal.size < 4
        rbsp = strip_emulation_prevention(nal[1..])
        br = BitStream.new(rbsp)
        profile_idc = br.read(8)
        br.skip(16) # constraint flags + level_idc
        _sps_id = br.ue
        if {100, 110, 122, 244, 44, 83, 86, 118, 128, 138, 139, 134, 135}.includes?(profile_idc)
          chroma = br.ue
          @separate_colour_plane = (br.read(1) == 1) if chroma == 3
          _bit_depth_luma = br.ue
          _bit_depth_chroma = br.ue
          br.skip(1)         # qpprime_y_zero_transform_bypass_flag
          if br.read(1) == 1 # seq_scaling_matrix_present_flag
            count = chroma != 3 ? 8 : 12
            count.times do |i|
              if br.read(1) == 1
                skip_scaling_list(br, i < 6 ? 16 : 64)
              end
            end
          end
        end
        @log2_max_frame_num = br.ue + 4
        @poc_type = br.ue
        if @poc_type == 0
          @log2_max_poc_lsb = br.ue + 4
        elsif @poc_type == 1
          br.skip(1)
          _off1 = br.se
          _off2 = br.se
          n_ref = br.ue
          n_ref.times { br.se }
        end
        _max_num_ref = br.ue
        br.skip(1) # gaps_in_frame_num_value_allowed_flag
        _pic_w = br.ue
        _pic_h = br.ue
        @frame_mbs_only = br.read(1) == 1
        @sps_ready = true
      rescue
        nil
      end

      private def skip_scaling_list(br : BitStream, size : Int32) : Nil
        last_scale = 8
        next_scale = 8
        size.times do
          if next_scale != 0
            delta = br.se
            next_scale = (last_scale + delta + 256) & 0xFF
          end
          last_scale = next_scale == 0 ? last_scale : next_scale
        end
      end

      private def strip_emulation_prevention(src : Bytes) : Bytes
        dst = IO::Memory.new(src.size)
        i = 0
        zeros = 0
        while i < src.size
          b = src[i]
          if zeros == 2 && b == 0x03_u8
            zeros = 0
            i += 1
            next
          end
          dst.write_byte(b)
          zeros = b == 0x00_u8 ? zeros + 1 : 0
          i += 1
        end
        dst.to_slice
      end

      private class BitStream
        @data : Bytes
        @bit_pos : Int32 = 0

        def initialize(@data : Bytes)
        end

        def read(n : Int32) : Int32
          val = 0
          n.times do
            byte_idx = @bit_pos >> 3
            raise IndexError.new if byte_idx >= @data.size
            bit = (@data[byte_idx].to_i32 >> (7 - (@bit_pos & 7))) & 1
            val = (val << 1) | bit
            @bit_pos += 1
          end
          val
        end

        def skip(n : Int32) : Nil
          @bit_pos += n
        end

        def ue : Int32
          zeros = 0
          while read(1) == 0
            zeros += 1
            raise IndexError.new if zeros > 31
          end
          zeros == 0 ? 0 : ((1 << zeros) - 1 + read(zeros))
        end

        def se : Int32
          code = ue
          (code & 1) == 1 ? ((code + 1) >> 1) : -(code >> 1)
        end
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
    @codec_config : Bytes = Bytes.empty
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
    @decode_queue : Deque(Frame) = Deque(Frame).new
    @reorder_buffer : Array({Frame, Float64}) = [] of {Frame, Float64}
    @reorder_dts_queue : Deque({Float64, Float64}) = Deque({Float64, Float64}).new
    @reorder_eof : Bool = false
    @hevc_flushed : Bool = false
    @avi_poc_tracker : H264PocTracker? = nil
    @pending_sort_key : Float64? = nil

    private REORDER_DEPTH = 16

    # Opens a `Kino::Video::Decoder`, yields it to the block, and ensures it is
    # closed when the block exits. Returns the block's value.
    def self.open(*args, **kwargs, &)
      decoder = new(*args, **kwargs)
      begin
        yield decoder
      ensure
        decoder.close
      end
    end

    def initialize(io : IO, *, hardware : Bool = true, zero_copy : Bool = false)
      @container, stream = detect_container(io)
      @codec_config = open_container!(stream)
      @mode = setup_codec!(@codec, @codec_config, hardware)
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
      elsif @mode.hevc?
        "Software (Kino::HEVC)"
      elsif @mode.vp9?
        "Software (Kino::VP9)"
      elsif @mode.av1?
        "Software (Kino::AV1)"
      else
        "Raw RGBA8"
      end
    end

    # Decodes and returns the next video frame in presentation order, or `nil` at EOF.
    def read_frame : Frame?
      raise Error.new("Video decoder is closed") if @closed
      return @buffered_frames.shift unless @buffered_frames.empty?
      needs_reorder? ? read_reordered_frame : read_raw_frame
    rescue ex : BackingError
      raise Error.new(ex.message, cause: ex)
    end

    # Seeks to *seconds* on seekable `IO` streams (seeking to the nearest keyframe
    # at or before *seconds* and decoding forward to the target frame).
    def seek(seconds : Float64) : Bool
      raise Error.new("Video decoder is closed") if @closed
      target = seconds < 0.0 ? 0.0 : seconds
      return false unless seek_container(target)

      @buffered_frames.clear
      @decode_queue.clear
      @reorder_buffer.clear
      @reorder_dts_queue.clear
      @reorder_eof = false
      @hevc_flushed = false
      @avi_poc_tracker.try(&.reset)
      @pending_sort_key = nil
      @h264.try(&.reset)
      @hevc.try(&.reset)
      @vp8.try(&.reset)
      @vp9.try(&.reset)
      @av1.try(&.reset)
      @mpeg2.try(&.reset)
      @mpeg2_flushed = false
      feed_annex_b_codec_config!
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
        @annex_b = track.codec_private.empty? || annex_b_start_code?(track.codec_private)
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
        @annex_b = track.codec_private.empty? || annex_b_start_code?(track.codec_private)
        track.codec_private
      end
    end

    private def annex_b_start_code?(bytes : Bytes) : Bool
      (bytes.size >= 3 && bytes[0] == 0x00_u8 && bytes[1] == 0x00_u8 && bytes[2] == 0x01_u8) ||
        (bytes.size >= 4 && bytes[0] == 0x00_u8 && bytes[1] == 0x00_u8 && bytes[2] == 0x00_u8 && bytes[3] == 0x01_u8)
    end

    private def feed_annex_b_codec_config! : Nil
      return unless @annex_b && !@codec_config.empty?
      if h264 = @h264
        Kino::HW::AnnexB.split_nals(@codec_config).each do |nal|
          h264.decode_video_frame(nal)
        end
      elsif hevc = @hevc
        hevc.decode_annex_b(@codec_config)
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
        @avi_poc_tracker = H264PocTracker.new(codec_config, @annex_b) if @container.avi?
        feed_annex_b_codec_config!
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
        setup_prores_codec!(codec, codec_config, hardware)
      when "raw "
        Mode::RawRGBA
      else
        raise Error.new("Unsupported video codec: #{codec.inspect}")
      end
    end

    private def setup_prores_codec!(codec : String, codec_config : Bytes, hardware : Bool) : Mode
      prores_fourccs = {"apch", "apcn", "apcs", "apco", "ap4h", "ap4x"}
      hw_fourcc = if prores_fourccs.includes?(codec)
                    codec
                  elsif codec_config.size == 4 && prores_fourccs.includes?(String.new(codec_config))
                    String.new(codec_config)
                  else
                    "apcn"
                  end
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
      @hevc = if codec_config.empty? || @annex_b
                HEVC::Decoder.new(hardware: hardware)
              else
                HEVC::Decoder.from_hvcc(codec_config, hardware: hardware)
              end
      feed_annex_b_codec_config!
      Mode::HEVC
    end

    private def setup_vp9_codec!(codec_config : Bytes, hardware : Bool) : Mode
      # Matroska V_VP9 CodecPrivate uses TLV format rather than ISO vpcC;
      # pass empty config for MKV so Kino::VP9::Decoder synthesizes vpcC from the keyframe.
      vp9_cfg = @container.mp4? ? codec_config : Bytes.empty
      @vp9 = VP9::Decoder.new(vp9_cfg, width: @width, height: @height, hardware: hardware)
      Mode::VP9
    end

    private def setup_av1_codec!(codec_config : Bytes, hardware : Bool) : Mode
      @av1 = AV1::Decoder.new(codec_config, width: @width, height: @height, hardware: hardware)
      Mode::AV1
    end

    private def needs_reorder? : Bool
      @mode.h264? || @mode.hevc?
    end

    private def read_raw_frame : Frame?
      return @decode_queue.shift unless @decode_queue.empty?
      if frame = decode_next_sample
        return frame
      end
      if (hevc = @hevc) && !@hevc_flushed
        @hevc_flushed = true
        hevc.flush.each { |f| @decode_queue << update_dimensions(f) }
        return @decode_queue.shift unless @decode_queue.empty?
      end
      if (mpeg2 = @mpeg2) && !@mpeg2_flushed
        @mpeg2_flushed = true
        mpeg2.flush { |f| @decode_queue << update_dimensions(f) }
        return @decode_queue.shift unless @decode_queue.empty?
      end
      nil
    end

    private def read_reordered_frame : Frame?
      while !@reorder_eof && @reorder_buffer.size < REORDER_DEPTH
        @pending_sort_key = nil
        if frame = read_raw_frame
          if @avi_poc_tracker
            @reorder_dts_queue.push({frame.pts, frame.duration})
          end
          sort_key = @pending_sort_key || frame.pts
          @reorder_buffer << {frame, sort_key}
        else
          @reorder_eof = true
          break
        end
      end
      return nil if @reorder_buffer.empty?

      min_idx = 0
      min_key = @reorder_buffer[0][1]
      i = 1
      while i < @reorder_buffer.size
        if @reorder_buffer[i][1] < min_key
          min_key = @reorder_buffer[i][1]
          min_idx = i
        end
        i += 1
      end
      frame, _ = @reorder_buffer.delete_at(min_idx)
      if @avi_poc_tracker && (dts_dur = @reorder_dts_queue.shift?)
        Frame.new(
          frame.width,
          frame.height,
          frame.pixel_format,
          frame.planes,
          frame.strides,
          pts: dts_dur[0],
          duration: dts_dur[1],
          index: frame.index,
          keyframe: frame.keyframe?,
          color_space: frame.color_space,
          color_range: frame.color_range,
          native_surface: frame.native_surface,
        )
      else
        frame
      end
    end

    private def advance_to_target(target : Float64) : Nil
      last_frame : Frame? = nil
      while frame = (needs_reorder? ? read_reordered_frame : read_raw_frame)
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
          mpeg2.flush { |decoded| @decode_queue.push(update_dimensions(decoded)) }
          return @decode_queue.shift?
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

        if tracker = @avi_poc_tracker
          @pending_sort_key = tracker.next_order_key(pkt.data, @annex_b)
        end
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
        next if pkt.data.empty?
        pts = pkt.pts_seconds
        dur = pkt.duration_seconds
        idx = @frame_index
        @frame_index += 1

        if tracker = @avi_poc_tracker
          @pending_sort_key = tracker.next_order_key(pkt.data, @annex_b)
        end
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

    private def seek_demuxer(demuxer, &)
      return false unless demuxer && demuxer.seekable?
      yield demuxer
      true
    end

    private def seek_container(target) : Bool
      case @container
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
      in .avi? then seek_demuxer(@avi_demuxer) { |reader| reader.seek(target, keyframe: true) }
      in .flv? then seek_demuxer(@flv_demuxer, &.seek(target))
      in .asf? then seek_demuxer(@asf_demuxer, &.seek(target))
      end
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
        decode_mpeg2_payload(data)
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

    private def decode_mpeg2_payload(data) : Frame?
      mpeg2 = @mpeg2
      return unless mpeg2
      first_frame : Frame? = nil
      mpeg2.feed(data) do |decoded|
        if first_frame.nil?
          first_frame = decoded
        else
          @decode_queue.push(decoded)
        end
      end
      first_frame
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
            @decode_queue.push(frame)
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

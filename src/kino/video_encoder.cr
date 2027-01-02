module Kino::Video
  # Unified video encoder supporting all Kino video codecs with automatic
  # hardware-acceleration priority (`Kino::HW::VideoEncoder`) and transparent
  # pure-Crystal software fallback across every format and platform.
  #
  # Supported codecs (and aliases):
  # - H.264 / AVC: `"avc1"`, `"avc3"`, `"h264"`, `"avc"`, `"V_MPEG4/ISO/AVC"`
  # - HEVC / H.265: `"hvc1"`, `"hev1"`, `"hevc"`, `"h265"`, `"V_MPEGH/ISO/HEVC"`
  # - VP9: `"vp09"`, `"vp9"`, `"VP90"`, `"V_VP9"`
  # - AV1: `"av01"`, `"av1"`, `"AV01"`, `"V_AV1"`
  # - VP8: `"vp08"`, `"vp8"`, `"VP80"`, `"V_VP8"`
  # - Apple ProRes: `"apco"`, `"apcs"`, `"apcn"`, `"apch"`, `"ap4h"`, `"ap4x"`, `"prores"`, `"V_PRORES"`
  # - MPEG-2 Video: `"mp2v"`, `"mpg2"`, `"mpeg2"`, `"mpeg2video"`, `"MPEG"`, `"V_MPEG2"`
  # - Raw RGBA8: `"raw "`, `"raw"`, `"rgba"`
  class Encoder
    alias EncodedSample = HW::VideoEncoder::EncodedSample

    private enum Mode
      H264
      HEVC
      VP9
      AV1
      VP8
      ProRes
      MPEG2
      RawRGBA
    end

    getter width : Int32
    getter height : Int32
    getter fps : Int32
    getter bitrate : Int32
    getter codec : String
    getter? hardware_accelerated : Bool = false
    getter? closed : Bool = false

    @mode : Mode
    @hw : HW::VideoEncoder? = nil
    @h264_sw : H264::Encoder? = nil
    @hevc_sw : HEVC::SoftwareEncoder? = nil
    @vp9_sw : VP9::SoftwareEncoder? = nil
    @av1_sw : AV1::SoftwareEncoder? = nil
    @vp8_sw : VP8::Encoder? = nil
    @prores_sw : ProRes::Encoder? = nil
    @mpeg2_sw : MPEG2::Encoder? = nil
    @h264_avcc : Bytes = Bytes.empty
    @vpcc : Bytes = Bytes.empty

    # Returns the canonical list of supported video codec FourCCs.
    def self.supported_codecs : Array(String)
      %w[avc1 hvc1 vp09 av01 vp08 apco apcs apcn apch ap4h ap4x mp2v raw]
    end

    # Returns `true` if the current platform exposes hardware acceleration for *codec*.
    def self.hardware_supported?(codec : String) : Bool
      norm, _mode = normalize_codec(codec)
      return false if norm == "raw "
      HW.encode_supported?(norm)
    rescue Error
      false
    end

    # Normalizes a codec name / FourCC / Matroska CodecID into `{canonical_fourcc, mode}`.
    protected def self.normalize_codec(codec : String) : {String, Mode}
      case codec
      when "avc1", "avc3", "h264", "H264", "avc", "AVC", "AVC1", "X264", "V_MPEG4/ISO/AVC"
        {"avc1", Mode::H264}
      when "hvc1", "hev1", "hevc", "HEVC", "h265", "H265", "V_MPEGH/ISO/HEVC"
        {"hvc1", Mode::HEVC}
      when "vp09", "vp9", "VP9", "VP90", "V_VP9"
        {"vp09", Mode::VP9}
      when "av01", "av1", "AV1", "AV01", "V_AV1"
        {"av01", Mode::AV1}
      when "vp08", "vp8", "VP8", "VP80", "V_VP8"
        {"vp08", Mode::VP8}
      when "apco", "apcs", "apcn", "apch", "ap4h", "ap4x"
        {codec, Mode::ProRes}
      when "prores", "ProRes", "PRORES", "V_PRORES"
        {"apcn", Mode::ProRes}
      when "mp2v", "mpg2", "mpeg2", "mpeg2video", "MPEG", "V_MPEG2", "m2v1"
        {"mp2v", Mode::MPEG2}
      when "raw ", "raw", "rgba", "RGBA", "RGBA8"
        {"raw ", Mode::RawRGBA}
      else
        raise Error.new("Unsupported video codec: #{codec.inspect}")
      end
    end

    def initialize(
      @width : Int32,
      @height : Int32,
      *,
      codec : String = "avc1",
      @fps : Int32 = 30,
      @bitrate : Int32 = 2_000_000,
      hardware : Bool = true,
      qp : Int32 = 24,
      gop_size : Int32 = 60,
      qindex : Int32? = nil,
      qscale : Int32? = nil,
    )
      raise ArgumentError.new("Video dimensions must be positive") unless @width > 0 && @height > 0
      raise ArgumentError.new("Video FPS must be positive") unless @fps > 0

      @codec, @mode = Encoder.normalize_codec(codec)

      if hardware && !@mode.raw_rgba? && HW.encode_supported?(@codec)
        begin
          @hw = HW::VideoEncoder.new(@width, @height, fps: @fps, bitrate: @bitrate, codec: @codec)
          @hardware_accelerated = true
          if @mode.vp9?
            @vpcc = build_default_vpcc
          end
          return
        rescue HW::Error
          @hw = nil
          @hardware_accelerated = false
        end
      end

      init_software_encoder!(qp: qp, gop_size: gop_size, qindex: qindex, qscale: qscale)
    end

    # Human-readable name of the active encoding backend (e.g. `"VA-API (1.22)"`,
    # `"VideoToolbox"`, `"MediaFoundation"`, or `"Software"`).
    def backend_name : String
      @hardware_accelerated ? HW.backend_name : "Software"
    end

    # Returns the `avcC` decoder configuration record for H.264 streams (empty for other codecs).
    def avcc_config : Bytes
      if hw = @hw
        hw.avcc_config
      else
        @h264_avcc
      end
    end

    # Returns the `hvcC` decoder configuration record for HEVC streams (empty for other codecs).
    def hvcc_config : Bytes
      if hw = @hw
        hw.hvcc_config
      elsif sw = @hevc_sw
        sw.hvcc_config
      else
        Bytes.empty
      end
    end

    # Returns the `vpcC` FullBox configuration record for VP9 streams (empty for other codecs).
    def vpcc_config : Bytes
      if sw = @vp9_sw
        sw.vpcc_config
      else
        @vpcc
      end
    end

    # Returns the `av1C` decoder configuration record for AV1 streams (empty for other codecs).
    def av1c_config : Bytes
      if hw = @hw
        hw.av1c_config
      elsif sw = @av1_sw
        sw.av1c_config
      else
        Bytes.empty
      end
    end

    # Returns the codec-specific configuration record (`avcC`, `hvcC`, `vpcC`, or `av1C`),
    # or `Bytes.empty` for self-describing codecs (VP8, ProRes, MPEG-2, Raw RGBA).
    def codec_config : Bytes
      case @mode
      in .h264?     then avcc_config
      in .hevc?     then hvcc_config
      in .vp9?      then vpcc_config
      in .av1?      then av1c_config
      in .vp8?      then Bytes.empty
      in .pro_res?  then Bytes.empty
      in .mpeg2?    then Bytes.empty
      in .raw_rgba? then Bytes.empty
      end
    end

    # Encodes one `Kino::Video::Frame` (`NV12`, `I420`, or `RGBA8`) and returns
    # zero or more encoded samples.
    def encode_frame(frame : Frame) : Array(EncodedSample)
      raise Error.new("Video::Encoder is closed") if @closed

      if hw = @hw
        return hw.encode_frame(frame)
      end

      case @mode
      in .h264?
        encode_h264_sw(frame)
      in .hevc?
        @hevc_sw.not_nil!.encode_frame(frame)
      in .vp9?
        @vp9_sw.not_nil!.encode_frame(frame)
      in .av1?
        @av1_sw.not_nil!.encode_frame(frame)
      in .vp8?
        @vp8_sw.not_nil!.encode_frame(frame)
      in .pro_res?
        @prores_sw.not_nil!.encode_frame(frame)
      in .mpeg2?
        @mpeg2_sw.not_nil!.encode_frame(frame)
      in .raw_rgba?
        [EncodedSample.new(frame.to_rgba, true)]
      end
    end

    # Opens an encoder, yields it to the block, and closes it automatically.
    def self.open(*args, **kwargs, &)
      encoder = new(*args, **kwargs)
      begin
        yield encoder
      ensure
        encoder.close
      end
    end

    # Releases all encoder resources.
    def close : Nil
      return if @closed
      @closed = true
      @hw.try(&.close)
      @hevc_sw.try(&.close)
      @vp9_sw.try(&.close)
      @av1_sw.try(&.close)
      @vp8_sw.try(&.close)
      @prores_sw.try(&.close)
      @mpeg2_sw.try(&.close)
    end

    def finalize
      close
    end

    private def init_software_encoder!(*, qp : Int32, gop_size : Int32, qindex : Int32?, qscale : Int32?) : Nil
      case @mode
      in .h264?
        sw = H264::Encoder.new(@width, @height, fps: @fps, qp: qp, gop_size: gop_size)
        @h264_avcc = HW::AnnexB.build_avcc(sw.sps, sw.pps)
        @h264_sw = sw
      in .hevc?
        @hevc_sw = HEVC::SoftwareEncoder.new(@width, @height, fps: @fps, bitrate: @bitrate, qp: qp)
      in .vp9?
        @vp9_sw = VP9::SoftwareEncoder.new(@width, @height, fps: @fps, bitrate: @bitrate, qindex: qindex || 40)
      in .av1?
        @av1_sw = AV1::SoftwareEncoder.new(@width, @height, fps: @fps, bitrate: @bitrate, qindex: qindex || 40)
      in .vp8?
        @vp8_sw = VP8::Encoder.new(@width, @height, fps: @fps, bitrate: @bitrate, qindex: qindex || 24)
      in .pro_res?
        @prores_sw = ProRes::Encoder.new(@width, @height, fps: @fps, bitrate: @bitrate, profile: @codec, qscale: qscale)
      in .mpeg2?
        @mpeg2_sw = MPEG2::Encoder.new(@width, @height, fps: @fps, bitrate: @bitrate, qscale: qscale || 4)
      in .raw_rgba?
        # No backing codec state required
      end
    end

    private def encode_h264_sw(frame : Frame) : Array(EncodedSample)
      sw = @h264_sw.not_nil!
      ew = sw.width
      eh = sw.height
      cw = ew // 2
      ch = eh // 2

      if frame.width == ew && frame.height == eh
        y = Bytes.new(ew * eh)
        u = Bytes.new(cw * ch)
        v = Bytes.new(cw * ch)
        frame.to_i420(y, u, v)
        res = sw.encode_yuv420(y, u, v)
      else
        fw = frame.width
        fh = frame.height
        fcw = (fw + 1) // 2
        fch = (fh + 1) // 2
        fy = Bytes.new(fw * fh)
        fu = Bytes.new(fcw * fch)
        fv = Bytes.new(fcw * fch)
        frame.to_i420(fy, fu, fv)

        y = Bytes.new(ew * eh)
        eh.times do |row|
          sr = row < fh ? row : fh - 1
          ew.times do |col|
            sc = col < fw ? col : fw - 1
            y[row * ew + col] = fy[sr * fw + sc]
          end
        end
        u = Bytes.new(cw * ch)
        v = Bytes.new(cw * ch)
        ch.times do |row|
          sr = row < fch ? row : fch - 1
          cw.times do |col|
            sc = col < fcw ? col : fcw - 1
            u[row * cw + col] = fu[sr * fcw + sc]
            v[row * cw + col] = fv[sr * fcw + sc]
          end
        end
        res = sw.encode_yuv420(y, u, v)
      end

      [EncodedSample.new(HW::AnnexB.pack_avcc([res.nal]), res.keyframe)]
    end

    private def build_default_vpcc : Bytes
      Bytes[
        1_u8, 0_u8, 0_u8, 0_u8, # FullBox version=1, flags=0
        0_u8,                   # profile=0
        31_u8,                  # level=3.1
        0x82_u8,                # bitDepth=8, chromaSubsampling=1 (4:2:0), videoFullRangeFlag=0
        1_u8,                   # colorPrimaries (BT.709)
        1_u8,                   # transferCharacteristics (BT.709)
        1_u8,                   # matrixCoefficients (BT.709)
        0_u8, 0_u8,             # codecIntializationDataSize = 0
      ]
    end
  end

  # Convenience helper encoding an enumerable of `Frame`s using `Kino::Video::Encoder`.
  # Returns `{encoded_samples, codec_config}`.
  def self.encode(
    frames : Enumerable(Frame),
    *,
    width : Int32? = nil,
    height : Int32? = nil,
    codec : String = "avc1",
    fps : Int32 = 30,
    bitrate : Int32 = 2_000_000,
    hardware : Bool = true,
  ) : {Array(Encoder::EncodedSample), Bytes}
    list = frames.is_a?(Array(Frame)) ? frames : frames.to_a
    return {[] of Encoder::EncodedSample, Bytes.empty} if list.empty?

    w = width || list.first.width
    h = height || list.first.height
    samples = [] of Encoder::EncodedSample
    cfg = Bytes.empty

    enc = Encoder.new(w, h, codec: codec, fps: fps, bitrate: bitrate, hardware: hardware)
    begin
      list.each do |frame|
        samples.concat(enc.encode_frame(frame))
      end
      cfg = enc.codec_config
    ensure
      enc.close
    end

    {samples, cfg}
  end
end

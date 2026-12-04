module Kino::Video
  # Unified streaming video decoder operating on any Crystal `IO`.
  #
  # Demuxes ISO BMFF / MP4 / M4V / fMP4 containers via `Kino::MP4::Reader` and
  # decodes the video track to universal raw `Kino::Video::Frame`s (`NV12` on
  # hardware backends, `I420` on pure-Crystal software backends, or `RGBA8` for
  # uncompressed tracks). Video-only — audio tracks are ignored.
  #
  # Codec selection seamlessly prefers `Kino::HW` hardware acceleration when
  # `hardware: true` and the platform supports the codec, falling back
  # transparently to pure-Crystal software decoding (`Kino::H264::Decoder`).
  class Decoder
    private enum Mode
      H264
      HEVC
      RawRGBA
    end

    getter width : Int32
    getter height : Int32
    getter duration : Float64
    getter frame_count : Int32
    getter timescale : UInt32
    getter codec : String
    getter? closed : Bool = false

    @reader : MP4::Reader
    @track : MP4::TrackInfo
    @mode : Mode
    @h264 : H264::Decoder? = nil
    @hw_hevc : HW::VideoDecoder? = nil
    @frame_index : Int32 = 0
    @buffered_frame : Frame? = nil

    def initialize(io : IO, *, hardware : Bool = true)
      @reader = MP4::Reader.new(io)
      track = @reader.first_video_track
      raise Error.new("Video stream contains no video track") unless track
      @track = track
      @width = track.width
      @height = track.height
      @timescale = track.timescale > 0 ? track.timescale : 1000_u32
      @duration = track.duration_seconds
      @frame_count = track.sample_count
      @codec = track.codec
      @mode = setup_codec!(track, hardware)
    end

    def hardware_active? : Bool
      if h264 = @h264
        h264.hardware_active?
      elsif @hw_hevc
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
      else
        "Raw RGBA8"
      end
    end

    # Decodes and returns the next video frame in presentation order, or `nil` at EOF.
    def read_frame : Frame?
      raise Error.new("Video decoder is closed") if @closed
      if buffered = @buffered_frame
        @buffered_frame = nil
        return buffered
      end
      decode_next_sample
    end

    # Seeks to *seconds* on seekable `IO` streams (seeking to the nearest keyframe
    # at or before *seconds* and decoding forward to the target frame).
    def seek(seconds : Float64) : Bool
      raise Error.new("Video decoder is closed") if @closed
      target = seconds < 0.0 ? 0.0 : seconds
      target_ts = (target * @timescale.to_f64).round.to_i64
      return false unless @reader.seek(@track.id, target_ts)

      @buffered_frame = nil
      @h264.try(&.reset)
      advance_to_target(target)
      true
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
      @hw_hevc.try(&.close)
    end

    private def setup_codec!(track : MP4::TrackInfo, hardware : Bool) : Mode
      case track.codec
      when "avc1", "avc3"
        @h264 = if track.codec_config.empty?
                  H264::Decoder.new(hardware: hardware)
                else
                  H264::Decoder.from_avcc(track.codec_config, hardware: hardware)
                end
        Mode::H264
      when "hvc1", "hev1"
        unless hardware && HW.decode_supported?(track.codec)
          raise Error.new("HEVC video decoding requires platform hardware acceleration (#{HW.backend_name})")
        end
        @hw_hevc = HW::VideoDecoder.new(track.codec, track.codec_config)
        Mode::HEVC
      when "raw "
        Mode::RawRGBA
      else
        raise Error.new("Unsupported MP4 video codec: #{track.codec.inspect}")
      end
    end

    private def advance_to_target(target : Float64) : Nil
      last_frame : Frame? = nil
      while frame = decode_next_sample
        last_frame = frame
        if frame.pts + frame.duration > target || target <= 0.0
          @buffered_frame = frame
          return
        end
      end
      @buffered_frame = last_frame if last_frame
    end

    private def decode_next_sample : Frame?
      ts = @timescale.to_f64
      while sample = @reader.read_sample(@track.id)
        pts = sample.pts.to_f64 / ts
        dur = sample.duration.to_f64 / ts
        idx = sample.index
        @frame_index = idx + 1

        frame = decode_sample_payload(sample.data, pts, dur, idx, sample.keyframe?)
        return frame if frame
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
        h264.decode_avcc_video_frame(data, pts: pts, duration: duration, index: index, keyframe: keyframe)
      in .hevc?
        hevc = @hw_hevc
        return unless hevc
        hevc.decode_sample(data, pts: pts, duration: duration, index: index, keyframe: keyframe)
      in .raw_rgba?
        expected = @width * @height * 4
        return if data.size < expected
        Frame.from_rgba(data[0, expected], @width, @height, pts: pts, duration: duration, index: index, keyframe: true)
      end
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
    decode(IO::Memory.new(bytes, writeable: false), hardware: hardware)
  end
end

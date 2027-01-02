module Kino
  # High-level pure-Crystal video + audio recorder composing `Kino::H264`,
  # `Kino::AAC`, and `Kino::MP4`.
  #
  # Supports:
  # - File output (progressive `+faststart` MP4 by default, or fragmented MP4)
  # - Arbitrary Crystal `IO` output (fragmented MP4 by default for continuous
  #   live streaming over sockets, HTTP responses, pipes, or memory buffers)
  # - Arbitrary output resolutions and optional viewport sub-region cropping
  # - Optional synchronized stereo/mono AAC-LC audio track
  #
  # ```
  # # File capture (progressive +faststart MP4):
  # rec = Kino::Recorder.new("/tmp/demo.mp4", width: 1280, height: 720, fps: 30)
  # rec.write_rgb(rgb_bytes)
  # rec.write_audio(pcm_samples, sample_rate: 48_000)
  # rec.finish
  #
  # # Continuous live streaming over any IO (fragmented MP4):
  # rec = Kino::Recorder.new(socket_io, width: 640, height: 360, fps: 30,
  #   audio_sample_rate: 48_000, fragmented: true)
  # loop do
  #   rec.write_rgb(rgb_bytes)
  #   rec.write_audio(pcm_samples, sample_rate: 48_000)
  #   rec.flush_fragment # emits moof+mdat immediately
  # end
  # ```
  class Recorder
    DEFAULT_QP            =      24
    DEFAULT_GOP           =      60
    DEFAULT_AUDIO_BITRATE = 192_000

    getter width : Int32
    getter height : Int32
    getter fps : Int32
    getter qp : Int32
    getter? fragmented : Bool
    getter video_frames = 0
    getter audio_frames = 0_u64
    getter audio_sample_rate : Int32? = nil
    getter audio_channels : Int32
    getter? finished = false
    getter? closed = false

    @h264 : H264::Encoder
    @aac : AAC::Encoder? = nil
    @mp4 : MP4::Writer
    @frame_duration : UInt32
    @audio_bitrate : Int32
    @accept_audio : Bool

    # Opens a `Kino::Recorder`, yields it to the block, finishes it on normal
    # completion, and always closes it when the block exits. Returns the
    # block's value.
    def self.open(*args, **kwargs, &)
      recorder = new(*args, **kwargs)
      begin
        result = yield recorder
        recorder.finish unless recorder.finished? || recorder.closed?
        result
      ensure
        recorder.close
      end
    end

    # Records to a file at *path*. Defaults to progressive `+faststart` MP4
    # (`fragmented: false`).
    def initialize(path : String, *, width : Int32, height : Int32, @fps : Int32 = 30,
                   @qp : Int32 = DEFAULT_QP, gop_size : Int32 = DEFAULT_GOP,
                   audio_sample_rate : Int32? = nil, @audio_channels : Int32 = 2,
                   @audio_bitrate : Int32 = DEFAULT_AUDIO_BITRATE,
                   @accept_audio : Bool = true, @fragmented : Bool = false)
      @h264 = H264::Encoder.new(width, height, fps: @fps, qp: @qp, gop_size: gop_size)
      @width = @h264.width
      @height = @h264.height
      @frame_duration = 1000_u32
      vc = MP4::VideoTrackConfig.new(@width, @height, (@fps * 1000).to_u32, @h264.sps, @h264.pps)
      ac = init_audio_config(audio_sample_rate)
      @mp4 = MP4::Writer.new(path, vc, ac, fragmented: @fragmented)
    end

    # Records or continuously streams to any Crystal *io*. Defaults to
    # fragmented MP4 (`fragmented: true`) so non-seekable streams work without
    # temporary files.
    def initialize(io : IO, *, width : Int32, height : Int32, @fps : Int32 = 30,
                   @qp : Int32 = DEFAULT_QP, gop_size : Int32 = DEFAULT_GOP,
                   audio_sample_rate : Int32? = nil, @audio_channels : Int32 = 2,
                   @audio_bitrate : Int32 = DEFAULT_AUDIO_BITRATE,
                   @accept_audio : Bool = true, @fragmented : Bool = true)
      @h264 = H264::Encoder.new(width, height, fps: @fps, qp: @qp, gop_size: gop_size)
      @width = @h264.width
      @height = @h264.height
      @frame_duration = 1000_u32
      vc = MP4::VideoTrackConfig.new(@width, @height, (@fps * 1000).to_u32, @h264.sps, @h264.pps)
      ac = init_audio_config(audio_sample_rate)
      @mp4 = MP4::Writer.new(io, vc, ac, fragmented: @fragmented)
    end

    # Encodes one top-down sRGB RGB24 frame (optionally cropping *region*
    # and/or scaling from *src_width*x*src_height* to `#width`x`#height`).
    def write_rgb(rgb : Bytes, src_width : Int32 = @width, src_height : Int32 = @height,
                  *, region : H264::Region? = nil) : Nil
      raise MP4::Error.new("Kino::Recorder is already closed") if @closed || @finished
      encoded = @h264.encode_rgb(rgb, src_width, src_height, region: region)
      @mp4.write_video_nal(encoded.nal, @frame_duration, keyframe: encoded.keyframe)
      @video_frames += 1
    end

    # Encodes one block of interleaved `Float32` PCM samples (in `[-1.0, 1.0]`).
    def write_audio(samples : Slice(Float32), sample_rate : Int32) : Nil
      return unless @accept_audio
      raise MP4::Error.new("Kino::Recorder is already closed") if @closed || @finished
      return if samples.empty?
      aac = ensure_audio(sample_rate)
      aac.encode_interleaved(samples) do |pkt|
        @mp4.write_audio_sample(pkt, AAC::Encoder::FRAME_SAMPLES.to_u32)
      end
      @audio_frames += (samples.size // @audio_channels).to_u64
    end

    # In `fragmented: true` mode, immediately flushes buffered video/audio
    # samples as one `moof` + `mdat` fragment to the backing `IO`.
    def flush_fragment : Nil
      @mp4.flush_fragment
    end

    # Number of `moof`+`mdat` fragments emitted so far in fragmented mode.
    def fragments_written : Int32
      @mp4.fragments_written
    end

    # Flushes remaining AAC samples and finalizes the MP4 stream/file.
    def finish : Nil
      return if @finished
      raise MP4::Error.new("Kino::Recorder was aborted") if @closed
      if aac = @aac
        aac.flush do |pkt|
          @mp4.write_audio_sample(pkt, AAC::Encoder::FRAME_SAMPLES.to_u32)
        end
      end
      @mp4.finish
      @finished = true
    end

    # Aborts an unfinished recording and releases owned resources.
    def close : Nil
      return if @closed
      @closed = true
      @mp4.close
    end

    private def init_audio_config(sample_rate : Int32?) : MP4::AudioTrackConfig?
      return nil unless @accept_audio && sample_rate
      aac = AAC::Encoder.new(sample_rate: sample_rate, channels: @audio_channels, bitrate: @audio_bitrate)
      @aac = aac
      @audio_sample_rate = sample_rate
      MP4::AudioTrackConfig.new(sample_rate, @audio_channels, aac.audio_specific_config, @audio_bitrate.to_u32)
    end

    private def ensure_audio(sample_rate : Int32) : AAC::Encoder
      if existing = @aac
        if @audio_sample_rate != sample_rate
          raise MP4::Error.new("Audio sample rate changed from #{@audio_sample_rate} Hz to #{sample_rate} Hz")
        end
        return existing
      end
      aac = AAC::Encoder.new(sample_rate: sample_rate, channels: @audio_channels, bitrate: @audio_bitrate)
      @aac = aac
      @audio_sample_rate = sample_rate
      @mp4.audio_config = MP4::AudioTrackConfig.new(sample_rate, @audio_channels, aac.audio_specific_config, @audio_bitrate.to_u32)
      aac
    end
  end
end

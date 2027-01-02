module Kino::Audio
  class Decoder
    include Kino::Mixer::Session::PlaylistSource::Decoder
  end

  class PlaylistSource < Kino::Mixer::Session::PlaylistSource
    def self.open(*args, **kwargs, &)
      source = new(*args, **kwargs)
      begin
        yield source
      ensure
        source.close
      end
    end

    protected def decoder_for(file : File, rate : Int32) : Kino::Audio::Decoder
      Kino::Audio::Decoder.new(file, sample_rate: rate, channels: 2)
    end
  end

  # Mixer session with the decoders selected by the Kino umbrella shard.
  class Session < Kino::Mixer::Session
    def self.open(*args, **kwargs, &)
      session = new(*args, **kwargs)
      begin
        yield session
      ensure
        session.close
      end
    end

    protected def stream_class
      DecodedStream
    end

    class DecodedStream < Kino::Mixer::Session::Stream
      @decoder : Kino::Audio::Decoder? = nil
      @owned_io : IO? = nil

      def self.open(*args, **kwargs, &)
        stream = new(*args, **kwargs)
        begin
          yield stream
        ensure
          stream.close
        end
      end

      protected def stream_error(message) : Exception
        Kino::Mixer::PlaybackError.new(message)
      end

      def initialize(io : IO, rate : Int32, bus : Int32, start : UInt64, gain : Float32, pan : Float32,
                     loop : Bool, buffer_frames : Int32, owns_io : Bool = false, pending_clock : Kino::Mixer::ClockTime? = nil, region = nil)
        super(rate, bus, start, gain, pan, loop, buffer_frames, pending_clock, region)
        attach(io, rate, owns_io)
      end

      def initialize(path : String, rate : Int32, bus : Int32, start : UInt64, gain : Float32, pan : Float32,
                     loop : Bool, buffer_frames : Int32, pending_clock : Kino::Mixer::ClockTime? = nil, region = nil)
        if !(1..65_536).includes?(buffer_frames) || path.includes?('\0')
          raise ArgumentError.new("Invalid streaming path or buffer size")
        end
        super(rate, bus, start, gain, pan, loop, buffer_frames, pending_clock, region)
        file = begin
          File.open(path, "rb")
        rescue ex : IO::Error
          raise stream_error("Could not open audio stream: #{path} (#{ex.message})")
        end
        attach(file, rate, true, path)
      end

      # Decodes from an in-memory copy of *encoded* via `Kino::Audio::Decoder`.
      def initialize(encoded : Bytes, rate : Int32, bus : Int32, start : UInt64, gain : Float32, pan : Float32,
                     loop : Bool, buffer_frames : Int32, pending_clock : Kino::Mixer::ClockTime? = nil, region = nil)
        super(rate, bus, start, gain, pan, loop, buffer_frames, pending_clock, region)
        attach(IO::Memory.new(encoded.dup, false), rate, true)
      end

      private def attach(io, rate, owns_io, path = nil)
        @owned_io = owns_io ? io : nil
        @decoder = open_decoder(io, rate)
      rescue ex : Kino::Audio::Error | IO::Error
        io.close if owns_io
        @owned_io = nil
        detail = path ? "#{path} (#{ex.message})" : ex.message
        raise stream_error("Could not open audio stream: #{detail}")
      end

      private def open_decoder(io, rate)
        decoder = Kino::Audio::Decoder.new(io, sample_rate: rate, channels: 2)
        if (region = @region) && region.first > 0
          decoder.seek(region.first)
        end
        decoder
      end

      def close : Nil
        @decoder = nil
        if io = @owned_io
          @owned_io = nil
          io.close unless io.closed?
        end
      end

      private def decoder
        @decoder || raise Kino::Mixer::PlaybackError.new("Audio stream is closed")
      end

      protected def input_position : Int64
        decoder.current_frame
      end

      protected def seek_input(frame : Int64) : Nil
        decoder.seek(frame)
      rescue ex : Kino::Audio::Error | IO::Error
        raise Kino::Mixer::PlaybackError.new("Could not seek audio stream: #{ex.message}")
      end

      protected def read_input(output : Slice(Float32)) : Int32
        decoder.read(output)
      rescue ex : Kino::Audio::Error | IO::Error
        raise Kino::Mixer::PlaybackError.new("Could not read audio stream: #{ex.message}")
      end
    end

    protected def open_stream(path, bus, start, gain, pan, loop, buffer_frames, pending_clock, region) : Stream
      return super if stream_factory
      stream_class.new(path, sample_rate, bus.index, start, gain, pan, loop, buffer_frames, pending_clock, region)
    end

    # The caller retains ownership of the IO.
    def play_stream(io : IO, bus : Bus = master, gain : Number = 1_f32, pan : Number = 0_f32,
                    at : UInt64 = sample_clock, *, loop = false, buffer_frames = 4096, region : Kino::Mixer::StreamRegion? = nil,
                    start_time : Kino::Mixer::StartTime = Kino::Mixer::StartTime.immediate, pitch : Number = 1_f32) : Voice
      start_stream(bus, gain, pan, pitch, at, start_time) do |gain_f, pan_f, start_frame, pending_clock|
        stream_class.new(io, sample_rate, bus.index, start_frame, gain_f, pan_f,
          loop, buffer_frames, owns_io: false, pending_clock: pending_clock, region: region)
      end
    end

    # Retain a private copy for playback after the caller reuses the buffer.
    def play_stream(encoded : Bytes, bus : Bus = master, gain : Number = 1_f32, pan : Number = 0_f32,
                    at : UInt64 = sample_clock, *, loop = false, buffer_frames = 4096, region : Kino::Mixer::StreamRegion? = nil,
                    start_time : Kino::Mixer::StartTime = Kino::Mixer::StartTime.immediate, pitch : Number = 1_f32) : Voice
      start_stream(bus, gain, pan, pitch, at, start_time) do |gain_f, pan_f, start_frame, pending_clock|
        stream_class.new(encoded, sample_rate, bus.index, start_frame, gain_f, pan_f,
          loop, buffer_frames, pending_clock: pending_clock, region: region)
      end
    end
  end

  # Measure once off the render thread. No decoded PCM is retained.
  def self.measure_stream(path : String, sample_rate : Int32 = 48_000) : Kino::Mixer::Session::MusicStream
    measure_stream(path, sample_rate) { }
  end

  def self.measure_stream(path : String, sample_rate : Int32 = 48_000, &) : Kino::Mixer::Session::MusicStream
    Kino::DSP.check_rate(sample_rate)
    File.open(path, "rb") do |io|
      decoder = Decoder.new(io, sample_rate: sample_rate, channels: 2)
      block = Slice(Float32).new(8192)
      while decoder.read(block) > 0
        yield decoder.current_frame
      end
      raise Kino::Mixer::PlaybackError.new("Empty music stream: #{path}") if decoder.current_frame == 0
      Kino::Mixer::Session::MusicStream.new(path, decoder.current_frame, sample_rate)
    end
  rescue ex : Error | IO::Error
    raise Kino::Mixer::PlaybackError.new("Could not measure music stream: #{path} (#{ex.message})")
  end
end

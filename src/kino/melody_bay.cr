require "../kino"
require "melody-bay"

# Optional synthesis integration. A normal Kino install needs no Melody Bay.
module Kino::Audio
  # `MelodyBay::PatchStream` backed by `Kino::Audio::Decoder` for streaming
  # audio files on disk into `PatchSource` clip nodes.
  class FilePatchStream < MelodyBay::PatchStream
    getter path : String

    def initialize(@path : String)
      raise ArgumentError.new("Invalid patch clip path") if @path.includes?('\0')
    end

    def open(sample_rate : Int32) : Reader
      FileReader.new(@path, sample_rate)
    end

    def open(sample_rate : Int32, &)
      reader = open(sample_rate)
      begin
        yield reader
      ensure
        reader.close
      end
    end

    private class FileReader < Reader
      @file : File
      @decoder : Kino::Audio::Decoder

      def initialize(@path : String, sample_rate : Int32)
        file = begin
          File.open(@path, "rb")
        rescue ex : IO::Error
          raise MelodyBay::Error.new("Could not open patch clip: #{@path} (#{ex.message})")
        end
        @file = file
        @decoder = begin
          Kino::Audio::Decoder.new(file, sample_rate: sample_rate, channels: 2)
        rescue ex : IO::Error | Kino::Audio::Error
          file.close
          raise MelodyBay::Error.new("Could not open patch clip: #{@path} (#{ex.message})")
        end
      end

      def read(buffer : Slice(Float32)) : Int32
        @decoder.read(buffer)
      rescue ex : IO::Error | Kino::Audio::Error
        raise MelodyBay::Error.new("Could not read patch clip: #{@path} (#{ex.message})")
      end

      def seek(frame : Int64) : Nil
        @decoder.seek(frame)
      rescue ex : IO::Error | Kino::Audio::Error
        raise MelodyBay::Error.new("Could not seek patch clip: #{@path} (#{ex.message})")
      end

      def close : Nil
        @file.close unless @file.closed?
      end
    end
  end

  # Play a Melody Bay patch as a stereo source with resident or streamed clips.
  class PatchSource < Kino::Mixer::SoundSource
    protected def patch_error(ex : MelodyBay::Error) : Exception
      ex
    end

    MAX_HITS = MelodyBay::PatchSource::MAX_HITS

    # Melody Bay opens the per-node buffers together and can release them
    # inside the very first render. Preserve the measurement, never the buffers.
    private class Voice < MelodyBay::PatchSource
      @released_bytes = 0_i64

      def peak_stream_buffer_bytes : Int64
        {@released_bytes, stream_buffer_bytes}.max
      end

      def close : Nil
        @released_bytes = peak_stream_buffer_bytes
        super
      end
    end

    @inner : Voice

    # Inspectors draw the same envelope curve that the renderer samples.
    def self.adsr_level(start : Float64, target : Float64, fraction : Float64, curve : Float64)
      MelodyBay::PatchSource.adsr_level(start, target, fraction, curve)
    end

    def self.open(*args, **kwargs, &)
      source = new(*args, **kwargs)
      begin
        yield source
      ensure
        source.close
      end
    end

    def initialize(patch : MelodyBay::SoundPatch, clips = {} of String => Kino::Mixer::Sound,
                   *, streams = {} of String => String,
                   preset : (String | MelodyBay::PatchPreset)? = nil)
      buffers = clips.transform_values { |sound| MelodyBay::AudioBuffer.from_interleaved_pcm(sound.samples, sound.sample_rate, 2) }
      patch_streams = {} of String => MelodyBay::PatchStream
      streams.each do |name, entry|
        patch_streams[name] = case entry
                              when MelodyBay::PatchStream then entry
                              when String                 then FilePatchStream.new(entry)
                              else                             FilePatchStream.new(entry.path)
                              end
      end
      @inner = begin
        Voice.new(patch, buffers, streams: patch_streams, preset: preset)
      rescue ex : MelodyBay::Error
        raise patch_error(ex)
      end
    end

    def frame : Int64
      @inner.frame
    end

    def patch : MelodyBay::SoundPatch
      @inner.patch
    end

    def finished? : Bool
      @inner.finished?
    end

    def parameter(name : String, value : Number, frames : Int32 = 0) : Nil
      @inner.parameter(name, value, frames)
    end

    def trigger(name : String, *, at_frame : Int64? = nil) : Nil
      @inner.trigger(name, at_frame: at_frame)
    end

    def trigger_state
      @inner.trigger_state
    end

    def trigger_state(name : String)
      @inner.trigger_state(name)
    end

    def probe : MelodyBay::PatchProbe?
      @inner.probe
    end

    def reference_probe : MelodyBay::PatchProbe?
      @inner.reference_probe
    end

    def probe(name : String, *, capacity : Int32 = 4096, reference : String? = nil) : MelodyBay::PatchProbe
      @inner.probe(name, capacity: capacity, reference: reference)
    end

    def clear_probe : Nil
      @inner.clear_probe
    end

    def stream_count : Int32
      @inner.stream_count
    end

    def stream_buffer_bytes : Int64
      @inner.stream_buffer_bytes
    end

    def peak_stream_buffer_bytes : Int64
      @inner.peak_stream_buffer_bytes
    end

    def close : Nil
      @inner.close
    end

    def render(output : Slice(Float32), sample_rate : Int32) : Int32
      Kino::DSP.check_rate(sample_rate)
      @inner.render(output, sample_rate)
    rescue ex : MelodyBay::Error
      raise patch_error(ex)
    end
  end
end

module Kino::Audio
  # Streaming audio decoder for ISO BMFF / MP4 / M4A / fMP4 containers.
  # Demuxes the first audio track via `Kino::MP4::Reader` and decodes AAC-LC,
  # ALAC, FLAC, Opus, MP3, LPCM, or G.711 samples to interleaved `Float32` PCM.
  class MP4AudioDecoder
    private enum Mode
      AAC
      ALAC
      FLAC
      Opus
      MP3
      RawPCM
    end

    # Virtual streaming IO that feeds demuxed MP4 sample payloads to a codec decoder
    # (used for FLAC, MP3, and Ogg-wrapped Opus inside MP4/M4A containers).
    private class PacketStreamIO < IO
      @reader : MP4::Reader
      @track_id : UInt32
      @buffer : IO::Memory
      @read_pos : Int32 = 0
      @ogg_writer : Ogg::Writer?
      @granule : Int64 = 0_i64
      @eof : Bool = false

      def initialize(@reader : MP4::Reader, @track_id : UInt32, header : Bytes, @ogg_writer : Ogg::Writer? = nil)
        @buffer = IO::Memory.new
        @buffer.write(header) unless header.empty?
      end

      def read(slice : Bytes) : Int32
        return 0 if slice.empty?
        while @read_pos >= @buffer.size && !@eof
          refill!
        end
        avail = @buffer.size - @read_pos
        return 0 if avail <= 0
        take = Math.min(avail, slice.size)
        slice[0, take].copy_from(@buffer.to_slice[@read_pos, take])
        @read_pos += take
        if @read_pos >= @buffer.size
          @buffer.clear
          @read_pos = 0
        end
        take
      end

      def write(slice : Bytes) : Nil
        raise IO::Error.new("PacketStreamIO is read-only")
      end

      private def refill! : Nil
        @buffer.clear
        @read_pos = 0
        sample = @reader.read_sample(@track_id)
        unless sample
          @eof = true
          return
        end
        if writer = @ogg_writer
          dur = sample.duration > 0 ? sample.duration.to_i64 : 960_i64
          @granule += dur
          writer.write_packet(sample.data, @granule, flush: true)
        else
          @buffer.write(sample.data)
        end
      end
    end

    getter sample_rate : Int32
    getter channels : Int32
    getter current_frame : Int64 = 0_i64

    alias SubDecoder = FLAC::Decoder | Opus::Decoder | MP3::Decoder

    @reader : MP4::Reader
    @track : MP4::TrackInfo
    @mode : Mode
    @alac : ALACDecoder? = nil
    @aac : AAC::FrameDecoder? = nil
    @sub_decoder : SubDecoder? = nil
    @pcm_buf : Slice(Float32) = Slice(Float32).empty
    @pcm_frames : Int32 = 0
    @pcm_cursor : Int32 = 0
    @alac_seek_frame : Int64? = nil
    @skip_frames : Int64 = 0_i64

    def initialize(io : IO)
      @reader = MP4::Reader.new(io)
      track = @reader.first_audio_track
      raise Error.new("MP4 stream contains no audio track") unless track
      @track = track
      @sample_rate = track.sample_rate
      @channels = track.channels
      @skip_frames = Math.max(0_i64, track.encoder_delay)
      @mode = resolve_mode(track)
      setup_codec!
    end

    def seek(frame : Int64) : Nil
      raise ArgumentError.new("MP4 seek frame must be non-negative") if frame < 0
      scale = @track.timescale > 0 ? @track.timescale.to_f64 / @sample_rate.to_f64 : 1.0
      target_ts = ((frame + Math.max(0_i64, @track.encoder_delay)).to_f64 * scale).round.to_i64
      sought = @reader.seek(@track.id, target_ts)
      if @mode == Mode::ALAC
        raise Error.new("ALAC stream is not seekable") unless sought
        @alac_seek_frame = frame
      end
      @pcm_frames = 0
      @pcm_cursor = 0
      @skip_frames = 0_i64
      @current_frame = frame

      case @mode
      when Mode::AAC
        @aac.try(&.reset)
      when Mode::FLAC, Mode::Opus, Mode::MP3
        setup_codec!
      end
    end

    def read(buffer : Slice(Float32)) : Int32
      raise ArgumentError.new("Output buffer size must be a multiple of channels (#{@channels})") unless buffer.size % @channels == 0
      if sub = @sub_decoder
        got = sub.read(buffer)
        @current_frame += got
        return got
      end

      requested = buffer.size // @channels
      written = 0
      while written < requested
        if @pcm_cursor >= @pcm_frames
          break unless decode_next_sample!
        end
        avail = @pcm_frames - @pcm_cursor
        if @skip_frames > 0
          drop = Math.min(avail.to_i64, @skip_frames).to_i
          @pcm_cursor += drop
          @skip_frames -= drop
          next
        end
        take = Math.min(avail, requested - written)
        count = take * @channels
        buffer[written * @channels, count].copy_from(@pcm_buf[@pcm_cursor * @channels, count])
        @pcm_cursor += take
        @current_frame += take
        written += take
      end
      written
    end

    private def resolve_mode(track : MP4::TrackInfo) : Mode
      case track.codec
      when "mp4a"
        oti = track.object_type_indication
        if oti == 0x6B_u8 || oti == 0x69_u8
          Mode::MP3
        else
          Mode::AAC
        end
      when ".mp3"
        Mode::MP3
      when "alac"
        Mode::ALAC
      when "fLaC"
        Mode::FLAC
      when "Opus"
        Mode::Opus
      when "lpcm", "twos", "sowt", "raw ", "fl32", "fl64", "ulaw", "alaw"
        Mode::RawPCM
      else
        raise Error.new("Unsupported MP4 audio codec: #{track.codec.inspect}")
      end
    end

    private def setup_codec! : Nil
      case @mode
      when Mode::ALAC
        dec = ALACDecoder.new(@track.codec_config)
        @alac = dec
        @sample_rate = dec.sample_rate
        @channels = dec.channels
      when Mode::AAC
        aac = @track.codec_config.empty? ? AAC::FrameDecoder.new(@sample_rate, @channels) : AAC::FrameDecoder.new(@track.codec_config)
        @aac = aac
        @sample_rate = aac.sample_rate
        @channels = aac.channels
        @pcm_buf = Slice(Float32).new(AAC::FrameDecoder::FRAME_SAMPLES * @channels)
      when Mode::FLAC
        setup_flac!
      when Mode::Opus
        setup_opus!
      when Mode::MP3
        stream = PacketStreamIO.new(@reader, @track.id, Bytes.empty)
        dec = MP3::Decoder.new(stream)
        @sub_decoder = dec
        @sample_rate = dec.sample_rate
        @channels = dec.channels
      when Mode::RawPCM
        @sample_rate = @track.sample_rate
        @channels = @track.channels
      end
    end

    private def setup_flac! : Nil
      header = IO::Memory.new
      header.write("fLaC".to_slice)
      header.write(@track.codec_config)
      stream = PacketStreamIO.new(@reader, @track.id, header.to_slice)
      dec = FLAC::Decoder.new(stream)
      @sub_decoder = dec
      @sample_rate = dec.sample_rate
      @channels = dec.channels
    end

    private def setup_opus! : Nil
      head = build_opus_head(@track)
      dec = Opus::Decoder.new(OpusPacketStreamIO.new(@reader, @track.id, head))
      @sub_decoder = dec
      @sample_rate = dec.sample_rate
      @channels = dec.channels
    end

    # Streams demuxed MP4 Opus packets wrapped in RFC 7845 Ogg pages.
    private class OpusPacketStreamIO < IO
      @reader : MP4::Reader
      @track_id : UInt32
      @buf : IO::Memory
      @read_pos : Int32 = 0
      @writer : Ogg::Writer
      @granule : Int64 = 0_i64
      @eof : Bool = false

      def initialize(@reader : MP4::Reader, @track_id : UInt32, opus_head : Bytes)
        @buf = IO::Memory.new
        @writer = Ogg::Writer.new(@buf, 1_u32)
        @writer.write_packet(opus_head, 0_i64, bos: true, flush: true)
        @writer.write_packet(MP4AudioDecoder.build_opus_tags, 0_i64, flush: true)
      end

      def read(slice : Bytes) : Int32
        return 0 if slice.empty?
        while @read_pos >= @buf.size && !@eof
          @buf.clear
          @read_pos = 0
          sample = @reader.read_sample(@track_id)
          unless sample
            @eof = true
            break
          end
          dur = sample.duration > 0 ? sample.duration.to_i64 : 960_i64
          @granule += dur
          @writer.write_packet(sample.data, @granule, flush: true)
        end
        avail = @buf.size - @read_pos
        return 0 if avail <= 0
        take = Math.min(avail, slice.size)
        slice[0, take].copy_from(@buf.to_slice[@read_pos, take])
        @read_pos += take
        take
      end

      def write(slice : Bytes) : Nil
        raise IO::Error.new("OpusPacketStreamIO is read-only")
      end
    end

    protected def self.build_opus_tags : Bytes
      io = IO::Memory.new
      le = IO::ByteFormat::LittleEndian
      io.write("OpusTags".to_slice)
      vendor = "kino"
      io.write_bytes(vendor.bytesize.to_u32, le)
      io.write(vendor.to_slice)
      io.write_bytes(0_u32, le)
      io.to_slice
    end

    private def build_opus_head(track : MP4::TrackInfo) : Bytes
      dops = track.codec_config
      io = IO::Memory.new
      le = IO::ByteFormat::LittleEndian
      be = IO::ByteFormat::BigEndian
      io.write("OpusHead".to_slice)
      io.write_byte(1_u8)
      if dops.size >= 11
        io.write_byte(dops[1]) # channels
        io.write_bytes(be.decode(UInt16, dops[2, 2]), le)
        io.write_bytes(be.decode(UInt32, dops[4, 4]), le)
        io.write_bytes(be.decode(Int16, dops[8, 2]), le)
        io.write_byte(dops[10]) # channel mapping family
        io.write(dops[11..]) if dops.size > 11
      else
        io.write_byte(track.channels.to_u8)
        io.write_bytes(312_u16, le)
        io.write_bytes(track.sample_rate.to_u32, le)
        io.write_bytes(0_i16, le)
        io.write_byte(0_u8)
      end
      io.to_slice
    end

    private def decode_next_sample! : Bool
      sample = @reader.read_sample(@track.id)
      return false unless sample

      case @mode
      when Mode::AAC
        aac = @aac
        return false unless aac
        aac.decode_frame(sample.data, @pcm_buf)
        @pcm_frames = AAC::FrameDecoder::FRAME_SAMPLES
        @pcm_cursor = 0
        true
      when Mode::ALAC
        if dec = @alac
          @pcm_buf = dec.decode(sample.data)
          if target = @alac_seek_frame
            scale = @track.timescale > 0 ? @sample_rate.to_f64 / @track.timescale : 1.0
            @skip_frames = Math.max(0_i64, target - (sample.dts * scale).round.to_i64)
            @alac_seek_frame = nil
          end
          @pcm_frames = @pcm_buf.size // @channels
          @pcm_cursor = 0
          true
        else
          false
        end
      when Mode::RawPCM
        decode_raw_pcm(sample.data)
      else
        false
      end
    end

    private def decode_raw_pcm(data : Bytes) : Bool
      bps = @track.bits_per_sample > 0 ? @track.bits_per_sample : 16
      bytes_per_sample = case @track.codec
                         when "ulaw", "alaw", "raw " then 1
                         when "fl32"                 then 4
                         when "fl64"                 then 8
                         else                             Math.max(1, bps // 8)
                         end
      frame_bytes = @channels * bytes_per_sample
      frames = data.size // frame_bytes
      return false if frames <= 0

      need = frames * @channels
      @pcm_buf = Slice(Float32).new(need) if @pcm_buf.size < need
      out_idx = 0
      frames.times do |frame_idx|
        base = frame_idx * frame_bytes
        @channels.times do |channel|
          @pcm_buf[out_idx] = decode_pcm_sample(data, base + channel * bytes_per_sample, bytes_per_sample)
          out_idx += 1
        end
      end
      @pcm_frames = frames
      @pcm_cursor = 0
      true
    end

    private def decode_pcm_sample(data : Bytes, off : Int32, bytes_per_sample : Int32) : Float32
      be = IO::ByteFormat::BigEndian
      case @track.codec
      when "ulaw" then AIFF::G711.decode_ulaw(data[off])
      when "alaw" then AIFF::G711.decode_alaw(data[off])
      when "raw " then (data[off].to_i32 - 128) / 128.0_f32
      when "fl32" then be.decode(Float32, data[off, 4]).clamp(-1.0_f32, 1.0_f32)
      when "fl64" then be.decode(Float64, data[off, 8]).to_f32.clamp(-1.0_f32, 1.0_f32)
      when "sowt" then decode_le_int(data, off, bytes_per_sample)
      when "twos" then decode_be_int(data, off, bytes_per_sample)
      else             decode_lpcm_sample(data, off, bytes_per_sample)
      end
    end

    private def decode_lpcm_sample(data : Bytes, off : Int32, bytes_per_sample : Int32) : Float32
      is_float = (@track.pcm_flags & 0x01_u32) != 0
      is_be = (@track.pcm_flags & 0x02_u32) != 0
      if is_float
        fmt = is_be ? IO::ByteFormat::BigEndian : IO::ByteFormat::LittleEndian
        bytes_per_sample == 8 ? fmt.decode(Float64, data[off, 8]).to_f32 : fmt.decode(Float32, data[off, 4])
      else
        is_be ? decode_be_int(data, off, bytes_per_sample) : decode_le_int(data, off, bytes_per_sample)
      end
    end

    private def decode_le_int(data : Bytes, off : Int32, bytes_per_sample : Int32) : Float32
      le = IO::ByteFormat::LittleEndian
      case bytes_per_sample
      when 1 then data[off].to_i8!.to_f32 / 128.0_f32
      when 2 then le.decode(Int16, data[off, 2]).to_f32 / 32768.0_f32
      when 3
        raw = data[off].to_i32 | (data[off + 1].to_i32 << 8) | (data[off + 2].to_i32 << 16)
        raw -= 16_777_216 if (raw & 0x800000) != 0
        raw.to_f32 / 8_388_608.0_f32
      when 4 then (le.decode(Int32, data[off, 4]).to_f64 / 2_147_483_648.0).to_f32
      else        0.0_f32
      end
    end

    private def decode_be_int(data : Bytes, off : Int32, bytes_per_sample : Int32) : Float32
      be = IO::ByteFormat::BigEndian
      case bytes_per_sample
      when 1 then data[off].to_i8!.to_f32 / 128.0_f32
      when 2 then be.decode(Int16, data[off, 2]).to_f32 / 32768.0_f32
      when 3
        raw = (data[off].to_i32 << 16) | (data[off + 1].to_i32 << 8) | data[off + 2].to_i32
        raw -= 16_777_216 if (raw & 0x800000) != 0
        raw.to_f32 / 8_388_608.0_f32
      when 4 then (be.decode(Int32, data[off, 4]).to_f64 / 2_147_483_648.0).to_f32
      else        0.0_f32
      end
    end
  end
end

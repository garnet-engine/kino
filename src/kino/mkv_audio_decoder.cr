module Kino::Audio
  # Streaming audio decoder for Matroska / WebM (`.mkv`, `.mka`, `.webm`) containers.
  # Demuxes the first audio track via `Kino::MKV::Reader` and decodes Opus, Vorbis,
  # AAC, FLAC, MP3, or PCM samples to interleaved `Float32` PCM.
  class MKVAudioDecoder
    private enum Mode
      Opus
      Vorbis
      AAC
      FLAC
      MP3
      AC3
      DTS
      TrueHD
      WavPack
      RawPCM
    end

    # Virtual streaming IO feeding raw MKV audio packets (with optional header bytes)
    # to a streaming codec decoder (FLAC, MP3).
    private class PacketStreamIO < IO
      @reader : MKV::Reader
      @track_number : UInt64
      @buffer : IO::Memory
      @read_pos : Int32 = 0
      @eof : Bool = false

      def initialize(@reader : MKV::Reader, @track_number : UInt64, header : Bytes)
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
        pkt = @reader.read_packet(@track_number)
        unless pkt
          @eof = true
          return
        end
        @buffer.write(pkt.data)
      end
    end

    # Virtual streaming IO wrapping MKV packets into Ogg pages for Opus or Vorbis.
    private class OggPacketStreamIO < IO
      @reader : MKV::Reader
      @track_number : UInt64
      @buf : IO::Memory
      @read_pos : Int32 = 0
      @writer : Ogg::Writer
      @granule : Int64 = 0_i64
      @granule_step : Int64
      @eof : Bool = false

      def initialize(@reader : MKV::Reader, @track_number : UInt64, header_packets : Array(Bytes), @granule_step : Int64 = 960_i64)
        @buf = IO::Memory.new
        @writer = Ogg::Writer.new(@buf, 1_u32)
        header_packets.each_with_index do |hdr, idx|
          @writer.write_packet(hdr, 0_i64, bos: idx == 0, flush: true)
        end
      end

      def read(slice : Bytes) : Int32
        return 0 if slice.empty?
        while @read_pos >= @buf.size && !@eof
          @buf.clear
          @read_pos = 0
          pkt = @reader.read_packet(@track_number)
          unless pkt
            @eof = true
            break
          end
          @granule += @granule_step
          @writer.write_packet(pkt.data, @granule, flush: true)
        end
        avail = @buf.size - @read_pos
        return 0 if avail <= 0
        take = Math.min(avail, slice.size)
        slice[0, take].copy_from(@buf.to_slice[@read_pos, take])
        @read_pos += take
        take
      end

      def write(slice : Bytes) : Nil
        raise IO::Error.new("OggPacketStreamIO is read-only")
      end
    end

    getter sample_rate : Int32
    getter channels : Int32
    getter current_frame : Int64 = 0_i64

    alias SubDecoder = Opus::Decoder | Vorbis::Decoder | FLAC::Decoder | MP3::Decoder |
                       AC3::Decoder | DTS::Decoder | TrueHD::Decoder | WavPack::Decoder

    @reader : MKV::Reader
    @track : MKV::TrackInfo
    @mode : Mode
    @aac : AAC::FrameDecoder? = nil
    @sub_decoder : SubDecoder? = nil
    @pcm_buf : Slice(Float32) = Slice(Float32).empty
    @pcm_frames : Int32 = 0
    @pcm_cursor : Int32 = 0

    def initialize(io : IO, *, track_index : Int32 = 0)
      @reader = MKV::Reader.new(io)
      tracks = @reader.audio_tracks
      track = tracks[track_index]?
      raise Error.new("MKV stream contains no audio track at index #{track_index}") unless track
      @track = track
      audio = track.audio
      @sample_rate = audio ? audio.sample_rate : 48_000
      @channels = audio && audio.channels > 0 ? audio.channels : 2
      @mode = resolve_mode(track.codec_id)
      setup_codec!
    end

    def seek(frame : Int64) : Nil
      raise ArgumentError.new("MKV seek frame must be non-negative") if frame < 0
      seconds = frame.to_f64 / @sample_rate.to_f64
      @reader.seek(seconds)
      @pcm_frames = 0
      @pcm_cursor = 0
      @current_frame = frame

      case @mode
      when Mode::AAC
        @aac.try(&.reset)
      when Mode::Opus, Mode::Vorbis, Mode::FLAC, Mode::MP3, Mode::AC3, Mode::DTS, Mode::TrueHD, Mode::WavPack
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
          break unless decode_next_packet!
        end
        avail = @pcm_frames - @pcm_cursor
        take = Math.min(avail, requested - written)
        count = take * @channels
        buffer[written * @channels, count].copy_from(@pcm_buf[@pcm_cursor * @channels, count])
        @pcm_cursor += take
        @current_frame += take
        written += take
      end
      written
    end

    private def resolve_mode(codec_id : String) : Mode
      case codec_id
      when "A_OPUS"
        Mode::Opus
      when "A_VORBIS"
        Mode::Vorbis
      when "A_FLAC"
        Mode::FLAC
      when "A_MPEG/L3", "A_MPEG/L2", "A_MPEG/L1"
        Mode::MP3
      when "A_AC3", "A_EAC3"
        Mode::AC3
      when "A_DTS"
        Mode::DTS
      when "A_TRUEHD", "A_MLP"
        Mode::TrueHD
      when "A_WAVPACK4"
        Mode::WavPack
      when "A_PCM/INT/LIT", "A_PCM/INT/BIG", "A_PCM/FLOAT/IEEE"
        Mode::RawPCM
      else
        if codec_id == "A_AAC" || codec_id.starts_with?("A_AAC/")
          Mode::AAC
        else
          raise Error.new("Unsupported MKV audio codec: #{codec_id.inspect}")
        end
      end
    end

    private def setup_codec! : Nil
      case @mode
      in .opus?
        setup_opus!
      in .vorbis?
        setup_vorbis!
      in .aac?
        aac = @track.codec_private.empty? ? AAC::FrameDecoder.new(@sample_rate, @channels) : AAC::FrameDecoder.new(@track.codec_private)
        @aac = aac
        @sample_rate = aac.sample_rate
        @channels = aac.channels
        @pcm_buf = Slice(Float32).new(aac.frame_samples * @channels)
      in .flac?
        setup_flac!
      in .mp3?
        stream = PacketStreamIO.new(@reader, @track.track_number, Bytes.empty)
        dec = MP3::Decoder.new(stream)
        @sub_decoder = dec
        @sample_rate = dec.sample_rate
        @channels = dec.channels
      in .ac3?
        stream = PacketStreamIO.new(@reader, @track.track_number, Bytes.empty)
        dec = AC3::Decoder.new(stream, downmix_stereo: true)
        @sub_decoder = dec
        @sample_rate = dec.sample_rate
        @channels = dec.channels
      in .dts?
        stream = PacketStreamIO.new(@reader, @track.track_number, Bytes.empty)
        dec = DTS::Decoder.new(stream, downmix_stereo: true)
        @sub_decoder = dec
        @sample_rate = dec.sample_rate
        @channels = dec.channels
      in .true_hd?
        stream = PacketStreamIO.new(@reader, @track.track_number, Bytes.empty)
        dec = TrueHD::Decoder.new(stream)
        @sub_decoder = dec
        @sample_rate = dec.sample_rate
        @channels = dec.channels
      in .wav_pack?
        stream = PacketStreamIO.new(@reader, @track.track_number, Bytes.empty)
        dec = WavPack::Decoder.new(stream)
        @sub_decoder = dec
        @sample_rate = dec.sample_rate
        @channels = dec.channels
      in .raw_pcm?
        # @sample_rate and @channels already set from TrackInfo
      end
    end

    private def setup_opus! : Nil
      head = if @track.codec_private.size >= 8 && String.new(@track.codec_private[0, 8]) == "OpusHead"
               @track.codec_private
             else
               build_opus_head
             end
      headers = [head, MP4AudioDecoder.build_opus_tags]
      stream = OggPacketStreamIO.new(@reader, @track.track_number, headers, granule_step: 960_i64)
      dec = Opus::Decoder.new(stream)
      @sub_decoder = dec
      @sample_rate = dec.sample_rate
      @channels = dec.channels
    end

    private def build_opus_head : Bytes
      io = IO::Memory.new
      le = IO::ByteFormat::LittleEndian
      io.write("OpusHead".to_slice)
      io.write_byte(1_u8)
      io.write_byte(@channels.to_u8)
      pre_skip = ((@track.codec_delay * 48_000_u64) // 1_000_000_000_u64).to_u16
      io.write_bytes(pre_skip, le)
      io.write_bytes(@sample_rate.to_u32, le)
      io.write_bytes(0_i16, le)
      io.write_byte(0_u8)
      io.to_slice
    end

    private def setup_vorbis! : Nil
      headers = unpack_xiph_laced_headers(@track.codec_private)
      # Use a granule step larger than max Vorbis blocksize (8192) so Vorbis::Decoder
      # streams one packet per page without applying first-page granule trimming.
      stream = OggPacketStreamIO.new(@reader, @track.track_number, headers, granule_step: 16_384_i64)
      dec = Vorbis::Decoder.new(stream)
      @sub_decoder = dec
      @sample_rate = dec.sample_rate
      @channels = dec.channels
    end

    private def unpack_xiph_laced_headers(data : Bytes) : Array(Bytes)
      raise Error.new("MKV Vorbis track missing CodecPrivate headers") if data.size < 3
      count_minus_one = data[0].to_i32
      raise Error.new("Expected 3 Vorbis header packets in MKV CodecPrivate, got #{count_minus_one + 1}") unless count_minus_one == 2

      pos = 1
      lengths = Array(Int32).new(2, 0)
      2.times do |i|
        len = 0
        loop do
          raise Error.new("Truncated MKV Vorbis CodecPrivate lacing") if pos >= data.size
          b = data[pos].to_i32
          pos += 1
          len += b
          break if b < 255
        end
        lengths[i] = len
      end

      raise Error.new("Truncated MKV Vorbis CodecPrivate header payloads") if pos + lengths[0] + lengths[1] > data.size
      p0 = data[pos, lengths[0]]
      pos += lengths[0]
      p1 = data[pos, lengths[1]]
      pos += lengths[1]
      p2 = data[pos, data.size - pos]
      [p0, p1, p2]
    end

    private def setup_flac! : Nil
      priv = @track.codec_private
      header = if priv.size >= 4 && String.new(priv[0, 4]) == "fLaC"
                 priv
               else
                 io = IO::Memory.new
                 io.write("fLaC".to_slice)
                 io.write(priv)
                 io.to_slice
               end
      stream = PacketStreamIO.new(@reader, @track.track_number, header)
      dec = FLAC::Decoder.new(stream)
      @sub_decoder = dec
      @sample_rate = dec.sample_rate
      @channels = dec.channels
    end

    private def decode_next_packet! : Bool
      pkt = @reader.read_packet(@track.track_number)
      return false unless pkt

      case @mode
      when Mode::AAC
        aac = @aac
        return false unless aac
        @pcm_buf = aac.decode_frame(pkt.data, @pcm_buf)
        @sample_rate = aac.sample_rate
        @pcm_frames = aac.frame_samples
        @pcm_cursor = 0
        true
      when Mode::RawPCM
        decode_raw_pcm(pkt.data)
      else
        false
      end
    end

    private def decode_raw_pcm(data : Bytes) : Bool
      bps = @track.bit_depth || (@track.codec_id == "A_PCM/FLOAT/IEEE" ? 32 : 16)
      bytes_per_sample = Math.max(1, bps // 8)
      frame_bytes = @channels * bytes_per_sample
      frames = data.size // frame_bytes
      return false if frames <= 0

      need = frames * @channels
      @pcm_buf = Slice(Float32).new(need) if @pcm_buf.size < need
      big_endian = @track.codec_id == "A_PCM/INT/BIG"
      is_float = @track.codec_id == "A_PCM/FLOAT/IEEE"
      unsigned = !is_float && bps == 8

      out_idx = 0
      frames.times do |frame_idx|
        base = frame_idx * frame_bytes
        @channels.times do |channel|
          @pcm_buf[out_idx] = ::Kino::PCM.decode_sample(
            data,
            base + channel * bytes_per_sample,
            bytes_per_sample,
            big_endian: big_endian,
            float: is_float,
            unsigned: unsigned,
          )
          out_idx += 1
        end
      end
      @pcm_frames = frames
      @pcm_cursor = 0
      true
    end
  end
end

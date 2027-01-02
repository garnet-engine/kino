module Kino::Audio
  # Shared streaming IO adapter that pulls packets from a callback and exposes them as a byte stream.
  private class CallbackPacketStreamIO < IO
    @buffer : IO::Memory
    @read_pos : Int32 = 0
    @eof : Bool = false
    @next_packet : Proc(Bytes?)

    def initialize(header : Bytes, &block : -> Bytes?)
      @buffer = IO::Memory.new
      @buffer.write(header) unless header.empty?
      @next_packet = block
    end

    def read(slice : Bytes) : Int32
      return 0 if slice.empty?
      while @read_pos >= @buffer.size && !@eof
        @buffer.clear
        @read_pos = 0
        pkt = @next_packet.call
        unless pkt
          @eof = true
          break
        end
        @buffer.write(pkt) unless pkt.empty?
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
      raise IO::Error.new("CallbackPacketStreamIO is read-only")
    end
  end

  # Streaming audio decoder for Apple Core Audio Format (`.caf`) via `Kino::CAF::Demuxer`.
  # Supports LPCM (8/16/24/32-bit int, Float32/64, BE/LE), u-law, A-law, ALAC, AAC, FLAC, and Opus.
  class CAFAudioDecoder
    private enum Mode
      RawPCM
      ALAC
      AAC
      FLAC
      Opus
    end

    getter sample_rate : Int32
    getter channels : Int32
    getter current_frame : Int64 = 0_i64

    alias SubDecoder = FLAC::Decoder | Opus::Decoder

    @demuxer : CAF::Demuxer
    @mode : Mode
    @alac : ALAC::Decoder? = nil
    @aac : AAC::FrameDecoder? = nil
    @sub_decoder : SubDecoder? = nil
    @pcm_buf : Slice(Float32) = Slice(Float32).empty
    @pcm_frames : Int32 = 0
    @pcm_cursor : Int32 = 0

    def initialize(io : IO)
      @demuxer = CAF::Demuxer.new(io)
      desc = @demuxer.description
      @sample_rate = desc.sample_rate.round.to_i32
      @channels = desc.channels_per_frame.to_i32
      @mode = resolve_mode(desc.format_id)
      setup_codec!
    end

    def seek(frame : Int64) : Nil
      raise ArgumentError.new("CAF seek frame must be non-negative") if frame < 0
      @demuxer.seek_frame(frame)
      @pcm_frames = 0
      @pcm_cursor = 0
      @current_frame = frame
      case @mode
      when Mode::AAC
        @aac.try(&.reset)
      when Mode::FLAC, Mode::Opus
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

    private def resolve_mode(format_id : String) : Mode
      case format_id
      when CAF::FORMAT_LPCM, CAF::FORMAT_ULAW, CAF::FORMAT_ALAW
        Mode::RawPCM
      when CAF::FORMAT_ALAC
        Mode::ALAC
      when CAF::FORMAT_AAC
        Mode::AAC
      when CAF::FORMAT_FLAC
        Mode::FLAC
      when CAF::FORMAT_OPUS
        Mode::Opus
      else
        raise Error.new("Unsupported CAF audio format: #{format_id.inspect}")
      end
    end

    private def setup_codec! : Nil
      case @mode
      in .raw_pcm?
        # Ready to decode directly from CAF packets
      in .alac?
        dec = ALAC::Decoder.new(@demuxer.codec_config)
        @alac = dec
        @sample_rate = dec.sample_rate
        @channels = dec.channels
      in .aac?
        cookie = @demuxer.codec_config
        aac = cookie.empty? ? AAC::FrameDecoder.new(@sample_rate, @channels) : AAC::FrameDecoder.new(cookie)
        @aac = aac
        @sample_rate = aac.sample_rate
        @channels = aac.channels
        @pcm_buf = Slice(Float32).new(aac.frame_samples * @channels)
      in .flac?
        cookie = @demuxer.codec_config
        demuxer = @demuxer
        first_pkt : Bytes? = nil
        hdr = if cookie.size >= 4 && String.new(cookie[0, 4]) == "fLaC"
                cookie
              elsif !cookie.empty?
                io = IO::Memory.new
                io.write("fLaC".to_slice)
                io.write(cookie)
                io.to_slice
              else
                first_pkt = demuxer.next_packet.try(&.data)
                build_synthetic_flac_header(first_pkt)
              end
        header_buf = if fp = first_pkt
                       io = IO::Memory.new(hdr.size + fp.size)
                       io.write(hdr)
                       io.write(fp)
                       io.to_slice
                     else
                       hdr
                     end
        stream = CallbackPacketStreamIO.new(header_buf) { demuxer.next_packet.try(&.data) }
        dec = FLAC::Decoder.new(stream)
        @sub_decoder = dec
        @sample_rate = dec.sample_rate
        @channels = dec.channels
      in .opus?
        demuxer = @demuxer
        buf = IO::Memory.new
        ogg_writer = Ogg::Writer.new(buf, 1_u32)
        head = build_opus_head
        ogg_writer.write_packet(head, 0_i64, bos: true, flush: true)
        ogg_writer.write_packet(MP4AudioDecoder.build_opus_tags, 0_i64, flush: true)
        granule = 0_i64
        stream = CallbackPacketStreamIO.new(buf.to_slice.dup) do
          if pkt = demuxer.next_packet
            tmp = IO::Memory.new
            w = Ogg::Writer.new(tmp, 1_u32)
            granule += pkt.frames > 0 ? pkt.frames.to_i64 : 960_i64
            w.write_packet(pkt.data, granule, flush: true)
            tmp.to_slice
          end
        end
        dec = Opus::Decoder.new(stream)
        @sub_decoder = dec
        @sample_rate = dec.sample_rate
        @channels = dec.channels
      end
    end

    private def build_synthetic_flac_header(first_pkt : Bytes?) : Bytes
      bps = @demuxer.description.bits_per_channel.to_i32
      if bps <= 0 && (pkt = first_pkt) && pkt.size >= 4 && pkt[0] == 0xFF_u8 && (pkt[1] & 0xFC_u8) == 0xF8_u8
        bps = case (pkt[3] >> 1) & 0x07_u8
              when 1 then 8
              when 2 then 12
              when 4 then 16
              when 5 then 20
              when 6 then 24
              when 7 then 32
              else        16
              end
      end
      bps = 16 if bps <= 0

      io = IO::Memory.new(42)
      be = IO::ByteFormat::BigEndian
      io.write("fLaC".to_slice)
      # Last-metadata-block flag (0x80) | STREAMINFO (0), length = 34
      io.write_byte(0x80_u8)
      io.write_byte(0x00_u8)
      io.write_byte(0x00_u8)
      io.write_byte(34_u8)
      # min_block_size = 16, max_block_size = 65535
      io.write_bytes(16_u16, be)
      io.write_bytes(65535_u16, be)
      # min_frame_size = 0 (3 bytes), max_frame_size = 0 (3 bytes)
      6.times { io.write_byte(0_u8) }
      # 20-bit sample_rate | 3-bit (channels - 1) | 5-bit (bps - 1) | 36-bit total_samples
      sr = @sample_rate.to_u64 & 0xFFFFF_u64
      ch = (Math.max(1, @channels) - 1).to_u64 & 0x7_u64
      bp = (bps - 1).to_u64 & 0x1F_u64
      total = Math.max(0_i64, @demuxer.total_frames).to_u64 & 0xF_FFFF_FFFF_u64
      packed = (sr << 44) | (ch << 41) | (bp << 36) | total
      io.write_bytes(packed, be)
      # 16-byte MD5 signature (zeroed)
      16.times { io.write_byte(0_u8) }
      io.to_slice
    end

    private def build_opus_head : Bytes
      io = IO::Memory.new
      le = IO::ByteFormat::LittleEndian
      io.write("OpusHead".to_slice)
      io.write_byte(1_u8)
      io.write_byte(@channels.to_u8)
      io.write_bytes(312_u16, le)
      io.write_bytes(@sample_rate.to_u32, le)
      io.write_bytes(0_i16, le)
      io.write_byte(0_u8)
      io.to_slice
    end

    private def decode_next_packet! : Bool
      pkt = @demuxer.next_packet
      return false unless pkt

      case @mode
      when Mode::RawPCM
        decode_raw_pcm(pkt.data)
      when Mode::ALAC
        if dec = @alac
          @pcm_buf = dec.decode(pkt.data)
          @pcm_frames = @pcm_buf.size // @channels
          @pcm_cursor = 0
          true
        else
          false
        end
      when Mode::AAC
        if aac = @aac
          @pcm_buf = aac.decode_frame(pkt.data, @pcm_buf)
          @sample_rate = aac.sample_rate
          @pcm_frames = aac.frame_samples
          @pcm_cursor = 0
          true
        else
          false
        end
      else
        false
      end
    end

    private def decode_raw_pcm(data : Bytes) : Bool
      desc = @demuxer.description
      companding = case desc.format_id
                   when CAF::FORMAT_ULAW then "ulaw"
                   when CAF::FORMAT_ALAW then "alaw"
                   end
      bytes_per_sample = if companding
                           1
                         elsif desc.bits_per_channel > 0
                           Math.max(1, (desc.bits_per_channel // 8).to_i32)
                         elsif desc.bytes_per_packet > 0 && @channels > 0
                           Math.max(1, (desc.bytes_per_packet // @channels).to_i32)
                         else
                           2
                         end
      frame_bytes = @channels * bytes_per_sample
      frames = data.size // frame_bytes
      return false if frames <= 0

      big_endian = !desc.lpcm_little_endian?
      is_float = desc.lpcm_float?
      need = frames * @channels
      @pcm_buf = Slice(Float32).new(need) if @pcm_buf.size < need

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
            unsigned: false,
            companding: companding,
          )
          out_idx += 1
        end
      end
      @pcm_frames = frames
      @pcm_cursor = 0
      true
    end
  end

  # Streaming audio decoder for AVI (`.avi`) containers via `Kino::AVI::Demuxer`.
  class AVIAudioDecoder
    private enum Mode
      RawPCM
      MP3
      AAC
      AC3
      DTS
      TrueHD
      WavPack
    end

    getter sample_rate : Int32
    getter channels : Int32
    getter current_frame : Int64 = 0_i64

    alias SubDecoder = MP3::Decoder | AC3::Decoder | DTS::Decoder | TrueHD::Decoder | WavPack::Decoder

    @demuxer : AVI::Demuxer
    @track : AVI::Track
    @mode : Mode
    @aac : AAC::FrameDecoder? = nil
    @sub_decoder : SubDecoder? = nil
    @pcm_buf : Slice(Float32) = Slice(Float32).empty
    @pcm_frames : Int32 = 0
    @pcm_cursor : Int32 = 0

    def initialize(io : IO, *, track_index : Int32 = 0)
      @demuxer = AVI::Demuxer.new(io)
      tracks = @demuxer.audio_tracks
      track = tracks[track_index]?
      raise Error.new("AVI stream contains no audio track at index #{track_index}") unless track
      @track = track
      @sample_rate = track.sample_rate > 0 ? track.sample_rate.to_i32 : 48_000
      @channels = track.channels > 0 ? track.channels.to_i32 : 2
      @mode = resolve_mode(track)
      setup_codec!
    end

    def seek(frame : Int64) : Nil
      raise ArgumentError.new("AVI seek frame must be non-negative") if frame < 0
      seconds = frame.to_f64 / @sample_rate.to_f64
      @demuxer.seek(seconds, keyframe: false)
      @pcm_frames = 0
      @pcm_cursor = 0
      @current_frame = frame
      case @mode
      when Mode::AAC
        @aac.try(&.reset)
      when Mode::MP3, Mode::AC3, Mode::DTS, Mode::TrueHD, Mode::WavPack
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

    private def resolve_mode(track : AVI::Track) : Mode
      tag = track.audio.try(&.format_tag) || 0_u16
      case tag
      when AVI::WAVE_FORMAT_PCM, AVI::WAVE_FORMAT_IEEE_FLOAT, AVI::WAVE_FORMAT_ALAW, AVI::WAVE_FORMAT_MULAW
        Mode::RawPCM
      when AVI::WAVE_FORMAT_MP3, 0x0050_u16
        Mode::MP3
      when AVI::WAVE_FORMAT_AAC
        Mode::AAC
      when AVI::WAVE_FORMAT_AC3
        Mode::AC3
      when 0x2001_u16 # WAVE_FORMAT_DTS
        Mode::DTS
      when 0x5756_u16 # WAVE_FORMAT_WAVPACK
        Mode::WavPack
      else
        mode_from_codec(track)
      end
    end

    private def mode_from_codec(track : AVI::Track) : Mode
      case track.codec.downcase
      when "pcm", "pcm_float", "alaw", "mulaw" then Mode::RawPCM
      when "mp3"                               then Mode::MP3
      when "aac"                               then Mode::AAC
      when "ac3", "eac3"                       then Mode::AC3
      when "dts"                               then Mode::DTS
      when "truehd", "mlp"                     then Mode::TrueHD
      when "wavpack", "wvpk"                   then Mode::WavPack
      else
        raise Error.new("Unsupported AVI audio codec: #{track.codec.inspect}")
      end
    end

    private def next_track_packet : Bytes?
      target = @track.index
      while pkt = @demuxer.next_packet
        return pkt.data if pkt.track_index == target
      end
      nil
    end

    private def setup_codec! : Nil
      case @mode
      in .raw_pcm?
        # Ready
      in .aac?
        priv = @track.codec_private
        aac = priv.empty? ? AAC::FrameDecoder.new(@sample_rate, @channels) : AAC::FrameDecoder.new(priv)
        @aac = aac
        @sample_rate = aac.sample_rate
        @channels = aac.channels
        @pcm_buf = Slice(Float32).new(aac.frame_samples * @channels)
      in .mp3?
        stream = CallbackPacketStreamIO.new(Bytes.empty) { next_track_packet }
        dec = MP3::Decoder.new(stream)
        @sub_decoder = dec
        @sample_rate = dec.sample_rate
        @channels = dec.channels
      in .ac3?
        stream = CallbackPacketStreamIO.new(Bytes.empty) { next_track_packet }
        dec = AC3::Decoder.new(stream, downmix_stereo: true)
        @sub_decoder = dec
        @sample_rate = dec.sample_rate
        @channels = dec.channels
      in .dts?
        stream = CallbackPacketStreamIO.new(Bytes.empty) { next_track_packet }
        dec = DTS::Decoder.new(stream, downmix_stereo: true)
        @sub_decoder = dec
        @sample_rate = dec.sample_rate
        @channels = dec.channels
      in .true_hd?
        stream = CallbackPacketStreamIO.new(Bytes.empty) { next_track_packet }
        dec = TrueHD::Decoder.new(stream)
        @sub_decoder = dec
        @sample_rate = dec.sample_rate
        @channels = dec.channels
      in .wav_pack?
        stream = CallbackPacketStreamIO.new(Bytes.empty) { next_track_packet }
        dec = WavPack::Decoder.new(stream)
        @sub_decoder = dec
        @sample_rate = dec.sample_rate
        @channels = dec.channels
      end
    end

    private def decode_next_packet! : Bool
      data = next_track_packet
      return false unless data

      case @mode
      when Mode::AAC
        if aac = @aac
          @pcm_buf = aac.decode_frame(data, @pcm_buf)
          @sample_rate = aac.sample_rate
          @pcm_frames = aac.frame_samples
          @pcm_cursor = 0
          true
        else
          false
        end
      when Mode::RawPCM
        decode_raw_pcm(data)
      else
        false
      end
    end

    private def decode_raw_pcm(data : Bytes) : Bool
      audio = @track.audio
      tag = audio.try(&.format_tag) || AVI::WAVE_FORMAT_PCM
      bps = audio && audio.bits_per_sample > 0 ? audio.bits_per_sample.to_i32 : 16
      companding = case tag
                   when AVI::WAVE_FORMAT_MULAW then "ulaw"
                   when AVI::WAVE_FORMAT_ALAW  then "alaw"
                   end
      bytes_per_sample = companding ? 1 : Math.max(1, bps // 8)
      frame_bytes = @channels * bytes_per_sample
      frames = data.size // frame_bytes
      return false if frames <= 0

      is_float = tag == AVI::WAVE_FORMAT_IEEE_FLOAT
      unsigned = !is_float && !companding && bps == 8
      need = frames * @channels
      @pcm_buf = Slice(Float32).new(need) if @pcm_buf.size < need

      out_idx = 0
      frames.times do |frame_idx|
        base = frame_idx * frame_bytes
        @channels.times do |channel|
          @pcm_buf[out_idx] = ::Kino::PCM.decode_sample(
            data,
            base + channel * bytes_per_sample,
            bytes_per_sample,
            big_endian: false,
            float: is_float,
            unsigned: unsigned,
            companding: companding,
          )
          out_idx += 1
        end
      end
      @pcm_frames = frames
      @pcm_cursor = 0
      true
    end
  end

  # Streaming audio decoder for FLV (`.flv`) containers via `Kino::FLV::Demuxer`.
  class FLVAudioDecoder
    private enum Mode
      AAC
      MP3
      RawPCM
    end

    getter sample_rate : Int32
    getter channels : Int32
    getter current_frame : Int64 = 0_i64

    @demuxer : FLV::Demuxer
    @track : FLV::Track
    @mode : Mode
    @aac : AAC::FrameDecoder? = nil
    @mp3 : MP3::Decoder? = nil
    @pcm_buf : Slice(Float32) = Slice(Float32).empty
    @pcm_frames : Int32 = 0
    @pcm_cursor : Int32 = 0

    def initialize(io : IO)
      @demuxer = FLV::Demuxer.new(io)
      track = @demuxer.audio_track
      raise Error.new("FLV stream contains no audio track") unless track
      @track = track
      @sample_rate = track.sample_rate > 0 ? track.sample_rate : 44_100
      @channels = track.channels > 0 ? track.channels : 2
      @mode = resolve_mode(track.codec)
      setup_codec!
    end

    def seek(frame : Int64) : Nil
      raise ArgumentError.new("FLV seek frame must be non-negative") if frame < 0
      seconds = frame.to_f64 / @sample_rate.to_f64
      @demuxer.seek(seconds)
      @pcm_frames = 0
      @pcm_cursor = 0
      @current_frame = frame
      case @mode
      when Mode::AAC then @aac.try(&.reset)
      when Mode::MP3 then setup_codec!
      end
    end

    def read(buffer : Slice(Float32)) : Int32
      raise ArgumentError.new("Output buffer size must be a multiple of channels (#{@channels})") unless buffer.size % @channels == 0
      if mp3 = @mp3
        got = mp3.read(buffer)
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

    private def resolve_mode(codec : String) : Mode
      case codec
      when "aac"                            then Mode::AAC
      when "mp3"                            then Mode::MP3
      when "pcm", "pcm_le", "alaw", "mulaw" then Mode::RawPCM
      else
        raise Error.new("Unsupported FLV audio codec: #{codec.inspect}")
      end
    end

    private def next_audio_packet : Bytes?
      while pkt = @demuxer.next_packet
        return pkt.data if pkt.audio?
      end
      nil
    end

    private def setup_codec! : Nil
      case @mode
      in .aac?
        priv = @track.codec_private
        aac = priv.empty? ? AAC::FrameDecoder.new(@sample_rate, @channels) : AAC::FrameDecoder.new(priv)
        @aac = aac
        @sample_rate = aac.sample_rate
        @channels = aac.channels
        @pcm_buf = Slice(Float32).new(aac.frame_samples * @channels)
      in .mp3?
        stream = CallbackPacketStreamIO.new(Bytes.empty) { next_audio_packet }
        dec = MP3::Decoder.new(stream)
        @mp3 = dec
        @sample_rate = dec.sample_rate
        @channels = dec.channels
      in .raw_pcm?
        # Ready
      end
    end

    private def decode_next_packet! : Bool
      data = next_audio_packet
      return false unless data

      case @mode
      when Mode::AAC
        if aac = @aac
          @pcm_buf = aac.decode_frame(data, @pcm_buf)
          @sample_rate = aac.sample_rate
          @pcm_frames = aac.frame_samples
          @pcm_cursor = 0
          true
        else
          false
        end
      when Mode::RawPCM
        decode_raw_pcm(data)
      else
        false
      end
    end

    private def decode_raw_pcm(data : Bytes) : Bool
      companding = case @track.codec
                   when "mulaw" then "ulaw"
                   when "alaw"  then "alaw"
                   end
      bps = @track.sample_size > 0 ? @track.sample_size : 16
      bytes_per_sample = companding ? 1 : Math.max(1, bps // 8)
      frame_bytes = @channels * bytes_per_sample
      frames = data.size // frame_bytes
      return false if frames <= 0

      unsigned = !companding && bps == 8
      need = frames * @channels
      @pcm_buf = Slice(Float32).new(need) if @pcm_buf.size < need

      out_idx = 0
      frames.times do |frame_idx|
        base = frame_idx * frame_bytes
        @channels.times do |channel|
          @pcm_buf[out_idx] = ::Kino::PCM.decode_sample(
            data,
            base + channel * bytes_per_sample,
            bytes_per_sample,
            big_endian: false,
            float: false,
            unsigned: unsigned,
            companding: companding,
          )
          out_idx += 1
        end
      end
      @pcm_frames = frames
      @pcm_cursor = 0
      true
    end
  end

  # Streaming audio decoder for ASF / WMA / WMV (`.asf`, `.wma`, `.wmv`) containers via `Kino::ASF::Demuxer`.
  class ASFAudioDecoder
    private enum Mode
      RawPCM
      MP3
      AAC
      AC3
      DTS
    end

    getter sample_rate : Int32
    getter channels : Int32
    getter current_frame : Int64 = 0_i64

    alias SubDecoder = MP3::Decoder | AC3::Decoder | DTS::Decoder

    @demuxer : ASF::Demuxer
    @track : ASF::Track
    @mode : Mode
    @aac : AAC::FrameDecoder? = nil
    @sub_decoder : SubDecoder? = nil
    @pcm_buf : Slice(Float32) = Slice(Float32).empty
    @pcm_frames : Int32 = 0
    @pcm_cursor : Int32 = 0

    def initialize(io : IO, *, track_index : Int32 = 0)
      @demuxer = ASF::Demuxer.new(io)
      tracks = @demuxer.audio_tracks
      track = tracks[track_index]?
      raise Error.new("ASF stream contains no audio track at index #{track_index}") unless track
      @track = track
      @sample_rate = track.sample_rate > 0 ? track.sample_rate.to_i32 : 44_100
      @channels = track.channels > 0 ? track.channels.to_i32 : 2
      @mode = resolve_mode(track)
      setup_codec!
    end

    def seek(frame : Int64) : Nil
      raise ArgumentError.new("ASF seek frame must be non-negative") if frame < 0
      seconds = frame.to_f64 / @sample_rate.to_f64
      @demuxer.seek(seconds)
      @pcm_frames = 0
      @pcm_cursor = 0
      @current_frame = frame
      case @mode
      when Mode::AAC                       then @aac.try(&.reset)
      when Mode::MP3, Mode::AC3, Mode::DTS then setup_codec!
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

    private def resolve_mode(track : ASF::Track) : Mode
      case track.format_tag
      when 0x0001_u16, 0x0003_u16, 0x0006_u16, 0x0007_u16 then Mode::RawPCM
      when 0x0055_u16, 0x0050_u16                         then Mode::MP3
      when 0x00FF_u16                                     then Mode::AAC
      when 0x2000_u16                                     then Mode::AC3
      when 0x2001_u16                                     then Mode::DTS
      else
        raise Error.new("Unsupported ASF audio codec: #{track.codec.inspect}")
      end
    end

    private def next_track_packet : Bytes?
      target = @track.stream_number
      while pkt = @demuxer.next_packet
        return pkt.data if pkt.stream_number == target
      end
      nil
    end

    private def setup_codec! : Nil
      case @mode
      in .raw_pcm?
        # Ready
      in .aac?
        priv = @track.codec_private
        aac = priv.empty? ? AAC::FrameDecoder.new(@sample_rate, @channels) : AAC::FrameDecoder.new(priv)
        @aac = aac
        @sample_rate = aac.sample_rate
        @channels = aac.channels
        @pcm_buf = Slice(Float32).new(aac.frame_samples * @channels)
      in .mp3?
        stream = CallbackPacketStreamIO.new(Bytes.empty) { next_track_packet }
        dec = MP3::Decoder.new(stream)
        @sub_decoder = dec
        @sample_rate = dec.sample_rate
        @channels = dec.channels
      in .ac3?
        stream = CallbackPacketStreamIO.new(Bytes.empty) { next_track_packet }
        dec = AC3::Decoder.new(stream, downmix_stereo: true)
        @sub_decoder = dec
        @sample_rate = dec.sample_rate
        @channels = dec.channels
      in .dts?
        stream = CallbackPacketStreamIO.new(Bytes.empty) { next_track_packet }
        dec = DTS::Decoder.new(stream, downmix_stereo: true)
        @sub_decoder = dec
        @sample_rate = dec.sample_rate
        @channels = dec.channels
      end
    end

    private def decode_next_packet! : Bool
      data = next_track_packet
      return false unless data

      case @mode
      when Mode::AAC
        if aac = @aac
          @pcm_buf = aac.decode_frame(data, @pcm_buf)
          @sample_rate = aac.sample_rate
          @pcm_frames = aac.frame_samples
          @pcm_cursor = 0
          true
        else
          false
        end
      when Mode::RawPCM
        decode_raw_pcm(data)
      else
        false
      end
    end

    private def decode_raw_pcm(data : Bytes) : Bool
      bps = @track.bits_per_sample > 0 ? @track.bits_per_sample.to_i32 : 16
      companding = case @track.format_tag
                   when 0x0007_u16 then "ulaw"
                   when 0x0006_u16 then "alaw"
                   end
      bytes_per_sample = companding ? 1 : Math.max(1, bps // 8)
      frame_bytes = @channels * bytes_per_sample
      frames = data.size // frame_bytes
      return false if frames <= 0

      is_float = @track.format_tag == 0x0003_u16
      unsigned = !is_float && !companding && bps == 8
      need = frames * @channels
      @pcm_buf = Slice(Float32).new(need) if @pcm_buf.size < need

      out_idx = 0
      frames.times do |frame_idx|
        base = frame_idx * frame_bytes
        @channels.times do |channel|
          @pcm_buf[out_idx] = ::Kino::PCM.decode_sample(
            data,
            base + channel * bytes_per_sample,
            bytes_per_sample,
            big_endian: false,
            float: is_float,
            unsigned: unsigned,
            companding: companding,
          )
          out_idx += 1
        end
      end
      @pcm_frames = frames
      @pcm_cursor = 0
      true
    end
  end

  # Streaming audio decoder for MPEG-TS / M2TS (`.ts`, `.m2ts`) containers via `Kino::TS::Reader`.
  # Supports AAC (ADTS), MP3, AC-3, E-AC-3, DTS, and TrueHD/MLP audio tracks.
  class TSAudioDecoder
    private enum Mode
      AAC
      AACLATM
      MP3
      AC3
      DTS
      TrueHD
    end

    getter sample_rate : Int32 = 48_000
    getter channels : Int32 = 2
    getter current_frame : Int64 = 0_i64

    alias SubDecoder = AAC::ADTSDecoder | AAC::LATMDecoder | MP3::Decoder | AC3::Decoder | DTS::Decoder | TrueHD::Decoder

    @reader : TS::Reader
    @track : TS::Track
    @mode : Mode
    @sub_decoder : SubDecoder? = nil

    def initialize(io : IO, *, track_index : Int32 = 0)
      @reader = TS::Reader.new(io)
      tracks = @reader.audio_tracks
      track = tracks[track_index]?
      raise Error.new("MPEG-TS stream contains no audio track at index #{track_index}") unless track
      @track = track
      @mode = resolve_mode(track.codec)
      setup_codec!
    end

    def seek(frame : Int64) : Nil
      raise ArgumentError.new("MPEG-TS seek frame must be non-negative") if frame < 0
      seconds = frame.to_f64 / @sample_rate.to_f64
      @reader.seek(seconds)
      @current_frame = frame
      setup_codec!
    end

    def read(buffer : Slice(Float32)) : Int32
      raise ArgumentError.new("Output buffer size must be a multiple of channels (#{@channels})") unless buffer.size % @channels == 0
      sub = @sub_decoder
      return 0 unless sub
      got = sub.read(buffer)
      @current_frame += got
      got
    end

    private def resolve_mode(codec : String) : Mode
      case codec
      when "aac"           then Mode::AAC
      when "aac_latm"      then Mode::AACLATM
      when "mp3"           then Mode::MP3
      when "ac3", "eac3"   then Mode::AC3
      when "dts"           then Mode::DTS
      when "truehd", "mlp" then Mode::TrueHD
      else
        raise Error.new("Unsupported MPEG-TS audio codec: #{codec.inspect}")
      end
    end

    private def next_track_packet : Bytes?
      pid = @track.pid
      while pkt = @reader.read_packet
        return pkt.data if pkt.pid == pid
      end
      nil
    end

    private def setup_codec! : Nil
      stream = CallbackPacketStreamIO.new(Bytes.empty) { next_track_packet }
      dec : SubDecoder = case @mode
      in .aac?     then AAC::ADTSDecoder.new(stream)
      in .aaclatm? then AAC::LATMDecoder.new(stream)
      in .mp3?     then MP3::Decoder.new(stream)
      in .ac3?     then AC3::Decoder.new(stream, downmix_stereo: true)
      in .dts?     then DTS::Decoder.new(stream, downmix_stereo: true)
      in .true_hd? then TrueHD::Decoder.new(stream)
      end
      @sub_decoder = dec
      @sample_rate = dec.sample_rate
      @channels = dec.channels
    end
  end
end

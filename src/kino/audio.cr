module Kino::Audio
  class Error < Exception
  end

  enum Format
    WAV
    AIFF
    CAF
    FLAC
    MP3
    AC3
    EAC3
    DTS
    WavPack
    TrueHD
    OggVorbis
    OggOpus
    OggFLAC
    AAC
    MP4
    MOV
    MKV
    AVI
    FLV
    ASF
    TS
    MOD
    XM
    S3M
    IT
    MIDI
    VGM
    SPC
    NSF
    SID
  end

  # Raw interleaved `Float32` PCM audio buffer (samples in `[-1.0, 1.0]`).
  record PCM, samples : Slice(Float32), sample_rate : Int32, channels : Int32 do
    def frames : Int32
      @channels > 0 ? @samples.size // @channels : 0
    end
  end

  # Wraps an `IO` with a small sniffed byte prefix so format auto-detection works
  # seamlessly on both seekable streams (`File`, `IO::Memory`) and non-seekable
  # streams (`IO::Pipe`, sockets). Delegates seeking cleanly to the backing `IO`.
  private class PrefixedIO < IO
    @io : IO
    @prefix : Bytes
    @prefix_pos : Int32 = 0
    @base_pos : Int64?

    def initialize(@io : IO, @prefix : Bytes, @base_pos : Int64?)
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

    def pos : Int64
      base = @base_pos || raise IO::Error.new("Underlying IO is not seekable")
      if @prefix_pos < @prefix.size
        base + @prefix_pos.to_i64
      else
        @io.pos.to_i64
      end
    end

    def pos=(value : Int64 | Int32) : Int64
      @base_pos || raise IO::Error.new("Underlying IO is not seekable")
      @prefix_pos = @prefix.size
      @io.pos = value.to_i64
      value.to_i64
    end

    def seek(offset : Int, whence : IO::Seek = IO::Seek::Set) : Int64
      @base_pos || raise IO::Error.new("Underlying IO is not seekable")
      case whence
      when IO::Seek::Set
        @prefix_pos = @prefix.size
        @io.seek(offset, IO::Seek::Set)
      when IO::Seek::Current
        target = pos + offset.to_i64
        @prefix_pos = @prefix.size
        @io.seek(target, IO::Seek::Set)
      when IO::Seek::End
        @prefix_pos = @prefix.size
        @io.seek(offset, IO::Seek::End)
      end
      @io.pos.to_i64
    end
  end

  # Streaming Ogg-FLAC (Xiph Ogg FLAC 1.0) decoder wrapping `Kino::Ogg::Reader`
  # and feeding the embedded native FLAC stream to `Kino::FLAC::Decoder`.
  private class OggFLACDecoder
    private class PacketStreamIO < IO
      @reader : Ogg::Reader
      @buf : Bytes = Bytes.empty
      @pos : Int32 = 0
      @eof : Bool = false

      def initialize(@reader : Ogg::Reader, initial : Bytes)
        @buf = initial
      end

      def read(slice : Bytes) : Int32
        return 0 if slice.empty? || @eof
        while @pos >= @buf.size
          pkt = @reader.read_packet
          unless pkt
            @eof = true
            return 0
          end
          @buf = pkt.data
          @pos = 0
        end
        avail = @buf.size - @pos
        take = slice.size < avail ? slice.size : avail
        slice[0, take].copy_from(@buf[@pos, take])
        @pos += take
        take
      end

      def write(slice : Bytes) : Nil
        raise IO::Error.new("PacketStreamIO is read-only")
      end
    end

    getter sample_rate : Int32
    getter channels : Int32

    @io : IO
    @base_pos : Int64?
    @flac : FLAC::Decoder
    @header_bytes : Bytes

    def initialize(@io : IO)
      @base_pos = begin
        @io.pos.to_i64
      rescue IO::Error
        nil
      end
      @flac, @header_bytes = open_decoder!(@io)
      @sample_rate = @flac.sample_rate
      @channels = @flac.channels
    end

    def read(buffer : Slice(Float32)) : Int32
      @flac.read(buffer)
    end

    def seek(frame : Int64) : Nil
      base = @base_pos || raise Error.new("Underlying Ogg-FLAC IO is not seekable")
      @io.pos = base
      @flac, _ = open_decoder!(@io)
      return if frame <= 0

      skip_buf = Slice(Float32).new(2048 * @channels)
      remaining = frame
      while remaining > 0
        want = remaining < 2048 ? remaining.to_i32 : 2048
        got = @flac.read(skip_buf[0, want * @channels])
        break if got == 0
        remaining -= got
      end
    end

    private def open_decoder!(io : IO) : {FLAC::Decoder, Bytes}
      reader = Ogg::Reader.new(io)
      bos = reader.read_packet || raise Error.new("Empty Ogg-FLAC stream")
      data = bos.data
      unless data.size >= 51 && data[0] == 0x7F_u8 && String.new(data[1, 4]) == "FLAC" &&
             String.new(data[9, 4]) == "fLaC"
        raise Error.new("Invalid Ogg-FLAC identification packet")
      end
      native_prefix = data[9..]
      stream = PacketStreamIO.new(reader, native_prefix)
      {FLAC::Decoder.new(stream), native_prefix}
    end
  end

  # Unified streaming audio decoder operating on any Crystal `IO`.
  # Automatically detects WAV, AIFF/AIFF-C, Apple CAF, FLAC, MP3, Ogg Vorbis,
  # Ogg Opus, ADTS AAC, MP4/M4A, QuickTime MOV, and Matroska/WebM (MKV/MKA/WebM)
  # streams and decodes them directly to raw interleaved `Float32` PCM at the
  # requested target *sample_rate* and *channels*.
  class Decoder < Kino::Mixer::AudioSource
    alias CodecDecoder = WAV::Decoder | AIFF::Decoder | CAFAudioDecoder | FLAC::Decoder |
                         MP3::Decoder | AC3::Decoder | DTS::Decoder | WavPack::Decoder | TrueHD::Decoder |
                         Vorbis::Decoder | Opus::Decoder | OggFLACDecoder | AAC::ADTSDecoder |
                         MP4AudioDecoder | MKVAudioDecoder | AVIAudioDecoder | FLVAudioDecoder |
                         ASFAudioDecoder | TSAudioDecoder |
                         MOD::Decoder | XM::Decoder | S3M::Decoder | IT::Decoder | MIDI::Decoder |
                         VGM::Decoder | SPC::Decoder | NSF::Decoder | SID::Decoder

    alias CodecError = ALAC::Error | ::Kino::PCM::Error | WAV::Error | AIFF::Error | FLAC::Error | MP3::Error |
                       AC3::Error | DTS::Error | WavPack::Error | TrueHD::Error |
                       Ogg::Error | Vorbis::Error | Opus::Error | AAC::Error |
                       MP4::Error | MOV::Error | MKV::Error | AVI::Error | FLV::Error | ASF::Error | TS::Error |
                       MOD::Error | XM::Error | S3M::Error | IT::Error | MIDI::Error |
                       VGM::Error | SPC::Error | NSF::Error | SID::Error

    getter format : Format
    getter source_sample_rate : Int32
    getter source_channels : Int32
    getter sample_rate : Int32
    getter channels : Int32
    getter current_frame : Int64 = 0_i64

    @codec : CodecDecoder
    @src_chunk : Slice(Float32)
    @ch_buf : Slice(Float32)
    @ch_frames : Int32 = 0
    @ch_cursor : Int32 = 0

    # Linear resampler state (only active when @source_sample_rate != @sample_rate)
    # Fractional source position in units of 1 / output sample rate.
    # Integer increments make every seek agree with continuous playback.
    @resamp_phase = 0_i64
    @prev_frame : Slice(Float32)
    @curr_frame : Slice(Float32)
    @have_prev : Bool = false
    @src_eof : Bool = false
    @eof : Bool = false

    def eof? : Bool
      @eof
    end

    def initialize(io : IO, *, sample_rate : Int32? = nil, @channels : Int32 = 2, format : Format? = nil, track_index : Int32 = 0)
      raise ArgumentError.new("Target channels must be 1 or 2, got #{@channels}") unless @channels == 1 || @channels == 2
      if sr = sample_rate
        raise ArgumentError.new("Target sample_rate must be positive") unless sr > 0
      end

      @format, stream = detect_stream(io, format)
      @codec = build_codec(@format, stream, track_index: track_index)

      @source_sample_rate = @codec.sample_rate
      @source_channels = @codec.channels
      @sample_rate = sample_rate || @source_sample_rate

      @src_chunk = Slice(Float32).new(2048 * @source_channels)
      @ch_buf = Slice(Float32).new(2048 * @channels)
      @prev_frame = Slice(Float32).new(@channels, 0.0_f32)
      @curr_frame = Slice(Float32).new(@channels, 0.0_f32)
    end

    # Seeks to zero-based output PCM frame *frame* (requires a seekable `IO`).
    def seek(frame : Int64) : Nil
      raise ArgumentError.new("Seek frame must be non-negative") if frame < 0
      position = frame.to_i128 * @source_sample_rate
      src_frame = (position // @sample_rate).to_i64
      begin
        @codec.seek(src_frame)
      rescue ex : CodecError
        raise Error.new(ex.message)
      end
      @ch_frames = 0
      @ch_cursor = 0
      @resamp_phase = (position % @sample_rate).to_i64
      @have_prev = false
      @src_eof = false
      @eof = false
      @current_frame = frame
    end

    # Decodes up to `buffer.size // channels` raw interleaved `Float32` PCM frames
    # into *buffer* (values in `[-1.0, 1.0]`). Returns frames written (`0` at EOF).
    def read(buffer : Slice(Float32)) : Int32
      raise ArgumentError.new("Output buffer size must be a multiple of channels (#{@channels})") unless buffer.size % @channels == 0
      requested = buffer.size // @channels
      return 0 if requested == 0

      written = @source_sample_rate == @sample_rate ? read_direct(buffer, requested) : read_resampled(buffer, requested)
      @current_frame += written
      written
    end

    private def detect_stream(io : IO, explicit_format : Format?) : {Format, IO}
      return {explicit_format, io} if explicit_format

      base_pos = current_pos(io)
      probe = Bytes.new(1084)
      got = read_up_to(io, probe)
      prefix = probe[0, got]
      detected = sniff_format(prefix, io, base_pos)

      stream : IO = rewind_or_prefix(io, prefix, base_pos)
      {detected, stream}
    end

    private def rewind_or_prefix(io : IO, prefix : Bytes, base_pos : Int64?) : IO
      if base_pos
        begin
          io.pos = base_pos
          return io
        rescue IO::Error
        end
      end
      PrefixedIO.new(io, prefix, nil)
    end

    private def current_pos(io : IO) : Int64?
      io.pos.to_i64
    rescue IO::Error
      nil
    end

    private def build_codec(fmt : Format, stream : IO, *, track_index : Int32 = 0) : CodecDecoder
      case fmt
      in .wav?         then WAV::Decoder.new(stream)
      in .aiff?        then AIFF::Decoder.new(stream)
      in .caf?         then CAFAudioDecoder.new(stream)
      in .flac?        then FLAC::Decoder.new(stream)
      in .mp3?         then MP3::Decoder.new(stream)
      in .ac3?, .eac3? then AC3::Decoder.new(stream, downmix_stereo: true)
      in .dts?         then DTS::Decoder.new(stream, downmix_stereo: true)
      in .wav_pack?    then WavPack::Decoder.new(stream)
      in .true_hd?     then TrueHD::Decoder.new(stream)
      in .ogg_vorbis?  then Vorbis::Decoder.new(stream)
      in .ogg_opus?    then Opus::Decoder.new(stream)
      in .ogg_flac?    then OggFLACDecoder.new(stream)
      in .aac?         then AAC::ADTSDecoder.new(stream)
      in .mp4?, .mov?  then MP4AudioDecoder.new(stream, track_index: track_index)
      in .mkv?         then MKVAudioDecoder.new(stream, track_index: track_index)
      in .avi?         then AVIAudioDecoder.new(stream, track_index: track_index)
      in .flv?         then FLVAudioDecoder.new(stream)
      in .asf?         then ASFAudioDecoder.new(stream, track_index: track_index)
      in .ts?          then TSAudioDecoder.new(stream, track_index: track_index)
      in .mod?         then MOD::Decoder.new(stream)
      in .xm?          then XM::Decoder.new(stream)
      in .s3_m?        then S3M::Decoder.new(stream)
      in .it?          then IT::Decoder.new(stream)
      in .midi?        then MIDI::Decoder.new(stream)
      in .vgm?         then VGM::Decoder.new(stream)
      in .spc?         then SPC::Decoder.new(stream)
      in .nsf?         then NSF::Decoder.new(stream)
      in .sid?         then SID::Decoder.new(stream)
      end
    rescue ex : CodecError
      raise Error.new(ex.message)
    end

    private def read_direct(buffer : Slice(Float32), requested : Int32) : Int32
      written = 0
      while written < requested
        if @ch_cursor >= @ch_frames
          unless refill_channel_buffer!
            @eof = true
            break
          end
        end
        avail = @ch_frames - @ch_cursor
        take = Math.min(avail, requested - written)
        count = take * @channels
        buffer[written * @channels, count].copy_from(@ch_buf[@ch_cursor * @channels, count])
        @ch_cursor += take
        written += take
      end
      written
    end

    private def read_resampled(buffer : Slice(Float32), requested : Int32) : Int32
      unless @have_prev
        unless next_source_frame(@prev_frame)
          @eof = true
          return 0
        end
        @have_prev = true
        @src_eof = !next_source_frame(@curr_frame)
        @curr_frame.copy_from(@prev_frame) if @src_eof
      end

      written = 0
      while written < requested
        while @resamp_phase >= @sample_rate
          # The final sample still occupies one source-frame interval.
          # Keep it as both endpoints until that interval is exhausted.
          if @src_eof
            @eof = true
            return written
          end
          @resamp_phase -= @sample_rate
          @prev_frame.copy_from(@curr_frame)
          @src_eof = !next_source_frame(@curr_frame)
          @curr_frame.copy_from(@prev_frame) if @src_eof
        end

        frac = (@resamp_phase / @sample_rate).to_f32
        inv_frac = 1.0_f32 - frac
        off = written * @channels
        @channels.times do |channel|
          buffer[off + channel] = (@prev_frame[channel] * inv_frac + @curr_frame[channel] * frac).clamp(-1.0_f32, 1.0_f32)
        end
        written += 1
        @resamp_phase += @source_sample_rate
      end
      written
    end

    private def next_source_frame(dst : Slice(Float32)) : Bool
      if @ch_cursor >= @ch_frames
        return false unless refill_channel_buffer!
      end
      off = @ch_cursor * @channels
      @channels.times { |channel| dst[channel] = @ch_buf[off + channel] }
      @ch_cursor += 1
      true
    end

    private def refill_channel_buffer! : Bool
      frames = begin
        @codec.read(@src_chunk)
      rescue ex : CodecError
        raise Error.new(ex.message)
      end
      return false if frames <= 0

      convert_channels(frames)
      @ch_frames = frames
      @ch_cursor = 0
      true
    end

    private def convert_channels(frames : Int32) : Nil
      if @source_channels == @channels
        @ch_buf[0, frames * @channels].copy_from(@src_chunk[0, frames * @channels])
      elsif @source_channels == 1 && @channels == 2
        frames.times do |frame_idx|
          sample = @src_chunk[frame_idx]
          @ch_buf[frame_idx * 2] = sample
          @ch_buf[frame_idx * 2 + 1] = sample
        end
      elsif @source_channels >= 2 && @channels == 1
        frames.times do |frame_idx|
          sum = 0.0_f32
          @source_channels.times { |channel| sum += @src_chunk[frame_idx * @source_channels + channel] }
          @ch_buf[frame_idx] = (sum / @source_channels.to_f32).clamp(-1.0_f32, 1.0_f32)
        end
      else
        # Standard ITU-R BS.775 surround -> stereo downmix (SMPTE channel order).
        k = 0.70710678_f32
        case @source_channels
        when 3 # L, R, C
          norm = 1.0_f32 / (1.0_f32 + k)
          frames.times do |frame_idx|
            base = frame_idx * 3
            l = @src_chunk[base]
            r = @src_chunk[base + 1]
            c = @src_chunk[base + 2]
            @ch_buf[frame_idx * 2] = ((l + k * c) * norm).clamp(-1.0_f32, 1.0_f32)
            @ch_buf[frame_idx * 2 + 1] = ((r + k * c) * norm).clamp(-1.0_f32, 1.0_f32)
          end
        when 4 # L, R, Ls, Rs
          norm = 1.0_f32 / (1.0_f32 + k)
          frames.times do |frame_idx|
            base = frame_idx * 4
            l = @src_chunk[base]
            r = @src_chunk[base + 1]
            ls = @src_chunk[base + 2]
            rs = @src_chunk[base + 3]
            @ch_buf[frame_idx * 2] = ((l + k * ls) * norm).clamp(-1.0_f32, 1.0_f32)
            @ch_buf[frame_idx * 2 + 1] = ((r + k * rs) * norm).clamp(-1.0_f32, 1.0_f32)
          end
        when 5 # L, R, C, Ls, Rs
          norm = 1.0_f32 / (1.0_f32 + 2.0_f32 * k)
          frames.times do |frame_idx|
            base = frame_idx * 5
            l = @src_chunk[base]
            r = @src_chunk[base + 1]
            c = @src_chunk[base + 2]
            ls = @src_chunk[base + 3]
            rs = @src_chunk[base + 4]
            @ch_buf[frame_idx * 2] = ((l + k * c + k * ls) * norm).clamp(-1.0_f32, 1.0_f32)
            @ch_buf[frame_idx * 2 + 1] = ((r + k * c + k * rs) * norm).clamp(-1.0_f32, 1.0_f32)
          end
        when 6 # 5.1: L, R, C, LFE, Ls, Rs
          norm = 1.0_f32 / (1.0_f32 + 2.0_f32 * k)
          frames.times do |frame_idx|
            base = frame_idx * 6
            l = @src_chunk[base]
            r = @src_chunk[base + 1]
            c = @src_chunk[base + 2]
            ls = @src_chunk[base + 4]
            rs = @src_chunk[base + 5]
            @ch_buf[frame_idx * 2] = ((l + k * c + k * ls) * norm).clamp(-1.0_f32, 1.0_f32)
            @ch_buf[frame_idx * 2 + 1] = ((r + k * c + k * rs) * norm).clamp(-1.0_f32, 1.0_f32)
          end
        when 8 # 7.1: L, R, C, LFE, Ls, Rs, Lrs, Rrs
          norm = 1.0_f32 / (1.0_f32 + 3.0_f32 * k)
          frames.times do |frame_idx|
            base = frame_idx * 8
            l = @src_chunk[base]
            r = @src_chunk[base + 1]
            c = @src_chunk[base + 2]
            ls = @src_chunk[base + 4]
            rs = @src_chunk[base + 5]
            lrs = @src_chunk[base + 6]
            rrs = @src_chunk[base + 7]
            @ch_buf[frame_idx * 2] = ((l + k * c + k * ls + k * lrs) * norm).clamp(-1.0_f32, 1.0_f32)
            @ch_buf[frame_idx * 2 + 1] = ((r + k * c + k * rs + k * rrs) * norm).clamp(-1.0_f32, 1.0_f32)
          end
        else
          # Generic multichannel fallback: L/R + center + remaining channels split L/R
          norm = 1.0_f32 / (1.0_f32 + 2.0_f32 * k)
          frames.times do |frame_idx|
            base = frame_idx * @source_channels
            l = @src_chunk[base]
            r = @src_chunk[base + 1]
            c = @src_chunk[base + 2]
            extra_l = 0.0_f32
            extra_r = 0.0_f32
            i = 4
            while i < @source_channels
              if i.even?
                extra_l += @src_chunk[base + i]
              else
                extra_r += @src_chunk[base + i]
              end
              i += 1
            end
            @ch_buf[frame_idx * 2] = ((l + k * c + k * extra_l) * norm).clamp(-1.0_f32, 1.0_f32)
            @ch_buf[frame_idx * 2 + 1] = ((r + k * c + k * extra_r) * norm).clamp(-1.0_f32, 1.0_f32)
          end
        end
      end
    end

    private def sniff_format(header : Bytes, io : IO, base_pos : Int64?) : Format
      if fmt = sniff_container_magic(header)
        return fmt
      end
      return sniff_ogg_codec(header) if ogg_magic?(header)
      return sniff_after_id3(header, io, base_pos) if id3_magic?(header)
      if fmt = sniff_tracker_or_retro_magic(header)
        return fmt
      end
      return sniff_ac3_or_eac3(header) if ac3_sync?(header)
      return Format::DTS if dts_sync?(header)
      return Format::TrueHD if truehd_sync?(header)
      return Format::TS if mpeg_ts_magic?(header)
      return sniff_mpeg_sync(header[1]) if mpeg_sync?(header)
      raise Error.new("Unrecognized audio stream format")
    end

    private def sniff_container_magic(header : Bytes) : Format?
      return if header.size < 4
      return Format::MKV if ebml_magic?(header)
      return Format::ASF if asf_magic?(header)
      return Format::FLV if flv_magic?(header)
      sniff_fourcc(header)
    end

    private def sniff_fourcc(header : Bytes) : Format?
      case String.new(header[0, 4])
      when "caff" then Format::CAF
      when "fLaC" then Format::FLAC
      when "wvpk" then Format::WavPack
      when "RIFF"
        return Format::WAV if riff_wave?(header)
        return Format::AVI if riff_avi?(header)
        nil
      when "RF64" then riff_wave?(header) ? Format::WAV : nil
      when "FORM" then form_aiff?(header) ? Format::AIFF : nil
      else             sniff_isobmff_magic(header)
      end
    end

    private def sniff_tracker_or_retro_magic(header : Bytes) : Format?
      return if header.size < 4
      magic4 = String.new(header[0, 4])
      case magic4
      when "IMPM"         then return Format::IT
      when "MThd"         then return Format::MIDI
      when "Vgm "         then return Format::VGM
      when "PSID", "RSID" then return Format::SID
      when "NSFE"         then return Format::NSF
      end
      return Format::NSF if header.size >= 5 && magic4 == "NESM" && header[4] == 0x1A_u8
      sniff_module_magic(header)
    end

    private def sniff_module_magic(header : Bytes) : Format?
      return Format::XM if header.size >= 17 && String.new(header[0, 17]) == "Extended Module: "
      return Format::SPC if header.size >= 27 && String.new(header[0, 27]) == "SNES-SPC700 Sound File Data"
      return Format::S3M if header.size >= 48 && String.new(header[44, 4]) == "SCRM"
      return Format::VGM if gzip_magic?(header)
      return Format::MOD if mod_magic?(header)
      nil
    end

    private def asf_magic?(header : Bytes) : Bool
      header.size >= 16 && ASF::GUID.from_slice(header[0, 16]) == ASF::GUID::HEADER_OBJECT
    end

    private def flv_magic?(header : Bytes) : Bool
      header.size >= 9 && header[0] == 0x46_u8 && header[1] == 0x4C_u8 && header[2] == 0x56_u8 && header[3] == 0x01_u8
    end

    private def riff_avi?(header : Bytes) : Bool
      header.size >= 12 && String.new(header[8, 4]) == "AVI "
    end

    private def mpeg_ts_magic?(header : Bytes) : Bool
      (header.size >= 189 && header[0] == 0x47_u8 && header[188] == 0x47_u8) ||
        (header.size >= 197 && header[4] == 0x47_u8 && header[196] == 0x47_u8)
    end

    private def gzip_magic?(header : Bytes) : Bool
      header.size >= 10 && header[0] == 0x1F_u8 && header[1] == 0x8B_u8
    end

    private def mod_magic?(header : Bytes) : Bool
      return false if header.size < 1084
      tag = String.new(header[1080, 4])
      return true if {"M.K.", "M!K!", "4CHN", "FLT4", "6CHN", "8CHN", "FLT8", "CD81", "2CHN", "5CHN", "7CHN", "9CHN", "TDZ1", "TDZ2", "TDZ3"}.includes?(tag)
      tag.size == 4 && tag[0].ascii_number? && tag[1].ascii_number? && tag[2] == 'C' && tag[3] == 'H'
    end

    private def sniff_ac3_or_eac3(header : Bytes) : Format
      if header.size >= 6
        bsid = (header[5] >> 3) & 0x1F_u8
        return Format::EAC3 if bsid > 10_u8
      end
      Format::AC3
    end

    private def dts_sync?(header : Bytes) : Bool
      return false if header.size < 4
      sync = IO::ByteFormat::BigEndian.decode(UInt32, header[0, 4])
      {0x7FFE8001_u32, 0xFE7F0180_u32, 0x1FFFE800_u32, 0xFF1F00E8_u32}.includes?(sync)
    end

    private def truehd_sync?(header : Bytes) : Bool
      return false if header.size < 8
      header[4] == 0xF8_u8 && header[5] == 0x72_u8 && header[6] == 0x6F_u8 &&
        (header[7] == 0xBA_u8 || header[7] == 0xBB_u8)
    end

    private def sniff_isobmff_magic(header : Bytes) : Format?
      return Format::MOV if MOV.detect?(header)
      Format::MP4 if mp4_ftyp?(header)
    end

    private def ebml_magic?(header : Bytes) : Bool
      header[0] == 0x1A_u8 && header[1] == 0x45_u8 && header[2] == 0xDF_u8 && header[3] == 0xA3_u8
    end

    private def ogg_magic?(header : Bytes) : Bool
      header.size >= 4 && String.new(header[0, 4]) == "OggS"
    end

    private def id3_magic?(header : Bytes) : Bool
      header.size >= 10 && String.new(header[0, 3]) == "ID3"
    end

    private def ac3_sync?(header : Bytes) : Bool
      header.size >= 2 && header[0] == 0x0B_u8 && header[1] == 0x77_u8
    end

    private def mpeg_sync?(header : Bytes) : Bool
      header.size >= 2 && header[0] == 0xFF_u8 && (header[1] & 0xE0_u8) == 0xE0_u8
    end

    private def riff_wave?(header : Bytes) : Bool
      header.size >= 12 && String.new(header[8, 4]) == "WAVE"
    end

    private def form_aiff?(header : Bytes) : Bool
      header.size >= 12 && {"AIFF", "AIFC"}.includes?(String.new(header[8, 4]))
    end

    private def mp4_ftyp?(header : Bytes) : Bool
      header.size >= 8 && String.new(header[4, 4]) == "ftyp"
    end

    private def sniff_ogg_codec(header : Bytes) : Format
      if header.size >= 27
        num_segments = header[26].to_i
        payload_off = 27 + num_segments
        if payload_off + 8 <= header.size && String.new(header[payload_off, 8]) == "OpusHead"
          return Format::OggOpus
        elsif payload_off + 7 <= header.size && header[payload_off] == 0x01_u8 &&
              String.new(header[payload_off + 1, 6]) == "vorbis"
          return Format::OggVorbis
        elsif payload_off + 5 <= header.size && header[payload_off] == 0x7F_u8 &&
              String.new(header[payload_off + 1, 4]) == "FLAC"
          return Format::OggFLAC
        end
      end
      raise Error.new("Unsupported Ogg audio codec (expected Vorbis, Opus, or FLAC)")
    end

    private def sniff_after_id3(header : Bytes, io : IO, base_pos : Int64?) : Format
      tag_size = ((header[6].to_i & 0x7F) << 21) | ((header[7].to_i & 0x7F) << 14) |
                 ((header[8].to_i & 0x7F) << 7) | (header[9].to_i & 0x7F)
      sync_off = 10 + tag_size
      if sync_off + 2 <= header.size && header[sync_off] == 0xFF_u8 && (header[sync_off + 1] & 0xE0_u8) == 0xE0_u8
        return sniff_mpeg_sync(header[sync_off + 1])
      end
      if base_pos
        begin
          io.pos = base_pos + sync_off.to_i64
          sync = Bytes.new(2)
          if read_up_to(io, sync) == 2 && sync[0] == 0xFF_u8 && (sync[1] & 0xE0_u8) == 0xE0_u8
            return sniff_mpeg_sync(sync[1])
          end
        rescue IO::Error
        end
      end
      Format::MP3
    end

    private def sniff_mpeg_sync(second_byte : UInt8) : Format
      layer = (second_byte >> 1) & 0x03_u8
      layer == 0_u8 ? Format::AAC : Format::MP3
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
  end

  # Decodes any supported audio `IO` stream to raw interleaved `Float32` PCM
  # at *sample_rate* and *channels*.
  def self.decode(io : IO, *, sample_rate : Int32? = nil, channels : Int32 = 2,
                  max_frames : Int32? = nil, format : Format? = nil) : PCM
    dec = Decoder.new(io, sample_rate: sample_rate, channels: channels, format: format)
    samples = [] of Float32
    chunk = Slice(Float32).new(4096 * dec.channels)
    total = 0_i64
    while (frames = dec.read(chunk)) > 0
      total += frames
      if (limit = max_frames) && total > limit
        raise Error.new("Decoded audio exceeds max_frames limit (#{total} > #{limit})")
      end
      samples.concat(chunk[0, frames * dec.channels])
    end
    raise Error.new("Decoded audio stream is empty") if samples.empty?
    out_slice = Slice(Float32).new(samples.size)
    out_slice.copy_from(samples.to_unsafe, samples.size)
    PCM.new(out_slice, dec.sample_rate, dec.channels)
  end

  def self.decode(bytes : Bytes, *, sample_rate : Int32? = nil, channels : Int32 = 2,
                  max_frames : Int32? = nil, format : Format? = nil) : PCM
    decode(IO::Memory.new(bytes, false),
      sample_rate: sample_rate, channels: channels, max_frames: max_frames, format: format)
  end

  # Encodes raw interleaved `Float32` PCM samples to *io* in the chosen *format*.
  def self.encode(format : Format, io : IO, samples : Slice(Float32), *,
                  sample_rate : Int32 = 48_000, channels : Int32 = 2,
                  bitrate : Int32 = 192_000, bits_per_sample : Int32 = 16) : Nil
    case format
    in .wav?
      fmt = case bits_per_sample
            when 24 then WAV::SampleFormat::PCM24
            when 32 then WAV::SampleFormat::Float32
            when 64 then WAV::SampleFormat::Float64
            else         WAV::SampleFormat::PCM16
            end
      WAV.encode(io, samples, sample_rate: sample_rate, channels: channels, format: fmt)
    in .aiff?
      fmt = bits_per_sample == 24 ? AIFF::SampleFormat::PCM24 : (bits_per_sample == 32 ? AIFF::SampleFormat::Float32 : AIFF::SampleFormat::PCM16)
      AIFF.encode(io, samples, sample_rate: sample_rate, channels: channels, format: fmt)
    in .caf?
      fmt = bits_per_sample == 24 ? CAF::SampleFormat::PCM24 : (bits_per_sample == 32 ? CAF::SampleFormat::Float32 : CAF::SampleFormat::PCM16)
      CAF.encode(io, samples, sample_rate: sample_rate, channels: channels, format: fmt)
    in .flac?
      FLAC.encode(io, samples, sample_rate: sample_rate, channels: channels, bits_per_sample: bits_per_sample)
    in .mp3?
      MP3.encode(io, samples, sample_rate: sample_rate, channels: channels, bitrate: bitrate)
    in .ac3?
      AC3.encode(io, samples, sample_rate: sample_rate, channels: channels, bitrate: bitrate)
    in .dts?
      DTS.encode(io, samples, sample_rate: sample_rate, channels: channels, bitrate: bitrate)
    in .wav_pack?
      WavPack.encode(io, samples, sample_rate: sample_rate, channels: channels, bits_per_sample: bits_per_sample)
    in .true_hd?
      TrueHD.encode(io, samples, sample_rate: sample_rate, channels: channels, bits_per_sample: bits_per_sample)
    in .asf?
      encode_asf(io, samples, sample_rate, channels, bitrate)
    in .eac3?, .avi?, .flv?, .ts?,
       .mod?, .xm?, .s3_m?, .it?, .midi?, .vgm?, .spc?, .nsf?, .sid?
      raise Error.new("#{format} encoding is not supported")
    in .ogg_vorbis?
      Vorbis.encode(io, samples, sample_rate: sample_rate, channels: channels)
    in .ogg_opus?
      Opus.encode(io, samples, sample_rate: sample_rate, channels: channels, bitrate: bitrate)
    in .ogg_flac?
      encode_ogg_flac(io, samples, sample_rate, channels, bits_per_sample)
    in .aac?
      AAC.encode_adts(io, samples, sample_rate, channels, bitrate)
    in .mp4?
      encode_m4a(io, samples, sample_rate, channels, bitrate)
    in .mov?
      encode_mov(io, samples, sample_rate, channels, bitrate)
    in .mkv?
      encode_mkv(io, samples, sample_rate, channels, bitrate)
    end
  end

  def self.encode(format : Format, samples : Slice(Float32), *,
                  sample_rate : Int32 = 48_000, channels : Int32 = 2,
                  bitrate : Int32 = 192_000, bits_per_sample : Int32 = 16) : Bytes
    io = IO::Memory.new
    encode(format, io, samples, sample_rate: sample_rate, channels: channels,
      bitrate: bitrate, bits_per_sample: bits_per_sample)
    io.to_slice
  end

  private def self.encode_ogg_flac(io : IO, samples : Slice(Float32), sample_rate : Int32, channels : Int32, bits_per_sample : Int32) : Nil
    mem = IO::Memory.new
    block_size = FLAC::Encoder::DEFAULT_BLOCK_SIZE
    enc = FLAC::Encoder.new(mem, sample_rate: sample_rate, channels: channels, bits_per_sample: bits_per_sample, block_size: block_size)
    frame_ranges = [] of {Int32, Int32, Int64}

    total_frames = samples.size // channels
    pos_frame = 0
    while pos_frame < total_frames
      take = Math.min(block_size, total_frames - pos_frame)
      before = mem.pos.to_i32
      enc.write_interleaved(samples[pos_frame * channels, take * channels])
      pos_frame += take
      enc.finish if pos_frame >= total_frames
      after = mem.pos.to_i32
      if after > before
        frame_ranges << {before, after - before, pos_frame.to_i64}
      end
    end
    enc.finish unless enc.finished?

    native = mem.to_slice
    raise Error.new("FLAC encoder produced invalid stream") if native.size < 42

    # Build Ogg-FLAC 1.0 BOS packet: 0x7F "FLAC" 1 0 0 1 + "fLaC" + STREAMINFO (is_last=0)
    bos = Bytes.new(9 + 42)
    bos[0] = 0x7F_u8
    bos[1, 4].copy_from("FLAC".to_slice)
    bos[5] = 1_u8
    bos[6] = 0_u8
    bos[7] = 0_u8
    bos[8] = 1_u8 # 1 additional header packet (VORBIS_COMMENT)
    bos[9, 42].copy_from(native[0, 42])
    bos[13] &= 0x7F_u8 # clear is_last on STREAMINFO

    # Build minimal VORBIS_COMMENT packet (is_last=1, type=4, len=12, vendor="kino", 0 comments)
    vc = Bytes[
      0x84_u8, 0x00_u8, 0x00_u8, 0x0C_u8,
      0x04_u8, 0x00_u8, 0x00_u8, 0x00_u8,
      'k'.ord.to_u8, 'i'.ord.to_u8, 'n'.ord.to_u8, 'o'.ord.to_u8,
      0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8,
    ]

    writer = Ogg::Writer.new(io)
    writer.write_packet(bos, 0_i64, bos: true, flush: true)
    writer.write_packet(vc, 0_i64, flush: true)
    frame_ranges.each_with_index do |(off, len, granule), idx|
      writer.write_packet(native[off, len], granule, eos: idx == frame_ranges.size - 1, flush: true)
    end
  end

  private def self.encode_m4a(io : IO, samples : Slice(Float32), sample_rate : Int32, channels : Int32, bitrate : Int32) : Nil
    enc = AAC::Encoder.new(sample_rate: sample_rate, channels: channels, bitrate: bitrate)
    frames = enc.encode_interleaved(samples)
    frames.concat(enc.flush)
    config = MP4::AudioTrackConfig.new(sample_rate, channels, enc.audio_specific_config, bitrate.to_u32)
    MP4.write_audio(io, frames, config)
  end

  private def self.encode_mov(io : IO, samples : Slice(Float32), sample_rate : Int32, channels : Int32, bitrate : Int32) : Nil
    enc = AAC::Encoder.new(sample_rate: sample_rate, channels: channels, bitrate: bitrate)
    frames = enc.encode_interleaved(samples)
    frames.concat(enc.flush)
    config = MOV::AudioTrackConfig.new(
      codec: MOV::AudioCodec::AAC,
      sample_rate: sample_rate,
      channels: channels,
      codec_config: enc.audio_specific_config,
      bitrate: bitrate.to_u32,
    )
    writer = MOV::Writer.new(io, audio_config: config)
    frames.each { |frame| writer.write_audio_sample(frame, AAC::FrameDecoder::FRAME_SAMPLES.to_u32) }
    writer.finish
  end

  private def self.encode_mkv(io : IO, samples : Slice(Float32), sample_rate : Int32, channels : Int32, bitrate : Int32) : Nil
    enc = AAC::Encoder.new(sample_rate: sample_rate, channels: channels, bitrate: bitrate)
    frames = enc.encode_interleaved(samples)
    frames.concat(enc.flush)
    writer = MKV::Writer.new(io, doc_type: "matroska")
    track_num = writer.add_audio_track(
      codec_id: "A_AAC",
      sampling_frequency: sample_rate.to_f64,
      channels: channels,
      codec_private: enc.audio_specific_config,
    )
    frame_ns = (AAC::FrameDecoder::FRAME_SAMPLES.to_i64 * 1_000_000_000_i64) // sample_rate.to_i64
    frames.each_with_index do |frame, idx|
      writer.write_packet(track_num, frame, pts_ns: idx.to_i64 * frame_ns, keyframe: true, duration_ns: frame_ns)
    end
    writer.finish
  end

  private def self.encode_asf(io : IO, samples : Slice(Float32), sample_rate : Int32, channels : Int32, bitrate : Int32) : Nil
    enc = AAC::Encoder.new(sample_rate: sample_rate, channels: channels, bitrate: bitrate)
    frames = enc.encode_interleaved(samples)
    frames.concat(enc.flush)
    ASF::Writer.open(io) do |writer|
      stream_num = writer.add_audio_track(
        format_tag: 0x00FF_u16,
        channels: channels,
        sample_rate: sample_rate,
        avg_bytes_per_sec: bitrate // 8,
        block_align: 1,
        bits_per_sample: 16,
        codec_private: enc.audio_specific_config,
      )
      frames.each_with_index do |frame, idx|
        pts_ms = (idx.to_i64 * AAC::FrameDecoder::FRAME_SAMPLES * 1000_i64) // sample_rate.to_i64
        writer.write_packet(stream_num, frame, pts_ms: pts_ms, keyframe: true)
      end
    end
  end
end

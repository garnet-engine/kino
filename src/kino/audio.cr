module Kino::Audio
  class Error < Exception
  end

  enum Format
    WAV
    AIFF
    CAF
    FLAC
    MP3
    OggVorbis
    OggOpus
    AAC
    MP4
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

  # Unified streaming audio decoder operating on any Crystal `IO`.
  # Automatically detects WAV, AIFF/AIFF-C, Apple CAF, FLAC, MP3, Ogg Vorbis,
  # Ogg Opus, ADTS AAC, and MP4/M4A streams and decodes them directly to raw
  # interleaved `Float32` PCM at the requested target *sample_rate* and *channels*.
  class Decoder
    alias CodecDecoder = WAV::Decoder | AIFF::Decoder | CAF::Decoder | FLAC::Decoder |
                         MP3::Decoder | Vorbis::Decoder | Opus::Decoder |
                         AAC::ADTSDecoder | MP4AudioDecoder

    alias CodecError = WAV::Error | AIFF::Error | FLAC::Error | MP3::Error |
                       Ogg::Error | Vorbis::Error | Opus::Error | AAC::Error | MP4::Error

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
    @resamp_phase : Float64 = 0.0
    @resamp_ratio : Float64 = 1.0
    @prev_frame : Slice(Float32)
    @curr_frame : Slice(Float32)
    @have_prev : Bool = false
    @have_curr : Bool = false
    @src_eof : Bool = false

    def initialize(io : IO, *, sample_rate : Int32? = nil, @channels : Int32 = 2, format : Format? = nil)
      raise ArgumentError.new("Target channels must be 1 or 2, got #{@channels}") unless @channels == 1 || @channels == 2
      if sr = sample_rate
        raise ArgumentError.new("Target sample_rate must be positive") unless sr > 0
      end

      @format, stream = detect_stream(io, format)
      @codec = build_codec(@format, stream)

      @source_sample_rate = @codec.sample_rate
      @source_channels = @codec.channels
      @sample_rate = sample_rate || @source_sample_rate
      @resamp_ratio = @source_sample_rate.to_f64 / @sample_rate.to_f64

      @src_chunk = Slice(Float32).new(2048 * @source_channels)
      @ch_buf = Slice(Float32).new(2048 * @channels)
      @prev_frame = Slice(Float32).new(@channels, 0.0_f32)
      @curr_frame = Slice(Float32).new(@channels, 0.0_f32)
    end

    # Seeks to zero-based output PCM frame *frame* (requires a seekable `IO`).
    def seek(frame : Int64) : Nil
      raise ArgumentError.new("Seek frame must be non-negative") if frame < 0
      src_frame = (@source_sample_rate == @sample_rate) ? frame : (frame.to_f64 * @resamp_ratio).round.to_i64
      begin
        @codec.seek(src_frame)
      rescue ex : CodecError
        raise Error.new(ex.message)
      end
      @ch_frames = 0
      @ch_cursor = 0
      @resamp_phase = 0.0
      @have_prev = false
      @have_curr = false
      @src_eof = false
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
      probe = Bytes.new(64)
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

    private def build_codec(fmt : Format, stream : IO) : CodecDecoder
      case fmt
      in .wav?        then WAV::Decoder.new(stream)
      in .aiff?       then AIFF::Decoder.new(stream)
      in .caf?        then CAF::Decoder.new(stream)
      in .flac?       then FLAC::Decoder.new(stream)
      in .mp3?        then MP3::Decoder.new(stream)
      in .ogg_vorbis? then Vorbis::Decoder.new(stream)
      in .ogg_opus?   then Opus::Decoder.new(stream)
      in .aac?        then AAC::ADTSDecoder.new(stream)
      in .mp4?        then MP4AudioDecoder.new(stream)
      end
    rescue ex : CodecError
      raise Error.new(ex.message)
    end

    private def read_direct(buffer : Slice(Float32), requested : Int32) : Int32
      written = 0
      while written < requested
        if @ch_cursor >= @ch_frames
          break unless refill_channel_buffer!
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
      return 0 if @src_eof
      unless @have_prev
        return 0 unless next_source_frame(@prev_frame)
        @have_prev = true
      end
      unless @have_curr
        if next_source_frame(@curr_frame)
          @have_curr = true
        else
          @curr_frame.copy_from(@prev_frame)
          @src_eof = true
        end
      end

      written = 0
      while written < requested
        while @resamp_phase >= 1.0
          @resamp_phase -= 1.0
          return written if @src_eof
          @prev_frame.copy_from(@curr_frame)
          unless next_source_frame(@curr_frame)
            @src_eof = true
            return written
          end
        end

        frac = @resamp_phase.to_f32
        inv_frac = 1.0_f32 - frac
        off = written * @channels
        @channels.times do |channel|
          buffer[off + channel] = (@prev_frame[channel] * inv_frac + @curr_frame[channel] * frac).clamp(-1.0_f32, 1.0_f32)
        end
        written += 1
        @resamp_phase += @resamp_ratio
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
        frames.times do |frame_idx|
          @ch_buf[frame_idx * 2] = @src_chunk[frame_idx * @source_channels]
          @ch_buf[frame_idx * 2 + 1] = @src_chunk[frame_idx * @source_channels + 1]
        end
      end
    end

    private def sniff_format(header : Bytes, io : IO, base_pos : Int64?) : Format
      if fmt = sniff_container_magic(header)
        return fmt
      end
      if header.size >= 4 && String.new(header[0, 4]) == "OggS"
        return sniff_ogg_codec(header)
      end
      if header.size >= 10 && String.new(header[0, 3]) == "ID3"
        return sniff_after_id3(header, io, base_pos)
      end
      if header.size >= 2 && header[0] == 0xFF_u8 && (header[1] & 0xE0_u8) == 0xE0_u8
        return sniff_mpeg_sync(header[1])
      end
      raise Error.new("Unrecognized audio stream format")
    end

    private def sniff_container_magic(header : Bytes) : Format?
      return if header.size < 4
      case String.new(header[0, 4])
      when "caff" then Format::CAF
      when "fLaC" then Format::FLAC
      when "RIFF" then riff_wave?(header) ? Format::WAV : nil
      when "FORM" then form_aiff?(header) ? Format::AIFF : nil
      else             mp4_ftyp?(header) ? Format::MP4 : nil
      end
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
        end
      end
      raise Error.new("Unsupported Ogg audio codec (expected Vorbis or Opus)")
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
    decode(IO::Memory.new(bytes, writeable: false),
      sample_rate: sample_rate, channels: channels, max_frames: max_frames, format: format)
  end

  # Encodes raw interleaved `Float32` PCM samples to *io* in the chosen *format*.
  def self.encode(format : Format, io : IO, samples : Slice(Float32), *,
                  sample_rate : Int32 = 48_000, channels : Int32 = 2,
                  bitrate : Int32 = 192_000, bits_per_sample : Int32 = 16) : Nil
    case format
    in .wav?
      fmt = bits_per_sample == 24 ? WAV::SampleFormat::PCM24 : (bits_per_sample == 32 ? WAV::SampleFormat::Float32 : WAV::SampleFormat::PCM16)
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
    in .ogg_vorbis?
      Vorbis.encode(io, samples, sample_rate: sample_rate, channels: channels)
    in .ogg_opus?
      Opus.encode(io, samples, sample_rate: sample_rate, channels: channels, bitrate: bitrate)
    in .aac?
      encode_adts_aac(io, samples, sample_rate, channels, bitrate)
    in .mp4?
      encode_m4a(io, samples, sample_rate, channels, bitrate)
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

  private def self.encode_adts_aac(io : IO, samples : Slice(Float32), sample_rate : Int32, channels : Int32, bitrate : Int32) : Nil
    enc = AAC::Encoder.new(sample_rate: sample_rate, channels: channels, bitrate: bitrate)
    sr_idx = AAC::DecoderTables.sample_rate_index(sample_rate)
    enc.encode_interleaved(samples) do |raw|
      write_adts_header(io, raw.size, sr_idx, channels)
      io.write(raw)
    end
    enc.flush do |raw|
      write_adts_header(io, raw.size, sr_idx, channels)
      io.write(raw)
    end
  end

  private def self.write_adts_header(io : IO, payload_size : Int32, sr_idx : Int32, channels : Int32) : Nil
    frame_len = payload_size + 7
    hdr = Bytes.new(7)
    hdr[0] = 0xFF_u8
    hdr[1] = 0xF1_u8 # MPEG-4, Layer 0, no CRC
    hdr[2] = ((1 << 6) | ((sr_idx & 0x0F) << 2) | ((channels >> 2) & 0x01)).to_u8
    hdr[3] = (((channels & 0x03) << 6) | ((frame_len >> 11) & 0x03)).to_u8
    hdr[4] = ((frame_len >> 3) & 0xFF).to_u8
    hdr[5] = (((frame_len & 0x07) << 5) | 0x1F).to_u8
    hdr[6] = 0xFC_u8
    io.write(hdr)
  end

  private def self.encode_m4a(io : IO, samples : Slice(Float32), sample_rate : Int32, channels : Int32, bitrate : Int32) : Nil
    enc = AAC::Encoder.new(sample_rate: sample_rate, channels: channels, bitrate: bitrate)
    frames = enc.encode_interleaved(samples)
    frames.concat(enc.flush)
    write_m4a_container(io, frames, enc.audio_specific_config, sample_rate, channels, bitrate)
  end

  private def self.write_m4a_container(
    io : IO,
    frames : Array(Bytes),
    asc : Bytes,
    sample_rate : Int32,
    channels : Int32,
    bitrate : Int32,
  ) : Nil
    be = IO::ByteFormat::BigEndian
    ftyp = mp4_box("ftyp") do |box|
      box.write("M4A ".to_slice)
      box.write_bytes(0_u32, be)
      box.write("M4A mp42isom".to_slice)
    end

    mdat_size = frames.sum(&.size)
    # Build moov first with placeholder chunk offset to compute exact mdat data offset (+faststart)
    moov_probe = build_m4a_moov(frames, asc, sample_rate, channels, bitrate, 0_u32)
    mdat_data_offset = (ftyp.size + moov_probe.size + 8).to_u32
    moov = build_m4a_moov(frames, asc, sample_rate, channels, bitrate, mdat_data_offset)

    io.write(ftyp)
    io.write(moov)
    io.write_bytes((mdat_size + 8).to_u32, be)
    io.write("mdat".to_slice)
    frames.each { |frame| io.write(frame) }
  end

  private def self.build_m4a_moov(
    frames : Array(Bytes),
    asc : Bytes,
    sample_rate : Int32,
    channels : Int32,
    bitrate : Int32,
    chunk_offset : UInt32,
  ) : Bytes
    be = IO::ByteFormat::BigEndian
    total_samples = (frames.size.to_u32 * AAC::FrameDecoder::FRAME_SAMPLES.to_u32)
    mvhd = mp4_full_box("mvhd", 0_u8, 0_u32) do |box|
      box.write_bytes(0_u32, be) # creation
      box.write_bytes(0_u32, be) # modification
      box.write_bytes(sample_rate.to_u32, be)
      box.write_bytes(total_samples, be)
      box.write_bytes(0x0001_0000_u32, be) # rate 1.0
      box.write_bytes(0x0100_u16, be)      # volume 1.0
      box.write(Bytes.new(10, 0_u8))
      # Identity matrix
      [0x0001_0000_u32, 0_u32, 0_u32, 0_u32, 0x0001_0000_u32, 0_u32, 0_u32, 0_u32, 0x4000_0000_u32].each { |val| box.write_bytes(val, be) }
      box.write(Bytes.new(24, 0_u8))
      box.write_bytes(2_u32, be) # next_track_id
    end

    tkhd = mp4_full_box("tkhd", 0_u8, 3_u32) do |box|
      box.write_bytes(0_u32, be)
      box.write_bytes(0_u32, be)
      box.write_bytes(1_u32, be) # track_id
      box.write_bytes(0_u32, be)
      box.write_bytes(total_samples, be)
      box.write(Bytes.new(12, 0_u8))
      box.write_bytes(0x0100_u16, be) # audio volume
      box.write_bytes(0_u16, be)
      [0x0001_0000_u32, 0_u32, 0_u32, 0_u32, 0x0001_0000_u32, 0_u32, 0_u32, 0_u32, 0x4000_0000_u32].each { |val| box.write_bytes(val, be) }
      box.write_bytes(0_u32, be)
      box.write_bytes(0_u32, be)
    end

    mdhd = mp4_full_box("mdhd", 0_u8, 0_u32) do |box|
      box.write_bytes(0_u32, be)
      box.write_bytes(0_u32, be)
      box.write_bytes(sample_rate.to_u32, be)
      box.write_bytes(total_samples, be)
      box.write_bytes(0x55C4_u16, be) # und
      box.write_bytes(0_u16, be)
    end

    hdlr = mp4_full_box("hdlr", 0_u8, 0_u32) do |box|
      box.write_bytes(0_u32, be)
      box.write("soun".to_slice)
      box.write(Bytes.new(12, 0_u8))
      box.write("SoundHandler\0".to_slice)
    end

    stbl = build_m4a_stbl(frames, asc, sample_rate, channels, bitrate, chunk_offset)
    smhd = mp4_full_box("smhd", 0_u8, 0_u32) { |box| box.write(Bytes.new(4, 0_u8)) }
    dref = mp4_full_box("dref", 0_u8, 0_u32) do |box|
      box.write_bytes(1_u32, be)
      box.write(mp4_full_box("url ", 0_u8, 1_u32) { })
    end
    dinf = mp4_box("dinf", &.write(dref))
    minf = mp4_box("minf") do |box|
      box.write(smhd)
      box.write(dinf)
      box.write(stbl)
    end
    mdia = mp4_box("mdia") do |box|
      box.write(mdhd)
      box.write(hdlr)
      box.write(minf)
    end
    trak = mp4_box("trak") do |box|
      box.write(tkhd)
      box.write(mdia)
    end
    mp4_box("moov") do |box|
      box.write(mvhd)
      box.write(trak)
    end
  end

  private def self.build_m4a_stbl(
    frames : Array(Bytes),
    asc : Bytes,
    sample_rate : Int32,
    channels : Int32,
    bitrate : Int32,
    chunk_offset : UInt32,
  ) : Bytes
    be = IO::ByteFormat::BigEndian
    esds = build_esds_box(asc, bitrate)
    mp4a = mp4_box("mp4a") do |box|
      box.write(Bytes.new(6, 0_u8))
      box.write_bytes(1_u16, be) # data_reference_index
      box.write(Bytes.new(8, 0_u8))
      box.write_bytes(channels.to_u16, be)
      box.write_bytes(16_u16, be)
      box.write_bytes(0_u32, be)
      box.write_bytes((sample_rate.to_u32 << 16), be)
      box.write(esds)
    end
    stsd = mp4_full_box("stsd", 0_u8, 0_u32) do |box|
      box.write_bytes(1_u32, be)
      box.write(mp4a)
    end
    stts = mp4_full_box("stts", 0_u8, 0_u32) do |box|
      box.write_bytes(1_u32, be)
      box.write_bytes(frames.size.to_u32, be)
      box.write_bytes(AAC::FrameDecoder::FRAME_SAMPLES.to_u32, be)
    end
    stsc = mp4_full_box("stsc", 0_u8, 0_u32) do |box|
      box.write_bytes(1_u32, be)
      box.write_bytes(1_u32, be)
      box.write_bytes(frames.size.to_u32, be)
      box.write_bytes(1_u32, be)
    end
    stsz = mp4_full_box("stsz", 0_u8, 0_u32) do |box|
      box.write_bytes(0_u32, be)
      box.write_bytes(frames.size.to_u32, be)
      frames.each { |frame| box.write_bytes(frame.size.to_u32, be) }
    end
    stco = mp4_full_box("stco", 0_u8, 0_u32) do |box|
      box.write_bytes(1_u32, be)
      box.write_bytes(chunk_offset, be)
    end
    mp4_box("stbl") do |box|
      box.write(stsd)
      box.write(stts)
      box.write(stsc)
      box.write(stsz)
      box.write(stco)
    end
  end

  private def self.build_esds_box(asc : Bytes, bitrate : Int32) : Bytes
    be = IO::ByteFormat::BigEndian
    dsi = mp4_descriptor(0x05_u8, &.write(asc))
    dcd = mp4_descriptor(0x04_u8) do |desc|
      desc.write_byte(0x40_u8) # MPEG-4 Audio
      desc.write_byte(0x15_u8) # Audio stream
      desc.write(Bytes[0_u8, 0_u8, 0_u8])
      desc.write_bytes(bitrate.to_u32, be)
      desc.write_bytes(bitrate.to_u32, be)
      desc.write(dsi)
    end
    sl = mp4_descriptor(0x06_u8, &.write_byte(0x02_u8))
    es = mp4_descriptor(0x03_u8) do |desc|
      desc.write_bytes(1_u16, be)
      desc.write_byte(0_u8)
      desc.write(dcd)
      desc.write(sl)
    end
    mp4_full_box("esds", 0_u8, 0_u32, &.write(es))
  end

  private def self.mp4_descriptor(tag : UInt8, & : IO::Memory ->) : Bytes
    body = IO::Memory.new
    yield body
    payload = body.to_slice
    out_io = IO::Memory.new
    out_io.write_byte(tag)
    out_io.write_byte(payload.size.to_u8)
    out_io.write(payload)
    out_io.to_slice
  end

  private def self.mp4_box(fourcc : String, & : IO::Memory ->) : Bytes
    body = IO::Memory.new
    yield body
    payload = body.to_slice
    out_io = IO::Memory.new
    out_io.write_bytes((payload.size + 8).to_u32, IO::ByteFormat::BigEndian)
    out_io.write(fourcc.to_slice)
    out_io.write(payload)
    out_io.to_slice
  end

  private def self.mp4_full_box(fourcc : String, version : UInt8, flags : UInt32, & : IO::Memory ->) : Bytes
    mp4_box(fourcc) do |box|
      box.write_bytes(((version.to_u32 << 24) | (flags & 0x00FF_FFFF_u32)), IO::ByteFormat::BigEndian)
      yield box
    end
  end
end

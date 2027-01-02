require "base64"
require "compress/gzip"

module Kino
  # Unified media metadata model covering tags, ReplayGain, embedded artwork, and chapters
  # across audio, video, tracker, MIDI, and retro game music formats.
  struct Metadata
    struct Picture
      getter mime_type : String
      getter picture_type : String
      getter description : String
      getter data : Bytes

      def initialize(
        @mime_type : String,
        @picture_type : String = "front_cover",
        @description : String = "",
        @data : Bytes = Bytes.empty,
      )
      end
    end

    struct Chapter
      getter title : String
      getter start_time : Float64
      getter end_time : Float64?

      def initialize(@title : String, @start_time : Float64, @end_time : Float64? = nil)
      end
    end

    struct ReplayGain
      getter track_gain_db : Float64?
      getter track_peak : Float64?
      getter album_gain_db : Float64?
      getter album_peak : Float64?

      def initialize(
        @track_gain_db : Float64? = nil,
        @track_peak : Float64? = nil,
        @album_gain_db : Float64? = nil,
        @album_peak : Float64? = nil,
      )
      end

      def empty? : Bool
        @track_gain_db.nil? && @track_peak.nil? && @album_gain_db.nil? && @album_peak.nil?
      end
    end

    getter title : String?
    getter artist : String?
    getter album_artist : String?
    getter album : String?
    getter year : String?
    getter genre : String?
    getter comment : String?
    getter composer : String?
    getter track_number : Int32?
    getter track_total : Int32?
    getter disc_number : Int32?
    getter disc_total : Int32?
    getter bpm : Int32?
    getter replay_gain : ReplayGain
    getter pictures : Array(Picture)
    getter chapters : Array(Chapter)

    def initialize(
      @title : String? = nil,
      @artist : String? = nil,
      @album_artist : String? = nil,
      @album : String? = nil,
      @year : String? = nil,
      @genre : String? = nil,
      @comment : String? = nil,
      @composer : String? = nil,
      @track_number : Int32? = nil,
      @track_total : Int32? = nil,
      @disc_number : Int32? = nil,
      @disc_total : Int32? = nil,
      @bpm : Int32? = nil,
      @replay_gain : ReplayGain = ReplayGain.new,
      @pictures : Array(Picture) = [] of Picture,
      @chapters : Array(Chapter) = [] of Chapter,
    )
    end

    def cover_art : Picture?
      @pictures.find { |pic| pic.picture_type == "front_cover" } || @pictures.first?
    end

    def cover_art_bytes : Bytes?
      cover_art.try(&.data)
    end

    def empty? : Bool
      @title.nil? && @artist.nil? && @album_artist.nil? && @album.nil? &&
        @year.nil? && @genre.nil? && @comment.nil? && @composer.nil? &&
        @track_number.nil? && @track_total.nil? && @disc_number.nil? && @disc_total.nil? &&
        @bpm.nil? && @replay_gain.empty? && @pictures.empty? && @chapters.empty?
    end

    def merge_fallback(other : Metadata) : Metadata
      Metadata.new(
        title: @title || other.title,
        artist: @artist || other.artist,
        album_artist: @album_artist || other.album_artist,
        album: @album || other.album,
        year: @year || other.year,
        genre: @genre || other.genre,
        comment: @comment || other.comment,
        composer: @composer || other.composer,
        track_number: @track_number || other.track_number,
        track_total: @track_total || other.track_total,
        disc_number: @disc_number || other.disc_number,
        disc_total: @disc_total || other.disc_total,
        bpm: @bpm || other.bpm,
        replay_gain: @replay_gain.empty? ? other.replay_gain : @replay_gain,
        pictures: @pictures.empty? ? other.pictures : @pictures,
        chapters: @chapters.empty? ? other.chapters : @chapters,
      )
    end

    # Reads and extracts metadata from a file at *path*.
    def self.read(path : String) : Metadata
      return new unless File.file?(path)
      File.open(path, "rb") { |io| read(io) }
    end

    # Reads and extracts metadata from an `IO`.
    def self.read(io : IO) : Metadata
      read(io.getb_to_end)
    end

    # Extracts metadata from raw media *bytes*.
    def self.read(bytes : Bytes) : Metadata
      return new if bytes.empty?

      # 1. Check for ID3v2 prefix (may wrap MP3 or FLAC)
      if bytes.size >= 10 && String.new(bytes[0, 3]) == "ID3"
        id3_meta = from_id3_tag(ID3.parse(bytes))
        tag_size = ID3.synchsafe_decode(bytes, 6)
        after = 10 + tag_size
        if after + 4 <= bytes.size && String.new(bytes[after, 4]) == "fLaC"
          flac_meta = read_flac(bytes[after..])
          return flac_meta.merge_fallback(id3_meta)
        end
        return id3_meta
      end

      # 2. Container & codec magic dispatch
      if bytes.size >= 4
        magic4 = String.new(bytes[0, 4])
        case magic4
        when "fLaC"
          return read_flac(bytes)
        when "OggS"
          return read_ogg(bytes)
        when "caff"
          return read_caf(bytes)
        when "RIFF"
          if bytes.size >= 12
            form = String.new(bytes[8, 4])
            return read_avi(bytes) if form == "AVI "
            return read_wav(bytes) if form == "WAVE"
          end
        when "FORM"
          if bytes.size >= 12 && {"AIFF", "AIFC"}.includes?(String.new(bytes[8, 4]))
            return read_aiff(bytes)
          end
        when "IMPM"
          return read_it(bytes)
        when "MThd"
          return read_midi(bytes)
        when "Vgm "
          return read_vgm(bytes)
        when "PSID", "RSID"
          return read_sid(bytes)
        when "NSFE"
          return read_nsf(bytes)
        end
      end

      return read_mkv(bytes) if ebml_magic?(bytes)
      return read_asf(bytes) if asf_magic?(bytes)
      return read_flv(bytes) if flv_magic?(bytes)
      return read_mp4(bytes) if mp4_or_mov_magic?(bytes)
      return read_xm(bytes) if xm_magic?(bytes)
      return read_s3m(bytes) if s3m_magic?(bytes)
      return read_spc(bytes) if spc_magic?(bytes)
      return read_nsf(bytes) if nsf_magic?(bytes)
      return read_vgm(bytes) if gzip_vgm_magic?(bytes)
      return read_mod(bytes) if mod_magic?(bytes)

      # Fallback: check for ID3v1 trailer (e.g. raw MP3 without ID3v2 header)
      if tag = ID3.parse(bytes)
        return from_id3_tag(tag)
      end

      new
    rescue
      new
    end

    # =========================================================================
    # Magic helpers
    # =========================================================================

    private def self.ebml_magic?(b : Bytes) : Bool
      b.size >= 4 && b[0] == 0x1A_u8 && b[1] == 0x45_u8 && b[2] == 0xDF_u8 && b[3] == 0xA3_u8
    end

    private def self.asf_magic?(b : Bytes) : Bool
      b.size >= 16 && ASF::GUID.from_slice(b[0, 16]) == ASF::GUID::HEADER_OBJECT
    end

    private def self.flv_magic?(b : Bytes) : Bool
      b.size >= 9 && b[0] == 0x46_u8 && b[1] == 0x4C_u8 && b[2] == 0x56_u8 && b[3] == 0x01_u8
    end

    private def self.mp4_or_mov_magic?(b : Bytes) : Bool
      return true if MOV.detect?(b)
      return false if b.size < 8
      box = String.new(b[4, 4])
      box == "ftyp" || box == "moov" || box == "free" || box == "wide" || box == "mdat"
    end

    private def self.xm_magic?(b : Bytes) : Bool
      b.size >= 17 && String.new(b[0, 17]) == "Extended Module: "
    end

    private def self.s3m_magic?(b : Bytes) : Bool
      b.size >= 48 && String.new(b[44, 4]) == "SCRM"
    end

    private def self.spc_magic?(b : Bytes) : Bool
      b.size >= 27 && String.new(b[0, 27]) == "SNES-SPC700 Sound File Data"
    end

    private def self.nsf_magic?(b : Bytes) : Bool
      b.size >= 5 && b[0] == 0x4E_u8 && b[1] == 0x45_u8 && b[2] == 0x53_u8 && b[3] == 0x4D_u8 && b[4] == 0x1A_u8
    end

    private def self.gzip_vgm_magic?(b : Bytes) : Bool
      return false unless b.size >= 18 && b[0] == 0x1F_u8 && b[1] == 0x8B_u8
      Compress::Gzip::Reader.open(IO::Memory.new(b, writable: false)) do |gz|
        hdr = Bytes.new(4)
        n = gz.read(hdr)
        n == 4 && String.new(hdr) == "Vgm "
      end
    rescue
      false
    end

    private def self.mod_magic?(b : Bytes) : Bool
      return false if b.size < 1084
      tag = String.new(b[1080, 4])
      return true if {"M.K.", "M!K!", "4CHN", "FLT4", "6CHN", "8CHN", "FLT8", "CD81", "2CHN", "5CHN", "7CHN", "9CHN", "TDZ1", "TDZ2", "TDZ3"}.includes?(tag)
      tag.size == 4 && tag[0].ascii_number? && tag[1].ascii_number? && tag[2] == 'C' && tag[3] == 'H'
    end

    # =========================================================================
    # ID3
    # =========================================================================

    private def self.from_id3_tag(tag : ID3::Tag?) : Metadata
      return new unless tag
      rg = ReplayGain.new(
        track_gain_db: tag.replay_gain.track_gain_db,
        track_peak: tag.replay_gain.track_peak,
        album_gain_db: tag.replay_gain.album_gain_db,
        album_peak: tag.replay_gain.album_peak,
      )
      pics = tag.pictures.map do |pic|
        Picture.new(
          mime_type: pic.mime_type,
          picture_type: pic.picture_type.to_s.underscore,
          description: pic.description,
          data: pic.data,
        )
      end
      Metadata.new(
        title: tag.title,
        artist: tag.artist,
        album_artist: tag.album_artist,
        album: tag.album,
        year: tag.year,
        genre: tag.genre,
        comment: tag.comment,
        composer: tag.composer,
        track_number: tag.track_number,
        track_total: tag.track_total,
        disc_number: tag.disc_number,
        disc_total: tag.disc_total,
        bpm: tag.bpm,
        replay_gain: rg,
        pictures: pics,
      )
    end

    # =========================================================================
    # WAV & AIFF (ID3 chunk + RIFF LIST INFO / AIFF text chunks)
    # =========================================================================

    private def self.read_wav(bytes : Bytes) : Metadata
      le = IO::ByteFormat::LittleEndian
      pos = 12
      id3_meta : Metadata? = nil
      info = {} of String => String

      while pos + 8 <= bytes.size
        fourcc = String.new(bytes[pos, 4])
        size = le.decode(UInt32, bytes[pos + 4, 4]).to_i32
        data_pos = pos + 8
        break if size < 0 || data_pos + size > bytes.size

        if fourcc == "id3 " || fourcc == "ID3 "
          if tag = ID3.parse(bytes[data_pos, size])
            id3_meta = from_id3_tag(tag)
          end
        elsif fourcc == "LIST" && size >= 4 && String.new(bytes[data_pos, 4]) == "INFO"
          parse_riff_info(bytes[data_pos + 4, size - 4], info)
        end

        pos = data_pos + size + (size.odd? ? 1 : 0)
      end

      info_meta = from_riff_info(info)
      id3_meta ? id3_meta.merge_fallback(info_meta) : info_meta
    end

    private def self.read_aiff(bytes : Bytes) : Metadata
      be = IO::ByteFormat::BigEndian
      pos = 12
      id3_meta : Metadata? = nil
      title : String? = nil
      artist : String? = nil
      comment : String? = nil

      while pos + 8 <= bytes.size
        fourcc = String.new(bytes[pos, 4])
        size = be.decode(UInt32, bytes[pos + 4, 4]).to_i32
        data_pos = pos + 8
        break if size < 0 || data_pos + size > bytes.size

        case fourcc
        when "ID3 "
          if tag = ID3.parse(bytes[data_pos, size])
            id3_meta = from_id3_tag(tag)
          end
        when "NAME"
          title = non_empty(String.new(bytes[data_pos, size]).rstrip('\0').strip)
        when "AUTH"
          artist = non_empty(String.new(bytes[data_pos, size]).rstrip('\0').strip)
        when "ANNO"
          comment = non_empty(String.new(bytes[data_pos, size]).rstrip('\0').strip)
        end

        pos = data_pos + size + (size.odd? ? 1 : 0)
      end

      chunk_meta = Metadata.new(title: title, artist: artist, comment: comment)
      id3_meta ? id3_meta.merge_fallback(chunk_meta) : chunk_meta
    end

    private def self.parse_riff_info(data : Bytes, out_map : Hash(String, String)) : Nil
      le = IO::ByteFormat::LittleEndian
      pos = 0
      while pos + 8 <= data.size
        key = String.new(data[pos, 4])
        size = le.decode(UInt32, data[pos + 4, 4]).to_i32
        data_pos = pos + 8
        break if size < 0 || data_pos + size > data.size
        val = String.new(data[data_pos, size]).rstrip('\0').strip
        out_map[key] = val unless val.empty?
        pos = data_pos + size + (size.odd? ? 1 : 0)
      end
    end

    private def self.from_riff_info(info : Hash(String, String)) : Metadata
      track_num, track_tot = parse_pair(info["ITRK"]? || info["IPRT"]?)
      Metadata.new(
        title: non_empty(info["INAM"]?),
        artist: non_empty(info["IART"]?),
        album: non_empty(info["IPRD"]?),
        year: non_empty(info["ICRD"]?),
        genre: non_empty(info["IGNR"]?),
        comment: non_empty(info["ICMT"]?),
        track_number: track_num,
        track_total: track_tot,
      )
    end

    # =========================================================================
    # FLAC & Ogg (Vorbis Comments + METADATA_BLOCK_PICTURE)
    # =========================================================================

    private def self.read_flac(bytes : Bytes) : Metadata
      pos = 4
      comments = {} of String => String
      pictures = [] of Picture

      while pos + 4 <= bytes.size
        header = bytes[pos]
        is_last = (header & 0x80_u8) != 0
        block_type = header & 0x7F_u8
        length = (bytes[pos + 1].to_i32 << 16) | (bytes[pos + 2].to_i32 << 8) | bytes[pos + 3].to_i32
        pos += 4
        break if pos + length > bytes.size

        block = bytes[pos, length]
        case block_type
        when 4_u8 # VORBIS_COMMENT
          parse_vorbis_comments(block, comments, pictures)
        when 6_u8 # PICTURE
          if pic = parse_flac_picture(block)
            pictures << pic
          end
        end

        pos += length
        break if is_last
      end

      from_vorbis_comments(comments, pictures)
    end

    private def self.read_ogg(bytes : Bytes) : Metadata
      reader = Ogg::Reader.new(IO::Memory.new(bytes, writable: false))
      pkt0 = reader.read_packet
      return new unless pkt0
      pkt1 = reader.read_packet
      return new unless pkt1

      comments = {} of String => String
      pictures = [] of Picture
      d1 = pkt1.data

      if d1.size >= 8 && String.new(d1[0, 8]) == "OpusTags"
        parse_vorbis_comments(d1[8..], comments, pictures)
      elsif d1.size >= 7 && d1[0] == 0x03_u8 && String.new(d1[1, 6]) == "vorbis"
        parse_vorbis_comments(d1[7..], comments, pictures)
      end

      from_vorbis_comments(comments, pictures)
    end

    private def self.parse_vorbis_comments(data : Bytes, comments : Hash(String, String), pictures : Array(Picture)) : Nil
      return if data.size < 8
      le = IO::ByteFormat::LittleEndian
      pos = 0
      vendor_len = le.decode(UInt32, data[pos, 4]).to_i32
      pos += 4
      return if vendor_len < 0 || pos + vendor_len + 4 > data.size
      pos += vendor_len

      count = le.decode(UInt32, data[pos, 4]).to_i32
      pos += 4

      count.times do
        break if pos + 4 > data.size
        len = le.decode(UInt32, data[pos, 4]).to_i32
        pos += 4
        break if len < 0 || pos + len > data.size
        entry = String.new(data[pos, len])
        pos += len

        if eq = entry.index('=')
          key = entry[0, eq].upcase
          val = entry[(eq + 1)..]
          if key == "METADATA_BLOCK_PICTURE"
            begin
              decoded = Base64.decode(val)
              if pic = parse_flac_picture(decoded)
                pictures << pic
              end
            rescue
            end
          else
            comments[key] = val unless comments.has_key?(key)
          end
        end
      end
    end

    private def self.parse_flac_picture(data : Bytes) : Picture?
      return nil if data.size < 32
      be = IO::ByteFormat::BigEndian
      pos = 0
      pic_type_id = be.decode(UInt32, data[pos, 4])
      pos += 4
      mime_len = be.decode(UInt32, data[pos, 4]).to_i32
      pos += 4
      return nil if mime_len < 0 || pos + mime_len + 4 > data.size
      mime = String.new(data[pos, mime_len])
      pos += mime_len
      desc_len = be.decode(UInt32, data[pos, 4]).to_i32
      pos += 4
      return nil if desc_len < 0 || pos + desc_len + 20 > data.size
      desc = String.new(data[pos, desc_len])
      pos += desc_len
      pos += 16 # width, height, depth, colors
      img_len = be.decode(UInt32, data[pos, 4]).to_i32
      pos += 4
      return nil if img_len < 0 || pos + img_len > data.size
      img_data = data[pos, img_len].dup
      pic_type = ID3::PictureType.from_byte(pic_type_id.to_u8).to_s.underscore
      Picture.new(mime_type: mime, picture_type: pic_type, description: desc, data: img_data)
    end

    private def self.from_vorbis_comments(comments : Hash(String, String), pictures : Array(Picture)) : Metadata
      track_num, track_tot = parse_pair(comments["TRACKNUMBER"]?)
      track_tot ||= comments["TRACKTOTAL"]?.try(&.to_i?) || comments["TOTALTRACKS"]?.try(&.to_i?)
      disc_num, disc_tot = parse_pair(comments["DISCNUMBER"]?)
      disc_tot ||= comments["DISCTOTAL"]?.try(&.to_i?) || comments["TOTALDISCS"]?.try(&.to_i?)

      rg = ReplayGain.new(
        track_gain_db: parse_db(comments["REPLAYGAIN_TRACK_GAIN"]?),
        track_peak: comments["REPLAYGAIN_TRACK_PEAK"]?.try(&.strip.to_f64?),
        album_gain_db: parse_db(comments["REPLAYGAIN_ALBUM_GAIN"]?),
        album_peak: comments["REPLAYGAIN_ALBUM_PEAK"]?.try(&.strip.to_f64?),
      )

      Metadata.new(
        title: non_empty(comments["TITLE"]?),
        artist: non_empty(comments["ARTIST"]?),
        album_artist: non_empty(comments["ALBUMARTIST"]? || comments["ALBUM_ARTIST"]?),
        album: non_empty(comments["ALBUM"]?),
        year: non_empty(comments["DATE"]? || comments["YEAR"]?),
        genre: non_empty(comments["GENRE"]?),
        comment: non_empty(comments["COMMENT"]? || comments["DESCRIPTION"]?),
        composer: non_empty(comments["COMPOSER"]?),
        track_number: track_num,
        track_total: track_tot,
        disc_number: disc_num,
        disc_total: disc_tot,
        bpm: comments["BPM"]?.try(&.strip.to_f64?.try(&.round.to_i32)),
        replay_gain: rg,
        pictures: pictures,
      )
    end

    # =========================================================================
    # MP4 / MOV (moov -> udta -> meta -> ilst / covr, and udta -> chpl)
    # =========================================================================

    private def self.read_mp4(bytes : Bytes) : Metadata
      title : String? = nil
      artist : String? = nil
      album_artist : String? = nil
      album : String? = nil
      year : String? = nil
      genre : String? = nil
      comment : String? = nil
      composer : String? = nil
      track_number : Int32? = nil
      track_total : Int32? = nil
      disc_number : Int32? = nil
      disc_total : Int32? = nil
      bpm : Int32? = nil
      rg_track_gain : Float64? = nil
      rg_track_peak : Float64? = nil
      rg_album_gain : Float64? = nil
      rg_album_peak : Float64? = nil
      pictures = [] of Picture
      chapters = [] of Chapter

      each_mp4_box(bytes) do |box_type, box_data|
        next unless box_type == 0x6D6F6F76_u32 # "moov"
        each_mp4_box(box_data) do |moov_child, moov_data|
          next unless moov_child == 0x75647461_u32 # "udta"
          each_mp4_box(moov_data) do |udta_child, udta_data|
            if udta_child == 0x6D657461_u32 # "meta"
              meta_body = udta_data.size >= 4 ? udta_data[4..] : Bytes.empty
              each_mp4_box(meta_body) do |meta_child, meta_data|
                next unless meta_child == 0x696C7374_u32 # "ilst"
                each_mp4_box(meta_data) do |atom_type, atom_data|
                  if atom_type == 0x2D2D2D2D_u32 # "----"
                    name, val = parse_mp4_freeform_atom(atom_data)
                    if name && val
                      case name.downcase
                      when "replaygain_track_gain" then rg_track_gain = parse_db(val)
                      when "replaygain_track_peak" then rg_track_peak = val.strip.to_f64?
                      when "replaygain_album_gain" then rg_album_gain = parse_db(val)
                      when "replaygain_album_peak" then rg_album_peak = val.strip.to_f64?
                      end
                    end
                  else
                    parse_mp4_data_atoms(atom_data) do |data_type, payload|
                      case atom_type
                      when 0xA96E616D_u32 then title = non_empty(String.new(payload))        # ©nam
                      when 0xA9415254_u32 then artist = non_empty(String.new(payload))       # ©ART
                      when 0x61415254_u32 then album_artist = non_empty(String.new(payload)) # aART
                      when 0xA9616C62_u32 then album = non_empty(String.new(payload))        # ©alb
                      when 0xA9646179_u32 then year = non_empty(String.new(payload))         # ©day
                      when 0xA967656E_u32 then genre = non_empty(String.new(payload))        # ©gen
                      when 0x676E7265_u32                                                    # gnre
                        if payload.size >= 2
                          idx = IO::ByteFormat::BigEndian.decode(UInt16, payload[0, 2]).to_i32 - 1
                          genre ||= ID3::Genres.name_for(idx)
                        end
                      when 0xA9636D74_u32 then comment = non_empty(String.new(payload))  # ©cmt
                      when 0xA9777274_u32 then composer = non_empty(String.new(payload)) # ©wrt
                      when 0x74726B6E_u32                                                # trkn
                        if payload.size >= 6
                          be = IO::ByteFormat::BigEndian
                          n = be.decode(UInt16, payload[2, 2]).to_i32
                          t = be.decode(UInt16, payload[4, 2]).to_i32
                          track_number = n if n > 0
                          track_total = t if t > 0
                        end
                      when 0x6469736B_u32 # disk
                        if payload.size >= 6
                          be = IO::ByteFormat::BigEndian
                          n = be.decode(UInt16, payload[2, 2]).to_i32
                          t = be.decode(UInt16, payload[4, 2]).to_i32
                          disc_number = n if n > 0
                          disc_total = t if t > 0
                        end
                      when 0x746D706F_u32 # tmpo
                        if payload.size >= 2
                          val = IO::ByteFormat::BigEndian.decode(UInt16, payload[0, 2]).to_i32
                          bpm = val if val > 0
                        end
                      when 0x636F7672_u32 # covr
                        mime = case data_type
                               when 13_u32 then "image/jpeg"
                               when 14_u32 then "image/png"
                               when 27_u32 then "image/bmp"
                               else             detect_image_mime(payload)
                               end
                        pictures << Picture.new(mime_type: mime, picture_type: "front_cover", data: payload.dup)
                      end
                    end
                  end
                end
              end
            elsif udta_child == 0x6368706C_u32 # "chpl"
              parse_mp4_chpl(udta_data, chapters)
            end
          end
        end
      end

      Metadata.new(
        title: title,
        artist: artist,
        album_artist: album_artist,
        album: album,
        year: year,
        genre: genre,
        comment: comment,
        composer: composer,
        track_number: track_number,
        track_total: track_total,
        disc_number: disc_number,
        disc_total: disc_total,
        bpm: bpm,
        replay_gain: ReplayGain.new(rg_track_gain, rg_track_peak, rg_album_gain, rg_album_peak),
        pictures: pictures,
        chapters: chapters,
      )
    end

    private def self.each_mp4_box(data : Bytes, & : UInt32, Bytes ->) : Nil
      be = IO::ByteFormat::BigEndian
      pos = 0
      while pos + 8 <= data.size
        raw_size = be.decode(UInt32, data[pos, 4]).to_i64
        box_type = be.decode(UInt32, data[pos + 4, 4])
        hdr_size = 8_i64
        if raw_size == 1
          break if pos + 16 > data.size
          raw_size = be.decode(UInt64, data[pos + 8, 8]).to_i64
          hdr_size = 16_i64
        elsif raw_size == 0
          raw_size = (data.size - pos).to_i64
        end
        break if raw_size < hdr_size || pos + raw_size > data.size
        yield box_type, data[pos + hdr_size.to_i32, (raw_size - hdr_size).to_i32]
        pos += raw_size.to_i32
      end
    end

    private def self.parse_mp4_data_atoms(atom_data : Bytes, & : UInt32, Bytes ->) : Nil
      be = IO::ByteFormat::BigEndian
      each_mp4_box(atom_data) do |child_type, child_data|
        next unless child_type == 0x64617461_u32 && child_data.size >= 8 # "data"
        data_type = be.decode(UInt32, child_data[0, 4])
        yield data_type, child_data[8..]
      end
    end

    private def self.parse_mp4_freeform_atom(atom_data : Bytes) : {String?, String?}
      name : String? = nil
      val : String? = nil
      each_mp4_box(atom_data) do |child_type, child_data|
        case child_type
        when 0x6E616D65_u32 # "name"
          name = String.new(child_data[4..]) if child_data.size > 4
        when 0x64617461_u32 # "data"
          val = String.new(child_data[8..]) if child_data.size > 8
        end
      end
      {name, val}
    end

    private def self.parse_mp4_chpl(data : Bytes, chapters : Array(Chapter)) : Nil
      return if data.size < 5
      be = IO::ByteFormat::BigEndian
      version = data[0]
      pos = version == 1_u8 ? 8 : 4
      return if pos >= data.size
      count = data[pos].to_i32
      pos += 1
      count.times do
        break if pos + 9 > data.size
        ts_100ns = be.decode(UInt64, data[pos, 8])
        pos += 8
        title_len = data[pos].to_i32
        pos += 1
        break if pos + title_len > data.size
        ch_title = String.new(data[pos, title_len])
        pos += title_len
        chapters << Chapter.new(title: ch_title, start_time: ts_100ns.to_f64 / 10_000_000.0)
      end
    end

    # =========================================================================
    # MKV / WebM (EBML Tags / Chapters / Attachments)
    # =========================================================================

    private def self.read_mkv(bytes : Bytes) : Metadata
      tags = {} of String => String
      pictures = [] of Picture
      chapters = [] of Chapter

      each_ebml_element(bytes) do |id, payload|
        next unless id == 0x18538067_u32 # Segment
        each_ebml_element(payload) do |seg_id, seg_data|
          case seg_id
          when 0x1254C367_u32 # Tags
            parse_mkv_tags(seg_data, tags)
          when 0x1043A770_u32 # Chapters
            parse_mkv_chapters(seg_data, chapters)
          when 0x1941A469_u32 # Attachments
            parse_mkv_attachments(seg_data, pictures)
          end
        end
      end

      track_num, track_tot = parse_pair(tags["PART_NUMBER"]? || tags["TRACK"]? || tags["TRACKNUMBER"]?)
      track_tot ||= tags["TOTAL_PARTS"]?.try(&.to_i?)
      disc_num, disc_tot = parse_pair(tags["DISC"]? || tags["DISCNUMBER"]?)
      rg = ReplayGain.new(
        track_gain_db: parse_db(tags["REPLAYGAIN_TRACK_GAIN"]?),
        track_peak: tags["REPLAYGAIN_TRACK_PEAK"]?.try(&.strip.to_f64?),
        album_gain_db: parse_db(tags["REPLAYGAIN_ALBUM_GAIN"]?),
        album_peak: tags["REPLAYGAIN_ALBUM_PEAK"]?.try(&.strip.to_f64?),
      )

      Metadata.new(
        title: non_empty(tags["TITLE"]?),
        artist: non_empty(tags["ARTIST"]?),
        album_artist: non_empty(tags["ALBUM_ARTIST"]? || tags["ALBUMARTIST"]?),
        album: non_empty(tags["ALBUM"]?),
        year: non_empty(tags["DATE_RELEASED"]? || tags["DATE"]? || tags["YEAR"]?),
        genre: non_empty(tags["GENRE"]?),
        comment: non_empty(tags["COMMENT"]? || tags["DESCRIPTION"]?),
        composer: non_empty(tags["COMPOSER"]?),
        track_number: track_num,
        track_total: track_tot,
        disc_number: disc_num,
        disc_total: disc_tot,
        bpm: tags["BPM"]?.try(&.strip.to_f64?.try(&.round.to_i32)),
        replay_gain: rg,
        pictures: pictures,
        chapters: chapters,
      )
    end

    private def self.parse_mkv_tags(data : Bytes, out_tags : Hash(String, String)) : Nil
      each_ebml_element(data) do |id, tag_data|
        next unless id == 0x7373_u32 # Tag
        each_ebml_element(tag_data) do |child_id, child_data|
          next unless child_id == 0x67C8_u32 # SimpleTag
          name : String? = nil
          value : String? = nil
          each_ebml_element(child_data) do |st_id, st_data|
            case st_id
            when 0x45A3_u32 then name = String.new(st_data).strip.upcase
            when 0x4487_u32 then value = String.new(st_data).strip
            end
          end
          if n = name
            if v = value
              out_tags[n] = v unless v.empty? || out_tags.has_key?(n)
            end
          end
        end
      end
    end

    private def self.parse_mkv_chapters(data : Bytes, chapters : Array(Chapter)) : Nil
      each_ebml_element(data) do |id, ed_data|
        next unless id == 0x45B9_u32 # EditionEntry
        each_ebml_element(ed_data) do |child_id, atom_data|
          next unless child_id == 0xB6_u32 # ChapterAtom
          start_ns = 0_u64
          end_ns : UInt64? = nil
          ch_title = ""
          each_ebml_element(atom_data) do |at_id, at_data|
            case at_id
            when 0x91_u32 then start_ns = read_ebml_uint(at_data)
            when 0x92_u32 then end_ns = read_ebml_uint(at_data)
            when 0x80_u32 # ChapterDisplay
              each_ebml_element(at_data) do |disp_id, disp_data|
                ch_title = String.new(disp_data) if disp_id == 0x85_u32
              end
            end
          end
          chapters << Chapter.new(
            title: ch_title,
            start_time: start_ns.to_f64 / 1_000_000_000.0,
            end_time: end_ns.try { |e| e.to_f64 / 1_000_000_000.0 },
          )
        end
      end
    end

    private def self.parse_mkv_attachments(data : Bytes, pictures : Array(Picture)) : Nil
      each_ebml_element(data) do |id, af_data|
        next unless id == 0x61A7_u32 # AttachedFile
        mime = ""
        desc = ""
        name = ""
        file_data = Bytes.empty
        each_ebml_element(af_data) do |child_id, child_data|
          case child_id
          when 0x466E_u32 then name = String.new(child_data)
          when 0x4660_u32 then mime = String.new(child_data)
          when 0x467E_u32 then desc = String.new(child_data)
          when 0x465C_u32 then file_data = child_data.dup
          end
        end
        if !file_data.empty? && (mime.starts_with?("image/") || name.downcase.ends_with?(".jpg") || name.downcase.ends_with?(".png"))
          resolved_mime = mime.empty? ? detect_image_mime(file_data) : mime
          pictures << Picture.new(
            mime_type: resolved_mime,
            picture_type: "front_cover",
            description: desc.empty? ? name : desc,
            data: file_data,
          )
        end
      end
    end

    private def self.each_ebml_element(data : Bytes, & : UInt32, Bytes ->) : Nil
      pos = 0
      while pos < data.size
        id, id_len = read_ebml_id(data, pos)
        break if id_len == 0
        pos += id_len
        size, size_len, unknown = read_ebml_size(data, pos)
        break if size_len == 0
        pos += size_len
        actual_size = unknown ? (data.size - pos).to_i64 : size
        break if actual_size < 0 || pos + actual_size > data.size
        yield id, data[pos, actual_size.to_i32]
        pos += actual_size.to_i32
      end
    end

    private def self.read_ebml_id(data : Bytes, pos : Int32) : {UInt32, Int32}
      return {0_u32, 0} if pos >= data.size
      first = data[pos]
      return {0_u32, 0} if first == 0_u8
      len = 1
      mask = 0x80_u8
      while (first & mask) == 0 && len < 4
        mask >>= 1
        len += 1
      end
      return {0_u32, 0} if pos + len > data.size
      val = 0_u32
      len.times { |i| val = (val << 8) | data[pos + i].to_u32 }
      {val, len}
    end

    private def self.read_ebml_size(data : Bytes, pos : Int32) : {Int64, Int32, Bool}
      return {0_i64, 0, false} if pos >= data.size
      first = data[pos]
      return {0_i64, 0, false} if first == 0_u8
      len = 1
      mask = 0x80_u8
      while (first & mask) == 0 && len < 8
        mask >>= 1
        len += 1
      end
      return {0_i64, 0, false} if pos + len > data.size
      val = (first & (mask - 1_u8)).to_i64
      all_ones = (first & (mask - 1_u8)) == (mask - 1_u8)
      (1...len).each do |i|
        b = data[pos + i]
        val = (val << 8) | b.to_i64
        all_ones &&= (b == 0xFF_u8)
      end
      {val, len, all_ones}
    end

    private def self.read_ebml_uint(data : Bytes) : UInt64
      val = 0_u64
      data.each { |b| val = (val << 8) | b.to_u64 }
      val
    end

    # =========================================================================
    # AVI / CAF / ASF / FLV
    # =========================================================================

    private def self.read_avi(bytes : Bytes) : Metadata
      demuxer = AVI::Demuxer.new(IO::Memory.new(bytes, writable: false))
      from_riff_info(demuxer.metadata)
    end

    private def self.read_caf(bytes : Bytes) : Metadata
      demuxer = CAF::Demuxer.new(IO::Memory.new(bytes, writable: false))
      m = {} of String => String
      demuxer.metadata.each { |k, v| m[k.downcase] = v }
      track_num, track_tot = parse_pair(m["track number"]? || m["track"]?)
      Metadata.new(
        title: non_empty(m["title"]?),
        artist: non_empty(m["artist"]?),
        album_artist: non_empty(m["album artist"]?),
        album: non_empty(m["album"]?),
        year: non_empty(m["year"]? || m["recorded date"]?),
        genre: non_empty(m["genre"]?),
        comment: non_empty(m["comments"]? || m["comment"]?),
        composer: non_empty(m["composer"]?),
        track_number: track_num,
        track_total: track_tot,
        bpm: m["tempo"]?.try(&.strip.to_f64?.try(&.round.to_i32)),
      )
    end

    private def self.read_asf(bytes : Bytes) : Metadata
      demuxer = ASF::Demuxer.new(IO::Memory.new(bytes, writable: false))
      cd = demuxer.content_description
      ext = demuxer.extended_metadata

      ext_str = ->(key : String) : String? {
        if v = ext[key]?
          case v
          when String                 then non_empty(v)
          when UInt16, UInt32, UInt64 then v.to_s
          else                             nil
          end
        end
      }

      track_num, track_tot = parse_pair(ext_str.call("WM/TrackNumber"))
      Metadata.new(
        title: non_empty(cd.title) || ext_str.call("Title"),
        artist: non_empty(cd.author) || ext_str.call("Author"),
        album_artist: ext_str.call("WM/AlbumArtist"),
        album: ext_str.call("WM/AlbumTitle"),
        year: ext_str.call("WM/Year"),
        genre: ext_str.call("WM/Genre"),
        comment: non_empty(cd.description),
        composer: ext_str.call("WM/Composer"),
        track_number: track_num,
        track_total: track_tot,
        bpm: ext_str.call("WM/BeatsPerMinute").try(&.to_i?),
      )
    end

    private def self.read_flv(bytes : Bytes) : Metadata
      demuxer = FLV::Demuxer.new(IO::Memory.new(bytes, writable: false))
      m = demuxer.metadata
      str = ->(key : String) : String? {
        if v = m[key]?
          v.is_a?(String) ? non_empty(v) : nil
        end
      }
      Metadata.new(
        title: str.call("title"),
        artist: str.call("artist") || str.call("author"),
        album: str.call("album"),
        year: str.call("year") || str.call("date"),
        genre: str.call("genre"),
        comment: str.call("comment") || str.call("description"),
      )
    end

    # =========================================================================
    # Trackers, MIDI & Retro Game Audio
    # =========================================================================

    private def self.read_mod(bytes : Bytes) : Metadata
      meta = MOD::Decoder.new(bytes).metadata
      Metadata.new(title: non_empty(meta.title), composer: non_empty(meta.composer))
    end

    private def self.read_xm(bytes : Bytes) : Metadata
      meta = XM::Decoder.new(bytes).metadata
      Metadata.new(title: non_empty(meta.title), composer: non_empty(meta.composer))
    end

    private def self.read_s3m(bytes : Bytes) : Metadata
      meta = S3M::Decoder.new(bytes).metadata
      Metadata.new(title: non_empty(meta.title), composer: non_empty(meta.composer))
    end

    private def self.read_it(bytes : Bytes) : Metadata
      meta = IT::Decoder.new(bytes).metadata
      Metadata.new(title: non_empty(meta.title), composer: non_empty(meta.composer))
    end

    private def self.read_midi(bytes : Bytes) : Metadata
      meta = MIDI::Decoder.new(bytes).metadata
      Metadata.new(title: non_empty(meta.title), composer: non_empty(meta.composer))
    end

    private def self.read_vgm(bytes : Bytes) : Metadata
      raw = if bytes.size >= 2 && bytes[0] == 0x1F_u8 && bytes[1] == 0x8B_u8
              Compress::Gzip::Reader.open(IO::Memory.new(bytes, writable: false), &.getb_to_end)
            else
              bytes
            end
      meta = VGM::Header.parse(raw).metadata
      Metadata.new(
        title: non_empty(meta.title) || non_empty(meta.title_jp),
        artist: non_empty(meta.author) || non_empty(meta.author_jp),
        album: non_empty(meta.game) || non_empty(meta.game_jp),
        year: non_empty(meta.release_date),
        comment: non_empty(meta.notes),
      )
    end

    private def self.read_spc(bytes : Bytes) : Metadata
      meta = SPC::Header.parse(bytes).id666.to_metadata
      Metadata.new(
        title: non_empty(meta.title),
        artist: non_empty(meta.author),
        album: non_empty(meta.game),
        year: non_empty(meta.date),
        comment: non_empty(meta.notes),
      )
    end

    private def self.read_nsf(bytes : Bytes) : Metadata
      song = NSF::Parser.parse(bytes)
      Metadata.new(
        title: non_empty(song.title),
        artist: non_empty(song.author),
        album: non_empty(song.game),
      )
    end

    private def self.read_sid(bytes : Bytes) : Metadata
      meta = SID::Header.parse(bytes).metadata
      Metadata.new(
        title: non_empty(meta.title),
        artist: non_empty(meta.author),
        album: non_empty(meta.game),
        year: non_empty(meta.released),
      )
    end

    # =========================================================================
    # Helpers
    # =========================================================================

    private def self.non_empty(value : String?) : String?
      return nil unless value
      stripped = value.strip
      stripped.empty? ? nil : stripped
    end

    private def self.parse_pair(value : String?) : {Int32?, Int32?}
      return {nil, nil} unless value
      parts = value.strip.split('/', 2)
      first = parts[0]?.try(&.strip.to_i?)
      second = parts[1]?.try(&.strip.to_i?)
      {first, second}
    end

    private def self.parse_db(value : String?) : Float64?
      return nil unless value
      cleaned = value.strip.sub(/\s*dB\z/i, "")
      cleaned.to_f64?
    end

    private def self.detect_image_mime(data : Bytes) : String
      if data.size >= 4 && data[0] == 0x89_u8 && data[1] == 0x50_u8 && data[2] == 0x4E_u8 && data[3] == 0x47_u8
        "image/png"
      elsif data.size >= 3 && data[0] == 0xFF_u8 && data[1] == 0xD8_u8 && data[2] == 0xFF_u8
        "image/jpeg"
      else
        "application/octet-stream"
      end
    end
  end
end

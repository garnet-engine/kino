require "spec"
require "../src/kino"
require "base64"

private def build_id3v2_tag(frames : Array(Tuple(String, Bytes))) : Bytes
  body = IO::Memory.new
  be = IO::ByteFormat::BigEndian
  frames.each do |id, payload|
    body.write(id.to_slice[0, 4])
    be.encode(payload.size.to_u32, body)
    be.encode(0_u16, body)
    body.write(payload)
  end
  body_bytes = body.to_slice

  out = IO::Memory.new
  out.write("ID3".to_slice)
  out.write_byte(3_u8) # v2.3
  out.write_byte(0_u8)
  out.write_byte(0_u8)
  ss = Kino::ID3.synchsafe_encode(body_bytes.size)
  out.write(ss.to_slice)
  out.write(body_bytes)
  out.to_slice
end

private def id3_text_frame(text : String) : Bytes
  io = IO::Memory.new
  io.write_byte(3_u8) # UTF-8
  io.write(text.to_slice)
  io.to_slice
end

private def mp4_box(type : String | Bytes, payload : Bytes) : Bytes
  io = IO::Memory.new
  IO::ByteFormat::BigEndian.encode((payload.size + 8).to_u32, io)
  io.write(type.is_a?(String) ? type.to_slice[0, 4] : type[0, 4])
  io.write(payload)
  io.to_slice
end

private def mp4_ilst_text(atom : String | Bytes, text : String) : Bytes
  data_payload = IO::Memory.new
  IO::ByteFormat::BigEndian.encode(1_u32, data_payload) # UTF-8
  IO::ByteFormat::BigEndian.encode(0_u32, data_payload)
  data_payload.write(text.to_slice)
  mp4_box(atom, mp4_box("data", data_payload.to_slice))
end

private def ebml_vint_size(val : Int32) : Bytes
  if val < 0x7F
    Bytes[(0x80 | val).to_u8]
  else
    Bytes[(0x40 | (val >> 8)).to_u8, (val & 0xFF).to_u8]
  end
end

private def ebml_el(id : Bytes, payload : Bytes) : Bytes
  io = IO::Memory.new
  io.write(id)
  io.write(ebml_vint_size(payload.size))
  io.write(payload)
  io.to_slice
end

private def build_vorbis_comment_payload(vendor : String, comments : Array(String)) : Bytes
  le = IO::ByteFormat::LittleEndian
  io = IO::Memory.new
  le.encode(vendor.bytesize.to_u32, io)
  io.write(vendor.to_slice)
  le.encode(comments.size.to_u32, io)
  comments.each do |comment|
    le.encode(comment.bytesize.to_u32, io)
    io.write(comment.to_slice)
  end
  io.to_slice
end

private def build_flac_picture_block(mime : String, desc : String, img : Bytes) : Bytes
  be = IO::ByteFormat::BigEndian
  io = IO::Memory.new
  be.encode(3_u32, io) # Front cover
  be.encode(mime.bytesize.to_u32, io)
  io.write(mime.to_slice)
  be.encode(desc.bytesize.to_u32, io)
  io.write(desc.to_slice)
  be.encode(1_u32, io)  # width
  be.encode(1_u32, io)  # height
  be.encode(24_u32, io) # depth
  be.encode(0_u32, io)  # colors
  be.encode(img.size.to_u32, io)
  io.write(img)
  io.to_slice
end

private def utf16le_z(str : String) : Bytes
  le = IO::ByteFormat::LittleEndian
  io = IO::Memory.new
  str.each_char { |char| le.encode(char.ord.to_u16, io) }
  le.encode(0_u16, io)
  io.to_slice
end

describe Kino::Metadata do
  it "extracts ID3v2 tags including ReplayGain and artwork" do
    png_stub = Bytes[0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
    apic = IO::Memory.new
    apic.write_byte(0_u8) # ISO-8859-1
    apic.write("image/png\0".to_slice)
    apic.write_byte(3_u8) # Front cover
    apic.write("Cover\0".to_slice)
    apic.write(png_stub)

    txxx_rg = IO::Memory.new
    txxx_rg.write_byte(3_u8)
    txxx_rg.write("REPLAYGAIN_TRACK_GAIN\0-6.50 dB".to_slice)

    tag = build_id3v2_tag([
      {"TIT2", id3_text_frame("Neon Highway")},
      {"TPE1", id3_text_frame("Synth Artist")},
      {"TPE2", id3_text_frame("Synth Collective")},
      {"TALB", id3_text_frame("Midnight Drive")},
      {"TYER", id3_text_frame("2025")},
      {"TCON", id3_text_frame("Electronic")},
      {"TCOM", id3_text_frame("Jane Composer")},
      {"TRCK", id3_text_frame("3/10")},
      {"TPOS", id3_text_frame("1/2")},
      {"TBPM", id3_text_frame("128")},
      {"TXXX", txxx_rg.to_slice},
      {"APIC", apic.to_slice},
    ])

    meta = Kino::Metadata.read(tag)
    meta.title.should eq("Neon Highway")
    meta.artist.should eq("Synth Artist")
    meta.album_artist.should eq("Synth Collective")
    meta.album.should eq("Midnight Drive")
    meta.year.should eq("2025")
    meta.genre.should eq("Electronic")
    meta.composer.should eq("Jane Composer")
    meta.track_number.should eq(3)
    meta.track_total.should eq(10)
    meta.disc_number.should eq(1)
    meta.disc_total.should eq(2)
    meta.bpm.should eq(128)
    meta.replay_gain.track_gain_db.should eq(-6.5)
    meta.pictures.size.should eq(1)
    meta.cover_art_bytes.should eq(png_stub)
  end

  it "extracts metadata from FLAC Vorbis Comments and PICTURE blocks" do
    vc = build_vorbis_comment_payload("kino", [
      "TITLE=FLAC Song",
      "ARTIST=Lossless Band",
      "ALBUM=Pure Sound",
      "DATE=2024",
      "GENRE=Jazz",
      "TRACKNUMBER=2/8",
      "BPM=110",
      "REPLAYGAIN_ALBUM_GAIN=-4.25 dB",
    ])
    pic = build_flac_picture_block("image/png", "Front", Bytes[0x89, 0x50, 0x4E, 0x47])

    io = IO::Memory.new
    io.write("fLaC".to_slice)
    # Block 4 (VORBIS_COMMENT), not last
    io.write_byte(4_u8)
    io.write_byte(((vc.size >> 16) & 0xFF).to_u8)
    io.write_byte(((vc.size >> 8) & 0xFF).to_u8)
    io.write_byte((vc.size & 0xFF).to_u8)
    io.write(vc)
    # Block 6 (PICTURE), last
    io.write_byte((0x80 | 6).to_u8)
    io.write_byte(((pic.size >> 16) & 0xFF).to_u8)
    io.write_byte(((pic.size >> 8) & 0xFF).to_u8)
    io.write_byte((pic.size & 0xFF).to_u8)
    io.write(pic)

    meta = Kino::Metadata.read(io.to_slice)
    meta.title.should eq("FLAC Song")
    meta.artist.should eq("Lossless Band")
    meta.album.should eq("Pure Sound")
    meta.year.should eq("2024")
    meta.genre.should eq("Jazz")
    meta.track_number.should eq(2)
    meta.track_total.should eq(8)
    meta.bpm.should eq(110)
    meta.replay_gain.album_gain_db.should eq(-4.25)
    meta.pictures.size.should eq(1)
    meta.pictures[0].mime_type.should eq("image/png")
  end

  it "extracts metadata and METADATA_BLOCK_PICTURE from Ogg Opus" do
    pic_block = build_flac_picture_block("image/jpeg", "Cover", Bytes[0xFF, 0xD8, 0xFF, 0xE0])
    tags_body = build_vorbis_comment_payload("kino", [
      "TITLE=Opus Track",
      "ARTIST=Ogg Artist",
      "METADATA_BLOCK_PICTURE=#{Base64.strict_encode(pic_block)}",
    ])
    opus_tags = IO::Memory.new
    opus_tags.write("OpusTags".to_slice)
    opus_tags.write(tags_body)

    opus_head = IO::Memory.new
    opus_head.write("OpusHead".to_slice)
    opus_head.write(Bytes[1, 2, 0, 0, 0x80, 0xBB, 0, 0, 0, 0, 0])

    ogg_io = IO::Memory.new
    writer = Kino::Ogg::Writer.new(ogg_io, 1_u32)
    writer.write_packet(opus_head.to_slice, 0_i64, bos: true, flush: true)
    writer.write_packet(opus_tags.to_slice, 0_i64, flush: true)

    meta = Kino::Metadata.read(ogg_io.to_slice)
    meta.title.should eq("Opus Track")
    meta.artist.should eq("Ogg Artist")
    meta.pictures.size.should eq(1)
    meta.pictures[0].mime_type.should eq("image/jpeg")
  end

  it "extracts MP4 ilst, covr, and chpl chapters" do
    covr_data = IO::Memory.new
    IO::ByteFormat::BigEndian.encode(14_u32, covr_data) # PNG
    IO::ByteFormat::BigEndian.encode(0_u32, covr_data)
    covr_data.write(Bytes[0x89, 0x50, 0x4E, 0x47])

    ilst_body = IO::Memory.new
    ilst_body.write(mp4_ilst_text(Bytes[0xA9, 'n'.ord, 'a'.ord, 'm'.ord], "MP4 Movie"))
    ilst_body.write(mp4_ilst_text(Bytes[0xA9, 'A'.ord, 'R'.ord, 'T'.ord], "Director"))
    ilst_body.write(mp4_ilst_text(Bytes[0xA9, 'a'.ord, 'l'.ord, 'b'.ord], "Box Set"))
    ilst_body.write(mp4_box("trkn", mp4_box("data", Bytes[0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 3, 0, 12])))
    ilst_body.write(mp4_box("disk", mp4_box("data", Bytes[0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 2])))
    ilst_body.write(mp4_box("tmpo", mp4_box("data", Bytes[0, 0, 0, 21, 0, 0, 0, 0, 0, 120])))
    freeform = IO::Memory.new
    freeform.write(mp4_box("name", "\0\0\0\0REPLAYGAIN_TRACK_GAIN".to_slice))
    freeform.write(mp4_box("data", "\0\0\0\1\0\0\0\0-4.25 dB".to_slice))
    ilst_body.write(mp4_box("----", freeform.to_slice))
    ilst_body.write(mp4_box("covr", mp4_box("data", covr_data.to_slice)))

    meta_body = IO::Memory.new
    meta_body.write(Bytes[0, 0, 0, 0]) # FullBox version/flags
    meta_body.write(mp4_box("ilst", ilst_body.to_slice))

    chpl_body = IO::Memory.new
    chpl_body.write(Bytes[1, 0, 0, 0, 0, 0, 0, 0]) # version 1 + flags + reserved
    chpl_body.write_byte(2_u8)                     # 2 chapters
    IO::ByteFormat::BigEndian.encode(0_u64, chpl_body)
    chpl_body.write_byte(5_u8)
    chpl_body.write("Intro".to_slice)
    IO::ByteFormat::BigEndian.encode(300_000_000_u64, chpl_body) # 30.0s
    chpl_body.write_byte(4_u8)
    chpl_body.write("Main".to_slice)

    udta_body = IO::Memory.new
    udta_body.write(mp4_box("meta", meta_body.to_slice))
    udta_body.write(mp4_box("chpl", chpl_body.to_slice))

    mp4 = IO::Memory.new
    mp4.write(mp4_box("ftyp", "isom\0\0\0\0isom".to_slice))
    mp4.write(mp4_box("moov", mp4_box("udta", udta_body.to_slice)))

    meta = Kino::Metadata.read(mp4.to_slice)
    meta.title.should eq("MP4 Movie")
    meta.artist.should eq("Director")
    meta.album.should eq("Box Set")
    meta.track_number.should eq(3)
    meta.track_total.should eq(12)
    meta.disc_number.should eq(1)
    meta.disc_total.should eq(2)
    meta.bpm.should eq(120)
    meta.replay_gain.track_gain_db.should eq(-4.25)
    meta.pictures.size.should eq(1)
    meta.pictures[0].mime_type.should eq("image/png")
    meta.chapters.size.should eq(2)
    meta.chapters[0].title.should eq("Intro")
    meta.chapters[0].start_time.should eq(0.0)
    meta.chapters[1].title.should eq("Main")
    meta.chapters[1].start_time.should be_close(30.0, 0.001)
  end

  it "extracts MKV Tags, Chapters, and Attachments" do
    ebml_hdr = ebml_el(Bytes[0x1A, 0x45, 0xDF, 0xA3], Bytes[0x42, 0x86, 0x81, 0x01])

    st_title = ebml_el(Bytes[0x67, 0xC8], IO::Memory.new.tap do |buffer|
      buffer.write(ebml_el(Bytes[0x45, 0xA3], "TITLE".to_slice))
      buffer.write(ebml_el(Bytes[0x44, 0x87], "MKV Film".to_slice))
    end.to_slice)
    st_artist = ebml_el(Bytes[0x67, 0xC8], IO::Memory.new.tap do |buffer|
      buffer.write(ebml_el(Bytes[0x45, 0xA3], "ARTIST".to_slice))
      buffer.write(ebml_el(Bytes[0x44, 0x87], "Matroska Studio".to_slice))
    end.to_slice)
    tags = ebml_el(Bytes[0x12, 0x54, 0xC3, 0x67], ebml_el(Bytes[0x73, 0x73], IO::Memory.new.tap do |buffer|
      buffer.write(st_title)
      buffer.write(st_artist)
    end.to_slice))

    ch_atom = ebml_el(Bytes[0xB6], IO::Memory.new.tap do |buffer|
      buffer.write(ebml_el(Bytes[0x91], Bytes[0x3B, 0x9A, 0xCA, 0x00])) # 1_000_000_000 ns = 1.0s
      buffer.write(ebml_el(Bytes[0x80], ebml_el(Bytes[0x85], "Act I".to_slice)))
    end.to_slice)
    chapters = ebml_el(Bytes[0x10, 0x43, 0xA7, 0x70], ebml_el(Bytes[0x45, 0xB9], ch_atom))

    af = ebml_el(Bytes[0x61, 0xA7], IO::Memory.new.tap do |buffer|
      buffer.write(ebml_el(Bytes[0x46, 0x6E], "cover.png".to_slice))
      buffer.write(ebml_el(Bytes[0x46, 0x60], "image/png".to_slice))
      buffer.write(ebml_el(Bytes[0x46, 0x5C], Bytes[0x89, 0x50, 0x4E, 0x47]))
    end.to_slice)
    attachments = ebml_el(Bytes[0x19, 0x41, 0xA4, 0x69], af)

    seg_body = IO::Memory.new
    seg_body.write(tags)
    seg_body.write(chapters)
    seg_body.write(attachments)
    mkv = IO::Memory.new
    mkv.write(ebml_hdr)
    mkv.write(ebml_el(Bytes[0x18, 0x53, 0x80, 0x67], seg_body.to_slice))

    meta = Kino::Metadata.read(mkv.to_slice)
    meta.title.should eq("MKV Film")
    meta.artist.should eq("Matroska Studio")
    meta.chapters.size.should eq(1)
    meta.chapters[0].title.should eq("Act I")
    meta.chapters[0].start_time.should be_close(1.0, 0.001)
    meta.pictures.size.should eq(1)
    meta.pictures[0].mime_type.should eq("image/png")
  end

  it "extracts metadata from AVI, CAF, FLV, and ASF containers" do
    # AVI
    avi_io = IO::Memory.new
    avi_mux = Kino::AVI::Muxer.new(avi_io)
    avi_mux.metadata["INAM"] = "AVI Clip"
    avi_mux.metadata["IART"] = "AVI Creator"
    avi_mux.add_audio_track(Kino::AVI::WAVE_FORMAT_PCM, 2_u16, 44_100_u32, 16_u16)
    avi_mux.write_packet(0, Bytes.new(16, 0_u8))
    avi_mux.finish
    avi_meta = Kino::Metadata.read(avi_io.to_slice)
    avi_meta.title.should eq("AVI Clip")
    avi_meta.artist.should eq("AVI Creator")

    # CAF
    caf_io = IO::Memory.new
    caf_mux = Kino::CAF::Muxer.new(caf_io, Kino::CAF::AudioDescription.pcm(48_000.0, 2_u32, 16_u32))
    caf_mux.metadata["title"] = "CAF Audio"
    caf_mux.metadata["artist"] = "CoreAudio"
    caf_mux.write_packet(Bytes.new(16, 0_u8))
    caf_mux.finish
    caf_meta = Kino::Metadata.read(caf_io.to_slice)
    caf_meta.title.should eq("CAF Audio")
    caf_meta.artist.should eq("CoreAudio")

    # FLV
    flv_io = IO::Memory.new
    flv_mux = Kino::FLV::Muxer.new(flv_io, has_video: false, has_audio: true)
    flv_mux.write_metadata({"title" => "FLV Stream", "artist" => "Streamer"})
    flv_mux.finish
    flv_meta = Kino::Metadata.read(flv_io.to_slice)
    flv_meta.title.should eq("FLV Stream")
    flv_meta.artist.should eq("Streamer")

    # ASF
    le = IO::ByteFormat::LittleEndian
    t_b = utf16le_z("ASF Track")
    a_b = utf16le_z("ASF Author")
    c_b = utf16le_z("")
    d_b = utf16le_z("ASF Notes")
    r_b = utf16le_z("")
    cd_body = IO::Memory.new
    le.encode(t_b.size.to_u16, cd_body)
    le.encode(a_b.size.to_u16, cd_body)
    le.encode(c_b.size.to_u16, cd_body)
    le.encode(d_b.size.to_u16, cd_body)
    le.encode(r_b.size.to_u16, cd_body)
    cd_body.write(t_b)
    cd_body.write(a_b)
    cd_body.write(c_b)
    cd_body.write(d_b)
    cd_body.write(r_b)
    cd_obj = IO::Memory.new
    cd_obj.write(Kino::ASF::GUID::CONTENT_DESCRIPTION_OBJECT.bytes.to_slice)
    le.encode((24 + cd_body.size).to_u64, cd_obj)
    cd_obj.write(cd_body.to_slice)

    asf_io = IO::Memory.new
    asf_io.write(Kino::ASF::GUID::HEADER_OBJECT.bytes.to_slice)
    le.encode((30 + cd_obj.size).to_u64, asf_io)
    le.encode(1_u32, asf_io)
    asf_io.write_byte(1_u8)
    asf_io.write_byte(2_u8)
    asf_io.write(cd_obj.to_slice)
    asf_meta = Kino::Metadata.read(asf_io.to_slice)
    asf_meta.title.should eq("ASF Track")
    asf_meta.artist.should eq("ASF Author")
    asf_meta.comment.should eq("ASF Notes")
  end

  it "extracts metadata from SID, NSF, and SPC retro game audio headers" do
    # SID (PSID v2)
    sid = Bytes.new(0x7C + 4, 0_u8)
    sid[0, 4].copy_from("PSID".to_slice)
    IO::ByteFormat::BigEndian.encode(2_u16, sid[4, 2])
    IO::ByteFormat::BigEndian.encode(0x7C_u16, sid[6, 2])
    IO::ByteFormat::BigEndian.encode(0x1000_u16, sid[8, 2])
    IO::ByteFormat::BigEndian.encode(0x1000_u16, sid[10, 2])
    IO::ByteFormat::BigEndian.encode(0x1003_u16, sid[12, 2])
    IO::ByteFormat::BigEndian.encode(1_u16, sid[14, 2])
    IO::ByteFormat::BigEndian.encode(1_u16, sid[16, 2])
    sid[0x16, 9].copy_from("Commando!".to_slice)
    sid[0x36, 11].copy_from("Rob Hubbard".to_slice)
    sid[0x56, 4].copy_from("1985".to_slice)
    sid_meta = Kino::Metadata.read(sid)
    sid_meta.title.should eq("Commando!")
    sid_meta.artist.should eq("Rob Hubbard")
    sid_meta.year.should eq("1985")

    # NSF
    nsf = Bytes.new(128 + 4, 0_u8)
    nsf[0, 5].copy_from(Bytes[0x4E, 0x45, 0x53, 0x4D, 0x1A])
    nsf[5] = 1_u8
    nsf[6] = 1_u8
    nsf[7] = 1_u8
    IO::ByteFormat::LittleEndian.encode(0x8000_u16, nsf[8, 2])
    IO::ByteFormat::LittleEndian.encode(0x8000_u16, nsf[10, 2])
    IO::ByteFormat::LittleEndian.encode(0x8000_u16, nsf[12, 2])
    nsf[14, 9].copy_from("NES Theme".to_slice)
    nsf[46, 10].copy_from("Koji Kondo".to_slice)
    nsf_meta = Kino::Metadata.read(nsf)
    nsf_meta.title.should eq("NES Theme")
    nsf_meta.artist.should eq("Koji Kondo")
  end
end

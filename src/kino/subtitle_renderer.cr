require "./subtitle"

{% if flag?(:darwin) %}
  @[Link(framework: "CoreFoundation")]
  @[Link(framework: "CoreGraphics")]
  @[Link(framework: "CoreText")]
  lib LibCoreTextSub
    alias CFTypeRef = Void*
    alias CFStringRef = Void*
    alias CFAttributedStringRef = Void*
    alias CFMutableAttributedStringRef = Void*
    alias CFNumberRef = Void*
    alias CTFontRef = Void*
    alias CTLineRef = Void*
    alias CGContextRef = Void*
    alias CGColorSpaceRef = Void*
    alias CGColorRef = Void*
    alias CGFloat = Float64
    alias CFIndex = Int64
    alias CFStringEncoding = UInt32
    alias CTFontSymbolicTraits = UInt32

    K_CF_STRING_ENCODING_UTF8     = 0x08000100_u32
    K_CF_NUMBER_SINT32_TYPE       =          3_i64
    K_CF_NUMBER_FLOAT64_TYPE      =         13_i64
    K_CT_FONT_TRAIT_ITALIC        = 1_u32 << 0
    K_CT_FONT_TRAIT_BOLD          = 1_u32 << 1
    K_CG_IMAGE_ALPHA_PREMULT_LAST = 1_u32
    K_CG_LINE_JOIN_ROUND          = 1_i32

    struct CFRange
      location : CFIndex
      length : CFIndex
    end

    struct CGPoint
      x : CGFloat
      y : CGFloat
    end

    struct CGSize
      width : CGFloat
      height : CGFloat
    end

    struct CGRect
      origin : CGPoint
      size : CGSize
    end

    $kCTFontAttributeName : CFStringRef
    $kCTForegroundColorAttributeName : CFStringRef
    $kCTUnderlineStyleAttributeName : CFStringRef
    $kCTStrokeWidthAttributeName : CFStringRef
    $kCTStrokeColorAttributeName : CFStringRef

    fun cf_release = CFRelease(cf : CFTypeRef) : Void
    fun cf_string_create_with_bytes = CFStringCreateWithBytes(
      alloc : Void*,
      bytes : UInt8*,
      num_bytes : CFIndex,
      encoding : CFStringEncoding,
      is_external_representation : UInt8,
    ) : CFStringRef
    fun cf_string_get_length = CFStringGetLength(str : CFStringRef) : CFIndex
    fun cf_attributed_string_create_mutable = CFAttributedStringCreateMutable(alloc : Void*, max_length : CFIndex) : CFMutableAttributedStringRef
    fun cf_attributed_string_replace_string = CFAttributedStringReplaceString(astr : CFMutableAttributedStringRef, range : CFRange, str : CFStringRef) : Void
    fun cf_attributed_string_set_attribute = CFAttributedStringSetAttribute(astr : CFMutableAttributedStringRef, range : CFRange, attr_name : CFStringRef, value : CFTypeRef) : Void
    fun cf_attributed_string_get_length = CFAttributedStringGetLength(astr : CFAttributedStringRef) : CFIndex
    fun cf_number_create = CFNumberCreate(alloc : Void*, the_type : CFIndex, value_ptr : Void*) : CFNumberRef

    fun ct_font_create_with_name = CTFontCreateWithName(name : CFStringRef, size : CGFloat, matrix : Void*) : CTFontRef
    fun ct_font_create_copy_with_symbolic_traits = CTFontCreateCopyWithSymbolicTraits(
      font : CTFontRef,
      size : CGFloat,
      matrix : Void*,
      sym_trait_value : CTFontSymbolicTraits,
      sym_trait_mask : CTFontSymbolicTraits,
    ) : CTFontRef
    fun ct_line_create_with_attributed_string = CTLineCreateWithAttributedString(attr_string : CFAttributedStringRef) : CTLineRef
    fun ct_line_get_typographic_bounds = CTLineGetTypographicBounds(
      line : CTLineRef,
      ascent : CGFloat*,
      descent : CGFloat*,
      leading : CGFloat*,
    ) : Float64
    fun ct_line_draw = CTLineDraw(line : CTLineRef, context : CGContextRef) : Void

    fun cg_color_space_create_device_rgb = CGColorSpaceCreateDeviceRGB : CGColorSpaceRef
    fun cg_color_space_release = CGColorSpaceRelease(space : CGColorSpaceRef) : Void
    fun cg_color_create = CGColorCreate(space : CGColorSpaceRef, components : CGFloat*) : CGColorRef
    fun cg_color_release = CGColorRelease(color : CGColorRef) : Void
    fun cg_bitmap_context_create = CGBitmapContextCreate(
      data : Void*,
      width : LibC::SizeT,
      height : LibC::SizeT,
      bits_per_component : LibC::SizeT,
      bytes_per_row : LibC::SizeT,
      space : CGColorSpaceRef,
      bitmap_info : UInt32,
    ) : CGContextRef
    fun cg_context_release = CGContextRelease(c : CGContextRef) : Void
    fun cg_context_save_g_state = CGContextSaveGState(c : CGContextRef) : Void
    fun cg_context_restore_g_state = CGContextRestoreGState(c : CGContextRef) : Void
    fun cg_context_set_text_position = CGContextSetTextPosition(c : CGContextRef, x : CGFloat, y : CGFloat) : Void
    fun cg_context_set_rgb_fill_color = CGContextSetRGBFillColor(c : CGContextRef, r : CGFloat, g : CGFloat, b : CGFloat, a : CGFloat) : Void
    fun cg_context_set_line_join = CGContextSetLineJoin(c : CGContextRef, join : Int32) : Void
    fun cg_context_fill_rect = CGContextFillRect(c : CGContextRef, rect : CGRect) : Void
    fun cg_context_set_allows_antialiasing = CGContextSetAllowsAntialiasing(c : CGContextRef, allows : Bool) : Void
    fun cg_context_set_should_antialias = CGContextSetShouldAntialias(c : CGContextRef, should : Bool) : Void
    fun cg_context_set_allows_font_smoothing = CGContextSetAllowsFontSmoothing(c : CGContextRef, allows : Bool) : Void
    fun cg_context_set_should_smooth_fonts = CGContextSetShouldSmoothFonts(c : CGContextRef, should : Bool) : Void
  end
{% end %}

module Kino::Subtitle
  # A rendered subtitle overlay texture in tightly packed straight-alpha `RGBA8`.
  struct Texture
    getter x : Int32
    getter y : Int32
    getter width : Int32
    getter height : Int32
    getter rgba : Bytes

    def initialize(@x : Int32, @y : Int32, @width : Int32, @height : Int32, @rgba : Bytes)
    end

    def empty? : Bool
      @width <= 0 || @height <= 0 || @rgba.empty?
    end

    def to_frame(pts : Float64 = 0.0) : Kino::Video::Frame
      Kino::Video::Frame.from_rgba(@rgba, @width, @height, pts: pts)
    end

    def composite_onto(frame : Kino::Video::Frame) : Kino::Video::Frame
      frame.composite_rgba(@rgba, @x, @y, @width, @height)
    end
  end

  # Renders `Kino::Subtitle::Cue` arrays into tightly packed RGBA8 `Texture`s.
  #
  # - On macOS/iOS (`flag?(:darwin)`), `Backend::Auto` selects the native
  #   `CoreText` + `CoreGraphics` anti-aliased text rasterizer.
  # - On all platforms (or when `Backend::Software` is requested), a pure-Crystal
  #   software rasterizer with an embedded 8x16 bitmap font is used.
  # - Bitmap cues (`Cue#bitmap`, e.g. Blu-ray PGS and DVD VobSub) are composited
  #   directly with nearest-neighbor scaling when `play_res_x`/`play_res_y`
  #   differs from the target frame dimensions.
  class Renderer
    enum Backend
      Auto
      CoreText
      Software
    end

    getter backend : Backend

    @effective_backend : Backend

    def initialize(*, @backend : Backend = Backend::Auto)
      @effective_backend = resolve_backend(@backend)
    end

    def backend_name : String
      case @effective_backend
      in .core_text? then "CoreText"
      in .software?  then "Software"
      in .auto?      then "Software"
      end
    end

    def render(
      cues : Array(Cue),
      width : Int32,
      height : Int32,
      *,
      time : Float64 = 0.0,
      play_res_x : Int32? = nil,
      play_res_y : Int32? = nil,
      full_frame : Bool = false,
    ) : Texture?
      return if cues.empty? || width <= 0 || height <= 0

      # Stable sort by layer
      ordered = cues.each_with_index.to_a.sort_by! { |pair| {pair[0].layer, pair[1]} }.map(&.[0])

      canvas = Bytes.new(width * height * 4, 0_u8)

      ordered.each do |cue|
        alpha = cue.alpha_at(time)
        next if alpha <= 0.0

        res_x = cue.play_res_x || play_res_x || width
        res_y = cue.play_res_y || play_res_y || height
        res_x = width if res_x <= 0
        res_y = height if res_y <= 0

        if bm = cue.bitmap
          composite_bitmap_overlay(canvas, width, height, bm, res_x, res_y, alpha)
        else
          spans = effective_spans(cue)
          next if spans.empty?

          case @effective_backend
          in .core_text?
            {% if flag?(:darwin) %}
              render_cue_coretext(canvas, width, height, cue, spans, time, res_x, res_y, alpha)
            {% else %}
              render_cue_software(canvas, width, height, cue, spans, time, res_x, res_y, alpha)
            {% end %}
          in .software?, .auto?
            render_cue_software(canvas, width, height, cue, spans, time, res_x, res_y, alpha)
          end
        end
      end

      if full_frame
        return Texture.new(0, 0, width, height, canvas)
      end

      crop_to_bounds(canvas, width, height)
    end

    private def resolve_backend(requested : Backend) : Backend
      {% if flag?(:darwin) %}
        case requested
        in .auto?, .core_text? then Backend::CoreText
        in .software?          then Backend::Software
        end
      {% else %}
        case requested
        in .auto?, .software? then Backend::Software
        in .core_text?
          raise Error.new("CoreText subtitle renderer backend is only available on macOS/iOS")
        end
      {% end %}
    end

    private def effective_spans(cue : Cue) : Array(Span)
      if !cue.spans.empty?
        cue.spans
      elsif !cue.plain_text.empty?
        [Span.new(cue.plain_text, Style.new(alignment: cue.alignment))]
      else
        [] of Span
      end
    end

    # Splits a cue's styled spans on newline characters into logical lines.
    private def split_spans_into_lines(spans : Array(Span)) : Array(Array(Span))
      lines = [[] of Span]
      spans.each do |sp|
        parts = sp.text.split('\n', remove_empty: false)
        parts.each_with_index do |part, idx|
          lines << ([] of Span) if idx > 0
          lines.last << Span.new(part, sp.style) unless part.empty?
        end
      end
      lines
    end

    # Computes the top-left `(x, y)` of a text block of size `(block_w, block_h)`
    # given alignment `1..9`, margins, and optional `\pos`/`\move` anchor.
    private def compute_block_origin(
      alignment : Int32,
      block_w : Float64,
      block_h : Float64,
      width : Int32,
      height : Int32,
      margin_l : Float64,
      margin_r : Float64,
      margin_v : Float64,
      pos : {Float64, Float64}?,
      res_x : Int32,
      res_y : Int32,
    ) : {Float64, Float64}
      al = alignment.clamp(1, 9)
      h_align = (al - 1) % 3  # 0 = left, 1 = center, 2 = right
      v_align = (al - 1) // 3 # 0 = bottom, 1 = middle, 2 = top

      if p = pos
        ax = p[0] * width.to_f64 / res_x.to_f64
        ay = p[1] * height.to_f64 / res_y.to_f64

        x = case h_align
            when 0 then ax
            when 1 then ax - block_w * 0.5
            else        ax - block_w
            end
        y = case v_align
            when 0 then ay - block_h
            when 1 then ay - block_h * 0.5
            else        ay
            end
        {x, y}
      else
        x = case h_align
            when 0 then margin_l
            when 1 then (width.to_f64 - block_w) * 0.5
            else        width.to_f64 - margin_r - block_w
            end
        y = case v_align
            when 0 then height.to_f64 - margin_v - block_h
            when 1 then (height.to_f64 - block_h) * 0.5
            else        margin_v
            end
        {x, y}
      end
    end

    private def align_line_x(alignment : Int32, block_x : Float64, block_w : Float64, line_w : Float64) : Float64
      h_align = (alignment.clamp(1, 9) - 1) % 3
      case h_align
      when 0 then block_x
      when 1 then block_x + (block_w - line_w) * 0.5
      else        block_x + (block_w - line_w)
      end
    end

    # Composites a bitmap overlay (e.g. PGS) onto `canvas` with nearest-neighbor
    # scaling when `(res_x, res_y)` differs from `(width, height)`.
    private def composite_bitmap_overlay(
      canvas : Bytes,
      width : Int32,
      height : Int32,
      bm : BitmapOverlay,
      res_x : Int32,
      res_y : Int32,
      alpha_mul : Float64,
    ) : Nil
      return if bm.width <= 0 || bm.height <= 0 || bm.rgba.size < bm.width * bm.height * 4

      sx = width.to_f64 / res_x.to_f64
      sy = height.to_f64 / res_y.to_f64

      dst_x0 = (bm.x.to_f64 * sx).round.to_i32
      dst_y0 = (bm.y.to_f64 * sy).round.to_i32
      dst_w = Math.max(1, (bm.width.to_f64 * sx).round.to_i32)
      dst_h = Math.max(1, (bm.height.to_f64 * sy).round.to_i32)

      y_start = Math.max(0, dst_y0)
      y_end = Math.min(height, dst_y0 + dst_h)
      x_start = Math.max(0, dst_x0)
      x_end = Math.min(width, dst_x0 + dst_w)
      return if x_start >= x_end || y_start >= y_end

      (y_start...y_end).each do |dy|
        src_y = ((dy - dst_y0).to_f64 * bm.height.to_f64 / dst_h.to_f64).to_i32.clamp(0, bm.height - 1)
        src_row = src_y * bm.width * 4
        dst_row = dy * width * 4

        (x_start...x_end).each do |dx|
          src_x = ((dx - dst_x0).to_f64 * bm.width.to_f64 / dst_w.to_f64).to_i32.clamp(0, bm.width - 1)
          s = src_row + src_x * 4
          sa = (bm.rgba[s + 3].to_f64 * alpha_mul).round.to_i32.clamp(0, 255)
          next if sa == 0

          blend_pixel_over(canvas, dst_row + dx * 4, bm.rgba[s], bm.rgba[s + 1], bm.rgba[s + 2], sa.to_u8)
        end
      end
    end

    # Porter-Duff source-over alpha blend of straight-alpha `(sr, sg, sb, sa)` onto `canvas[off..off+3]`.
    private def blend_pixel_over(canvas : Bytes, off : Int32, sr : UInt8, sg : UInt8, sb : UInt8, sa : UInt8) : Nil
      return if sa == 0_u8
      da = canvas[off + 3]
      if sa == 255_u8 || da == 0_u8
        canvas[off] = sr
        canvas[off + 1] = sg
        canvas[off + 2] = sb
        canvas[off + 3] = sa
        return
      end

      sa_f = sa.to_f64 / 255.0
      da_f = da.to_f64 / 255.0
      inv_sa = 1.0 - sa_f
      out_a = sa_f + da_f * inv_sa
      return if out_a <= 0.0

      dr = canvas[off].to_f64
      dg = canvas[off + 1].to_f64
      db = canvas[off + 2].to_f64

      canvas[off] = ((sr.to_f64 * sa_f + dr * da_f * inv_sa) / out_a).round.to_i32.clamp(0, 255).to_u8
      canvas[off + 1] = ((sg.to_f64 * sa_f + dg * da_f * inv_sa) / out_a).round.to_i32.clamp(0, 255).to_u8
      canvas[off + 2] = ((sb.to_f64 * sa_f + db * da_f * inv_sa) / out_a).round.to_i32.clamp(0, 255).to_u8
      canvas[off + 3] = (out_a * 255.0).round.to_i32.clamp(0, 255).to_u8
    end

    private def crop_to_bounds(canvas : Bytes, width : Int32, height : Int32) : Texture?
      min_x = width
      min_y = height
      max_x = -1
      max_y = -1

      height.times do |y|
        row_off = y * width * 4
        width.times do |x|
          if canvas[row_off + x * 4 + 3] != 0_u8
            min_x = x if x < min_x
            max_x = x if x > max_x
            min_y = y if y < min_y
            max_y = y if y > max_y
          end
        end
      end

      return if max_x < min_x || max_y < min_y

      crop_w = max_x - min_x + 1
      crop_h = max_y - min_y + 1
      cropped = Bytes.new(crop_w * crop_h * 4)
      row_bytes = crop_w * 4

      crop_h.times do |row|
        src_off = ((min_y + row) * width + min_x) * 4
        cropped[row * row_bytes, row_bytes].copy_from(canvas[src_off, row_bytes])
      end

      Texture.new(min_x, min_y, crop_w, crop_h, cropped)
    end

    # =========================================================================
    # macOS / iOS CoreText + CoreGraphics Backend
    # =========================================================================
    {% if flag?(:darwin) %}
      private struct CTLineEntry
        getter fill_line : LibCoreTextSub::CTLineRef
        getter stroke_line : LibCoreTextSub::CTLineRef?
        getter shadow_line : LibCoreTextSub::CTLineRef?
        getter width : Float64
        getter ascent : Float64
        getter descent : Float64
        getter leading : Float64
        getter strikeout : Bool
        getter strikeout_color : Color

        def initialize(
          @fill_line : LibCoreTextSub::CTLineRef,
          @stroke_line : LibCoreTextSub::CTLineRef?,
          @shadow_line : LibCoreTextSub::CTLineRef?,
          @width : Float64,
          @ascent : Float64,
          @descent : Float64,
          @leading : Float64,
          @strikeout : Bool,
          @strikeout_color : Color,
        )
        end

        def line_height : Float64
          h = @ascent + @descent + @leading
          h > 0.0 ? h : 16.0
        end

        def release : Nil
          LibCoreTextSub.cf_release(@fill_line) unless @fill_line.null?
          if sl = @stroke_line
            LibCoreTextSub.cf_release(sl) unless sl.null?
          end
          if sh = @shadow_line
            LibCoreTextSub.cf_release(sh) unless sh.null?
          end
        end
      end

      private def render_cue_coretext(
        canvas : Bytes,
        width : Int32,
        height : Int32,
        cue : Cue,
        spans : Array(Span),
        time : Float64,
        res_x : Int32,
        res_y : Int32,
        alpha_mul : Float64,
      ) : Nil
        scale_y = height.to_f64 / res_y.to_f64
        scale_x = width.to_f64 / res_x.to_f64
        base_style = spans.first.style

        lines_spans = split_spans_into_lines(spans)
        return if lines_spans.empty?

        cs = LibCoreTextSub.cg_color_space_create_device_rgb
        return if cs.null?

        ct_lines = [] of CTLineEntry
        begin
          lines_spans.each do |line_spans|
            next if line_spans.empty?
            ct_lines << build_ct_line(line_spans, scale_y, cs)
          end
          return if ct_lines.empty?

          line_gap = 2.0 * scale_y
          block_w = ct_lines.max_of(&.width)
          block_h = ct_lines.sum(&.line_height) + line_gap * Math.max(0, ct_lines.size - 1)

          margin_l = base_style.margin_l.to_f64 * scale_x
          margin_r = base_style.margin_r.to_f64 * scale_x
          margin_v = base_style.margin_v.to_f64 * scale_y

          block_x, block_y = compute_block_origin(
            cue.alignment,
            block_w,
            block_h,
            width,
            height,
            margin_l,
            margin_r,
            margin_v,
            cue.position_at(time),
            res_x,
            res_y,
          )

          # Render into a temporary premultiplied RGBA8 CG bitmap context
          cg_buf = Bytes.new(width * height * 4, 0_u8)
          ctx = LibCoreTextSub.cg_bitmap_context_create(
            cg_buf.to_unsafe.as(Void*),
            width.to_u64,
            height.to_u64,
            8_u64,
            (width * 4).to_u64,
            cs,
            LibCoreTextSub::K_CG_IMAGE_ALPHA_PREMULT_LAST,
          )
          return if ctx.null?

          begin
            LibCoreTextSub.cg_context_set_allows_antialiasing(ctx, true)
            LibCoreTextSub.cg_context_set_should_antialias(ctx, true)
            LibCoreTextSub.cg_context_set_allows_font_smoothing(ctx, true)
            LibCoreTextSub.cg_context_set_should_smooth_fonts(ctx, true)
            LibCoreTextSub.cg_context_set_line_join(ctx, LibCoreTextSub::K_CG_LINE_JOIN_ROUND)

            # Optional opaque background box (ASS BorderStyle == 3)
            if base_style.border_style == 3 && base_style.back_color.a > 0
              pad = Math.max(4.0, base_style.outline * scale_y)
              bc = base_style.back_color
              LibCoreTextSub.cg_context_set_rgb_fill_color(
                ctx,
                bc.r.to_f64 / 255.0,
                bc.g.to_f64 / 255.0,
                bc.b.to_f64 / 255.0,
                bc.a.to_f64 / 255.0,
              )
              rect = LibCoreTextSub::CGRect.new(
                origin: LibCoreTextSub::CGPoint.new(
                  x: block_x - pad,
                  y: height.to_f64 - (block_y + block_h + pad),
                ),
                size: LibCoreTextSub::CGSize.new(
                  width: block_w + pad * 2.0,
                  height: block_h + pad * 2.0,
                ),
              )
              LibCoreTextSub.cg_context_fill_rect(ctx, rect)
            end

            shadow_px = base_style.shadow > 0.0 ? base_style.shadow * scale_y : 0.0
            cur_y = block_y

            ct_lines.each do |entry|
              lx = align_line_x(cue.alignment, block_x, block_w, entry.width)
              baseline_top = cur_y + entry.ascent
              cg_baseline_y = height.to_f64 - baseline_top

              # 1. Shadow pass
              if shadow_px > 0.0
                if sh_line = entry.shadow_line
                  LibCoreTextSub.cg_context_set_text_position(ctx, lx + shadow_px, cg_baseline_y - shadow_px)
                  LibCoreTextSub.ct_line_draw(sh_line, ctx)
                end
              end

              # 2. Outline stroke pass
              if st_line = entry.stroke_line
                LibCoreTextSub.cg_context_set_text_position(ctx, lx, cg_baseline_y)
                LibCoreTextSub.ct_line_draw(st_line, ctx)
              end

              # 3. Primary fill pass
              LibCoreTextSub.cg_context_set_text_position(ctx, lx, cg_baseline_y)
              LibCoreTextSub.ct_line_draw(entry.fill_line, ctx)

              # 4. Strikeout bar if requested
              if entry.strikeout
                sc = entry.strikeout_color
                LibCoreTextSub.cg_context_set_rgb_fill_color(
                  ctx,
                  sc.r.to_f64 / 255.0,
                  sc.g.to_f64 / 255.0,
                  sc.b.to_f64 / 255.0,
                  sc.a.to_f64 / 255.0,
                )
                bar_h = Math.max(1.0, (entry.ascent * 0.08))
                bar_rect = LibCoreTextSub::CGRect.new(
                  origin: LibCoreTextSub::CGPoint.new(x: lx, y: cg_baseline_y + entry.ascent * 0.3),
                  size: LibCoreTextSub::CGSize.new(width: entry.width, height: bar_h),
                )
                LibCoreTextSub.cg_context_fill_rect(ctx, bar_rect)
              end

              cur_y += entry.line_height + line_gap
            end
          ensure
            LibCoreTextSub.cg_context_release(ctx)
          end

          # Unpremultiply CG buffer and composite onto straight-alpha canvas with fade alpha
          pixel_count = width * height
          pixel_count.times do |i|
            off = i * 4
            pa = cg_buf[off + 3].to_i32
            next if pa == 0

            r = pa == 255 ? cg_buf[off] : ((cg_buf[off].to_i32 * 255 + (pa >> 1)) // pa).clamp(0, 255).to_u8
            g = pa == 255 ? cg_buf[off + 1] : ((cg_buf[off + 1].to_i32 * 255 + (pa >> 1)) // pa).clamp(0, 255).to_u8
            b = pa == 255 ? cg_buf[off + 2] : ((cg_buf[off + 2].to_i32 * 255 + (pa >> 1)) // pa).clamp(0, 255).to_u8
            a = alpha_mul < 1.0 ? (pa.to_f64 * alpha_mul).round.to_i32.clamp(0, 255).to_u8 : pa.to_u8
            next if a == 0_u8

            blend_pixel_over(canvas, off, r, g, b, a)
          end
        ensure
          ct_lines.each(&.release)
          LibCoreTextSub.cg_color_space_release(cs)
        end
      end

      private def build_ct_line(
        line_spans : Array(Span),
        scale_y : Float64,
        cs : LibCoreTextSub::CGColorSpaceRef,
      ) : CTLineEntry
        fill_astr = LibCoreTextSub.cf_attributed_string_create_mutable(Pointer(Void).null, 0_i64)
        stroke_astr = LibCoreTextSub.cf_attributed_string_create_mutable(Pointer(Void).null, 0_i64)
        shadow_astr = LibCoreTextSub.cf_attributed_string_create_mutable(Pointer(Void).null, 0_i64)

        has_stroke = false
        has_shadow = false
        has_strikeout = false
        strikeout_color = Color::WHITE

        begin
          line_spans.each do |sp|
            next if sp.text.empty?
            style = sp.style
            font_px = (style.font_size * scale_y).clamp(6.0, 512.0)

            cf_str = cf_string_from_crystal(sp.text)
            next if cf_str.null?
            font = create_ct_font(style.font_name, font_px, style.bold?, style.italic?)

            begin
              str_len = LibCoreTextSub.cf_string_get_length(cf_str)
              next if str_len <= 0

              # Append to fill_astr
              loc = LibCoreTextSub.cf_attributed_string_get_length(fill_astr)
              insert_range = LibCoreTextSub::CFRange.new(location: loc, length: 0_i64)
              attr_range = LibCoreTextSub::CFRange.new(location: loc, length: str_len)

              LibCoreTextSub.cf_attributed_string_replace_string(fill_astr, insert_range, cf_str)
              LibCoreTextSub.cf_attributed_string_set_attribute(fill_astr, attr_range, LibCoreTextSub.kCTFontAttributeName, font)

              fg_color = create_cg_color(cs, style.primary_color)
              begin
                LibCoreTextSub.cf_attributed_string_set_attribute(fill_astr, attr_range, LibCoreTextSub.kCTForegroundColorAttributeName, fg_color)
              ensure
                LibCoreTextSub.cg_color_release(fg_color)
              end

              if style.underline?
                u_val = 1_i32
                u_num = LibCoreTextSub.cf_number_create(Pointer(Void).null, LibCoreTextSub::K_CF_NUMBER_SINT32_TYPE, pointerof(u_val).as(Void*))
                begin
                  LibCoreTextSub.cf_attributed_string_set_attribute(fill_astr, attr_range, LibCoreTextSub.kCTUnderlineStyleAttributeName, u_num)
                ensure
                  LibCoreTextSub.cf_release(u_num)
                end
              end

              if style.strikeout?
                has_strikeout = true
                strikeout_color = style.primary_color
              end

              # Append to stroke_astr
              s_loc = LibCoreTextSub.cf_attributed_string_get_length(stroke_astr)
              s_ins = LibCoreTextSub::CFRange.new(location: s_loc, length: 0_i64)
              s_rng = LibCoreTextSub::CFRange.new(location: s_loc, length: str_len)
              LibCoreTextSub.cf_attributed_string_replace_string(stroke_astr, s_ins, cf_str)
              LibCoreTextSub.cf_attributed_string_set_attribute(stroke_astr, s_rng, LibCoreTextSub.kCTFontAttributeName, font)

              if style.outline > 0.0 && style.border_style != 3
                has_stroke = true
                # Positive stroke width in % of font point size (2x for full outer outline)
                stroke_pct = ((style.outline * scale_y) / font_px) * 200.0
                stroke_pct = stroke_pct.clamp(1.0, 40.0)
                sw_num = LibCoreTextSub.cf_number_create(Pointer(Void).null, LibCoreTextSub::K_CF_NUMBER_FLOAT64_TYPE, pointerof(stroke_pct).as(Void*))
                sc_color = create_cg_color(cs, style.outline_color)
                begin
                  LibCoreTextSub.cf_attributed_string_set_attribute(stroke_astr, s_rng, LibCoreTextSub.kCTStrokeWidthAttributeName, sw_num)
                  LibCoreTextSub.cf_attributed_string_set_attribute(stroke_astr, s_rng, LibCoreTextSub.kCTStrokeColorAttributeName, sc_color)
                ensure
                  LibCoreTextSub.cf_release(sw_num)
                  LibCoreTextSub.cg_color_release(sc_color)
                end
              else
                tr_color = create_cg_color(cs, Color::TRANSPARENT)
                begin
                  LibCoreTextSub.cf_attributed_string_set_attribute(stroke_astr, s_rng, LibCoreTextSub.kCTForegroundColorAttributeName, tr_color)
                ensure
                  LibCoreTextSub.cg_color_release(tr_color)
                end
              end

              # Append to shadow_astr
              sh_loc = LibCoreTextSub.cf_attributed_string_get_length(shadow_astr)
              sh_ins = LibCoreTextSub::CFRange.new(location: sh_loc, length: 0_i64)
              sh_rng = LibCoreTextSub::CFRange.new(location: sh_loc, length: str_len)
              LibCoreTextSub.cf_attributed_string_replace_string(shadow_astr, sh_ins, cf_str)
              LibCoreTextSub.cf_attributed_string_set_attribute(shadow_astr, sh_rng, LibCoreTextSub.kCTFontAttributeName, font)

              sh_color_val = style.shadow > 0.0 ? style.back_color : Color::TRANSPARENT
              has_shadow = true if style.shadow > 0.0 && style.back_color.a > 0
              sh_cg = create_cg_color(cs, sh_color_val)
              begin
                LibCoreTextSub.cf_attributed_string_set_attribute(shadow_astr, sh_rng, LibCoreTextSub.kCTForegroundColorAttributeName, sh_cg)
              ensure
                LibCoreTextSub.cg_color_release(sh_cg)
              end
            ensure
              LibCoreTextSub.cf_release(font) unless font.null?
              LibCoreTextSub.cf_release(cf_str)
            end
          end

          fill_line = LibCoreTextSub.ct_line_create_with_attributed_string(fill_astr)
          stroke_line = has_stroke ? LibCoreTextSub.ct_line_create_with_attributed_string(stroke_astr) : nil
          shadow_line = has_shadow ? LibCoreTextSub.ct_line_create_with_attributed_string(shadow_astr) : nil

          ascent = 0.0
          descent = 0.0
          leading = 0.0
          line_w = LibCoreTextSub.ct_line_get_typographic_bounds(
            fill_line,
            pointerof(ascent),
            pointerof(descent),
            pointerof(leading),
          )

          CTLineEntry.new(
            fill_line: fill_line,
            stroke_line: stroke_line,
            shadow_line: shadow_line,
            width: line_w,
            ascent: ascent,
            descent: descent,
            leading: leading,
            strikeout: has_strikeout,
            strikeout_color: strikeout_color,
          )
        ensure
          LibCoreTextSub.cf_release(fill_astr)
          LibCoreTextSub.cf_release(stroke_astr)
          LibCoreTextSub.cf_release(shadow_astr)
        end
      end

      private def cf_string_from_crystal(str : String) : LibCoreTextSub::CFStringRef
        slice = str.to_slice
        LibCoreTextSub.cf_string_create_with_bytes(
          Pointer(Void).null,
          slice.to_unsafe,
          slice.size.to_i64,
          LibCoreTextSub::K_CF_STRING_ENCODING_UTF8,
          0_u8,
        )
      end

      private def create_ct_font(name : String, size : Float64, bold : Bool, italic : Bool) : LibCoreTextSub::CTFontRef
        cf_name = cf_string_from_crystal(name.empty? ? "Helvetica" : name)
        base = begin
          LibCoreTextSub.ct_font_create_with_name(cf_name, size, Pointer(Void).null)
        ensure
          LibCoreTextSub.cf_release(cf_name) unless cf_name.null?
        end

        traits = 0_u32
        traits |= LibCoreTextSub::K_CT_FONT_TRAIT_BOLD if bold
        traits |= LibCoreTextSub::K_CT_FONT_TRAIT_ITALIC if italic

        if traits != 0_u32 && !base.null?
          styled = LibCoreTextSub.ct_font_create_copy_with_symbolic_traits(
            base,
            size,
            Pointer(Void).null,
            traits,
            traits,
          )
          unless styled.null?
            LibCoreTextSub.cf_release(base)
            return styled
          end
        end

        base
      end

      private def create_cg_color(cs : LibCoreTextSub::CGColorSpaceRef, c : Color) : LibCoreTextSub::CGColorRef
        comps = StaticArray[
          c.r.to_f64 / 255.0,
          c.g.to_f64 / 255.0,
          c.b.to_f64 / 255.0,
          c.a.to_f64 / 255.0,
        ]
        LibCoreTextSub.cg_color_create(cs, comps.to_unsafe)
      end
    {% end %}

    # =========================================================================
    # Pure-Crystal Software Rasterizer Backend (All Platforms)
    # =========================================================================
    private struct SoftGlyph
      getter ch : Char
      getter style : Style
      getter x : Int32
      getter y : Int32
      getter char_w : Int32
      getter char_h : Int32

      def initialize(@ch : Char, @style : Style, @x : Int32, @y : Int32, @char_w : Int32, @char_h : Int32)
      end
    end

    private def render_cue_software(
      canvas : Bytes,
      width : Int32,
      height : Int32,
      cue : Cue,
      spans : Array(Span),
      time : Float64,
      res_x : Int32,
      res_y : Int32,
      alpha_mul : Float64,
    ) : Nil
      scale_y = height.to_f64 / res_y.to_f64
      scale_x = width.to_f64 / res_x.to_f64
      base_style = spans.first.style

      margin_l = base_style.margin_l.to_f64 * scale_x
      margin_r = base_style.margin_r.to_f64 * scale_x
      margin_v = base_style.margin_v.to_f64 * scale_y
      max_line_w = Math.max(32.0, width.to_f64 - margin_l - margin_r)

      raw_lines = split_spans_into_lines(spans)
      wrapped_lines = wrap_soft_lines(raw_lines, scale_y, max_line_w, cue.position_at(time).nil?)
      return if wrapped_lines.empty?

      line_metrics = wrapped_lines.map do |line_spans|
        lw = 0
        lh = 0
        line_spans.each do |sp|
          ch_h = Math.max(8, (sp.style.font_size * scale_y).round.to_i32)
          ch_w = Math.max(4, (ch_h * 0.5).round.to_i32)
          lw += sp.text.size * ch_w
          lh = ch_h if ch_h > lh
        end
        lh = Math.max(8, (base_style.font_size * scale_y).round.to_i32) if lh == 0
        {lw, lh}
      end

      line_gap = Math.max(2, (2.0 * scale_y).round.to_i32)
      block_w = line_metrics.max_of(&.[0]).to_f64
      block_h = (line_metrics.sum(&.[1]) + line_gap * Math.max(0, line_metrics.size - 1)).to_f64

      block_x, block_y = compute_block_origin(
        cue.alignment,
        block_w,
        block_h,
        width,
        height,
        margin_l,
        margin_r,
        margin_v,
        cue.position_at(time),
        res_x,
        res_y,
      )

      # Optional opaque background box (ASS BorderStyle == 3)
      if base_style.border_style == 3 && base_style.back_color.a > 0
        pad = Math.max(2, (base_style.outline * scale_y).round.to_i32)
        bx0 = Math.max(0, block_x.round.to_i32 - pad)
        by0 = Math.max(0, block_y.round.to_i32 - pad)
        bx1 = Math.min(width, (block_x + block_w).round.to_i32 + pad)
        by1 = Math.min(height, (block_y + block_h).round.to_i32 + pad)
        bc = base_style.back_color
        ba = (bc.a.to_f64 * alpha_mul).round.to_i32.clamp(0, 255).to_u8
        if ba > 0_u8
          (by0...by1).each do |py|
            row_off = py * width * 4
            (bx0...bx1).each do |px|
              blend_pixel_over(canvas, row_off + px * 4, bc.r, bc.g, bc.b, ba)
            end
          end
        end
      end

      # Collect positioned glyphs and compute local bounding box for fast mask rendering
      glyphs = [] of SoftGlyph
      cur_y = block_y.round.to_i32
      max_outline = 0
      max_shadow = 0

      wrapped_lines.each_with_index do |line_spans, li|
        lw, lh = line_metrics[li]
        lx = align_line_x(cue.alignment, block_x, block_w, lw.to_f64).round.to_i32
        cur_x = lx

        line_spans.each do |sp|
          ch_h = Math.max(8, (sp.style.font_size * scale_y).round.to_i32)
          ch_w = Math.max(4, (ch_h * 0.5).round.to_i32)
          out_r = sp.style.border_style == 3 ? 0 : (sp.style.outline * scale_y).round.to_i32.clamp(0, 8)
          sh_px = (sp.style.shadow * scale_y).round.to_i32.clamp(0, 12)
          max_outline = out_r if out_r > max_outline
          max_shadow = sh_px if sh_px > max_shadow

          gy_off = cur_y + (lh - ch_h)
          sp.text.each_char do |ch|
            glyphs << SoftGlyph.new(ch, sp.style, cur_x, gy_off, ch_w, ch_h)
            cur_x += ch_w
          end
        end

        cur_y += lh + line_gap
      end

      return if glyphs.empty?

      # Compute tight local mask region
      pad = max_outline + max_shadow + 4
      min_x = Math.max(0, glyphs.min_of(&.x) - pad)
      min_y = Math.max(0, glyphs.min_of(&.y) - pad)
      max_x = Math.min(width, glyphs.max_of { |g| g.x + g.char_w + (g.char_h // 4) } + pad)
      max_y = Math.min(height, glyphs.max_of { |g| g.y + g.char_h } + pad)
      return if max_x <= min_x || max_y <= min_y

      mask_w = max_x - min_x
      mask_h = max_y - min_y
      fill_mask = Bytes.new(mask_w * mask_h, 0_u8)
      fill_rgba = Bytes.new(mask_w * mask_h * 4, 0_u8)
      cue_rgba = Bytes.new(mask_w * mask_h * 4, 0_u8)

      # Rasterize glyphs into fill_mask & fill_rgba
      glyphs.each do |g|
        rasterize_soft_glyph(g, fill_mask, fill_rgba, min_x, min_y, mask_w, mask_h)
      end

      # 1. Shadow pass (into per-cue buffer at full opacity)
      if max_shadow > 0 && base_style.back_color.a > 0
        sc = base_style.back_color
        mask_h.times do |my|
          ny = my + max_shadow
          next if ny < 0 || ny >= mask_h
          m_row = my * mask_w
          c_row = ny * mask_w * 4
          mask_w.times do |mx|
            next if fill_mask[m_row + mx] == 0_u8
            nx = mx + max_shadow
            next if nx < 0 || nx >= mask_w
            blend_pixel_over(cue_rgba, c_row + nx * 4, sc.r, sc.g, sc.b, sc.a)
          end
        end
      end

      # 2. 2D Outline stroke pass (Euclidean dilation into per-cue buffer)
      if max_outline > 0 && base_style.outline_color.a > 0
        oc = base_style.outline_color
        r = max_outline
        r2 = r * r
        outline_mask = Bytes.new(mask_w * mask_h, 0_u8)
        mask_h.times do |my|
          m_row = my * mask_w
          mask_w.times do |mx|
            next if fill_mask[m_row + mx] == 0_u8
            (-r..r).each do |oy|
              ny = my + oy
              next if ny < 0 || ny >= mask_h
              oy2 = oy * oy
              o_row = ny * mask_w
              (-r..r).each do |ox|
                next if ox * ox + oy2 > r2
                nx = mx + ox
                next if nx < 0 || nx >= mask_w
                outline_mask[o_row + nx] = 255_u8
              end
            end
          end
        end

        mask_h.times do |my|
          o_row = my * mask_w
          c_row = my * mask_w * 4
          mask_w.times do |mx|
            next if outline_mask[o_row + mx] == 0_u8
            blend_pixel_over(cue_rgba, c_row + mx * 4, oc.r, oc.g, oc.b, oc.a)
          end
        end
      end

      # 3. Primary glyph fill pass (into per-cue buffer)
      mask_h.times do |my|
        m_row = my * mask_w
        c_row = my * mask_w * 4
        mask_w.times do |mx|
          next if fill_mask[m_row + mx] == 0_u8
          f_off = (m_row + mx) * 4
          fa = fill_rgba[f_off + 3]
          next if fa == 0_u8
          blend_pixel_over(cue_rgba, c_row + mx * 4, fill_rgba[f_off], fill_rgba[f_off + 1], fill_rgba[f_off + 2], fa)
        end
      end

      # 4. Composite flattened cue buffer onto main canvas with cue fade alpha applied once
      mask_h.times do |my|
        dy = min_y + my
        next if dy < 0 || dy >= height
        s_row = my * mask_w * 4
        d_row = dy * width * 4
        mask_w.times do |mx|
          dx = min_x + mx
          next if dx < 0 || dx >= width
          s_off = s_row + mx * 4
          sa_raw = cue_rgba[s_off + 3]
          next if sa_raw == 0_u8
          sa = alpha_mul < 1.0 ? (sa_raw.to_f64 * alpha_mul).round.to_i32.clamp(0, 255).to_u8 : sa_raw
          next if sa == 0_u8
          blend_pixel_over(canvas, d_row + dx * 4, cue_rgba[s_off], cue_rgba[s_off + 1], cue_rgba[s_off + 2], sa)
        end
      end
    end

    private def wrap_soft_lines(
      lines : Array(Array(Span)),
      scale_y : Float64,
      max_width : Float64,
      allow_wrap : Bool,
    ) : Array(Array(Span))
      return lines unless allow_wrap

      result = [] of Array(Span)
      lines.each do |line_spans|
        if line_spans.empty?
          result << line_spans
          next
        end

        cur_line = [] of Span
        cur_w = 0.0

        line_spans.each do |sp|
          ch_h = Math.max(8, (sp.style.font_size * scale_y).round.to_i32)
          ch_w = Math.max(4, (ch_h * 0.5).round.to_i32).to_f64

          words = sp.text.split(/(\s+)/)
          words.each do |word|
            next if word.empty?
            w_px = word.size.to_f64 * ch_w
            if cur_w > 0.0 && cur_w + w_px > max_width && !word.blank?
              result << cur_line
              cur_line = [] of Span
              cur_w = 0.0
            end
            next if cur_w == 0.0 && word.blank? && !cur_line.empty?
            cur_line << Span.new(word, sp.style)
            cur_w += w_px
          end
        end

        result << cur_line unless cur_line.empty?
      end
      result
    end

    private def rasterize_soft_glyph(
      g : SoftGlyph,
      fill_mask : Bytes,
      fill_rgba : Bytes,
      min_x : Int32,
      min_y : Int32,
      mask_w : Int32,
      mask_h : Int32,
    ) : Nil
      code = g.ch.ord
      glyph = glyph_rows(code)

      c = g.style.primary_color
      bold = g.style.bold?
      italic = g.style.italic?
      underline = g.style.underline?
      strikeout = g.style.strikeout?

      g.char_h.times do |py|
        gy = (py * 16) // g.char_h
        row_bits = glyph[gy]
        row_bits = 0xFF_u8 if underline && gy == 14
        row_bits = 0xFF_u8 if strikeout && gy == 7

        shear_x = italic ? (((15 - gy) * g.char_w) // 32) : 0
        my = g.y + py - min_y
        next if my < 0 || my >= mask_h

        g.char_w.times do |px|
          gx = (px * 8) // g.char_w
          bit = (row_bits >> (7 - gx)) & 1_u8
          if bit == 0_u8 && bold && gx > 0
            bit = (row_bits >> (8 - gx)) & 1_u8
          end
          next if bit == 0_u8

          mx = g.x + px + shear_x - min_x
          next if mx < 0 || mx >= mask_w

          idx = my * mask_w + mx
          fill_mask[idx] = 255_u8
          f_off = idx * 4
          fill_rgba[f_off] = c.r
          fill_rgba[f_off + 1] = c.g
          fill_rgba[f_off + 2] = c.b
          fill_rgba[f_off + 3] = c.a
        end
      end
    end

    # Embedded 8x16 ASCII bitmap font for printable ASCII 32 (' ') .. 126 ('~').
    # Each glyph is 16 bytes (top to bottom, MSB = leftmost pixel).
    private FONT_8X16 = Bytes[
      # 32 ' '
      0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
      # 33 '!'
      0x00, 0x00, 0x18, 0x3C, 0x3C, 0x3C, 0x18, 0x18, 0x18, 0x00, 0x18, 0x18, 0x00, 0x00, 0x00, 0x00,
      # 34 '"'
      0x00, 0x66, 0x66, 0x66, 0x24, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
      # 35 '#'
      0x00, 0x00, 0x00, 0x6C, 0x6C, 0xFE, 0x6C, 0x6C, 0x6C, 0xFE, 0x6C, 0x6C, 0x00, 0x00, 0x00, 0x00,
      # 36 '$'
      0x18, 0x18, 0x7C, 0xC6, 0xC2, 0xC0, 0x7C, 0x06, 0x06, 0x86, 0xC6, 0x7C, 0x18, 0x18, 0x00, 0x00,
      # 37 '%'
      0x00, 0x00, 0x00, 0x00, 0xC2, 0xC6, 0x0C, 0x18, 0x30, 0x60, 0xC6, 0x86, 0x00, 0x00, 0x00, 0x00,
      # 38 '&'
      0x00, 0x00, 0x38, 0x6C, 0x6C, 0x38, 0x76, 0xDC, 0xCC, 0xCC, 0xCC, 0x76, 0x00, 0x00, 0x00, 0x00,
      # 39 '\''
      0x00, 0x30, 0x30, 0x30, 0x60, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
      # 40 '('
      0x00, 0x00, 0x0C, 0x18, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x18, 0x0C, 0x00, 0x00, 0x00, 0x00,
      # 41 ')'
      0x00, 0x00, 0x30, 0x18, 0x0C, 0x0C, 0x0C, 0x0C, 0x0C, 0x0C, 0x18, 0x30, 0x00, 0x00, 0x00, 0x00,
      # 42 '*'
      0x00, 0x00, 0x00, 0x00, 0x00, 0x66, 0x3C, 0xFF, 0x3C, 0x66, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
      # 43 '+'
      0x00, 0x00, 0x00, 0x00, 0x00, 0x18, 0x18, 0x7E, 0x18, 0x18, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
      # 44 ','
      0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x18, 0x18, 0x18, 0x30, 0x00, 0x00, 0x00,
      # 45 '-'
      0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xFE, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
      # 46 '.'
      0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x18, 0x18, 0x00, 0x00, 0x00, 0x00,
      # 47 '/'
      0x00, 0x00, 0x00, 0x00, 0x02, 0x06, 0x0C, 0x18, 0x30, 0x60, 0xC0, 0x80, 0x00, 0x00, 0x00, 0x00,
      # 48 '0'
      0x00, 0x00, 0x7C, 0xC6, 0xC6, 0xCE, 0xDE, 0xF6, 0xE6, 0xC6, 0xC6, 0x7C, 0x00, 0x00, 0x00, 0x00,
      # 49 '1'
      0x00, 0x00, 0x18, 0x38, 0x78, 0x18, 0x18, 0x18, 0x18, 0x18, 0x18, 0x7E, 0x00, 0x00, 0x00, 0x00,
      # 50 '2'
      0x00, 0x00, 0x7C, 0xC6, 0x06, 0x0C, 0x18, 0x30, 0x60, 0xC0, 0xC6, 0xFE, 0x00, 0x00, 0x00, 0x00,
      # 51 '3'
      0x00, 0x00, 0x7C, 0xC6, 0x06, 0x06, 0x3C, 0x06, 0x06, 0x06, 0xC6, 0x7C, 0x00, 0x00, 0x00, 0x00,
      # 52 '4'
      0x00, 0x00, 0x0C, 0x1C, 0x3C, 0x6C, 0xCC, 0xFE, 0x0C, 0x0C, 0x0C, 0x1E, 0x00, 0x00, 0x00, 0x00,
      # 53 '5'
      0x00, 0x00, 0xFE, 0xC0, 0xC0, 0xC0, 0xFC, 0x06, 0x06, 0x06, 0xC6, 0x7C, 0x00, 0x00, 0x00, 0x00,
      # 54 '6'
      0x00, 0x00, 0x38, 0x60, 0xC0, 0xC0, 0xFC, 0xC6, 0xC6, 0xC6, 0xC6, 0x7C, 0x00, 0x00, 0x00, 0x00,
      # 55 '7'
      0x00, 0x00, 0xFE, 0xC6, 0x06, 0x06, 0x0C, 0x18, 0x30, 0x30, 0x30, 0x30, 0x00, 0x00, 0x00, 0x00,
      # 56 '8'
      0x00, 0x00, 0x7C, 0xC6, 0xC6, 0xC6, 0x7C, 0xC6, 0xC6, 0xC6, 0xC6, 0x7C, 0x00, 0x00, 0x00, 0x00,
      # 57 '9'
      0x00, 0x00, 0x7C, 0xC6, 0xC6, 0xC6, 0x7E, 0x06, 0x06, 0x06, 0x0C, 0x78, 0x00, 0x00, 0x00, 0x00,
      # 58 ':'
      0x00, 0x00, 0x00, 0x00, 0x18, 0x18, 0x00, 0x00, 0x00, 0x18, 0x18, 0x00, 0x00, 0x00, 0x00, 0x00,
      # 59 ';'
      0x00, 0x00, 0x00, 0x00, 0x18, 0x18, 0x00, 0x00, 0x00, 0x18, 0x18, 0x30, 0x00, 0x00, 0x00, 0x00,
      # 60 '<'
      0x00, 0x00, 0x00, 0x06, 0x0C, 0x18, 0x30, 0x60, 0x30, 0x18, 0x0C, 0x06, 0x00, 0x00, 0x00, 0x00,
      # 61 '='
      0x00, 0x00, 0x00, 0x00, 0x00, 0x7E, 0x00, 0x00, 0x7E, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
      # 62 '>'
      0x00, 0x00, 0x00, 0x60, 0x30, 0x18, 0x0C, 0x06, 0x0C, 0x18, 0x30, 0x60, 0x00, 0x00, 0x00, 0x00,
      # 63 '?'
      0x00, 0x00, 0x7C, 0xC6, 0xC6, 0x0C, 0x18, 0x18, 0x18, 0x00, 0x18, 0x18, 0x00, 0x00, 0x00, 0x00,
      # 64 '@'
      0x00, 0x00, 0x00, 0x7C, 0xC6, 0xC6, 0xDE, 0xDE, 0xDE, 0xDC, 0xC0, 0x7C, 0x00, 0x00, 0x00, 0x00,
      # 65 'A'
      0x00, 0x00, 0x10, 0x38, 0x6C, 0xC6, 0xC6, 0xFE, 0xC6, 0xC6, 0xC6, 0xC6, 0x00, 0x00, 0x00, 0x00,
      # 66 'B'
      0x00, 0x00, 0xFC, 0x66, 0x66, 0x66, 0x7C, 0x66, 0x66, 0x66, 0x66, 0xFC, 0x00, 0x00, 0x00, 0x00,
      # 67 'C'
      0x00, 0x00, 0x3C, 0x66, 0xC2, 0xC0, 0xC0, 0xC0, 0xC0, 0xC2, 0x66, 0x3C, 0x00, 0x00, 0x00, 0x00,
      # 68 'D'
      0x00, 0x00, 0xF8, 0x6C, 0x66, 0x66, 0x66, 0x66, 0x66, 0x66, 0x6C, 0xF8, 0x00, 0x00, 0x00, 0x00,
      # 69 'E'
      0x00, 0x00, 0xFE, 0x66, 0x62, 0x68, 0x78, 0x68, 0x60, 0x62, 0x66, 0xFE, 0x00, 0x00, 0x00, 0x00,
      # 70 'F'
      0x00, 0x00, 0xFE, 0x66, 0x62, 0x68, 0x78, 0x68, 0x60, 0x60, 0x60, 0xF0, 0x00, 0x00, 0x00, 0x00,
      # 71 'G'
      0x00, 0x00, 0x3C, 0x66, 0xC2, 0xC0, 0xC0, 0xDE, 0xC6, 0xC6, 0x66, 0x3A, 0x00, 0x00, 0x00, 0x00,
      # 72 'H'
      0x00, 0x00, 0xC6, 0xC6, 0xC6, 0xC6, 0xFE, 0xC6, 0xC6, 0xC6, 0xC6, 0xC6, 0x00, 0x00, 0x00, 0x00,
      # 73 'I'
      0x00, 0x00, 0x3C, 0x18, 0x18, 0x18, 0x18, 0x18, 0x18, 0x18, 0x18, 0x3C, 0x00, 0x00, 0x00, 0x00,
      # 74 'J'
      0x00, 0x00, 0x1E, 0x0C, 0x0C, 0x0C, 0x0C, 0x0C, 0xCC, 0xCC, 0xCC, 0x78, 0x00, 0x00, 0x00, 0x00,
      # 75 'K'
      0x00, 0x00, 0xE6, 0x66, 0x66, 0x6C, 0x78, 0x78, 0x6C, 0x66, 0x66, 0xE6, 0x00, 0x00, 0x00, 0x00,
      # 76 'L'
      0x00, 0x00, 0xF0, 0x60, 0x60, 0x60, 0x60, 0x60, 0x60, 0x62, 0x66, 0xFE, 0x00, 0x00, 0x00, 0x00,
      # 77 'M'
      0x00, 0x00, 0xC6, 0xEE, 0xFE, 0xFE, 0xD6, 0xC6, 0xC6, 0xC6, 0xC6, 0xC6, 0x00, 0x00, 0x00, 0x00,
      # 78 'N'
      0x00, 0x00, 0xC6, 0xE6, 0xF6, 0xFE, 0xDE, 0xCE, 0xC6, 0xC6, 0xC6, 0xC6, 0x00, 0x00, 0x00, 0x00,
      # 79 'O'
      0x00, 0x00, 0x7C, 0xC6, 0xC6, 0xC6, 0xC6, 0xC6, 0xC6, 0xC6, 0xC6, 0x7C, 0x00, 0x00, 0x00, 0x00,
      # 80 'P'
      0x00, 0x00, 0xFC, 0x66, 0x66, 0x66, 0x7C, 0x60, 0x60, 0x60, 0x60, 0xF0, 0x00, 0x00, 0x00, 0x00,
      # 81 'Q'
      0x00, 0x00, 0x7C, 0xC6, 0xC6, 0xC6, 0xC6, 0xC6, 0xC6, 0xD6, 0xDE, 0x7C, 0x0E, 0x00, 0x00, 0x00,
      # 82 'R'
      0x00, 0x00, 0xFC, 0x66, 0x66, 0x66, 0x7C, 0x6C, 0x66, 0x66, 0x66, 0xE6, 0x00, 0x00, 0x00, 0x00,
      # 83 'S'
      0x00, 0x00, 0x7C, 0xC6, 0xC6, 0x60, 0x38, 0x0C, 0x06, 0xC6, 0xC6, 0x7C, 0x00, 0x00, 0x00, 0x00,
      # 84 'T'
      0x00, 0x00, 0x7E, 0x7E, 0x5A, 0x18, 0x18, 0x18, 0x18, 0x18, 0x18, 0x3C, 0x00, 0x00, 0x00, 0x00,
      # 85 'U'
      0x00, 0x00, 0xC6, 0xC6, 0xC6, 0xC6, 0xC6, 0xC6, 0xC6, 0xC6, 0xC6, 0x7C, 0x00, 0x00, 0x00, 0x00,
      # 86 'V'
      0x00, 0x00, 0xC6, 0xC6, 0xC6, 0xC6, 0xC6, 0xC6, 0xC6, 0x6C, 0x38, 0x10, 0x00, 0x00, 0x00, 0x00,
      # 87 'W'
      0x00, 0x00, 0xC6, 0xC6, 0xC6, 0xC6, 0xD6, 0xD6, 0xD6, 0xFE, 0xEE, 0x6C, 0x00, 0x00, 0x00, 0x00,
      # 88 'X'
      0x00, 0x00, 0xC6, 0xC6, 0x6C, 0x7C, 0x38, 0x38, 0x7C, 0x6C, 0xC6, 0xC6, 0x00, 0x00, 0x00, 0x00,
      # 89 'Y'
      0x00, 0x00, 0x66, 0x66, 0x66, 0x66, 0x3C, 0x18, 0x18, 0x18, 0x18, 0x3C, 0x00, 0x00, 0x00, 0x00,
      # 90 'Z'
      0x00, 0x00, 0xFE, 0xC6, 0x86, 0x0C, 0x18, 0x30, 0x60, 0xC2, 0xC6, 0xFE, 0x00, 0x00, 0x00, 0x00,
      # 91 '['
      0x00, 0x00, 0x3C, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x3C, 0x00, 0x00, 0x00, 0x00,
      # 92 '\\'
      0x00, 0x00, 0x00, 0x80, 0xC0, 0xE0, 0x70, 0x38, 0x1C, 0x0E, 0x06, 0x02, 0x00, 0x00, 0x00, 0x00,
      # 93 ']'
      0x00, 0x00, 0x3C, 0x0C, 0x0C, 0x0C, 0x0C, 0x0C, 0x0C, 0x0C, 0x0C, 0x3C, 0x00, 0x00, 0x00, 0x00,
      # 94 '^'
      0x10, 0x38, 0x6C, 0xC6, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
      # 95 '_'
      0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xFF, 0x00, 0x00,
      # 96 '`'
      0x30, 0x30, 0x18, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
      # 97 'a'
      0x00, 0x00, 0x00, 0x00, 0x00, 0x78, 0x0C, 0x7C, 0xCC, 0xCC, 0xCC, 0x76, 0x00, 0x00, 0x00, 0x00,
      # 98 'b'
      0x00, 0x00, 0xE0, 0x60, 0x60, 0x78, 0x6C, 0x66, 0x66, 0x66, 0x66, 0xDC, 0x00, 0x00, 0x00, 0x00,
      # 99 'c'
      0x00, 0x00, 0x00, 0x00, 0x00, 0x7C, 0xC6, 0xC0, 0xC0, 0xC0, 0xC6, 0x7C, 0x00, 0x00, 0x00, 0x00,
      # 100 'd'
      0x00, 0x00, 0x1C, 0x0C, 0x0C, 0x3C, 0x6C, 0xCC, 0xCC, 0xCC, 0xCC, 0x76, 0x00, 0x00, 0x00, 0x00,
      # 101 'e'
      0x00, 0x00, 0x00, 0x00, 0x00, 0x7C, 0xC6, 0xFE, 0xC0, 0xC0, 0xC6, 0x7C, 0x00, 0x00, 0x00, 0x00,
      # 102 'f'
      0x00, 0x00, 0x38, 0x6C, 0x64, 0x60, 0xF0, 0x60, 0x60, 0x60, 0x60, 0xF0, 0x00, 0x00, 0x00, 0x00,
      # 103 'g'
      0x00, 0x00, 0x00, 0x00, 0x00, 0x76, 0xCC, 0xCC, 0xCC, 0xCC, 0xCC, 0x7C, 0x0C, 0xCC, 0x78, 0x00,
      # 104 'h'
      0x00, 0x00, 0xE0, 0x60, 0x60, 0x6C, 0x76, 0x66, 0x66, 0x66, 0x66, 0xE6, 0x00, 0x00, 0x00, 0x00,
      # 105 'i'
      0x00, 0x00, 0x18, 0x18, 0x00, 0x38, 0x18, 0x18, 0x18, 0x18, 0x18, 0x3C, 0x00, 0x00, 0x00, 0x00,
      # 106 'j'
      0x00, 0x00, 0x06, 0x06, 0x00, 0x0E, 0x06, 0x06, 0x06, 0x06, 0x06, 0x06, 0x66, 0x66, 0x3C, 0x00,
      # 107 'k'
      0x00, 0x00, 0xE0, 0x60, 0x60, 0x66, 0x6C, 0x78, 0x78, 0x6C, 0x66, 0xE6, 0x00, 0x00, 0x00, 0x00,
      # 108 'l'
      0x00, 0x00, 0x38, 0x18, 0x18, 0x18, 0x18, 0x18, 0x18, 0x18, 0x18, 0x3C, 0x00, 0x00, 0x00, 0x00,
      # 109 'm'
      0x00, 0x00, 0x00, 0x00, 0x00, 0xEC, 0xFE, 0xD6, 0xD6, 0xD6, 0xD6, 0xC6, 0x00, 0x00, 0x00, 0x00,
      # 110 'n'
      0x00, 0x00, 0x00, 0x00, 0x00, 0xDC, 0x66, 0x66, 0x66, 0x66, 0x66, 0x66, 0x00, 0x00, 0x00, 0x00,
      # 111 'o'
      0x00, 0x00, 0x00, 0x00, 0x00, 0x7C, 0xC6, 0xC6, 0xC6, 0xC6, 0xC6, 0x7C, 0x00, 0x00, 0x00, 0x00,
      # 112 'p'
      0x00, 0x00, 0x00, 0x00, 0x00, 0xDC, 0x66, 0x66, 0x66, 0x66, 0x66, 0x7C, 0x60, 0x60, 0xF0, 0x00,
      # 113 'q'
      0x00, 0x00, 0x00, 0x00, 0x00, 0x76, 0xCC, 0xCC, 0xCC, 0xCC, 0xCC, 0x7C, 0x0C, 0x0C, 0x1E, 0x00,
      # 114 'r'
      0x00, 0x00, 0x00, 0x00, 0x00, 0xDC, 0x76, 0x66, 0x60, 0x60, 0x60, 0xF0, 0x00, 0x00, 0x00, 0x00,
      # 115 's'
      0x00, 0x00, 0x00, 0x00, 0x00, 0x7C, 0xC6, 0x60, 0x38, 0x0C, 0xC6, 0x7C, 0x00, 0x00, 0x00, 0x00,
      # 116 't'
      0x00, 0x00, 0x10, 0x30, 0x30, 0xFC, 0x30, 0x30, 0x30, 0x30, 0x36, 0x1C, 0x00, 0x00, 0x00, 0x00,
      # 117 'u'
      0x00, 0x00, 0x00, 0x00, 0x00, 0xCC, 0xCC, 0xCC, 0xCC, 0xCC, 0xCC, 0x76, 0x00, 0x00, 0x00, 0x00,
      # 118 'v'
      0x00, 0x00, 0x00, 0x00, 0x00, 0x66, 0x66, 0x66, 0x66, 0x66, 0x3C, 0x18, 0x00, 0x00, 0x00, 0x00,
      # 119 'w'
      0x00, 0x00, 0x00, 0x00, 0x00, 0xC6, 0xC6, 0xD6, 0xD6, 0xD6, 0xFE, 0x6C, 0x00, 0x00, 0x00, 0x00,
      # 120 'x'
      0x00, 0x00, 0x00, 0x00, 0x00, 0xC6, 0x6C, 0x38, 0x38, 0x38, 0x6C, 0xC6, 0x00, 0x00, 0x00, 0x00,
      # 121 'y'
      0x00, 0x00, 0x00, 0x00, 0x00, 0xC6, 0xC6, 0xC6, 0xC6, 0xC6, 0xC6, 0x7E, 0x06, 0x0C, 0xF8, 0x00,
      # 122 'z'
      0x00, 0x00, 0x00, 0x00, 0x00, 0xFE, 0xCC, 0x18, 0x30, 0x60, 0xC6, 0xFE, 0x00, 0x00, 0x00, 0x00,
      # 123 '{'
      0x00, 0x00, 0x0E, 0x18, 0x18, 0x18, 0x70, 0x18, 0x18, 0x18, 0x18, 0x0E, 0x00, 0x00, 0x00, 0x00,
      # 124 '|'
      0x00, 0x00, 0x18, 0x18, 0x18, 0x18, 0x00, 0x18, 0x18, 0x18, 0x18, 0x18, 0x00, 0x00, 0x00, 0x00,
      # 125 '}'
      0x00, 0x00, 0x70, 0x18, 0x18, 0x18, 0x0E, 0x18, 0x18, 0x18, 0x18, 0x70, 0x00, 0x00, 0x00, 0x00,
      # 126 '~'
      0x00, 0x00, 0x76, 0xDC, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    ]

    # Resolves an 8x16 glyph bitmap for printable ASCII, Latin-1 Supplement
    # (accented Western European letters & symbols), and common Unicode
    # punctuation / musical notes.
    private def glyph_rows(code : Int32) : StaticArray(UInt8, 16)
      if code >= 32 && code <= 126
        return ascii_glyph(code)
      end

      # Composed Latin-1 accented letters (base ASCII + diacritic)
      if composed = composed_latin1_glyph(code)
        return composed
      end

      if extra = EXTRA_GLYPHS[code]?
        return extra
      end

      ascii_glyph('?'.ord)
    end

    private def ascii_glyph(code : Int32) : StaticArray(UInt8, 16)
      off = (code - 32) * 16
      StaticArray(UInt8, 16).new { |i| FONT_8X16[off + i] }
    end

    private def composed_latin1_glyph(code : Int32) : StaticArray(UInt8, 16)?
      base, accent = case code
                     when 0x00C0 then {'A', :grave}
                     when 0x00C1 then {'A', :acute}
                     when 0x00C2 then {'A', :circumflex}
                     when 0x00C3 then {'A', :tilde}
                     when 0x00C4 then {'A', :diaeresis}
                     when 0x00C5 then {'A', :ring}
                     when 0x00C7 then {'C', :cedilla}
                     when 0x00C8 then {'E', :grave}
                     when 0x00C9 then {'E', :acute}
                     when 0x00CA then {'E', :circumflex}
                     when 0x00CB then {'E', :diaeresis}
                     when 0x00CC then {'I', :grave}
                     when 0x00CD then {'I', :acute}
                     when 0x00CE then {'I', :circumflex}
                     when 0x00CF then {'I', :diaeresis}
                     when 0x00D1 then {'N', :tilde}
                     when 0x00D2 then {'O', :grave}
                     when 0x00D3 then {'O', :acute}
                     when 0x00D4 then {'O', :circumflex}
                     when 0x00D5 then {'O', :tilde}
                     when 0x00D6 then {'O', :diaeresis}
                     when 0x00D8 then {'O', :slash}
                     when 0x00D9 then {'U', :grave}
                     when 0x00DA then {'U', :acute}
                     when 0x00DB then {'U', :circumflex}
                     when 0x00DC then {'U', :diaeresis}
                     when 0x00DD then {'Y', :acute}
                     when 0x00E0 then {'a', :grave}
                     when 0x00E1 then {'a', :acute}
                     when 0x00E2 then {'a', :circumflex}
                     when 0x00E3 then {'a', :tilde}
                     when 0x00E4 then {'a', :diaeresis}
                     when 0x00E5 then {'a', :ring}
                     when 0x00E7 then {'c', :cedilla}
                     when 0x00E8 then {'e', :grave}
                     when 0x00E9 then {'e', :acute}
                     when 0x00EA then {'e', :circumflex}
                     when 0x00EB then {'e', :diaeresis}
                     when 0x00EC then {'i', :grave}
                     when 0x00ED then {'i', :acute}
                     when 0x00EE then {'i', :circumflex}
                     when 0x00EF then {'i', :diaeresis}
                     when 0x00F1 then {'n', :tilde}
                     when 0x00F2 then {'o', :grave}
                     when 0x00F3 then {'o', :acute}
                     when 0x00F4 then {'o', :circumflex}
                     when 0x00F5 then {'o', :tilde}
                     when 0x00F6 then {'o', :diaeresis}
                     when 0x00F8 then {'o', :slash}
                     when 0x00F9 then {'u', :grave}
                     when 0x00FA then {'u', :acute}
                     when 0x00FB then {'u', :circumflex}
                     when 0x00FC then {'u', :diaeresis}
                     when 0x00FD then {'y', :acute}
                     when 0x00FF then {'y', :diaeresis}
                     else             return nil
                     end

      rows = ascii_glyph(base.ord)
      if base == 'i'
        rows[2] = 0_u8
        rows[3] = 0_u8
      end

      upper = base >= 'A' && base <= 'Z'
      top = upper ? 0 : 2
      case accent
      when :grave
        rows[top] |= 0x30_u8
        rows[top + 1] |= 0x18_u8
      when :acute
        rows[top] |= 0x0C_u8
        rows[top + 1] |= 0x18_u8
      when :circumflex
        rows[top] |= 0x18_u8
        rows[top + 1] |= 0x3C_u8
      when :tilde
        rows[top] |= 0x36_u8
        rows[top + 1] |= 0x6C_u8
      when :diaeresis
        rows[top + 1] |= 0x66_u8
      when :ring
        rows[top] |= 0x18_u8
        rows[top + 1] |= 0x24_u8
      when :cedilla
        rows[12] |= 0x18_u8
        rows[13] |= 0x0C_u8
        rows[14] |= 0x38_u8
      when :slash
        rows[4] |= 0x06_u8
        rows[5] |= 0x0C_u8
        rows[6] |= 0x18_u8
        rows[7] |= 0x30_u8
        rows[8] |= 0x60_u8
        rows[9] |= 0xC0_u8
      end
      rows
    end

    private EXTRA_GLYPHS = {
      0x00A0 => StaticArray[0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8], # NBSP
      0x00A1 => StaticArray[0x00_u8, 0x00_u8, 0x18_u8, 0x18_u8, 0x00_u8, 0x18_u8, 0x18_u8, 0x18_u8, 0x3C_u8, 0x3C_u8, 0x3C_u8, 0x18_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8], # ¡
      0x00A3 => StaticArray[0x00_u8, 0x00_u8, 0x3C_u8, 0x66_u8, 0x60_u8, 0x60_u8, 0xF8_u8, 0x60_u8, 0x60_u8, 0x60_u8, 0x66_u8, 0xFC_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8], # £
      0x00A5 => StaticArray[0x00_u8, 0x00_u8, 0x66_u8, 0x66_u8, 0x66_u8, 0x3C_u8, 0x7E_u8, 0x18_u8, 0x7E_u8, 0x18_u8, 0x18_u8, 0x18_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8], # ¥
      0x00A9 => StaticArray[0x00_u8, 0x00_u8, 0x3C_u8, 0x42_u8, 0x99_u8, 0xA5_u8, 0xA1_u8, 0xA1_u8, 0xA5_u8, 0x99_u8, 0x42_u8, 0x3C_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8], # ©
      0x00AB => StaticArray[0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x36_u8, 0x6C_u8, 0xD8_u8, 0x6C_u8, 0x36_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8], # «
      0x00B0 => StaticArray[0x00_u8, 0x00_u8, 0x38_u8, 0x6C_u8, 0x6C_u8, 0x38_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8], # °
      0x00B7 => StaticArray[0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x18_u8, 0x18_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8], # ·
      0x00BB => StaticArray[0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x6C_u8, 0x36_u8, 0x1B_u8, 0x36_u8, 0x6C_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8], # »
      0x00BF => StaticArray[0x00_u8, 0x00_u8, 0x18_u8, 0x18_u8, 0x00_u8, 0x18_u8, 0x18_u8, 0x30_u8, 0x60_u8, 0xC6_u8, 0xC6_u8, 0x7C_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8], # ¿
      0x00C6 => StaticArray[0x00_u8, 0x00_u8, 0x3E_u8, 0x68_u8, 0xC8_u8, 0xC8_u8, 0xFC_u8, 0xC8_u8, 0xC8_u8, 0xC8_u8, 0xC8_u8, 0xCE_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8], # Æ
      0x00DF => StaticArray[0x00_u8, 0x00_u8, 0x7C_u8, 0xC6_u8, 0xC6_u8, 0xCC_u8, 0xD8_u8, 0xCC_u8, 0xC6_u8, 0xC6_u8, 0xC6_u8, 0xDC_u8, 0xC0_u8, 0x00_u8, 0x00_u8, 0x00_u8], # ß
      0x00E6 => StaticArray[0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x7C_u8, 0x12_u8, 0x7E_u8, 0x90_u8, 0x90_u8, 0x92_u8, 0x7C_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8], # æ
      0x00D7 => StaticArray[0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0xC6_u8, 0x6C_u8, 0x38_u8, 0x6C_u8, 0xC6_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8], # ×
      0x00F7 => StaticArray[0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x18_u8, 0x18_u8, 0x00_u8, 0xFE_u8, 0x00_u8, 0x18_u8, 0x18_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8], # ÷
      0x2013 => StaticArray[0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0xFE_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8], # –
      0x2014 => StaticArray[0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0xFF_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8], # —
      0x2018 => StaticArray[0x00_u8, 0x18_u8, 0x30_u8, 0x30_u8, 0x30_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8], # ‘
      0x2019 => StaticArray[0x00_u8, 0x30_u8, 0x30_u8, 0x30_u8, 0x60_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8], # ’
      0x201C => StaticArray[0x00_u8, 0x24_u8, 0x66_u8, 0x66_u8, 0x66_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8], # “
      0x201D => StaticArray[0x00_u8, 0x66_u8, 0x66_u8, 0x66_u8, 0x24_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8], # ”
      0x2022 => StaticArray[0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x18_u8, 0x3C_u8, 0x3C_u8, 0x18_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8], # •
      0x2026 => StaticArray[0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0xDB_u8, 0xDB_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8], # …
      0x20AC => StaticArray[0x00_u8, 0x00_u8, 0x3C_u8, 0x66_u8, 0x60_u8, 0xFC_u8, 0x60_u8, 0xFC_u8, 0x60_u8, 0x60_u8, 0x66_u8, 0x3C_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8], # €
      0x266A => StaticArray[0x00_u8, 0x00_u8, 0x1C_u8, 0x1E_u8, 0x16_u8, 0x10_u8, 0x10_u8, 0x10_u8, 0x70_u8, 0xF0_u8, 0xF0_u8, 0x60_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8], # ♪
      0x266B => StaticArray[0x00_u8, 0x00_u8, 0x3F_u8, 0x3F_u8, 0x21_u8, 0x21_u8, 0x21_u8, 0x21_u8, 0x63_u8, 0xE7_u8, 0xE7_u8, 0x42_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8], # ♫
    }
  end
end

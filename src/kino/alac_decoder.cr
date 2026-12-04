# ALAC decoding algorithm: Copyright (c) 2011 Apple Inc.
# Adapted in Crystal from the Apache-2.0 ALAC reference implementation.
# See ../../licenses/Apache-2.0.txt and ../../README.md.
module Kino::Audio
  # ALAC packet decoding. Configuration is the 24-byte ALACSpecificConfig
  # extracted by MP4::Reader. No native codec or subprocess is required.
  class ALACDecoder
    getter sample_rate : Int32
    getter channels : Int32
    getter bit_depth : Int32

    private class Bits
      property position : Int32 = 0

      def initialize(@data : Bytes)
      end

      def read(count : Int32) : Int64
        raise Error.new("Truncated ALAC packet") if count < 0 || count > 32 || @position.to_i64 + count > @data.size.to_i64 * 8
        value = 0_i64
        count.times do
          value = (value << 1) | ((@data[@position // 8] >> (7 - @position % 8)) & 1)
          @position += 1
        end
        value
      end

      def signed(count : Int32) : Int64
        value = read(count)
        (value << (64 - count)) >> (64 - count)
      end

      def rice(k : Int32, width : Int32, mask : Int64 = (1_i64 << k) - 1) : Int64
        prefix = 0
        while prefix < 9 && read(1) == 1
          prefix += 1
        end
        return read(width) if prefix == 9
        return prefix.to_i64 if k == 1
        value = read(k)
        if value < 2
          @position -= 1
          prefix.to_i64 * mask
        else
          prefix.to_i64 * mask + value - 1
        end
      end
    end

    @frame_length : Int32
    @pb : Int32
    @mb : Int32
    @kb : Int32

    def initialize(config : Bytes)
      raise Error.new("Invalid ALAC configuration size") unless config.size == 24
      be = IO::ByteFormat::BigEndian
      length = be.decode(UInt32, config[0, 4])
      @frame_length = length.to_i32!
      @bit_depth = config[5].to_i
      @pb, @mb, @kb = config[6].to_i, config[7].to_i, config[8].to_i
      @channels = config[9].to_i
      @sample_rate = be.decode(UInt32, config[20, 4]).to_i32!
      unless length > 0 && length <= 65536 && config[4] == 0 &&
             {16, 20, 24, 32}.includes?(@bit_depth) && {1, 2}.includes?(@channels) &&
             @kb.in?(1..31) && @sample_rate > 0
        raise Error.new("Unsupported ALAC configuration")
      end
    end

    def decode(data : Bytes) : Slice(Float32)
      bits = Bits.new(data)
      count, shifted, escape, frames = read_header(bits)
      values = Array.new(count) { Array(Int64).new(frames, 0_i64) }
      low = Array(Int64).new(frames * count, 0_i64)
      mix_shift = 0
      mix_weight = 0_i64
      if escape
        frames.times { |i| count.times { |channel| values[channel][i] = bits.signed(@bit_depth) } }
        shifted = 0
      else
        values, low, mix_shift, mix_weight = decode_compressed(bits, frames, count, shifted)
      end
      raise Error.new("Missing ALAC end element") unless bits.read(3) == 7
      scale = (1_i64 << (@bit_depth - 1)).to_f64
      Slice(Float32).new(frames * count) do |i|
        frame, channel = i // count, i % count
        value = values[channel][frame]
        if count == 2 && mix_weight != 0
          difference = values[1][frame]
          right = values[0][frame] - ((difference * mix_weight) >> mix_shift)
          value = channel == 0 ? right + difference : right
        end
        value = signed_width((value << shifted) | low[i], @bit_depth)
        (value / scale).to_f32
      end
    end

    private def read_header(bits : Bits)
      tag = bits.read(3)
      count = tag == 1 ? 2 : 1
      raise Error.new("Unsupported ALAC channel element") unless (tag == 0 || tag == 1) && count == @channels
      bits.read(4)
      raise Error.new("Invalid ALAC reserved bits") unless bits.read(12) == 0
      partial = bits.read(1) == 1
      shifted = bits.read(2).to_i * 8
      escape = bits.read(1) == 1
      frames = partial ? bits.read(32).to_i32! : @frame_length
      raise Error.new("Invalid ALAC frame length") unless frames > 0 && frames <= @frame_length
      raise Error.new("Invalid ALAC shift") if shifted == 24 || shifted >= @bit_depth
      {count, shifted, escape, frames}
    end

    private def decode_compressed(bits : Bits, frames : Int32, count : Int32, shifted : Int32)
      values = Array.new(count) { Array(Int64).new(frames, 0_i64) }
      low = Array(Int64).new(frames * count, 0_i64)
      width = @bit_depth - shifted + count - 1
      raise Error.new("Unsupported ALAC residual width") unless width.in?(1..32)
      mix_shift = bits.read(8).to_i
      mix_weight = bits.signed(8)
      raise Error.new("Invalid ALAC mixing shift") if mix_shift > 31
      params = Array.new(count) do
        mode = bits.read(4).to_i
        shift = bits.read(4).to_i
        factor = bits.read(3).to_i
        order = bits.read(5).to_i
        raise Error.new("Invalid ALAC predictor") unless {0, 15}.includes?(mode) && (order == 0 || order == 31 || (order < frames && shift > 0))
        coefs = Array.new(order) { bits.signed(16) }
        {mode, shift, factor, coefs}
      end
      low.size.times { |i| low[i] = bits.read(shifted) } if shifted > 0
      count.times do |channel|
        mode, shift, factor, coefs = params[channel]
        residuals = residuals(bits, frames, width, factor)
        predict!(residuals, [] of Int64, 31, width, 0) if mode == 15
        predict!(residuals, coefs, coefs.size, width, shift)
        values[channel] = residuals
      end
      {values, low, mix_shift, mix_weight}
    end

    private def residuals(bits : Bits, frames : Int32, width : Int32, factor : Int32) : Array(Int64)
      output = Array(Int64).new(frames, 0_i64)
      history = @mb.to_i64
      multiplier = @pb * factor // 4
      sign_modifier = 0_i64
      index = 0
      while index < frames
        k = Math.min(63 - ((history >> 9) + 3).leading_zeros_count, @kb)
        raw = bits.rice(k, width)
        value = raw + sign_modifier
        output[index] = (value & 1) == 0 ? (value + 1) >> 1 : -((value + 1) >> 1)
        index += 1
        history += multiplier * value - ((multiplier * history) >> 9)
        history = 65535_i64 if raw > 65535
        sign_modifier = 0_i64
        if history < 128 && index < frames
          k = history == 0 ? 8 : 7 - (63 - history.leading_zeros_count) + ((history + 16) >> 6).to_i
          run = bits.rice(k, 16, ((1_i64 << k) - 1) & ((1_i64 << @kb) - 1))
          raise Error.new("ALAC zero run exceeds frame") if run > frames - index
          index += run.to_i
          sign_modifier = 1_i64 if run < 65535
          history = 0_i64
        end
      end
      output
    end

    private def signed_width(value : Int64, width : Int32) : Int64
      (value << (64 - width)) >> (64 - width)
    end

    private def predict!(values : Array(Int64), coefs : Array(Int64), order : Int32, width : Int32, shift : Int32) : Nil
      return if order == 0
      if order == 31
        (1...values.size).each { |i| values[i] = signed_width(values[i] + values[i - 1], width) }
        return
      end
      (1..order).each { |i| values[i] = signed_width(values[i] + values[i - 1], width) }
      (order + 1...values.size).each do |i|
        base = values[i - order - 1]
        sum = 0_i64
        order.times { |j| sum += coefs[j] * (values[i - j - 1] - base) }
        error = values[i]
        values[i] = signed_width(error + base + ((sum + (1_i64 << (shift - 1))) >> shift), width)
        direction = error <=> 0
        next if direction == 0
        (order - 1).downto(0) do |j|
          difference = base - values[i - j - 1]
          sign = difference <=> 0
          coefs[j] = ((coefs[j] - direction * sign).to_i16!).to_i64
          error -= (order - j) * ((direction * sign * difference) >> shift)
          break if error * direction <= 0
        end
      end
    end
  end
end

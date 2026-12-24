# frozen_string_literal: true

require "zlib"

# Images made in code, so that no picture file has to be committed, and a reader
# of their sizes that does not go through the library under test.
module TestImages
  GIF = "R0lGODlhAQABAIAAAP///wAAACH5BAEAAAAALAAAAAABAAEAAAICRAEAOw==".unpack1("m")
  WEBP = "UklGRhoAAABXRUJQVlA4TA0AAAAvAAAAEAcQERGIiP4HAA==".unpack1("m")
  PNG_SIGNATURE = "\x89PNG\r\n\x1A\n".b
  # The frame headers of JPEG, which carry the size. C4, C8 and CC are not frames.
  JPEG_FRAMES = [*0xC0..0xCF] - [0xC4, 0xC8, 0xCC]

  module_function

  def chunk(type, data)
    [data.bytesize].pack("N") + type.b + data.b + [Zlib.crc32(type.b + data.b)].pack("N")
  end

  # An RGB PNG of one colour, or of noise that does not compress.
  def png(width, height, noise: false)
    random = Random.new(20)
    flat = "\x40\x80\xC0".b * width unless noise
    raw = Array.new(height) { "\0".b + (flat || random.bytes(width * 3)) }.join
    PNG_SIGNATURE + chunk("IHDR", [width, height, 8, 2, 0, 0, 0].pack("NNC5")) +
      chunk("IDAT", Zlib::Deflate.deflate(raw, Zlib::BEST_SPEED)) + chunk("IEND", "")
  end

  # A small still PNG that takes exactly +bytesize+ bytes.
  def png_of(bytesize)
    plain = png(4, 4)
    body = plain.byteslice(0, plain.bytesize - 12)
    padding = "note\0".b + ("x".b * (bytesize - plain.bytesize - 17))
    body + chunk("tEXt", padding) + chunk("IEND", "")
  end

  # A PNG whose header claims a size its few bytes of data do not have.
  def png_claiming(width, height)
    PNG_SIGNATURE + chunk("IHDR", [width, height, 8, 2, 0, 0, 0].pack("NNC5")) +
      chunk("IDAT", Zlib::Deflate.deflate("\0" * 64)) + chunk("IEND", "")
  end

  def bmp(width, height)
    row = ("\x10\x20\x30".b * width).ljust((width * 3 + 3) / 4 * 4, "\0".b)
    pixels = row * height
    ["BM", 54 + pixels.bytesize, 0, 54, 40, width, height, 1, 24, 0, pixels.bytesize, 2835, 2835, 0, 0]
      .pack("a2VVVVl<l<vvVVl<l<VV") + pixels
  end

  # A JPEG of one colour. +orientation+ adds the EXIF tag that says how to turn it.
  def jpeg(width, height, orientation: nil)
    require "ratatui"
    data = Ratatui::ImageData.fit(png(width, height), max_width: width, max_height: height,
                                                      max_bytes: 1 << 30, formats: ["image/jpeg"]).data
    return data unless orientation

    exif = "Exif\0\0II".b + [42, 8, 1, 0x0112, 3, 1, orientation, 0, 0].pack("vVvvvVvvV")
    data.byteslice(0, 2) + "\xFF\xE1".b + [exif.bytesize + 2].pack("n") + exif + data.byteslice(2..)
  end

  # [width, height] as the header of a PNG or a JPEG states it.
  def size_of(bytes)
    return bytes.unpack("NN", offset: 16) if bytes.start_with?(PNG_SIGNATURE)

    position = 2
    while position + 9 <= bytes.bytesize
      marker = bytes.getbyte(position + 1)
      return bytes.unpack("nn", offset: position + 5).reverse if JPEG_FRAMES.include?(marker)

      position += 2 + bytes.unpack1("n", offset: position + 2)
    end
    raise "no size found"
  end
end

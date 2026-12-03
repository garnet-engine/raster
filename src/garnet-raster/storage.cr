require "base64"
require "random/secure"

module Garnet::Raster
  # Saves documents as a JSON manifest plus one image file per layer and
  # mask, and loads them back.
  #
  # `hero.paint.json` keeps its side files in `hero.paint/`. Pixel layers
  # are PNG (`rgba8`, `gray8`, `gray16`, and `indexed8` with the palette in
  # the file), cropped to their content with the offset in the manifest;
  # `rgba16f` layers are OpenEXR. Side file names carry a content hash, so
  # saving writes new files under temporary names, renames them into
  # place, then renames the manifest over the old one: a reader sees the
  # old document or the new one, never a mix. Side files the new manifest
  # no longer names are deleted last.
  module Storage
    # The side-file directory of *path* (`a/hero.paint.json` → `a/hero.paint`).
    def self.side_directory(path : String) : String
      path.ends_with?(".json") ? path.rchop(".json") : "#{path}.files"
    end

    def self.save(document : Document, path : String) : Nil
      directory = side_directory(path)
      Dir.mkdir_p(directory)
      files = {} of String => Bytes
      manifest = manifest(document, files)
      files.each do |name, bytes|
        target = File.join(directory, name)
        next if File.exists?(target) && File.size(target) == bytes.size
        write_atomic(target, bytes)
      end
      write_atomic(path, manifest.to_slice)
      Dir.each_child(directory) do |child|
        next if files.has_key?(child)
        next unless child.ends_with?(".png") || child.ends_with?(".exr") || child.includes?(".tmp-")
        File.delete(File.join(directory, child))
      end
    end

    def self.load(path : String) : Document
      text = File.read(path)
      directory = side_directory(path)
      json = JSON.parse(text)
      unless json["format"]?.try(&.as_s?) == Document::FORMAT
        raise Error.new("invalid_file", "#{path} is not a #{Document::FORMAT} document", path: "format",
          expected: Document::FORMAT, actual: json["format"]?.try(&.to_json))
      end
      palette = json["palette"]?.try { |colors| Palette.from_json(colors.to_json) }
      document = Document.new(json["width"].as_i, json["height"].as_i, PixelFormat.from_name(json["color_mode"].as_s), palette)
      document.base_dir = File.dirname(path)
      json["layers"].as_a.each { |entry| document.root.insert(document.root.children.size, read_layer(document, entry, directory)) }
      document.validate
      document.layers_changed
      document
    rescue error : KeyError | TypeCastError | JSON::ParseException
      raise Error.new("invalid_file", "Malformed document #{path}: #{error.message}")
    end

    # The manifest JSON. With *files*, encodes each layer's pixels into it
    # (name → bytes) and names them in the manifest; without, describes
    # each layer's content bounds instead.
    def self.manifest(document : Document, files : Hash(String, Bytes)?) : String
      JSON.build(2) do |json|
        json.object do
          json.field "format", Document::FORMAT
          json.field "width", document.width
          json.field "height", document.height
          json.field "color_mode", document.format.json_name
          document.palette.try { |palette| json.field "palette", palette }
          json.field "layers" do
            json.array { document.root.children.each { |layer| write_layer(json, layer, files) } }
          end
        end
      end + "\n"
    end

    private def self.write_layer(json : JSON::Builder, layer : Layer, files : Hash(String, Bytes)?) : Nil
      json.object do
        json.field "id", layer.id
        json.field "name", layer.name
        json.field "kind", layer.kind
        json.field "blend", layer.blend
        json.field "opacity", layer.opacity
        json.field "visible", layer.visible?
        json.field "locked", layer.locked?
        case layer
        when PixelLayer
          json.field "format", layer.image.format
          json.field "alpha_locked", layer.alpha_locked? if layer.alpha_locked?
          json.field "clip", layer.clip? if layer.clip?
          write_pixels(json, layer.image, layer.id, files)
          if mask = layer.mask
            json.field "mask" do
              json.object { write_pixels(json, mask, "#{layer.id}.mask", files) }
            end
          end
        when GroupLayer
          json.field "children" do
            json.array { layer.children.each { |child| write_layer(json, child, files) } }
          end
        end
      end
    end

    private def self.write_pixels(json : JSON::Builder, image : TiledImage, stem : String, files : Hash(String, Bytes)?) : Nil
      content = image.content_bounds
      if image.format.gray? && content.empty? && image.tile_count == 0
        content = Rect.new(0, 0, 0, 0)
      end
      json.field "offset", [content.x, content.y]
      json.field "size", [content.width, content.height]
      return if content.empty? || files.nil?
      bytes = encode(image, content)
      name = "#{safe(stem)}.#{fnv(bytes).to_s(16).rjust(16, '0')}.#{image.format.rgba16_f? ? "exr" : "png"}"
      files[name] = bytes
      json.field "file", name
    end

    # Encodes *rect* of *image* as PNG (or EXR for half floats).
    def self.encode(image : TiledImage, rect : Rect = image.bounds) : Bytes
      bpp = image.format.bytes_per_pixel
      raw = Bytes.new(rect.width * rect.height * bpp)
      rect.height.times do |row|
        image.each_tile_in(Rect.new(rect.x, rect.y + row, rect.width, 1)) do |tx, ty, part|
          next unless tile = image.tile(tx, ty)
          source = Codec.offset(image.format, part.x, part.y)
          target = (row * rect.width + part.x - rect.x) * bpp
          raw[target, part.width * bpp].copy_from(tile.data[source, part.width * bpp])
        end
      end
      if image.format.rgba16_f?
        EXR.encode(rect.width, rect.height, raw)
      else
        PNG.encode(rect.width, rect.height, image.format, raw, image.palette)
      end
    end

    # Writes an encoded PNG or EXR into *image* at (*x*, *y*), converting
    # pixel formats as needed (exact when the formats match).
    def self.blit(image : TiledImage, bytes : Bytes, x : Int32 = 0, y : Int32 = 0) : Nil
      if Graphics::OpenEXR.match?(bytes)
        data = begin
          Graphics::OpenEXR.read(IO::Memory.new(bytes))
        rescue error : IO::Error
          raise Error.new("invalid_file", error.message || "Invalid EXR")
        end
        halves = data.levels[0]
        data.height.times do |row|
          data.width.times do |column|
            base = (row * data.width + column) * 8
            px, py = x + column, y + row
            next unless image.bounds.contains?(px, py)
            if image.format.rgba16_f?
              next if halves[base, 8].all?(&.zero?) && image.tile(px // TILE, py // TILE).nil?
              image.writable_tile(px // TILE, py // TILE).data[Codec.offset(image.format, px, py), 8].copy_from(halves[base, 8])
            else
              image[px, py] = Codec.read(PixelFormat::RGBA16F, halves, base - (base % 8), nil)
            end
          end
        end
        return
      end
      decoded = PNG.decode(bytes)
      bpp = decoded.format.bytes_per_pixel
      same = decoded.format == image.format && (!image.format.indexed8? || decoded.palette == image.palette)
      decoded.height.times do |row|
        decoded.width.times do |column|
          px, py = x + column, y + row
          next unless image.bounds.contains?(px, py)
          base = (row * decoded.width + column) * bpp
          raw = decoded.pixels[base, bpp]
          next if raw.all?(&.zero?) && image.tile(px // TILE, py // TILE).nil?
          if same
            image.writable_tile(px // TILE, py // TILE).data[Codec.offset(image.format, px, py), bpp].copy_from(raw)
          elsif decoded.format.gray16? && image.format.gray?
            image.set_value(px, py, (raw[0].to_u16 | (raw[1].to_u16 << 8)) / 65535_f32)
          elsif decoded.format.gray8? && image.format.gray?
            image.set_value(px, py, raw[0] / 255_f32)
          elsif decoded.format.indexed8? && image.format.indexed8?
            image[px, py] = (decoded.palette || image.palette!)[raw[0]]
          else
            image[px, py] = Codec.read(decoded.format, decoded.pixels, base, decoded.palette)
          end
        end
      end
    end

    private def self.read_layer(document : Document, entry : JSON::Any, directory : String) : Layer
      id = entry["id"].as_s
      name = entry["name"]?.try(&.as_s) || id
      layer = case entry["kind"]?.try(&.as_s) || "pixel"
              when "group"
                group = GroupLayer.new(id, name)
                entry["children"]?.try(&.as_a.each { |child| group.insert(group.children.size, read_layer(document, child, directory)) })
                group
              else
                format = entry["format"]?.try { |value| PixelFormat.from_name(value.as_s) } || document.format
                pixel = PixelLayer.new(id, name, document.new_image(format))
                read_pixels(pixel.image, entry, directory)
                pixel.alpha_locked = entry["alpha_locked"]?.try(&.as_bool) || false
                pixel.clip = entry["clip"]?.try(&.as_bool) || false
                if mask_entry = entry["mask"]?
                  mask = TiledImage.new(document.width, document.height, PixelFormat::Gray8, clock: document.clock)
                  read_pixels(mask, mask_entry, directory)
                  pixel.mask = mask
                end
                pixel
              end
      layer.blend = entry["blend"]?.try { |value| BlendMode.from_name(value.as_s) } || BlendMode::Normal
      layer.opacity = entry["opacity"]?.try { |value| (value.as_f? || value.as_i.to_f).to_f32 } || 1_f32
      layer.visible = entry["visible"]?.try(&.as_bool) != false
      layer.locked = entry["locked"]?.try(&.as_bool) || false
      layer
    end

    private def self.read_pixels(image : TiledImage, entry : JSON::Any, directory : String) : Nil
      return unless file = entry["file"]?.try(&.as_s)
      offset = entry["offset"]?.try(&.as_a.map(&.as_i)) || [0, 0]
      path = File.join(directory, file)
      bytes = begin
        File.open(path, "rb", &.getb_to_end)
      rescue error : File::Error
        raise Error.new("invalid_file", "Missing side file #{path}: #{error.message}", path: "file", actual: file)
      end
      blit(image, bytes, offset[0], offset[1])
      image.each_tile { |_, _, tile| tile.freeze }
    end

    private def self.write_atomic(path : String, bytes : Bytes) : Nil
      temporary = "#{path}.tmp-#{Random::Secure.hex(6)}"
      File.open(temporary, "wb") { |file| file.write(bytes); file.flush; file.fsync }
      File.rename(temporary, path)
    rescue error : File::Error
      File.delete?(temporary) if temporary
      raise Error.new("invalid_file", "Cannot write #{path}: #{error.message}", actual: path)
    end

    private def self.safe(stem : String) : String
      stem.gsub(/[^A-Za-z0-9_.-]/, "_")
    end

    private def self.fnv(bytes : Bytes) : UInt64
      hash = 0xcbf29ce484222325_u64
      bytes.each { |byte| hash = (hash ^ byte) &* 0x100000001b3_u64 }
      hash
    end
  end

  class Document
    # Saves the manifest at *path* and its side files beside it (see `Storage`).
    def save(path : String) : Nil
      Storage.save(self, path)
    end

    def self.load(path : String) : Document
      Storage.load(path)
    end
  end
end

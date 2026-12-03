module Garnet::Raster
  # A node of a `Document`'s layer stack: a `PixelLayer` or a `GroupLayer`.
  # Within a group, children run from the bottom of the stack to the top.
  abstract class Layer
    property id : String
    property name : String
    property opacity : Float32 = 1_f32
    property blend : BlendMode = BlendMode::Normal
    property? visible : Bool = true
    property? locked : Bool = false
    # The group holding this layer (`nil` for the root and detached layers).
    property parent : GroupLayer? = nil

    def initialize(@id : String, @name : String)
    end

    abstract def kind : String

    # Each pixel layer in this subtree, bottom to top.
    def each_pixel_layer(& : PixelLayer ->) : Nil
      pixel_layers.each { |layer| yield layer }
    end

    # The pixel layers in this subtree, bottom to top.
    def pixel_layers : Array(PixelLayer)
      result = [] of PixelLayer
      collect_pixel_layers(result)
      result
    end

    protected abstract def collect_pixel_layers(into : Array(PixelLayer)) : Nil

    # Whether this layer or a group above it is locked.
    def effectively_locked? : Bool
      locked? || !!parent.try(&.effectively_locked?)
    end
  end

  # A layer of pixels, with an optional `Gray8` mask (white shows the
  # layer, black hides it).
  #
  # - `alpha_locked?` keeps each pixel's alpha when painting, so strokes
  #   only recolor what is already there.
  # - `clip?` clips the layer to the alpha of the nearest non-clipped pixel
  #   layer below it in the same group.
  class PixelLayer < Layer
    getter image : TiledImage
    property mask : TiledImage? = nil
    property? alpha_locked : Bool = false
    property? clip : Bool = false

    def initialize(id : String, name : String, @image : TiledImage)
      super(id, name)
    end

    def kind : String
      "pixel"
    end

    protected def collect_pixel_layers(into : Array(PixelLayer)) : Nil
      into << self
    end

    # Adds an all-white mask (fully shown) if the layer has none.
    def ensure_mask : TiledImage
      @mask ||= begin
        mask = TiledImage.new(image.width, image.height, PixelFormat::Gray8, clock: image.clock)
        mask.fill_rect(mask.bounds, RGBA::WHITE)
        mask
      end
    end
  end

  # A group of layers, composited in isolation and then blended as one.
  class GroupLayer < Layer
    getter children = [] of Layer

    def kind : String
      "group"
    end

    protected def collect_pixel_layers(into : Array(PixelLayer)) : Nil
      children.each(&.collect_pixel_layers(into))
    end

    # Each layer in this subtree, depth first, groups before their children.
    def each_layer(& : Layer ->) : Nil
      descendants.each { |layer| yield layer }
    end

    # The layers in this subtree, depth first, groups before their children.
    def descendants : Array(Layer)
      result = [] of Layer
      collect_descendants(result)
      result
    end

    protected def collect_descendants(into : Array(Layer)) : Nil
      children.each do |child|
        into << child
        child.as?(GroupLayer).try(&.collect_descendants(into))
      end
    end

    def insert(index : Int32, layer : Layer) : Nil
      unless 0 <= index <= children.size
        raise Error.new("out_of_range", "Layer index #{index} is outside 0..#{children.size}", path: "index", expected: "0..#{children.size}", actual: index.to_s)
      end
      layer.parent = self
      children.insert(index, layer)
    end

    def remove(layer : Layer) : Int32
      index = children.index(&.same?(layer)) || raise Error.new("unknown_layer", "Layer #{layer.id} is not in group #{id}")
      children.delete_at(index)
      layer.parent = nil
      index
    end
  end

  # Flattens layer stacks into straight-alpha float RGBA buffers.
  module Compositor
    # The visible result of *group*'s children over *rect*: 4 floats per
    # pixel, row by row, straight alpha. The group's own opacity and blend
    # are not applied (its parent applies them).
    def self.composite(group : GroupLayer, rect : Rect) : Slice(Float32)
      count = rect.width * rect.height
      output = Slice(Float32).new(count * 4)
      base_alpha = nil.as(Slice(Float32)?)
      group.children.each do |child|
        pixel = child.as?(PixelLayer)
        clipped = !!pixel.try(&.clip?)
        base_alpha = nil unless clipped
        buffer = child.visible? && child.opacity > 0_f32 ? layer_pixels(child, rect) : nil
        if pixel && !clipped
          opacity = child.opacity
          base_alpha = Slice(Float32).new(count) { |index| buffer ? buffer[index * 4 + 3] * opacity : 0_f32 }
        end
        next unless buffer
        if clipped && (clip = base_alpha)
          count.times { |index| buffer[index * 4 + 3] *= clip[index] }
        end
        blend_into(output, buffer, child.blend, child.opacity)
      end
      output
    end

    # The pixels of one layer over *rect*, mask applied, or nil when the
    # layer holds nothing there.
    def self.layer_pixels(layer : Layer, rect : Rect) : Slice(Float32)?
      case layer
      when PixelLayer
        image = layer.image
        return if !image.format.gray? && !touches_tiles?(image, rect)
        buffer = image.read_rgba(rect)
        if mask = layer.mask
          rect.height.times do |row|
            rect.width.times do |column|
              buffer[(row * rect.width + column) * 4 + 3] *= mask.value(rect.x + column, rect.y + row)
            end
          end
        end
        buffer
      when GroupLayer
        composite(layer, rect)
      end
    end

    # Blends straight-alpha *source* over *backdrop* in place.
    def self.blend_into(backdrop : Slice(Float32), source : Slice(Float32), mode : BlendMode, opacity : Float32) : Nil
      (backdrop.size // 4).times do |index|
        base = index * 4
        alpha = source[base + 3]
        next if alpha <= 0_f32
        if mode.normal? && alpha * opacity >= 1_f32
          4.times { |channel| backdrop[base + channel] = source[base + channel] }
          backdrop[base + 3] = 1_f32
          next
        end
        result = Blend.composite(
          RGBA.new(backdrop[base], backdrop[base + 1], backdrop[base + 2], backdrop[base + 3]),
          RGBA.new(source[base], source[base + 1], source[base + 2], alpha), mode, opacity)
        backdrop[base] = result.r
        backdrop[base + 1] = result.g
        backdrop[base + 2] = result.b
        backdrop[base + 3] = result.a
      end
    end

    private def self.touches_tiles?(image : TiledImage, rect : Rect) : Bool
      image.each_tile_in(rect) { |tx, ty, _| return true if image.tile(tx, ty) }
      false
    end
  end
end

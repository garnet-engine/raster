module Garnet::Raster
  # Solid fills: rectangles, the selection, and bucket (flood) fills.
  module Fill
    # Paints *color* over each pixel of *rect* (clipped to the image),
    # weighted by the selection.
    def self.rect(image : TiledImage, rect : Rect, color : PaintColor, *, selection : Selection? = nil,
                  blend : BlendMode = BlendMode::Normal, opacity : Float32 = 1_f32, alpha_locked : Bool = false) : Nil
      area = rect.intersect(image.bounds)
      area = area.intersect(selection.bounds) if selection && selection.active?
      return if area.empty?
      paint = color.resolve(image.palette)
      area.y.upto(area.bottom - 1) do |y|
        area.x.upto(area.right - 1) do |x|
          weight = (selection.try(&.weight(x, y)) || 1_f32) * opacity
          put(image, x, y, color, paint, weight, blend, alpha_locked)
        end
      end
    end

    # Fills the area similar to the pixel at (*x*, *y*) of *sample* (the
    # image itself by default) within *tolerance* (0 to 1), connected to it
    # when *contiguous*. Returns the number of pixels filled.
    def self.bucket(image : TiledImage, x : Int32, y : Int32, color : PaintColor, *, tolerance : Float32 = 0_f32,
                    contiguous : Bool = true, sample : TiledImage? = nil, selection : Selection? = nil,
                    blend : BlendMode = BlendMode::Normal, opacity : Float32 = 1_f32, alpha_locked : Bool = false) : Int32
      region = Region.similar(sample || image, x, y, tolerance, contiguous)
      paint = color.resolve(image.palette)
      filled = 0
      area = region.bounds
      area.y.upto(area.bottom - 1) do |py|
        area.x.upto(area.right - 1) do |px|
          next unless region.includes?(px, py)
          weight = (selection.try(&.weight(px, py)) || 1_f32) * opacity
          next if weight <= 0
          put(image, px, py, color, paint, weight, blend, alpha_locked)
          filled += 1
        end
      end
      filled
    end

    # :nodoc:
    def self.put(image : TiledImage, x : Int32, y : Int32, color : PaintColor, paint : RGBA, weight : Float32,
                 blend : BlendMode, alpha_locked : Bool) : Nil
      return if weight <= 0
      if image.format.indexed8?
        image.set_index(x, y, color.index || image.palette!.nearest(paint)) if weight >= 0.5_f32
        return
      end
      before = image[x, y]
      result = Blend.composite(before, paint, blend, weight)
      result = result.with_alpha(before.a) if alpha_locked && !image.format.gray?
      image[x, y] = result unless result == before
    end
  end
end

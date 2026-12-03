module Garnet::Raster
  # An integer pixel rectangle. Empty when either side is zero or negative.
  # In JSON it is `[x, y, width, height]`.
  struct Rect
    getter x : Int32, y : Int32, width : Int32, height : Int32

    def initialize(@x : Int32, @y : Int32, @width : Int32, @height : Int32)
    end

    def self.from_bounds(x0 : Int32, y0 : Int32, x1 : Int32, y1 : Int32) : self
      new(x0, y0, x1 - x0, y1 - y0)
    end

    def right : Int32
      x + width
    end

    def bottom : Int32
      y + height
    end

    def empty? : Bool
      width <= 0 || height <= 0
    end

    def area : Int64
      empty? ? 0_i64 : width.to_i64 * height
    end

    def contains?(px : Int32, py : Int32) : Bool
      px >= x && py >= y && px < right && py < bottom
    end

    def intersect(other : Rect) : Rect
      x0, y0 = {x, other.x}.max, {y, other.y}.max
      x1, y1 = {right, other.right}.min, {bottom, other.bottom}.min
      x1 <= x0 || y1 <= y0 ? Rect.new(x0, y0, 0, 0) : Rect.from_bounds(x0, y0, x1, y1)
    end

    def union(other : Rect) : Rect
      return other if empty?
      return self if other.empty?
      Rect.from_bounds({x, other.x}.min, {y, other.y}.min, {right, other.right}.max, {bottom, other.bottom}.max)
    end

    def expand(amount : Int32) : Rect
      Rect.new(x - amount, y - amount, width + amount * 2, height + amount * 2)
    end

    def to_a : Array(Int32)
      [x, y, width, height]
    end

    def to_json(json : JSON::Builder) : Nil
      to_a.to_json(json)
    end

    def self.new(pull : JSON::PullParser)
      values = Array(Int32).new(pull)
      raise Error.new("invalid_value", "A rect is [x, y, width, height]", expected: "[x, y, width, height]", actual: values.to_s) unless values.size == 4
      new(values[0], values[1], values[2], values[3])
    end
  end
end

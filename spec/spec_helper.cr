require "spec"
require "file_utils"
require "../src/garnet-raster"

alias R = Garnet::Raster

def red : R::RGBA
  R::RGBA.hex("#ff0000")
end

def ops(*operations : R::Operation) : Array(R::Operation)
  operations.to_a.map(&.as(R::Operation))
end

def line_points(x0, y0, x1, y1, count = 10, pressure = 1.0) : Array(R::StrokePoint)
  (0..count).map { |i| R::StrokePoint.new(x0 + (x1 - x0) * i / count.to_f, y0 + (y1 - y0) * i / count.to_f, pressure) }
end

def temp_dir(&)
  path = File.join(Dir.tempdir, "garnet-raster-#{Random::Secure.hex(6)}")
  Dir.mkdir_p(path)
  begin
    yield path
  ensure
    FileUtils.rm_rf(path)
  end
end

def approx(a : Number, b : Number, tolerance = 0.01) : Nil
  (a - b).abs.should be <= tolerance
end

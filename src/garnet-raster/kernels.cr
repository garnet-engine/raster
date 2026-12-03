module Garnet::Raster
  # :nodoc:
  # Separable image kernels over dense float buffers with *stride* floats
  # per pixel (1 for masks, 4 for RGBA).
  module Kernels
    # Gaussian weights for *radius* (sigma = radius / 2), normalized.
    def self.gaussian_weights(radius : Float64) : Array(Float32)
      size = {radius.ceil.to_i, 1}.max
      sigma = {radius / 2.0, 0.5}.max
      weights = (-size..size).map { |offset| ::Math.exp(-(offset * offset) / (2.0 * sigma * sigma)) }
      total = weights.sum
      weights.map { |weight| (weight / total).to_f32 }
    end

    # Convolves *buffer* (width × height pixels) with *weights* horizontally
    # then vertically. Samples beyond the edge clamp, or wrap with *wrap*.
    def self.convolve(buffer : Slice(Float32), width : Int32, height : Int32, stride : Int32, weights : Array(Float32), wrap : Bool = false) : Nil
      half = weights.size // 2
      line = Slice(Float32).new({width, height}.max * stride)
      height.times do |y|
        width.times do |x|
          stride.times do |channel|
            sum = 0_f32
            weights.each_with_index do |weight, index|
              sx = sample(x + index - half, width, wrap)
              sum += weight * buffer[(y * width + sx) * stride + channel]
            end
            line[x * stride + channel] = sum
          end
        end
        (width * stride).times { |index| buffer[y * width * stride + index] = line[index] }
      end
      width.times do |x|
        height.times do |y|
          stride.times do |channel|
            sum = 0_f32
            weights.each_with_index do |weight, index|
              sy = sample(y + index - half, height, wrap)
              sum += weight * buffer[(sy * width + x) * stride + channel]
            end
            line[y * stride + channel] = sum
          end
        end
        height.times do |y|
          stride.times { |channel| buffer[(y * width + x) * stride + channel] = line[y * stride + channel] }
        end
      end
    end

    # A square max (*grow*) or min filter of *radius* over a one-channel buffer.
    def self.morph(buffer : Slice(Float32), width : Int32, height : Int32, radius : Int32, grow : Bool) : Nil
      return if radius <= 0
      line = Slice(Float32).new({width, height}.max)
      height.times do |y|
        width.times do |x|
          value = grow ? 0_f32 : 1_f32
          ({x - radius, 0}.max..{x + radius, width - 1}.min).each do |sx|
            sample = buffer[y * width + sx]
            value = grow ? {value, sample}.max : {value, sample}.min
          end
          value = 0_f32 if !grow && (x - radius < 0 || x + radius >= width)
          line[x] = value
        end
        width.times { |x| buffer[y * width + x] = line[x] }
      end
      width.times do |x|
        height.times do |y|
          value = grow ? 0_f32 : 1_f32
          ({y - radius, 0}.max..{y + radius, height - 1}.min).each do |sy|
            sample = buffer[sy * width + x]
            value = grow ? {value, sample}.max : {value, sample}.min
          end
          value = 0_f32 if !grow && (y - radius < 0 || y + radius >= height)
          line[y] = value
        end
        height.times { |y| buffer[y * width + x] = line[y] }
      end
    end

    def self.sample(position : Int32, size : Int32, wrap : Bool) : Int32
      wrap ? position % size : position.clamp(0, size - 1)
    end
  end
end

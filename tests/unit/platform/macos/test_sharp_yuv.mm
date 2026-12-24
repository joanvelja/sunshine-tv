/**
 * @file tests/unit/platform/macos/test_sharp_yuv.mm
 * @brief Unit tests for CPU box and GPU Metal 8/10-bit Sharp-YUV conversion and VideoToolbox integration.
 */
// Only compile these tests on macOS
#ifdef __APPLE__
  // test includes
  #include "../../../tests_common.h"
  #include "sharp_yuv_reference.h"

  // standard includes
  #include <algorithm>
  #include <array>
  #include <cmath>
  #include <cstdint>
  #include <functional>
  #include <memory>
  #include <vector>

  // lib includes
  #import <CoreMedia/CoreMedia.h>
  #import <CoreVideo/CoreVideo.h>

  // local includes
  #include <src/config.h>
  #include <src/platform/macos/av_img_t.h>
  #include <src/platform/macos/sharp_yuv.h>
  #include <src/platform/macos/vt_encoder.h>
  #include <src/utility.h>
  #include <src/video.h>

namespace {
  /**
   * @brief An 8-bit color in byte order R, G, B.
   */
  struct rgb_t {
    uint8_t r;  ///< Red.
    uint8_t g;  ///< Green.
    uint8_t b;  ///< Blue.
  };

  constexpr rgb_t black {0, 0, 0};
  constexpr rgb_t white {255, 255, 255};
  constexpr rgb_t lavender {0xb1, 0xb9, 0xf9};
  constexpr rgb_t red {255, 0, 0};
  constexpr rgb_t blue {0, 0, 255};

  /**
   * @brief Chroma and luma samples read from an NV12 buffer.
   */
  struct ycbcr_t {
    int y;  ///< Luma of the top-left pixel.
    int cb;  ///< Cb of the top-left 2x2 block.
    int cr;  ///< Cr of the top-left 2x2 block.
  };

  /**
   * @brief Owns a `CVPixelBuffer` for the duration of a test.
   */
  struct pixel_buffer_t {
    CVPixelBufferRef buf {};  ///< Owned buffer.

    pixel_buffer_t(int width, int height, OSType format, bool iosurface = false) {
      if (iosurface) {
        CFDictionaryRef props {CFDictionaryCreate(kCFAllocatorDefault, nullptr, nullptr, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks)};
        const void *keys[] {kCVPixelBufferIOSurfacePropertiesKey};
        const void *values[] {props};
        CFDictionaryRef attrs {CFDictionaryCreate(kCFAllocatorDefault, keys, values, 1, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks)};
        CVPixelBufferCreate(kCFAllocatorDefault, width, height, format, attrs, &buf);
        CFRelease(attrs);
        CFRelease(props);
      } else {
        CVPixelBufferCreate(kCFAllocatorDefault, width, height, format, nullptr, &buf);
      }
    }

    ~pixel_buffer_t() {
      CVPixelBufferRelease(buf);
    }
  };

  /**
   * @brief Fill an 8-bit BGRA buffer with a color chosen per pixel.
   *
   * @param buffer BGRA buffer to fill.
   * @param color Returns the color at (x, y).
   */
  void fill_bgra(CVPixelBufferRef buffer, const std::function<rgb_t(int, int)> &color) {
    CVPixelBufferLockBaseAddress(buffer, 0);
    auto *base = static_cast<uint8_t *>(CVPixelBufferGetBaseAddress(buffer));
    const auto stride {CVPixelBufferGetBytesPerRow(buffer)};
    for (int y = 0; y < static_cast<int>(CVPixelBufferGetHeight(buffer)); ++y) {
      for (int x = 0; x < static_cast<int>(CVPixelBufferGetWidth(buffer)); ++x) {
        const auto c {color(x, y)};
        auto *px = base + y * stride + x * 4;
        px[0] = c.b;
        px[1] = c.g;
        px[2] = c.r;
        px[3] = 255;
      }
    }
    CVPixelBufferUnlockBaseAddress(buffer, 0);
  }

  /**
   * @brief Fill a 10-bit `l10r` (`ARGB2101010LEPacked`) buffer from normalized 8-bit RGB values.
   *
   * @param buffer `l10r` buffer to fill.
   * @param color Returns the 8-bit RGB color at (x, y).
   */
  void fill_l10r(CVPixelBufferRef buffer, const std::function<rgb_t(int, int)> &color) {
    CVPixelBufferLockBaseAddress(buffer, 0);
    auto *base = static_cast<uint8_t *>(CVPixelBufferGetBaseAddress(buffer));
    const auto stride {CVPixelBufferGetBytesPerRow(buffer)};
    for (int y = 0; y < static_cast<int>(CVPixelBufferGetHeight(buffer)); ++y) {
      auto *row = reinterpret_cast<uint32_t *>(base + y * stride);
      for (int x = 0; x < static_cast<int>(CVPixelBufferGetWidth(buffer)); ++x) {
        const auto c {color(x, y)};
        const uint32_t r10 = static_cast<uint32_t>(std::lround((c.r / 255.0) * 1023.0));
        const uint32_t g10 = static_cast<uint32_t>(std::lround((c.g / 255.0) * 1023.0));
        const uint32_t b10 = static_cast<uint32_t>(std::lround((c.b / 255.0) * 1023.0));
        row[x] = (3u << 30) | (r10 << 20) | (g10 << 10) | b10;
      }
    }
    CVPixelBufferUnlockBaseAddress(buffer, 0);
  }

  /**
   * @brief Convert a 2x2 BGRA pattern and read back the top-left block.
   *
   * @param colorspace Colorspace to convert with.
   * @param color Returns the color at (x, y).
   * @return Converted samples.
   */
  ycbcr_t convert_block(const video::sunshine_colorspace_t &colorspace, const std::function<rgb_t(int, int)> &color) {
    pixel_buffer_t bgra {2, 2, kCVPixelFormatType_32BGRA};
    pixel_buffer_t nv12 {2, 2, colorspace.full_range ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange};
    fill_bgra(bgra.buf, color);

    vImage_ARGBToYpCbCr info;
    EXPECT_EQ(platf::make_argb_to_ypcbcr_info(colorspace, info), kvImageNoError);

    CVPixelBufferLockBaseAddress(bgra.buf, kCVPixelBufferLock_ReadOnly);
    EXPECT_EQ(platf::convert_bgra_to_nv12(bgra.buf, nv12.buf, info), 0);
    CVPixelBufferUnlockBaseAddress(bgra.buf, kCVPixelBufferLock_ReadOnly);

    CVPixelBufferLockBaseAddress(nv12.buf, kCVPixelBufferLock_ReadOnly);
    const auto *yp = static_cast<const uint8_t *>(CVPixelBufferGetBaseAddressOfPlane(nv12.buf, 0));
    const auto *cbcr = static_cast<const uint8_t *>(CVPixelBufferGetBaseAddressOfPlane(nv12.buf, 1));
    const ycbcr_t out {yp[0], cbcr[0], cbcr[1]};
    CVPixelBufferUnlockBaseAddress(nv12.buf, kCVPixelBufferLock_ReadOnly);
    return out;
  }

  /**
   * @brief Convert a solid 2x2 block of one color.
   *
   * @param colorspace Colorspace to convert with.
   * @param c Color of every pixel.
   * @return Converted samples.
   */
  ycbcr_t convert_solid(const video::sunshine_colorspace_t &colorspace, rgb_t c) {
    return convert_block(colorspace, [c](int, int) {
      return c;
    });
  }

  constexpr video::sunshine_colorspace_t rec709_limited {video::colorspace_e::rec709, false, 8};
  constexpr video::sunshine_colorspace_t rec709_full {video::colorspace_e::rec709, true, 8};
  constexpr video::sunshine_colorspace_t rec601_limited {video::colorspace_e::rec601, false, 8};

  /**
   * @brief Assert that a mixed block's chroma is the average of its two colors.
   *
   * @param mixed Samples of the block containing both colors.
   * @param a Samples of a solid block of the first color.
   * @param b Samples of a solid block of the second color.
   */
  void expect_average_chroma(const ycbcr_t &mixed, const ycbcr_t &a, const ycbcr_t &b) {
    EXPECT_NEAR(mixed.cb, (a.cb + b.cb) / 2.0, 2.0);
    EXPECT_NEAR(mixed.cr, (a.cr + b.cr) / 2.0, 2.0);
  }

  constexpr int sharp_w {64};
  constexpr int sharp_h {32};

  /**
   * @brief One configuration of the sharp converter under test and its reference quality bounds.
   */
  struct variant_t {
    platf::chroma_filter_e filter;  ///< Filter under test.
    platf::sharp_eotf_e eotf;  ///< Transfer function (ignored by `sharp`).
    sharp_ref::eotf_e ref_eotf;  ///< Reference working domain.
    int iterations;  ///< Fixed iterations executed by the converter.
    const char *name;  ///< Diagnostic name.
    double min_retention_even;  ///< Lowest acceptable even-column stroke retention.
    double min_retention_rows;  ///< Lowest acceptable horizontal stroke retention.
    double max_fringe;  ///< Highest acceptable 8-bit deviation on black next to a stroke.
    double min_ramp_gain;  ///< Lowest acceptable PSNR gain over box on the vertical red-to-blue ramp (dB).
    double min_red_blue_psnr_gain;  ///< Lowest acceptable PSNR gain over box on red lines on blue (dB).
  };

  constexpr variant_t variants[] {
    {platf::chroma_filter_e::sharp, platf::sharp_eotf_e::srgb, sharp_ref::eotf_e::none, 2, "sharp", 0.62, 0.42, 40.0, 1.5, 0.0},
    {platf::chroma_filter_e::sharp_linear, platf::sharp_eotf_e::srgb, sharp_ref::eotf_e::srgb, 4, "sharp_linear/srgb", 0.93, 0.84, 80.0, 0.0, -0.6},
    {platf::chroma_filter_e::sharp_linear, platf::sharp_eotf_e::gamma22, sharp_ref::eotf_e::gamma22, 4, "sharp_linear/gamma22", 0.93, 0.84, 80.0, -1.0, -0.6},
    {platf::chroma_filter_e::sharp_linear, platf::sharp_eotf_e::gamma24, sharp_ref::eotf_e::gamma24, 4, "sharp_linear/gamma24", 0.93, 0.86, 80.0, -1.0, -0.6},
    {platf::chroma_filter_e::sharp_linear, platf::sharp_eotf_e::bt709, sharp_ref::eotf_e::bt709, 4, "sharp_linear/bt709", 0.90, 0.80, 80.0, 0.0, -0.6},
  };
  constexpr std::array sharp_colorspaces {rec709_limited, rec709_full, rec601_limited, video::sunshine_colorspace_t {video::colorspace_e::bt2020sdr, false, 8}};

  /**
   * @brief Build the float reference image of an 8-bit pattern.
   *
   * @param color Returns the color at (x, y).
   * @return Float RGB image.
   */
  sharp_ref::image_t make_image(const std::function<rgb_t(int, int)> &color) {
    sharp_ref::image_t img {sharp_w, sharp_h, std::vector<float>(static_cast<size_t>(sharp_w) * sharp_h * 3)};
    for (int y = 0; y < sharp_h; ++y) {
      for (int x = 0; x < sharp_w; ++x) {
        const auto c {color(x, y)};
        img.at(x, y, 0) = c.r / 255.0f;
        img.at(x, y, 1) = c.g / 255.0f;
        img.at(x, y, 2) = c.b / 255.0f;
      }
    }
    return img;
  }

  /**
   * @brief Build the float reference image matching `fill_l10r` quantization (`round(c/255 * 1023) / 1023`).
   *
   * @param color Returns the 8-bit RGB color at (x, y).
   * @return Float RGB image matching the exact 10-bit `l10r` input code values.
   */
  sharp_ref::image_t make_l10r_image(const std::function<rgb_t(int, int)> &color) {
    sharp_ref::image_t img {sharp_w, sharp_h, std::vector<float>(static_cast<size_t>(sharp_w) * sharp_h * 3)};
    for (int y = 0; y < sharp_h; ++y) {
      for (int x = 0; x < sharp_w; ++x) {
        const auto c {color(x, y)};
        img.at(x, y, 0) = static_cast<float>(std::lround((c.r / 255.0) * 1023.0)) / 1023.0f;
        img.at(x, y, 1) = static_cast<float>(std::lround((c.g / 255.0) * 1023.0)) / 1023.0f;
        img.at(x, y, 2) = static_cast<float>(std::lround((c.b / 255.0) * 1023.0)) / 1023.0f;
      }
    }
    return img;
  }

  /**
   * @brief Copy the planes of an 8-bit NV12 pixel buffer without row padding.
   *
   * @param buffer NV12 pixel buffer.
   * @return Unpadded NV12 planes.
   */
  sharp_ref::nv12_t read_nv12(CVPixelBufferRef buffer) {
    CVPixelBufferLockBaseAddress(buffer, kCVPixelBufferLock_ReadOnly);
    const int w {static_cast<int>(CVPixelBufferGetWidth(buffer))};
    const int h {static_cast<int>(CVPixelBufferGetHeight(buffer))};
    sharp_ref::nv12_t out {w, h, std::vector<uint8_t>(static_cast<size_t>(w) * h), std::vector<uint8_t>(static_cast<size_t>(w / 2) * (h / 2) * 2)};
    const auto *yp = static_cast<const uint8_t *>(CVPixelBufferGetBaseAddressOfPlane(buffer, 0));
    const auto ys {CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)};
    const auto *cp = static_cast<const uint8_t *>(CVPixelBufferGetBaseAddressOfPlane(buffer, 1));
    const auto cs {CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)};
    for (int y = 0; y < h; ++y) {
      std::copy_n(yp + y * ys, w, out.y.begin() + static_cast<ptrdiff_t>(y) * w);
    }
    for (int y = 0; y < h / 2; ++y) {
      std::copy_n(cp + y * cs, w, out.cbcr.begin() + static_cast<ptrdiff_t>(y) * w);
    }
    CVPixelBufferUnlockBaseAddress(buffer, kCVPixelBufferLock_ReadOnly);
    return out;
  }

  /**
   * @brief Copy the planes of a 10-bit `x420`/`xf20` pixel buffer and verify low 6 bits are zero.
   *
   * @param buffer 10-bit P010 pixel buffer.
   * @param low_bits_clean Set to `false` if any 16-bit word has non-zero bits in `[5:0]`.
   * @return Unpadded 10-bit code values in `[0, 1023]`.
   */
  sharp_ref::p010_t read_p010(CVPixelBufferRef buffer, bool &low_bits_clean) {
    low_bits_clean = true;
    CVPixelBufferLockBaseAddress(buffer, kCVPixelBufferLock_ReadOnly);
    const int w {static_cast<int>(CVPixelBufferGetWidth(buffer))};
    const int h {static_cast<int>(CVPixelBufferGetHeight(buffer))};
    sharp_ref::p010_t out {w, h, std::vector<uint16_t>(static_cast<size_t>(w) * h), std::vector<uint16_t>(static_cast<size_t>(w / 2) * (h / 2) * 2)};
    const auto *yp = static_cast<const uint8_t *>(CVPixelBufferGetBaseAddressOfPlane(buffer, 0));
    const auto ys {CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)};
    const auto *cp = static_cast<const uint8_t *>(CVPixelBufferGetBaseAddressOfPlane(buffer, 1));
    const auto cs {CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)};
    for (int y = 0; y < h; ++y) {
      const auto *row = reinterpret_cast<const uint16_t *>(yp + y * ys);
      for (int x = 0; x < w; ++x) {
        if ((row[x] & 0x3fu) != 0) {
          low_bits_clean = false;
        }
        out.y[static_cast<size_t>(y) * w + x] = static_cast<uint16_t>(row[x] >> 6);
      }
    }
    for (int y = 0; y < h / 2; ++y) {
      const auto *row = reinterpret_cast<const uint16_t *>(cp + y * cs);
      for (int x = 0; x < w; ++x) {
        if ((row[x] & 0x3fu) != 0) {
          low_bits_clean = false;
        }
        out.cbcr[static_cast<size_t>(y) * w + x] = static_cast<uint16_t>(row[x] >> 6);
      }
    }
    CVPixelBufferUnlockBaseAddress(buffer, kCVPixelBufferLock_ReadOnly);
    return out;
  }

  /**
   * @brief Convert an 8-bit pattern on the GPU.
   *
   * @param colorspace Colorspace to convert with.
   * @param filter Sharp filter variant.
   * @param color Returns the color at (x, y).
   * @param eotf Transfer function for `sharp_linear`.
   * @return Converted NV12 planes.
   */
  sharp_ref::nv12_t gpu_convert(
    const video::sunshine_colorspace_t &colorspace,
    platf::chroma_filter_e filter,
    const std::function<rgb_t(int, int)> &color,
    platf::sharp_eotf_e eotf = platf::sharp_eotf_e::srgb
  ) {
    pixel_buffer_t bgra {sharp_w, sharp_h, kCVPixelFormatType_32BGRA, true};
    pixel_buffer_t nv12 {sharp_w, sharp_h, colorspace.full_range ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, true};
    fill_bgra(bgra.buf, color);
    auto converter {platf::sharp_yuv_converter_t::create(colorspace, sharp_w, sharp_h, filter, eotf)};
    EXPECT_NE(converter, nullptr);
    if (!converter) {
      return {};
    }
    EXPECT_EQ(converter->convert(bgra.buf, nv12.buf), 0);
    return read_nv12(nv12.buf);
  }

  /**
   * @brief Convert an 8-bit pattern with the `vImage` box filter.
   *
   * @param colorspace Colorspace to convert with.
   * @param color Returns the color at (x, y).
   * @return Converted NV12 planes.
   */
  sharp_ref::nv12_t box_convert(const video::sunshine_colorspace_t &colorspace, const std::function<rgb_t(int, int)> &color) {
    pixel_buffer_t bgra {sharp_w, sharp_h, kCVPixelFormatType_32BGRA};
    pixel_buffer_t nv12 {sharp_w, sharp_h, colorspace.full_range ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange};
    fill_bgra(bgra.buf, color);
    vImage_ARGBToYpCbCr info;
    EXPECT_EQ(platf::make_argb_to_ypcbcr_info(colorspace, info), kvImageNoError);
    CVPixelBufferLockBaseAddress(bgra.buf, kCVPixelBufferLock_ReadOnly);
    EXPECT_EQ(platf::convert_bgra_to_nv12(bgra.buf, nv12.buf, info), 0);
    CVPixelBufferUnlockBaseAddress(bgra.buf, kCVPixelBufferLock_ReadOnly);
    return read_nv12(nv12.buf);
  }

  /**
   * @brief Quality metrics of a decoded reconstruction against its source.
   */
  struct quality_t {
    double retention;  ///< Regression coefficient of reconstructed off-gray RGB on original foreground pixels.
    double fringe;  ///< Largest 8-bit deviation on any channel of a background pixel.
    double psnr;  ///< PSNR in dB over all samples.
  };

  /**
   * @brief Measure a decoded image against the original.
   *
   * @param orig Source image.
   * @param recon Decoded image.
   * @param foreground Predicate selecting foreground pixels.
   * @return Retention, fringe, and PSNR.
   */
  quality_t measure(const sharp_ref::image_t &orig, const sharp_ref::image_t &recon, const std::function<bool(int, int)> &foreground) {
    double num {0.0};
    double den {0.0};
    double fringe {0.0};
    double mse {0.0};
    for (int y = 0; y < orig.height; ++y) {
      for (int x = 0; x < orig.width; ++x) {
        const double mo {(orig.at(x, y, 0) + orig.at(x, y, 1) + orig.at(x, y, 2)) / 3.0};
        const double mr {(recon.at(x, y, 0) + recon.at(x, y, 1) + recon.at(x, y, 2)) / 3.0};
        for (int c = 0; c < 3; ++c) {
          const double err {255.0 * (recon.at(x, y, c) - orig.at(x, y, c))};
          mse += err * err;
          if (foreground(x, y)) {
            num += (orig.at(x, y, c) - mo) * (recon.at(x, y, c) - mr);
            den += (orig.at(x, y, c) - mo) * (orig.at(x, y, c) - mo);
          } else {
            fringe = std::max(fringe, std::abs(err));
          }
        }
      }
    }
    mse /= static_cast<double>(orig.width) * orig.height * 3;
    return {den > 0 ? num / den : 0.0, fringe, 10.0 * std::log10(255.0 * 255.0 / std::max(mse, 1e-12))};
  }

  /**
   * @brief Run the 8-bit CPU reference for a variant.
   *
   * @param v Variant configuration.
   * @param colorspace Target colorspace.
   * @param color Pattern generator.
   * @return Reference NV12 planes.
   */
  sharp_ref::nv12_t ref_convert(const variant_t &v, const video::sunshine_colorspace_t &colorspace, const std::function<rgb_t(int, int)> &color) {
    return sharp_ref::sharp_convert(make_image(color), colorspace, v.ref_eotf, v.iterations);
  }

  /**
   * @brief Composite pattern combining thin strokes, alternating red/blue columns, and gradients.
   *
   * @param x Column.
   * @param y Row.
   * @return RGB color at (x, y).
   */
  rgb_t composite(int x, int y) {
    if (x < 24) {
      return (y < 16 ? x % 4 == 2 : y % 4 == 1) ? lavender : black;
    }
    if (x < 44) {
      return x % 2 ? blue : red;
    }
    const auto v {static_cast<uint8_t>((x - 44) * 12)};
    return {v, static_cast<uint8_t>(255 - v), static_cast<uint8_t>(y * 8)};
  }

  /**
   * @brief Silent Metal kernels that compile and run without writing output, used to test runtime verification.
   */
  constexpr const char *silent_shader {R"MSL(
#include <metal_stdlib>
using namespace metal;
struct sharp_params { float4 k; float sy, oy, sc, cm; float c_lo, c_hi; uint eotf; float g, qs, im; float2 pad; };
kernel void sharp_init(texture2d<float, access::read> a [[texture(0)]], texture2d<float, access::write> b [[texture(1)]], texture2d<float, access::write> c [[texture(2)]], texture2d<float, access::write> d [[texture(3)]], texture2d<float, access::write> e [[texture(4)]], constant sharp_params &p [[buffer(0)]], uint2 gid [[thread_position_in_grid]]) {}
kernel void sharp_iterate(texture2d<float, access::read_write> a [[texture(0)]], texture2d<float, access::read> b [[texture(1)]], texture2d<float, access::read> c [[texture(2)]], texture2d<float, access::read> d [[texture(3)]], texture2d<float, access::write> e [[texture(4)]], constant sharp_params &p [[buffer(0)]], uint2 gid [[thread_position_in_grid]]) {}
kernel void sharp_finish(texture2d<float, access::read> a [[texture(0)]], texture2d<float, access::read> b [[texture(1)]], texture2d<float, access::write> c [[texture(2)]], texture2d<float, access::write> d [[texture(3)]], constant sharp_params &p [[buffer(0)]], uint2 gid [[thread_position_in_grid]]) {}
)MSL"};

  /**
   * @brief Wrap a pixel buffer inside a `platf::av_img_t` sample buffer.
   *
   * @param pixel_buffer Source pixel buffer.
   * @return Populated `av_img_t`.
   */
  std::unique_ptr<platf::av_img_t> make_captured_img(CVPixelBufferRef pixel_buffer) {
    CMVideoFormatDescriptionRef format {};
    CMVideoFormatDescriptionCreateForImageBuffer(kCFAllocatorDefault, pixel_buffer, &format);
    CMSampleBufferRef sample {};
    CMSampleTimingInfo timing {kCMTimeInvalid, kCMTimeZero, kCMTimeInvalid};
    CMSampleBufferCreateReadyWithImageBuffer(kCFAllocatorDefault, pixel_buffer, format, &timing, &sample);
    CFRelease(format);

    auto img {std::make_unique<platf::av_img_t>()};
    img->sample_buffer = std::make_shared<platf::av_sample_buf_t>(sample);
    img->pixel_buffer = std::make_shared<platf::av_pixel_buf_t>(img->sample_buffer->buf);
    img->width = static_cast<int>(CVPixelBufferGetWidth(pixel_buffer));
    img->height = static_cast<int>(CVPixelBufferGetHeight(pixel_buffer));
    CFRelease(sample);
    return img;
  }
}  // namespace

TEST(SharpYuvBoxTest, AveragesChromaAndHonorsLevelsAndMatrices) {
  const auto mixed_v {convert_block(rec709_limited, [](int x, int) {
    return x == 1 ? lavender : black;
  })};
  expect_average_chroma(mixed_v, convert_solid(rec709_limited, lavender), convert_solid(rec709_limited, black));

  const auto mixed_h {convert_block(rec709_limited, [](int, int y) {
    return y == 0 ? lavender : black;
  })};
  expect_average_chroma(mixed_h, convert_solid(rec709_limited, lavender), convert_solid(rec709_limited, black));

  const auto w_lim {convert_solid(rec709_limited, white)};
  const auto k_lim {convert_solid(rec709_limited, black)};
  EXPECT_NEAR(w_lim.y, 235, 1);
  EXPECT_NEAR(k_lim.y, 16, 1);
  EXPECT_NEAR(w_lim.cb, 128, 1);
  EXPECT_NEAR(w_lim.cr, 128, 1);

  const auto w_full {convert_solid(rec709_full, white)};
  const auto k_full {convert_solid(rec709_full, black)};
  EXPECT_NEAR(w_full.y, 255, 1);
  EXPECT_NEAR(k_full.y, 0, 1);

  EXPECT_NEAR(convert_solid(rec709_limited, red).y, 16 + 219 * 0.2126, 1.0);
  EXPECT_NEAR(convert_solid(rec601_limited, red).y, 16 + 219 * 0.299, 1.0);

  pixel_buffer_t bgra4 {4, 4, kCVPixelFormatType_32BGRA};
  pixel_buffer_t nv12_2 {2, 2, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange};
  vImage_ARGBToYpCbCr info;
  ASSERT_EQ(platf::make_argb_to_ypcbcr_info(rec709_limited, info), kvImageNoError);
  EXPECT_NE(platf::convert_bgra_to_nv12(bgra4.buf, nv12_2.buf, info), 0);
}

TEST(SharpYuvReferenceTest, ClientUpsamplerWeightsFollowChromaSiting) {
  sharp_ref::plane3_t c {8, 4, std::vector<float>(8 * 4 * 3)};
  c.at(3, 1, 0) = 1.0f;
  EXPECT_FLOAT_EQ(sharp_ref::client_chroma_at(c, 6, 2, 0), 0.75f);
  EXPECT_FLOAT_EQ(sharp_ref::client_chroma_at(c, 6, 3, 0), 0.75f);
  EXPECT_FLOAT_EQ(sharp_ref::client_chroma_at(c, 6, 1, 0), 0.25f);
  EXPECT_FLOAT_EQ(sharp_ref::client_chroma_at(c, 6, 4, 0), 0.25f);
  EXPECT_FLOAT_EQ(sharp_ref::client_chroma_at(c, 5, 2, 0), 0.375f);
  EXPECT_FLOAT_EQ(sharp_ref::client_chroma_at(c, 7, 2, 0), 0.375f);
  EXPECT_FLOAT_EQ(sharp_ref::client_chroma_at(c, 5, 1, 0), 0.125f);
  EXPECT_FLOAT_EQ(sharp_ref::client_chroma_at(c, 7, 4, 0), 0.125f);
}

TEST(SharpYuvConverterTest, UsableCheckAndEncoderGateEnforceFailFast) {
  EXPECT_TRUE(platf::sharp_yuv_usable(platf::chroma_filter_e::box, platf::sharp_eotf_e::srgb));
  EXPECT_TRUE(platf::sharp_yuv_usable(platf::chroma_filter_e::box, platf::sharp_eotf_e::srgb, "kernel void nope("));
  EXPECT_TRUE(platf::sharp_yuv_usable(platf::chroma_filter_e::sharp, platf::sharp_eotf_e::srgb));
  for (const auto eotf : {platf::sharp_eotf_e::srgb, platf::sharp_eotf_e::gamma22, platf::sharp_eotf_e::gamma24, platf::sharp_eotf_e::bt709}) {
    EXPECT_TRUE(platf::sharp_yuv_usable(platf::chroma_filter_e::sharp_linear, eotf));
  }
  EXPECT_FALSE(platf::sharp_yuv_usable(platf::chroma_filter_e::sharp, platf::sharp_eotf_e::srgb, "kernel void nope("));
  EXPECT_FALSE(platf::sharp_yuv_usable(platf::chroma_filter_e::sharp_linear, platf::sharp_eotf_e::srgb, silent_shader));

  EXPECT_TRUE(video::chroma_filter_gate_applies(""));
  EXPECT_TRUE(video::chroma_filter_gate_applies("videotoolbox"));
  EXPECT_FALSE(video::chroma_filter_gate_applies("software"));
}

TEST(SharpYuvConverterTest, Matches8BitCpuReferenceWithinOneCodeValueAndImprovesStrokes) {
  for (const auto &colorspace : sharp_colorspaces) {
    for (const auto &v : variants) {
      const auto gpu {gpu_convert(colorspace, v.filter, composite, v.eotf)};
      ASSERT_FALSE(gpu.y.empty());
      const auto ref {ref_convert(v, colorspace, composite)};
      int off_by_one {0};
      for (size_t i = 0; i < ref.y.size(); ++i) {
        const int d {std::abs(gpu.y[i] - ref.y[i])};
        ASSERT_LE(d, 1) << "Y sample " << i << ' ' << v.name;
        off_by_one += d;
      }
      for (size_t i = 0; i < ref.cbcr.size(); ++i) {
        const int d {std::abs(gpu.cbcr[i] - ref.cbcr[i])};
        ASSERT_LE(d, 1) << "CbCr sample " << i << ' ' << v.name;
        off_by_one += d;
      }
      EXPECT_LT(off_by_one, static_cast<int>((ref.y.size() + ref.cbcr.size()) / 10)) << v.name;
    }
  }

  const auto stroke_color = [](int x, int) {
    return x % 4 == 2 ? lavender : black;
  };
  const auto stroke_fg = [](int x, int) {
    return x % 4 == 2;
  };
  const auto orig {make_image(stroke_color)};
  const auto box {measure(orig, sharp_ref::decode_bilinear(box_convert(rec709_limited, stroke_color), rec709_limited), stroke_fg)};
  for (const auto &v : variants) {
    const auto q {measure(orig, sharp_ref::decode_bilinear(gpu_convert(rec709_limited, v.filter, stroke_color, v.eotf), rec709_limited), stroke_fg)};
    EXPECT_GE(q.retention, v.min_retention_even) << v.name;
    EXPECT_GE(q.retention, box.retention + 0.08) << v.name;
    EXPECT_LE(q.fringe, v.max_fringe) << v.name;
    EXPECT_GE(q.psnr, box.psnr + 1.5) << v.name;
  }
}

TEST(SharpYuvConverterTest, Matches10BitCpuReferenceFromL10rAndBgraIntoX420AndXf20) {
  const std::array<video::sunshine_colorspace_t, 3> cs10_cases {{
    {video::colorspace_e::rec709, false, 10},
    {video::colorspace_e::rec709, true, 10},
    {video::colorspace_e::bt2020sdr, false, 10},
  }};

  for (const auto &cs10 : cs10_cases) {
    const OSType dst_fmt = cs10.full_range ? kCVPixelFormatType_420YpCbCr10BiPlanarFullRange : kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange;
    pixel_buffer_t l10r {sharp_w, sharp_h, kCVPixelFormatType_ARGB2101010LEPacked, true};
    pixel_buffer_t p010 {sharp_w, sharp_h, dst_fmt, true};
    fill_l10r(l10r.buf, composite);

    auto converter = platf::sharp_yuv_converter_t::create(cs10, sharp_w, sharp_h, platf::chroma_filter_e::sharp, platf::sharp_eotf_e::srgb);
    ASSERT_NE(converter, nullptr);
    ASSERT_EQ(converter->convert(l10r.buf, p010.buf), 0);

    bool low_bits_clean = false;
    const auto gpu = read_p010(p010.buf, low_bits_clean);
    EXPECT_TRUE(low_bits_clean);

    const auto ref = sharp_ref::sharp_convert_p010(make_l10r_image(composite), cs10, sharp_ref::eotf_e::none, 2);
    for (size_t i = 0; i < ref.y.size(); ++i) {
      ASSERT_LE(std::abs(static_cast<int>(gpu.y[i]) - static_cast<int>(ref.y[i])), 1) << "10-bit Y sample " << i;
    }
    for (size_t i = 0; i < ref.cbcr.size(); ++i) {
      ASSERT_LE(std::abs(static_cast<int>(gpu.cbcr[i]) - static_cast<int>(ref.cbcr[i])), 1) << "10-bit CbCr sample " << i;
    }

    // Fallback 8-bit BGRA input into a 10-bit P010 destination must also succeed cleanly.
    pixel_buffer_t bgra {sharp_w, sharp_h, kCVPixelFormatType_32BGRA, true};
    fill_bgra(bgra.buf, [](int, int) {
      return white;
    });
    ASSERT_EQ(converter->convert(bgra.buf, p010.buf), 0);
    const auto white_p010 = read_p010(p010.buf, low_bits_clean);
    EXPECT_TRUE(low_bits_clean);
    EXPECT_EQ(white_p010.y[0], cs10.full_range ? 1023 : 940);
    EXPECT_EQ(white_p010.cbcr[0], 512);
    EXPECT_EQ(white_p010.cbcr[1], 512);
  }
}

TEST(SharpYuvConverterTest, RejectsInvalidArgumentsAndEncodesViaVTEncodeDevice) {
  EXPECT_EQ(platf::sharp_yuv_converter_t::create(rec709_limited, 63, 32, platf::chroma_filter_e::sharp, platf::sharp_eotf_e::srgb), nullptr);
  EXPECT_EQ(platf::sharp_yuv_converter_t::create(rec709_limited, 64, 31, platf::chroma_filter_e::sharp, platf::sharp_eotf_e::srgb), nullptr);
  EXPECT_EQ(platf::sharp_yuv_converter_t::create(rec709_limited, 64, 32, platf::chroma_filter_e::box, platf::sharp_eotf_e::srgb), nullptr);
  EXPECT_EQ(platf::sharp_yuv_converter_t::create(rec709_limited, 64, 32, platf::chroma_filter_e::sharp, platf::sharp_eotf_e::srgb, "kernel void nope("), nullptr);

  // Default config uses vt_chroma_filter = sharp, sharp_eotf = srgb.
  const auto saved_vt = config::video.vt;
  auto restore_vt = util::fail_guard([&]() {
    config::video.vt = saved_vt;
  });

  config::apply_config_for_test("");
  EXPECT_EQ(config::video.vt.vt_chroma_filter, static_cast<int>(config::vt::chroma_filter_e::sharp));
  EXPECT_EQ(config::video.vt.sharp_eotf, static_cast<int>(config::vt::sharp_eotf_e::srgb));

  config::apply_config_for_test("vt_chroma_filter = sharp_linear\nsharp_eotf = gamma22\n");
  EXPECT_EQ(config::video.vt.vt_chroma_filter, static_cast<int>(config::vt::chroma_filter_e::sharp_linear));
  EXPECT_EQ(config::video.vt.sharp_eotf, static_cast<int>(config::vt::sharp_eotf_e::gamma22));

  // Preferred capture format checks across 8-bit SDR, 10-bit SDR, and 10-bit HDR.
  EXPECT_EQ(
    platf::vt::preferred_capture_pixel_format({video::colorspace_e::rec709, false, 8}, config::vt::chroma_filter_e::sharp, true),
    kCVPixelFormatType_32BGRA
  );
  EXPECT_EQ(
    platf::vt::preferred_capture_pixel_format({video::colorspace_e::bt2020sdr, false, 10}, config::vt::chroma_filter_e::sharp, true),
    kCVPixelFormatType_ARGB2101010LEPacked
  );
  EXPECT_EQ(
    platf::vt::preferred_capture_pixel_format({video::colorspace_e::bt2020sdr, false, 10}, config::vt::chroma_filter_e::sharp, false),
    kCVPixelFormatType_32BGRA
  );
  EXPECT_EQ(
    platf::vt::preferred_capture_pixel_format({video::colorspace_e::bt2020, false, 10}, config::vt::chroma_filter_e::sharp, true),
    kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
  );

  // Broken shader passed into vt::make_encode_device must fail init_encoder loudly when sharp is active.
  config::video.vt.vt_chroma_filter = static_cast<int>(config::vt::chroma_filter_e::sharp);
  auto broken_device = platf::vt::make_encode_device(
    platf::pix_fmt_e::nv12,
    [](int, int) {
    },
    [](int) {
    },
    true,
    "kernel void nope("
  );
  ASSERT_NE(broken_device, nullptr);
  video::config_t cfg {};
  cfg.width = 640;
  cfg.height = 360;
  cfg.framerate = 60;
  cfg.bitrate = 10000;
  cfg.videoFormat = 1;
  EXPECT_FALSE(broken_device->init_encoder(cfg, rec709_limited));

  // Valid Metal sharp conversion end-to-end through vt::make_encode_device (8-bit BGRA -> HEVC & 10-bit l10r -> HEVC Main10 SDR).
  OSType captured_fmt = 0;
  auto sharp_device = platf::vt::make_encode_device(
    platf::pix_fmt_e::p010,
    [](int, int) {
    },
    [&](int fmt) {
      captured_fmt = static_cast<OSType>(fmt);
    },
    true
  );
  ASSERT_NE(sharp_device, nullptr);
  cfg.dynamicRange = 1;
  cfg.encoderCscMode = 4;  // BT.2020 SDR 10-bit
  const auto bt2020_sdr = video::colorspace_from_client_config(cfg, false);
  ASSERT_EQ(bt2020_sdr.colorspace, video::colorspace_e::bt2020sdr);
  if (sharp_device->init_encoder(cfg, bt2020_sdr)) {
    EXPECT_EQ(captured_fmt, kCVPixelFormatType_ARGB2101010LEPacked);
    pixel_buffer_t l10r {640, 360, kCVPixelFormatType_ARGB2101010LEPacked, true};
    fill_l10r(l10r.buf, composite);
    auto img = make_captured_img(l10r.buf);
    EXPECT_EQ(sharp_device->convert(*img), 0);
    bool got_packet = false;
    EXPECT_TRUE(sharp_device->encode_frame(1, true, [&](platf::vt_encoded_frame &&frame) {
      got_packet = !frame.data.empty() && frame.idr;
    }));
    EXPECT_TRUE(got_packet);
  }
}
#endif

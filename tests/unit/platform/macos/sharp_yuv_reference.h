/**
 * @file tests/unit/platform/macos/sharp_yuv_reference.h
 * @brief CPU reference for the GPU sharp-YUV conversion in src/platform/macos/sharp_yuv.mm.
 *
 * This is the oracle the Metal kernels are tested against (within one code value for both 8-bit
 * NV12 and 10-bit P010) and the definition of record for the algorithm: a float port of libwebp's
 * SharpYUV iteration (sharpyuv/sharpyuv.c, BSD-3) generalized to 8-bit and 10-bit Y'CbCr matrices
 * and ranges, with the decoder's chroma upsampler modeled as bilinear with MPEG-2/HEVC siting.
 */
#pragma once

// standard includes
#include <algorithm>
#include <cmath>
#include <cstdint>
#include <vector>

// local includes
#include "src/video_colorspace.h"

namespace sharp_ref {
  /**
   * @brief Gamma-encoded RGB image, three floats per pixel in [0, 1], row-major.
   */
  struct image_t {
    int width;  ///< Width in pixels; must be even.
    int height;  ///< Height in pixels; must be even.
    std::vector<float> rgb;  ///< `width * height * 3` samples.

    /**
     * @brief Access one sample.
     *
     * @param x Column.
     * @param y Row.
     * @param c Channel: 0 red, 1 green, 2 blue.
     * @return Reference to the sample.
     */
    float &at(int x, int y, int c) {
      return rgb[(static_cast<size_t>(y) * width + x) * 3 + c];
    }

    /**
     * @brief Read one sample.
     *
     * @param x Column.
     * @param y Row.
     * @param c Channel: 0 red, 1 green, 2 blue.
     * @return The sample.
     */
    float at(int x, int y, int c) const {
      return rgb[(static_cast<size_t>(y) * width + x) * 3 + c];
    }
  };

  /**
   * @brief 8-bit NV12 planes.
   */
  struct nv12_t {
    int width;  ///< Luma width.
    int height;  ///< Luma height.
    std::vector<uint8_t> y;  ///< `width * height` luma samples.
    std::vector<uint8_t> cbcr;  ///< `(width / 2) * (height / 2)` interleaved Cb, Cr pairs.
  };

  /**
   * @brief 10-bit P010 planes (values in `[0, 1023]` after right-shifting the MSB-aligned 16-bit words by 6).
   */
  struct p010_t {
    int width;  ///< Luma width.
    int height;  ///< Luma height.
    std::vector<uint16_t> y;  ///< `width * height` 10-bit luma samples in `[0, 1023]`.
    std::vector<uint16_t> cbcr;  ///< `(width / 2) * (height / 2)` interleaved 10-bit Cb, Cr pairs in `[0, 1023]`.
  };

  /**
   * @brief Scalars of a Y'CbCr conversion: luma weights and range scaling.
   */
  struct matrix_t {
    float kr;  ///< Red luma weight.
    float kg;  ///< Green luma weight.
    float kb;  ///< Blue luma weight.
    float sy;  ///< Luma scale in code values.
    float oy;  ///< Luma offset in code values.
    float sc;  ///< Chroma scale in code values.
    float cmid;  ///< Neutral chroma code value (`128` for 8-bit, `512` for 10-bit).
    float clo;  ///< Lowest legal chroma code value.
    float chi;  ///< Highest legal chroma code value.
  };

  /**
   * @brief Build the conversion scalars for an 8-bit or 10-bit Sunshine colorspace.
   *
   * @param colorspace Negotiated colorspace.
   * @return Luma weights and range scaling.
   */
  inline matrix_t make_matrix(const video::sunshine_colorspace_t &colorspace) {
    matrix_t m {};
    switch (colorspace.colorspace) {
      case video::colorspace_e::rec601:
        m.kr = 0.299f;
        m.kb = 0.114f;
        break;
      case video::colorspace_e::rec709:
        m.kr = 0.2126f;
        m.kb = 0.0722f;
        break;
      default:
        m.kr = 0.2627f;
        m.kb = 0.0593f;
        break;
    }
    m.kg = 1.0f - m.kr - m.kb;
    if (colorspace.bit_depth == 10) {
      m.sy = colorspace.full_range ? 1023.0f : 876.0f;
      m.oy = colorspace.full_range ? 0.0f : 64.0f;
      m.sc = colorspace.full_range ? 1023.0f : 896.0f;
      m.cmid = 512.0f;
      m.clo = colorspace.full_range ? 0.0f : 64.0f;
      m.chi = colorspace.full_range ? 1023.0f : 960.0f;
    } else {
      m.sy = colorspace.full_range ? 255.0f : 219.0f;
      m.oy = colorspace.full_range ? 0.0f : 16.0f;
      m.sc = colorspace.full_range ? 255.0f : 224.0f;
      m.cmid = 128.0f;
      m.clo = colorspace.full_range ? 0.0f : 16.0f;
      m.chi = colorspace.full_range ? 255.0f : 240.0f;
    }
    return m;
  }

  constexpr float bt709_a = 0.09929682680944f;  ///< BT.709 OETF offset.
  constexpr float bt709_thresh = 0.018053968510807f;  ///< BT.709 OETF linear-segment limit.

  /**
   * @brief Transfer function of the working domain.
   */
  enum class eotf_e {
    none,  ///< Identity: the gamma-domain objective (filter `sharp`).
    srgb,  ///< IEC 61966-2-1 sRGB EOTF (filter `sharp_linear`, default).
    gamma22,  ///< Pure power 2.2.
    gamma24,  ///< Pure power 2.4.
    bt709,  ///< BT.709 OETF inverse (libwebp's SharpYUV curve).
  };

  /**
   * @brief Decode a gamma-encoded value to linear light.
   *
   * @param v Gamma-encoded value in [0, 1].
   * @param eotf Transfer function of the working domain.
   * @return Linear value in [0, 1].
   */
  inline float to_linear(float v, eotf_e eotf) {
    switch (eotf) {
      case eotf_e::none:
        return v;
      case eotf_e::srgb:
        return v <= 0.04045f ? v / 12.92f : std::pow((v + 0.055f) / 1.055f, 2.4f);
      case eotf_e::gamma22:
        return std::pow(v, 2.2f);
      case eotf_e::gamma24:
        return std::pow(v, 2.4f);
      case eotf_e::bt709:
        return v <= 4.5f * bt709_thresh ? v / 4.5f : std::pow((v + bt709_a) / (1.0f + bt709_a), 1.0f / 0.45f);
    }
    return v;
  }

  /**
   * @brief Encode a linear-light value.
   *
   * @param l Linear value; clamped to [0, 1].
   * @param eotf Transfer function of the working domain.
   * @return Gamma-encoded value in [0, 1].
   */
  inline float from_linear(float l, eotf_e eotf) {
    l = std::clamp(l, 0.0f, 1.0f);
    switch (eotf) {
      case eotf_e::none:
        return l;
      case eotf_e::srgb:
        return l <= 0.0031308f ? 12.92f * l : 1.055f * std::pow(l, 1.0f / 2.4f) - 0.055f;
      case eotf_e::gamma22:
        return std::pow(l, 1.0f / 2.2f);
      case eotf_e::gamma24:
        return std::pow(l, 1.0f / 2.4f);
      case eotf_e::bt709:
        return l <= bt709_thresh ? 4.5f * l : (1.0f + bt709_a) * std::pow(l, 0.45f) - bt709_a;
    }
    return l;
  }

  /**
   * @brief Three-channel half-resolution plane.
   */
  struct plane3_t {
    int width;  ///< Width in chroma samples.
    int height;  ///< Height in chroma samples.
    std::vector<float> v;  ///< `width * height * 3` samples.

    /**
     * @brief Access one sample.
     *
     * @param x Column.
     * @param y Row.
     * @param c Channel.
     * @return Reference to the sample.
     */
    float &at(int x, int y, int c) {
      return v[(static_cast<size_t>(y) * width + x) * 3 + c];
    }

    /**
     * @brief Read one sample.
     *
     * @param x Column.
     * @param y Row.
     * @param c Channel.
     * @return The sample.
     */
    float at(int x, int y, int c) const {
      return v[(static_cast<size_t>(y) * width + x) * 3 + c];
    }
  };

  /**
   * @brief Value a bilinear decoder with MPEG-2 chroma siting produces at a luma pixel.
   *
   * @param uv Half-resolution plane.
   * @param px Luma column.
   * @param py Luma row.
   * @param c Channel.
   * @return Interpolated value.
   */
  inline float upsample_bilinear(const plane3_t &uv, int px, int py, int c) {
    const int bx {px >> 1};
    const int by {py >> 1};
    const int byn {std::clamp(by + ((py & 1) ? 1 : -1), 0, uv.height - 1)};
    if ((px & 1) == 0) {
      return 0.75f * uv.at(bx, by, c) + 0.25f * uv.at(bx, byn, c);
    }
    const int bxn {std::min(bx + 1, uv.width - 1)};
    return 0.375f * (uv.at(bx, by, c) + uv.at(bxn, by, c)) + 0.125f * (uv.at(bx, byn, c) + uv.at(bxn, byn, c));
  }

  /**
   * @brief Round and clip to an integer code value.
   *
   * @tparam T Integer output type (`uint8_t` or `uint16_t`).
   * @param v Value in code units.
   * @param lo Lowest legal code value.
   * @param hi Highest legal code value.
   * @return Quantized code value.
   */
  template<class T>
  inline T quantize(float v, float lo, float hi) {
    return static_cast<T>(std::clamp(std::round(v), lo, hi));
  }

  /**
   * @brief Shared floating-point Sharp-YUV iteration producing unquantized `best_y` and `uv`.
   *
   * @param img Source image with even dimensions.
   * @param m Conversion matrix.
   * @param eotf Working domain.
   * @param iterations Fixed iteration count.
   * @param best_y Output full-resolution luma weights.
   * @param uv Output half-resolution RGB chroma residuals.
   */
  inline void sharp_solve(
    const image_t &img,
    const matrix_t &m,
    eotf_e eotf,
    int iterations,
    std::vector<float> &best_y,
    plane3_t &uv
  ) {
    const int w {img.width};
    const int h {img.height};
    const int cw {w / 2};
    const int ch {h / 2};
    const float k[3] {m.kr, m.kg, m.kb};

    best_y.assign(static_cast<size_t>(w) * h, 0.0f);
    std::vector<float> target_y(static_cast<size_t>(w) * h);
    plane3_t target_uv {cw, ch, std::vector<float>(static_cast<size_t>(cw) * ch * 3)};
    uv = plane3_t {cw, ch, std::vector<float>(static_cast<size_t>(cw) * ch * 3)};

    for (int by = 0; by < ch; ++by) {
      for (int bx = 0; bx < cw; ++bx) {
        float lsum[3] {};
        for (int j = 0; j < 2; ++j) {
          for (int i = 0; i < 2; ++i) {
            const int x {2 * bx + i};
            const int y {2 * by + j};
            float wsum {0.0f};
            float lum {0.0f};
            for (int c = 0; c < 3; ++c) {
              const float v {img.at(x, y, c)};
              const float lin {to_linear(v, eotf)};
              lsum[c] += lin;
              wsum += k[c] * v;
              lum += k[c] * lin;
            }
            best_y[static_cast<size_t>(y) * w + x] = wsum;
            target_y[static_cast<size_t>(y) * w + x] = from_linear(lum, eotf);
          }
        }
        float avg[3];
        float gray {0.0f};
        for (int c = 0; c < 3; ++c) {
          avg[c] = from_linear(lsum[c] * 0.25f, eotf);
          gray += k[c] * avg[c];
        }
        for (int c = 0; c < 3; ++c) {
          target_uv.at(bx, by, c) = avg[c] - gray;
          uv.at(bx, by, c) = avg[c] - gray;
        }
      }
    }

    for (int it = 0; it < iterations; ++it) {
      plane3_t next {cw, ch, std::vector<float>(static_cast<size_t>(cw) * ch * 3)};
      for (int by = 0; by < ch; ++by) {
        for (int bx = 0; bx < cw; ++bx) {
          float lsum[3] {};
          for (int j = 0; j < 2; ++j) {
            for (int i = 0; i < 2; ++i) {
              const int x {2 * bx + i};
              const int y {2 * by + j};
              const size_t p {static_cast<size_t>(y) * w + x};
              float lum {0.0f};
              for (int c = 0; c < 3; ++c) {
                const float recon {std::clamp(best_y[p] + upsample_bilinear(uv, x, y, c), 0.0f, 1.0f)};
                const float lin {to_linear(recon, eotf)};
                lsum[c] += lin;
                lum += k[c] * lin;
              }
              best_y[p] = std::clamp(best_y[p] + target_y[p] - from_linear(lum, eotf), 0.0f, 1.0f);
            }
          }
          float avg[3];
          float gray {0.0f};
          for (int c = 0; c < 3; ++c) {
            avg[c] = from_linear(lsum[c] * 0.25f, eotf);
            gray += k[c] * avg[c];
          }
          for (int c = 0; c < 3; ++c) {
            next.at(bx, by, c) = uv.at(bx, by, c) + target_uv.at(bx, by, c) - (avg[c] - gray);
          }
        }
      }
      uv = std::move(next);
    }
  }

  /**
   * @brief Sharp RGB to 8-bit NV12 conversion.
   *
   * @param img Source image with even dimensions.
   * @param colorspace Negotiated 8-bit colorspace.
   * @param eotf Working domain.
   * @param iterations Fixed iteration count (`2` for `sharp`, `4` for `sharp_linear`).
   * @return Quantized 8-bit NV12 planes.
   */
  inline nv12_t sharp_convert(const image_t &img, const video::sunshine_colorspace_t &colorspace, eotf_e eotf, int iterations) {
    auto cs8 = colorspace;
    cs8.bit_depth = 8;
    const matrix_t m {make_matrix(cs8)};
    const int w {img.width};
    const int h {img.height};
    const int cw {w / 2};
    const int ch {h / 2};
    std::vector<float> best_y;
    plane3_t uv {};
    sharp_solve(img, m, eotf, iterations, best_y, uv);

    nv12_t out {w, h, std::vector<uint8_t>(static_cast<size_t>(w) * h), std::vector<uint8_t>(static_cast<size_t>(cw) * ch * 2)};
    for (size_t p = 0; p < best_y.size(); ++p) {
      out.y[p] = quantize<uint8_t>(m.oy + m.sy * best_y[p], m.oy, m.oy + m.sy);
    }
    for (int by = 0; by < ch; ++by) {
      for (int bx = 0; bx < cw; ++bx) {
        const float gray {m.kr * uv.at(bx, by, 0) + m.kg * uv.at(bx, by, 1) + m.kb * uv.at(bx, by, 2)};
        const float cb {(uv.at(bx, by, 2) - gray) / (2.0f * (1.0f - m.kb))};
        const float cr {(uv.at(bx, by, 0) - gray) / (2.0f * (1.0f - m.kr))};
        const size_t p {(static_cast<size_t>(by) * cw + bx) * 2};
        out.cbcr[p] = quantize<uint8_t>(m.cmid + m.sc * cb, m.clo, m.chi);
        out.cbcr[p + 1] = quantize<uint8_t>(m.cmid + m.sc * cr, m.clo, m.chi);
      }
    }
    return out;
  }

  /**
   * @brief Sharp RGB to 10-bit P010 conversion (`[0, 1023]` code values).
   *
   * @param img Source image with even dimensions.
   * @param colorspace Negotiated 10-bit colorspace.
   * @param eotf Working domain.
   * @param iterations Fixed iteration count (`2` for `sharp`, `4` for `sharp_linear`).
   * @return Quantized 10-bit P010 planes.
   */
  inline p010_t sharp_convert_p010(const image_t &img, const video::sunshine_colorspace_t &colorspace, eotf_e eotf, int iterations) {
    auto cs10 = colorspace;
    cs10.bit_depth = 10;
    const matrix_t m {make_matrix(cs10)};
    const int w {img.width};
    const int h {img.height};
    const int cw {w / 2};
    const int ch {h / 2};
    std::vector<float> best_y;
    plane3_t uv {};
    sharp_solve(img, m, eotf, iterations, best_y, uv);

    p010_t out {w, h, std::vector<uint16_t>(static_cast<size_t>(w) * h), std::vector<uint16_t>(static_cast<size_t>(cw) * ch * 2)};
    for (size_t p = 0; p < best_y.size(); ++p) {
      out.y[p] = quantize<uint16_t>(m.oy + m.sy * best_y[p], m.oy, m.oy + m.sy);
    }
    for (int by = 0; by < ch; ++by) {
      for (int bx = 0; bx < cw; ++bx) {
        const float gray {m.kr * uv.at(bx, by, 0) + m.kg * uv.at(bx, by, 1) + m.kb * uv.at(bx, by, 2)};
        const float cb {(uv.at(bx, by, 2) - gray) / (2.0f * (1.0f - m.kb))};
        const float cr {(uv.at(bx, by, 0) - gray) / (2.0f * (1.0f - m.kr))};
        const size_t p {(static_cast<size_t>(by) * cw + bx) * 2};
        out.cbcr[p] = quantize<uint16_t>(m.cmid + m.sc * cb, m.clo, m.chi);
        out.cbcr[p + 1] = quantize<uint16_t>(m.cmid + m.sc * cr, m.clo, m.chi);
      }
    }
    return out;
  }

  /**
   * @brief Chroma a bilinear client reconstructs at a luma pixel, derived from MPEG-2 sample positions.
   *
   * @param c Half-resolution plane.
   * @param px Luma column.
   * @param py Luma row.
   * @param ch Channel.
   * @return Interpolated value.
   */
  inline float client_chroma_at(const plane3_t &c, int px, int py, int ch) {
    const float u {px / 2.0f};
    const float v {(py - 0.5f) / 2.0f};
    const int i0 {static_cast<int>(std::floor(u))};
    const int j0 {static_cast<int>(std::floor(v))};
    const float tu {u - i0};
    const float tv {v - j0};
    const auto at {[&](int i, int j) {
      return c.at(std::clamp(i, 0, c.width - 1), std::clamp(j, 0, c.height - 1), ch);
    }};
    return (1.0f - tu) * (1.0f - tv) * at(i0, j0) + tu * (1.0f - tv) * at(i0 + 1, j0) + (1.0f - tu) * tv * at(i0, j0 + 1) + tu * tv * at(i0 + 1, j0 + 1);
  }

  /**
   * @brief Model of the client: dequantize, upsample chroma with `client_chroma_at()`, invert the matrix.
   *
   * @param nv12 Planes to decode.
   * @param colorspace Colorspace the planes were encoded with.
   * @return Reconstructed RGB, clipped to [0, 1].
   */
  inline image_t decode_bilinear(const nv12_t &nv12, const video::sunshine_colorspace_t &colorspace) {
    auto cs8 = colorspace;
    cs8.bit_depth = 8;
    const matrix_t m {make_matrix(cs8)};
    const int w {nv12.width};
    const int h {nv12.height};
    const int cw {w / 2};
    const int ch {h / 2};
    plane3_t c {cw, ch, std::vector<float>(static_cast<size_t>(cw) * ch * 3)};
    for (int by = 0; by < ch; ++by) {
      for (int bx = 0; bx < cw; ++bx) {
        const size_t p {(static_cast<size_t>(by) * cw + bx) * 2};
        c.at(bx, by, 0) = (nv12.cbcr[p] - m.cmid) / m.sc;
        c.at(bx, by, 1) = (nv12.cbcr[p + 1] - m.cmid) / m.sc;
      }
    }
    image_t out {w, h, std::vector<float>(static_cast<size_t>(w) * h * 3)};
    for (int y = 0; y < h; ++y) {
      for (int x = 0; x < w; ++x) {
        const float yl {(nv12.y[static_cast<size_t>(y) * w + x] - m.oy) / m.sy};
        const float cb {client_chroma_at(c, x, y, 0)};
        const float cr {client_chroma_at(c, x, y, 1)};
        const float r {yl + 2.0f * (1.0f - m.kr) * cr};
        const float b {yl + 2.0f * (1.0f - m.kb) * cb};
        const float g {(yl - m.kr * r - m.kb * b) / m.kg};
        out.at(x, y, 0) = std::clamp(r, 0.0f, 1.0f);
        out.at(x, y, 1) = std::clamp(g, 0.0f, 1.0f);
        out.at(x, y, 2) = std::clamp(b, 0.0f, 1.0f);
      }
    }
    return out;
  }
}  // namespace sharp_ref

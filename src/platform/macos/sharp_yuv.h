/**
 * @file src/platform/macos/sharp_yuv.h
 * @brief Declarations for CPU box and GPU Metal Sharp-YUV 4:2:0 conversion on macOS.
 */
#pragma once

// standard includes
#include <memory>

// platform includes
#include <Accelerate/Accelerate.h>
#include <CoreVideo/CoreVideo.h>

// local includes
#include "src/config.h"
#include "src/platform/common.h"
#include "src/video_colorspace.h"

namespace platf {
  /**
   * @brief How SDR RGB frames are filtered into 4:2:0 chroma; the `vt_chroma_filter` option.
   */
  using chroma_filter_e = config::vt::chroma_filter_e;

  /**
   * @brief Transfer function the `sharp_linear` filter works in; the `sharp_eotf` option.
   */
  using sharp_eotf_e = config::vt::sharp_eotf_e;

  /**
   * @brief Build the vImage RGB to Y'CbCr conversion for an 8-bit Sunshine colorspace.
   *
   * The matrix is derived from the colorspace's luma coefficients (Kr, Kb) and the pixel
   * range from its full/limited flag, covering Rec. 601, Rec. 709, and BT.2020 SDR.
   *
   * @param colorspace Colorspace negotiated with the client.
   * @param info Conversion info to fill.
   * @return vImage status; `kvImageNoError` on success.
   */
  vImage_Error make_argb_to_ypcbcr_info(const video::sunshine_colorspace_t &colorspace, vImage_ARGBToYpCbCr &info);

  /**
   * @brief Convert a BGRA pixel buffer into an 8-bit 4:2:0 bi-planar (NV12) pixel buffer.
   *
   * vImage averages each 2x2 block for chroma, unlike WindowServer and VideoToolbox point
   * subsampling which keep only one chroma sample per block.
   *
   * @param bgra Locked source buffer in `kCVPixelFormatType_32BGRA`.
   * @param nv12 Destination buffer in a `420YpCbCr8BiPlanar` format, same dimensions.
   * @param info Conversion from `make_argb_to_ypcbcr_info()`.
   * @return 0 on success; nonzero on dimension or format mismatch, or vImage failure.
   */
  int convert_bgra_to_nv12(CVPixelBufferRef bgra, CVPixelBufferRef nv12, const vImage_ARGBToYpCbCr &info);

  /**
   * @brief Metal Shading Language source of the sharp YUV kernels.
   *
   * Compiled at runtime by `sharp_yuv_converter_t::create()`; exposed so tests can substitute an
   * unusable program and exercise the fail-fast error path.
   */
  extern const char *const sharp_yuv_shader_source;

  /**
   * @brief GPU sharp RGB to 8-bit NV12 (`420v`/`420f`) or 10-bit P010 (`x420`/`xf20`) conversion.
   *
   * Implements libwebp's SharpYUV iteration (sharpyuv/sharpyuv.c, BSD-3) in Metal, generalized to
   * 8-bit and 10-bit Y'CbCr matrices/ranges and to the display's transfer function. Luma is kept
   * at full resolution and chroma at half resolution; a fixed number of iterations (two for
   * `sharp`, four for `sharp_linear`) predict what a bilinear decoder with MPEG-2/HEVC chroma
   * siting reconstructs and correct luma per pixel and chroma per 2x2 block, so thin colored
   * strokes and UI text retain their tint rather than washing out under 4:2:0 subsampling.
   */
  class sharp_yuv_converter_t {
  public:
    /**
     * @brief Create a converter for one frame size and colorspace (8-bit or 10-bit SDR).
     *
     * Every Metal failure is logged and reported as a null result; callers must fail the session
     * rather than silently falling back to another chroma filter.
     *
     * @param colorspace Colorspace negotiated with the client (`bit_depth` 8 or 10).
     * @param width Frame width; must be positive and even.
     * @param height Frame height; must be positive and even.
     * @param filter Sharp variant; `chroma_filter_e::box` is rejected.
     * @param eotf Transfer function for the `sharp_linear` filter; ignored by `sharp`.
     * @param shader_source Metal source to compile; defaults to `sharp_yuv_shader_source`.
     * @return The converter, or `nullptr` on any failure.
     */
    static std::unique_ptr<sharp_yuv_converter_t> create(
      const video::sunshine_colorspace_t &colorspace,
      int width,
      int height,
      chroma_filter_e filter,
      sharp_eotf_e eotf,
      const char *shader_source = sharp_yuv_shader_source
    );

    ~sharp_yuv_converter_t();

    /**
     * @brief Convert one RGB frame into an 8-bit NV12 or 10-bit P010 destination, waiting for the GPU.
     *
     * Accepts IOSurface-backed `kCVPixelFormatType_32BGRA` or `kCVPixelFormatType_ARGB2101010LEPacked`
     * (`l10r`) sources and writes into an IOSurface-backed `420YpCbCr8BiPlanar` (when created for
     * 8-bit) or `420YpCbCr10BiPlanar` (when created for 10-bit) destination of matching dimensions.
     *
     * @param rgb IOSurface-backed RGB source pixel buffer.
     * @param yuv IOSurface-backed bi-planar 4:2:0 destination pixel buffer.
     * @return 0 on success; nonzero on mismatched buffers or GPU failure.
     */
    int convert(CVPixelBufferRef rgb, CVPixelBufferRef yuv);

    /**
     * @brief GPU execution time of the last successful `convert()`.
     *
     * @return Seconds between the command buffer's GPU start and end.
     */
    [[nodiscard]] double last_gpu_time() const;

  private:
    struct impl_t;  ///< Metal state, kept out of the header so C++ callers need not import Metal.

    explicit sharp_yuv_converter_t(std::unique_ptr<impl_t> impl);

    std::unique_ptr<impl_t> impl;  ///< Metal pipeline and intermediate textures.
  };
}  // namespace platf

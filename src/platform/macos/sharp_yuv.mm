/**
 * @file src/platform/macos/sharp_yuv.mm
 * @brief Definitions for CPU box and GPU Metal Sharp-YUV 4:2:0 conversion on macOS.
 */
// standard includes
#include <cstdint>
#include <cstring>
#include <initializer_list>
#include <string>
#include <string_view>
#include <utility>

// platform includes
#import <Metal/Metal.h>

// local includes
#include "src/logging.h"
#include "src/platform/macos/sharp_yuv.h"

namespace platf {
  using namespace std::literals;

  namespace {
    /**
     * @brief Luma coefficients (Kr, Kb) per ITU-R BT.601, BT.709, and BT.2020.
     *
     * @param colorspace Colorspace negotiated with the client.
     * @param kr Red luma weight to fill.
     * @param kb Blue luma weight to fill.
     * @return `true` when `colorspace` is a recognized Y'CbCr colorspace.
     */
    bool luma_coefficients(const video::sunshine_colorspace_t &colorspace, float &kr, float &kb) {
      switch (colorspace.colorspace) {
        case video::colorspace_e::rec601:
          kr = 0.299f;
          kb = 0.114f;
          return true;
        case video::colorspace_e::rec709:
          kr = 0.2126f;
          kb = 0.0722f;
          return true;
        case video::colorspace_e::bt2020sdr:
        case video::colorspace_e::bt2020:
          kr = 0.2627f;
          kb = 0.0593f;
          return true;
        default:
          return false;
      }
    }

    /**
     * @brief Check that an 8-bit BGRA source and NV12 destination match formats and dimensions.
     *
     * @param bgra Source pixel buffer.
     * @param nv12 Destination pixel buffer.
     * @param what Prefix for diagnostic error logs.
     * @return `true` when the buffers can be converted by `vImage`.
     */
    bool check_box_conversion_buffers(CVPixelBufferRef bgra, CVPixelBufferRef nv12, const char *what) {
      if (!bgra || !nv12) {
        BOOST_LOG(error) << what << ": null pixel buffer"sv;
        return false;
      }
      const auto nv12_format {CVPixelBufferGetPixelFormatType(nv12)};
      if (CVPixelBufferGetPixelFormatType(bgra) != kCVPixelFormatType_32BGRA || (nv12_format != kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange && nv12_format != kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)) {
        BOOST_LOG(error) << what << ": unexpected pixel formats"sv;
        return false;
      }

      const auto width {CVPixelBufferGetWidth(bgra)};
      const auto height {CVPixelBufferGetHeight(bgra)};
      if (width != CVPixelBufferGetWidth(nv12) || height != CVPixelBufferGetHeight(nv12)) {
        BOOST_LOG(error) << what << ": captured frame is "sv << width << 'x' << height
                         << " but encoder frame is "sv << CVPixelBufferGetWidth(nv12) << 'x' << CVPixelBufferGetHeight(nv12);
        return false;
      }
      return true;
    }

    /**
     * @brief Constant buffer layout shared with the Metal Sharp-YUV kernels.
     */
    struct sharp_params_t {
      float k[4];  ///< Luma weights `(kr, kg, kb, 0)`.
      float sy;  ///< Luma scale in code values (`219`/`255` for 8-bit, `876`/`1023` for 10-bit).
      float oy;  ///< Luma offset in code values (`16`/`0` for 8-bit, `64`/`0` for 10-bit).
      float sc;  ///< Chroma scale in code values (`224`/`255` for 8-bit, `896`/`1023` for 10-bit).
      float c_mid;  ///< Neutral chroma code value (`128` for 8-bit, `512` for 10-bit).
      float c_lo;  ///< Lowest legal chroma code value (`16`/`0` for 8-bit, `64`/`0` for 10-bit).
      float c_hi;  ///< Highest legal chroma code value (`240`/`255` for 8-bit, `960`/`1023` for 10-bit).
      uint32_t eotf;  ///< Working domain: `0` identity, `1` sRGB, `2` power gamma, `3` BT.709 OETF inverse.
      float gamma;  ///< Exponent when `eotf == 2`.
      float quant_step;  ///< `0.0` for 8-bit `R8Unorm`, `64.0` for 10-bit MSB-aligned `R16Unorm` (`q << 6`).
      float inv_unorm_max;  ///< `1/255` for 8-bit `R8Unorm`, `1/65535` for 10-bit `R16Unorm`.
      float pad[2];  ///< Alignment padding to 16-byte multiple.
    };

    /**
     * @brief Fixed iteration count per sharp filter mode.
     *
     * @param filter Sharp filter variant.
     * @return Number of chroma-luma refinement iterations (`2` for `sharp`, `4` for `sharp_linear`).
     */
    int sharp_iterations(chroma_filter_e filter) {
      return filter == chroma_filter_e::sharp_linear ? 4 : 2;
    }

    /**
     * @brief Format a transfer-function enum value for log output.
     *
     * @param eotf Transfer function enum value.
     * @return String matching the `sharp_eotf` configuration option.
     */
    std::string_view eotf_name(sharp_eotf_e eotf) {
      switch (eotf) {
        case sharp_eotf_e::srgb:
          return "srgb"sv;
        case sharp_eotf_e::gamma22:
          return "gamma22"sv;
        case sharp_eotf_e::gamma24:
          return "gamma24"sv;
        default:
          return "bt709"sv;
      }
    }

    /**
     * @brief Describe an `NSError` safely for Boost logs.
     *
     * @param ns_error Error from a Metal API call, or nil.
     * @return UTF-8 localized description, or a fallback placeholder.
     */
    std::string describe(NSError *ns_error) {
      return ns_error && ns_error.localizedDescription ? std::string {ns_error.localizedDescription.UTF8String} : "no error description"s;
    }
  }  // namespace

  vImage_Error make_argb_to_ypcbcr_info(const video::sunshine_colorspace_t &colorspace, vImage_ARGBToYpCbCr &info) {
    float kr = 0.0f;
    float kb = 0.0f;
    if (!luma_coefficients(colorspace, kr, kb)) {
      return kvImageInvalidParameter;
    }
    const float kg {1.0f - kr - kb};

    const vImage_ARGBToYpCbCrMatrix matrix {
      .R_Yp = kr,
      .G_Yp = kg,
      .B_Yp = kb,
      .R_Cb = -kr / (2.0f * (1.0f - kb)),
      .G_Cb = -kg / (2.0f * (1.0f - kb)),
      .B_Cb_R_Cr = 0.5f,
      .G_Cr = -kg / (2.0f * (1.0f - kr)),
      .B_Cr = -kb / (2.0f * (1.0f - kr)),
    };

    // Field order: Yp_bias, CbCr_bias, YpRangeMax, CbCrRangeMax, YpMax, YpMin, CbCrMax, CbCrMin.
    const vImage_YpCbCrPixelRange range = colorspace.full_range ?
                                            vImage_YpCbCrPixelRange {0, 128, 255, 255, 255, 0, 255, 0} :
                                            vImage_YpCbCrPixelRange {16, 128, 235, 240, 235, 16, 240, 16};

    return vImageConvert_ARGBToYpCbCr_GenerateConversion(&matrix, &range, &info, kvImageARGB8888, kvImage420Yp8_CbCr8, kvImageNoFlags);
  }

  int convert_bgra_to_nv12(CVPixelBufferRef bgra, CVPixelBufferRef nv12, const vImage_ARGBToYpCbCr &info) {
    if (!check_box_conversion_buffers(bgra, nv12, "BGRA to NV12")) {
      return -1;
    }

    const auto width {CVPixelBufferGetWidth(bgra)};
    const auto height {CVPixelBufferGetHeight(bgra)};

    if (CVPixelBufferLockBaseAddress(nv12, 0) != kCVReturnSuccess) {
      BOOST_LOG(error) << "BGRA to NV12: unable to lock destination buffer"sv;
      return -1;
    }

    const vImage_Buffer src {CVPixelBufferGetBaseAddress(bgra), height, width, CVPixelBufferGetBytesPerRow(bgra)};
    const vImage_Buffer dst_yp {
      CVPixelBufferGetBaseAddressOfPlane(nv12, 0),
      CVPixelBufferGetHeightOfPlane(nv12, 0),
      CVPixelBufferGetWidthOfPlane(nv12, 0),
      CVPixelBufferGetBytesPerRowOfPlane(nv12, 0),
    };
    const vImage_Buffer dst_cbcr {
      CVPixelBufferGetBaseAddressOfPlane(nv12, 1),
      CVPixelBufferGetHeightOfPlane(nv12, 1),
      CVPixelBufferGetWidthOfPlane(nv12, 1),
      CVPixelBufferGetBytesPerRowOfPlane(nv12, 1),
    };

    // vImage expects ARGB channel order; the source bytes are B, G, R, A.
    const uint8_t bgra_to_argb[4] {3, 2, 1, 0};
    const auto status {vImageConvert_ARGB8888To420Yp8_CbCr8(&src, &dst_yp, &dst_cbcr, &info, bgra_to_argb, kvImageNoFlags)};

    CVPixelBufferUnlockBaseAddress(nv12, 0);

    if (status != kvImageNoError) {
      BOOST_LOG(error) << "BGRA to NV12: vImage conversion failed ("sv << status << ')';
      return -1;
    }
    return 0;
  }

  // Sharp YUV. One thread per 2x2 block in every kernel. W is the luma-weighted sum of the
  // gamma-encoded RGB at full resolution; uv is (rgb_avg - k.rgb_avg) at half resolution. Each
  // iteration predicts the decoder output clip(W + upsample(uv)) for a bilinear decoder with
  // MPEG-2/HEVC chroma siting, then moves W by the per-pixel luminance error and uv by the
  // per-block mean error. Supports both 8-bit R8/RG8 NV12 and 10-bit MSB-aligned R16/RG16 P010.
  const char *const sharp_yuv_shader_source = R"MSL(
#include <metal_stdlib>
using namespace metal;

struct sharp_params {
  float4 k;          // luma weights (r, g, b, 0)
  float sy;          // luma scale in code values
  float oy;          // luma offset in code values
  float sc;          // chroma scale in code values
  float c_mid;       // neutral chroma code value (128 for 8-bit, 512 for 10-bit)
  float c_lo;        // lowest legal chroma code value
  float c_hi;        // highest legal chroma code value
  uint eotf;         // working domain: 0 identity, 1 sRGB, 2 power gamma, 3 BT.709 OETF inverse
  float gamma;       // exponent for eotf == 2
  float quant_step;  // 0 for 8-bit R8Unorm, 64 for 10-bit MSB-aligned R16Unorm (code << 6)
  float inv_unorm_max;
  float2 pad;
};

constant float A709 = 0.09929682680944;
constant float T709 = 0.018053968510807;

inline float3 to_lin(float3 v, uint eotf, float g) {
  switch (eotf) {
    case 0: return v;
    case 1: return select(pow((v + 0.055) / 1.055, 2.4), v / 12.92, v <= 0.04045);
    case 2: return pow(v, g);
    default: return select(pow((v + A709) / (1.0 + A709), 1.0 / 0.45), v / 4.5, v <= 4.5 * T709);
  }
}

inline float from_lin(float l, uint eotf, float g) {
  l = clamp(l, 0.0, 1.0);
  switch (eotf) {
    case 0: return l;
    case 1: return l <= 0.0031308 ? 12.92 * l : 1.055 * pow(l, 1.0 / 2.4) - 0.055;
    case 2: return pow(l, 1.0 / g);
    default: return l <= T709 ? 4.5 * l : (1.0 + A709) * pow(l, 0.45) - A709;
  }
}

inline float3 from_lin3(float3 l, uint eotf, float g) {
  return float3(from_lin(l.x, eotf, g), from_lin(l.y, eotf, g), from_lin(l.z, eotf, g));
}

inline float encode_code(float code, float lo, float hi, constant sharp_params &p) {
  float clamped = clamp(code, lo, hi);
  if (p.quant_step > 0.0) {
    return (rint(clamped) * p.quant_step) * p.inv_unorm_max;
  }
  return clamped * p.inv_unorm_max;
}

// Chroma a bilinear decoder with MPEG-2/HEVC siting reconstructs at luma pixel p: co-sited with
// the even column (weights 1 / 1/2,1/2) and centered between rows (3/4, 1/4).
inline float3 upsample(texture2d<float, access::read> uv, int2 p) {
  int2 b = p >> 1;
  int2 n = int2(uv.get_width(), uv.get_height()) - 1;
  int dy = (p.y & 1) ? 1 : -1;
  int2 by = clamp(int2(b.x, b.y + dy), int2(0), n);
  if ((p.x & 1) == 0) {
    return 0.75 * uv.read(uint2(b)).xyz + 0.25 * uv.read(uint2(by)).xyz;
  }
  int2 bx = clamp(int2(b.x + 1, b.y), int2(0), n);
  int2 bxy = clamp(int2(b.x + 1, by.y), int2(0), n);
  return 0.375 * (uv.read(uint2(b)).xyz + uv.read(uint2(bx)).xyz) + 0.125 * (uv.read(uint2(by)).xyz + uv.read(uint2(bxy)).xyz);
}

kernel void sharp_init(texture2d<float, access::read> src [[texture(0)]],
                       texture2d<float, access::write> best_y [[texture(1)]],
                       texture2d<float, access::write> target_y [[texture(2)]],
                       texture2d<float, access::write> target_uv [[texture(3)]],
                       texture2d<float, access::write> best_uv [[texture(4)]],
                       constant sharp_params &p [[buffer(0)]],
                       uint2 gid [[thread_position_in_grid]]) {
  if (gid.x >= target_uv.get_width() || gid.y >= target_uv.get_height()) return;
  float3 k = p.k.xyz;
  uint2 o = gid * 2;
  float3 lsum = 0;
  for (uint j = 0; j < 2; j++) {
    for (uint i = 0; i < 2; i++) {
      float3 rgb = src.read(o + uint2(i, j)).rgb;
      float3 lin = to_lin(rgb, p.eotf, p.gamma);
      lsum += lin;
      best_y.write(dot(rgb, k), o + uint2(i, j));
      target_y.write(from_lin(dot(lin, k), p.eotf, p.gamma), o + uint2(i, j));
    }
  }
  float3 avg = from_lin3(lsum * 0.25, p.eotf, p.gamma);
  float3 uv = avg - dot(avg, k);
  target_uv.write(float4(uv, 0), gid);
  best_uv.write(float4(uv, 0), gid);
}

kernel void sharp_iterate(texture2d<float, access::read_write> best_y [[texture(0)]],
                          texture2d<float, access::read> target_y [[texture(1)]],
                          texture2d<float, access::read> target_uv [[texture(2)]],
                          texture2d<float, access::read> uv_in [[texture(3)]],
                          texture2d<float, access::write> uv_out [[texture(4)]],
                          constant sharp_params &p [[buffer(0)]],
                          uint2 gid [[thread_position_in_grid]]) {
  if (gid.x >= uv_in.get_width() || gid.y >= uv_in.get_height()) return;
  float3 k = p.k.xyz;
  int2 o = int2(gid) * 2;
  float3 lsum = 0;
  for (int j = 0; j < 2; j++) {
    for (int i = 0; i < 2; i++) {
      int2 q = o + int2(i, j);
      float w = best_y.read(uint2(q)).x;
      float3 recon = clamp(w + upsample(uv_in, q), 0.0, 1.0);
      float3 lin = to_lin(recon, p.eotf, p.gamma);
      lsum += lin;
      float dy = target_y.read(uint2(q)).x - from_lin(dot(lin, k), p.eotf, p.gamma);
      best_y.write(clamp(w + dy, 0.0, 1.0), uint2(q));
    }
  }
  float3 avg = from_lin3(lsum * 0.25, p.eotf, p.gamma);
  float3 cur = avg - dot(avg, k);
  uv_out.write(float4(uv_in.read(gid).xyz + target_uv.read(gid).xyz - cur, 0), gid);
}

kernel void sharp_finish(texture2d<float, access::read> best_y [[texture(0)]],
                         texture2d<float, access::read> uv [[texture(1)]],
                         texture2d<float, access::write> y_plane [[texture(2)]],
                         texture2d<float, access::write> cbcr_plane [[texture(3)]],
                         constant sharp_params &p [[buffer(0)]],
                         uint2 gid [[thread_position_in_grid]]) {
  if (gid.x >= uv.get_width() || gid.y >= uv.get_height()) return;
  float3 k = p.k.xyz;
  uint2 o = gid * 2;
  float y_hi = p.oy + p.sy;
  for (uint j = 0; j < 2; j++) {
    for (uint i = 0; i < 2; i++) {
      float y_code = p.oy + p.sy * best_y.read(o + uint2(i, j)).x;
      y_plane.write(encode_code(y_code, p.oy, y_hi, p), o + uint2(i, j));
    }
  }
  float3 d = uv.read(gid).xyz;
  float g = dot(d, k);
  float cb = p.c_mid + p.sc * (d.z - g) / (2.0 * (1.0 - k.z));
  float cr = p.c_mid + p.sc * (d.x - g) / (2.0 * (1.0 - k.x));
  cbcr_plane.write(float4(encode_code(cb, p.c_lo, p.c_hi, p), encode_code(cr, p.c_lo, p.c_hi, p), 0, 0), gid);
}
)MSL";

  /**
   * @brief Metal state of one sharp converter instance.
   */
  struct sharp_yuv_converter_t::impl_t {
    int width {0};  ///< Frame width in pixels.
    int height {0};  ///< Frame height in pixels.
    unsigned bit_depth {8};  ///< Target YUV bit depth (`8` or `10`).
    int iterations {2};  ///< Fixed iteration count for this filter.
    id<MTLDevice> device {nil};  ///< Metal GPU device.
    id<MTLCommandQueue> queue {nil};  ///< Queue conversions are submitted to.
    id<MTLComputePipelineState> init_pso {nil};  ///< `sharp_init` pipeline state.
    id<MTLComputePipelineState> iterate_pso {nil};  ///< `sharp_iterate` pipeline state.
    id<MTLComputePipelineState> finish_pso {nil};  ///< `sharp_finish` pipeline state.
    id<MTLBuffer> params {nil};  ///< Constant buffer holding `sharp_params_t`.
    id<MTLTexture> best_y {nil};  ///< Full-resolution luma working buffer (`R32Float`).
    id<MTLTexture> target_y {nil};  ///< Full-resolution target luminance (`R16Float`).
    id<MTLTexture> target_uv {nil};  ///< Half-resolution target chroma (`RGBA16Float`).
    id<MTLTexture> uv_a {nil};  ///< Chroma ping buffer.
    id<MTLTexture> uv_b {nil};  ///< Chroma pong buffer.
    CVMetalTextureCacheRef texture_cache {nullptr};  ///< Wraps IOSurface-backed pixel buffers as textures.
    double last_gpu_time {0.0};  ///< Seconds the last command buffer spent executing on the GPU.

    ~impl_t() {
      [uv_b release];
      [uv_a release];
      [target_uv release];
      [target_y release];
      [best_y release];
      [params release];
      [finish_pso release];
      [iterate_pso release];
      [init_pso release];
      [queue release];
      if (texture_cache) {
        CFRelease(texture_cache);
      }
      [device release];
    }

    /**
     * @brief Allocate a private GPU texture for intermediate values.
     *
     * @param format Metal pixel format.
     * @param w Texture width.
     * @param h Texture height.
     * @return Allocated Metal texture, or nil when refused by the device.
     */
    id<MTLTexture> make_texture(MTLPixelFormat format, int w, int h) const {
      MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:w height:h mipmapped:NO];
      desc.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
      desc.storageMode = MTLStorageModePrivate;
      return [device newTextureWithDescriptor:desc];
    }
  };

  sharp_yuv_converter_t::sharp_yuv_converter_t(std::unique_ptr<impl_t> impl):
      impl(std::move(impl)) {
  }

  sharp_yuv_converter_t::~sharp_yuv_converter_t() = default;

  std::unique_ptr<sharp_yuv_converter_t> sharp_yuv_converter_t::create(
    const video::sunshine_colorspace_t &colorspace,
    int width,
    int height,
    chroma_filter_e filter,
    sharp_eotf_e eotf,
    const char *shader_source
  ) {
    if (filter != chroma_filter_e::sharp && filter != chroma_filter_e::sharp_linear) {
      BOOST_LOG(error) << "Sharp YUV: not a sharp chroma filter ("sv << static_cast<int>(filter) << ')';
      return nullptr;
    }
    if (width <= 0 || height <= 0 || width % 2 || height % 2) {
      BOOST_LOG(error) << "Sharp YUV: frame size "sv << width << 'x' << height << " must be even"sv;
      return nullptr;
    }
    if (colorspace.bit_depth != 8 && colorspace.bit_depth != 10) {
      BOOST_LOG(error) << "Sharp YUV: unsupported bit depth "sv << colorspace.bit_depth;
      return nullptr;
    }

    sharp_params_t params {};
    if (!luma_coefficients(colorspace, params.k[0], params.k[2])) {
      BOOST_LOG(error) << "Sharp YUV: unsupported colorspace"sv;
      return nullptr;
    }
    params.k[1] = 1.0f - params.k[0] - params.k[2];
    if (colorspace.bit_depth == 10) {
      params.sy = colorspace.full_range ? 1023.0f : 876.0f;
      params.oy = colorspace.full_range ? 0.0f : 64.0f;
      params.sc = colorspace.full_range ? 1023.0f : 896.0f;
      params.c_mid = 512.0f;
      params.c_lo = colorspace.full_range ? 0.0f : 64.0f;
      params.c_hi = colorspace.full_range ? 1023.0f : 960.0f;
      params.quant_step = 64.0f;
      params.inv_unorm_max = 1.0f / 65535.0f;
    } else {
      params.sy = colorspace.full_range ? 255.0f : 219.0f;
      params.oy = colorspace.full_range ? 0.0f : 16.0f;
      params.sc = colorspace.full_range ? 255.0f : 224.0f;
      params.c_mid = 128.0f;
      params.c_lo = colorspace.full_range ? 0.0f : 16.0f;
      params.c_hi = colorspace.full_range ? 255.0f : 240.0f;
      params.quant_step = 0.0f;
      params.inv_unorm_max = 1.0f / 255.0f;
    }

    if (filter == chroma_filter_e::sharp_linear) {
      switch (eotf) {
        case sharp_eotf_e::srgb:
          params.eotf = 1;
          break;
        case sharp_eotf_e::gamma22:
          params.eotf = 2;
          params.gamma = 2.2f;
          break;
        case sharp_eotf_e::gamma24:
          params.eotf = 2;
          params.gamma = 2.4f;
          break;
        default:
          params.eotf = 3;
          break;
      }
    }

    @autoreleasepool {
      auto impl {std::make_unique<impl_t>()};
      impl->width = width;
      impl->height = height;
      impl->bit_depth = colorspace.bit_depth;
      impl->iterations = sharp_iterations(filter);
      impl->device = MTLCreateSystemDefaultDevice();
      if (!impl->device) {
        BOOST_LOG(error) << "Sharp YUV: no Metal device"sv;
        return nullptr;
      }
      impl->queue = [impl->device newCommandQueue];
      if (!impl->queue) {
        BOOST_LOG(error) << "Sharp YUV: unable to create a Metal command queue"sv;
        return nullptr;
      }

      NSError *ns_error = nil;
      const char *effective_source = shader_source ? shader_source : sharp_yuv_shader_source;
      id<MTLLibrary> library = [impl->device newLibraryWithSource:[NSString stringWithUTF8String:effective_source] options:nil error:&ns_error];
      if (!library) {
        BOOST_LOG(error) << "Sharp YUV: shader compilation failed: "sv << describe(ns_error);
        return nullptr;
      }
      const auto make_pipeline {[&](const char *name) -> id<MTLComputePipelineState> {
        id<MTLFunction> function = [library newFunctionWithName:[NSString stringWithUTF8String:name]];
        if (!function) {
          BOOST_LOG(error) << "Sharp YUV: kernel "sv << name << " missing from the shader"sv;
          return nil;
        }
        NSError *pipeline_error = nil;
        id<MTLComputePipelineState> pso = [impl->device newComputePipelineStateWithFunction:function error:&pipeline_error];
        [function release];
        if (!pso) {
          BOOST_LOG(error) << "Sharp YUV: pipeline "sv << name << " failed: "sv << describe(pipeline_error);
        }
        return pso;
      }};
      impl->init_pso = make_pipeline("sharp_init");
      impl->iterate_pso = make_pipeline("sharp_iterate");
      impl->finish_pso = make_pipeline("sharp_finish");
      [library release];
      if (!impl->init_pso || !impl->iterate_pso || !impl->finish_pso) {
        return nullptr;
      }

      impl->params = [impl->device newBufferWithBytes:&params length:sizeof(params) options:MTLResourceStorageModeShared];
      impl->best_y = impl->make_texture(MTLPixelFormatR32Float, width, height);
      impl->target_y = impl->make_texture(MTLPixelFormatR16Float, width, height);
      impl->target_uv = impl->make_texture(MTLPixelFormatRGBA16Float, width / 2, height / 2);
      impl->uv_a = impl->make_texture(MTLPixelFormatRGBA16Float, width / 2, height / 2);
      impl->uv_b = impl->make_texture(MTLPixelFormatRGBA16Float, width / 2, height / 2);
      if (!impl->params || !impl->best_y || !impl->target_y || !impl->target_uv || !impl->uv_a || !impl->uv_b) {
        BOOST_LOG(error) << "Sharp YUV: unable to allocate GPU buffers for "sv << width << 'x' << height;
        return nullptr;
      }

      if (const auto status {CVMetalTextureCacheCreate(kCFAllocatorDefault, nullptr, impl->device, nullptr, &impl->texture_cache)}; status != kCVReturnSuccess) {
        BOOST_LOG(error) << "Sharp YUV: unable to create a Metal texture cache ("sv << status << ')';
        return nullptr;
      }

      BOOST_LOG(info) << "Sharp YUV: "sv << impl->bit_depth << "-bit "sv << (params.eotf ? "linear-light"sv : "gamma-domain"sv)
                      << " chroma filter"sv << (params.eotf ? " (sharp_eotf = "s + std::string {eotf_name(eotf)} + ')' : ""s)
                      << ", "sv << impl->iterations << " iterations, on "sv << [[impl->device name] UTF8String]
                      << " for "sv << width << 'x' << height;
      return std::unique_ptr<sharp_yuv_converter_t>(new sharp_yuv_converter_t(std::move(impl)));
    }
  }

  double sharp_yuv_converter_t::last_gpu_time() const {
    return impl->last_gpu_time;
  }

  int sharp_yuv_converter_t::convert(CVPixelBufferRef rgb, CVPixelBufferRef yuv) {
    if (!rgb || !yuv) {
      BOOST_LOG(error) << "Sharp YUV: null pixel buffer"sv;
      return -1;
    }

    const auto src_format = CVPixelBufferGetPixelFormatType(rgb);
    const auto dst_format = CVPixelBufferGetPixelFormatType(yuv);
    const bool valid_src = src_format == kCVPixelFormatType_32BGRA || src_format == kCVPixelFormatType_ARGB2101010LEPacked;
    const bool valid_dst = impl->bit_depth == 10 ?
                             (dst_format == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange || dst_format == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange) :
                             (dst_format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange || dst_format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange);
    if (!valid_src || !valid_dst) {
      BOOST_LOG(error) << "Sharp YUV: unexpected pixel formats"sv;
      return -1;
    }

    if (static_cast<int>(CVPixelBufferGetWidth(rgb)) != impl->width || static_cast<int>(CVPixelBufferGetHeight(rgb)) != impl->height || static_cast<int>(CVPixelBufferGetWidth(yuv)) != impl->width || static_cast<int>(CVPixelBufferGetHeight(yuv)) != impl->height) {
      BOOST_LOG(error) << "Sharp YUV: converter is "sv << impl->width << 'x' << impl->height
                       << " but buffers are "sv << CVPixelBufferGetWidth(rgb) << 'x' << CVPixelBufferGetHeight(rgb)
                       << " -> "sv << CVPixelBufferGetWidth(yuv) << 'x' << CVPixelBufferGetHeight(yuv);
      return -1;
    }

    if (!CVPixelBufferGetIOSurface(rgb) || !CVPixelBufferGetIOSurface(yuv)) {
      BOOST_LOG(error) << "Sharp YUV: pixel buffers must be IOSurface-backed"sv;
      return -1;
    }

    const MTLPixelFormat mtl_src_format = src_format == kCVPixelFormatType_ARGB2101010LEPacked ? MTLPixelFormatBGR10A2Unorm : MTLPixelFormatBGRA8Unorm;
    const MTLPixelFormat mtl_y_format = impl->bit_depth == 10 ? MTLPixelFormatR16Unorm : MTLPixelFormatR8Unorm;
    const MTLPixelFormat mtl_uv_format = impl->bit_depth == 10 ? MTLPixelFormatRG16Unorm : MTLPixelFormatRG8Unorm;

    @autoreleasepool {
      CVMetalTextureRef src_ref {nullptr};
      CVMetalTextureRef y_ref {nullptr};
      CVMetalTextureRef cbcr_ref {nullptr};
      const auto release_refs {[&]() {
        if (cbcr_ref) {
          CFRelease(cbcr_ref);
        }
        if (y_ref) {
          CFRelease(y_ref);
        }
        if (src_ref) {
          CFRelease(src_ref);
        }
        CVMetalTextureCacheFlush(impl->texture_cache, 0);
      }};
      const auto wrap {[&](CVPixelBufferRef buffer, size_t plane, MTLPixelFormat format, int w, int h, CVMetalTextureRef &ref) {
        const auto status {CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, impl->texture_cache, buffer, nullptr, format, w, h, plane, &ref)};
        if (status != kCVReturnSuccess) {
          BOOST_LOG(error) << "Sharp YUV: unable to wrap plane "sv << plane << " as a Metal texture ("sv << status << ')';
          return false;
        }
        return true;
      }};
      if (!wrap(rgb, 0, mtl_src_format, impl->width, impl->height, src_ref) || !wrap(yuv, 0, mtl_y_format, impl->width, impl->height, y_ref) || !wrap(yuv, 1, mtl_uv_format, impl->width / 2, impl->height / 2, cbcr_ref)) {
        release_refs();
        return -1;
      }
      id<MTLTexture> src = CVMetalTextureGetTexture(src_ref);
      id<MTLTexture> y_plane = CVMetalTextureGetTexture(y_ref);
      id<MTLTexture> cbcr_plane = CVMetalTextureGetTexture(cbcr_ref);

      id<MTLCommandBuffer> command_buffer = [impl->queue commandBuffer];
      id<MTLComputeCommandEncoder> encoder = [command_buffer computeCommandEncoder];
      const MTLSize grid {static_cast<NSUInteger>(impl->width / 2), static_cast<NSUInteger>(impl->height / 2), 1};
      const MTLSize threadgroup {16, 16, 1};
      const auto dispatch {[&](id<MTLComputePipelineState> pso, std::initializer_list<id<MTLTexture>> textures) {
        [encoder setComputePipelineState:pso];
        NSUInteger index {0};
        for (id<MTLTexture> texture : textures) {
          [encoder setTexture:texture atIndex:index++];
        }
        [encoder setBuffer:impl->params offset:0 atIndex:0];
        [encoder dispatchThreads:grid threadsPerThreadgroup:threadgroup];
      }};
      dispatch(impl->init_pso, {src, impl->best_y, impl->target_y, impl->target_uv, impl->uv_a});
      id<MTLTexture> uv_in = impl->uv_a;
      id<MTLTexture> uv_out = impl->uv_b;
      for (int i = 0; i < impl->iterations; ++i) {
        dispatch(impl->iterate_pso, {impl->best_y, impl->target_y, impl->target_uv, uv_in, uv_out});
        std::swap(uv_in, uv_out);
      }
      dispatch(impl->finish_pso, {impl->best_y, uv_in, y_plane, cbcr_plane});
      [encoder endEncoding];
      [command_buffer commit];
      // VideoToolbox reads the IOSurface on its own hardware queue without a Metal fence, so the
      // GPU pass must complete before the pooled pixel buffer is submitted for encoding.
      [command_buffer waitUntilCompleted];
      const auto status {[command_buffer status]};
      impl->last_gpu_time = [command_buffer GPUEndTime] - [command_buffer GPUStartTime];
      release_refs();
      if (status != MTLCommandBufferStatusCompleted) {
        BOOST_LOG(error) << "Sharp YUV: GPU conversion failed ("sv << static_cast<int>(status) << "): "sv << describe([command_buffer error]);
        return -1;
      }
    }
    return 0;
  }

  bool sharp_yuv_usable(config::vt::chroma_filter_e filter, config::vt::sharp_eotf_e eotf, const char *shader_source) {
    if (filter == chroma_filter_e::box) {
      return true;
    }
    const auto fail {[&]() {
      BOOST_LOG(error) << "vt_chroma_filter = "sv << (filter == chroma_filter_e::sharp ? "sharp"sv : "sharp_linear"sv)
                       << " cannot be used: the Metal sharp YUV setup failed (see the errors above). Sunshine does not fall back to the box filter or to another encoder; fix the GPU setup or set vt_chroma_filter = box"sv;
      return false;
    }};
    const video::sunshine_colorspace_t colorspace {video::colorspace_e::rec709, false, 8};
    constexpr int width {1920};
    constexpr int height {1080};
    auto converter {sharp_yuv_converter_t::create(colorspace, width, height, filter, eotf, shader_source ? shader_source : sharp_yuv_shader_source)};
    if (!converter) {
      return fail();
    }

    CFDictionaryRef props {CFDictionaryCreate(kCFAllocatorDefault, nullptr, nullptr, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks)};
    const void *keys[] {kCVPixelBufferIOSurfacePropertiesKey};
    const void *values[] {props};
    CFDictionaryRef attributes {CFDictionaryCreate(kCFAllocatorDefault, keys, values, 1, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks)};
    CVPixelBufferRef bgra {};
    CVPixelBufferRef nv12 {};
    const auto bgra_status {CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, attributes, &bgra)};
    const auto nv12_status {CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, attributes, &nv12)};
    CFRelease(attributes);
    CFRelease(props);
    const auto release {[&]() {
      if (nv12) {
        CVPixelBufferRelease(nv12);
      }
      if (bgra) {
        CVPixelBufferRelease(bgra);
      }
    }};
    if (bgra_status != kCVReturnSuccess || nv12_status != kCVReturnSuccess) {
      BOOST_LOG(error) << "Sharp YUV: unable to allocate IOSurface-backed test frames ("sv << bgra_status << ", "sv << nv12_status << ')';
      release();
      return fail();
    }
    CVPixelBufferLockBaseAddress(bgra, 0);
    std::memset(CVPixelBufferGetBaseAddress(bgra), 0xff, CVPixelBufferGetBytesPerRow(bgra) * height);
    CVPixelBufferUnlockBaseAddress(bgra, 0);
    CVPixelBufferLockBaseAddress(nv12, 0);
    std::memset(CVPixelBufferGetBaseAddressOfPlane(nv12, 0), 0, CVPixelBufferGetBytesPerRowOfPlane(nv12, 0) * height);
    std::memset(CVPixelBufferGetBaseAddressOfPlane(nv12, 1), 0, CVPixelBufferGetBytesPerRowOfPlane(nv12, 1) * (height / 2));
    CVPixelBufferUnlockBaseAddress(nv12, 0);

    if (converter->convert(bgra, nv12)) {
      release();
      return fail();
    }

    bool output_ok {true};
    CVPixelBufferLockBaseAddress(nv12, kCVPixelBufferLock_ReadOnly);
    const auto *yp = static_cast<const uint8_t *>(CVPixelBufferGetBaseAddressOfPlane(nv12, 0));
    const auto ys {CVPixelBufferGetBytesPerRowOfPlane(nv12, 0)};
    const auto *cp = static_cast<const uint8_t *>(CVPixelBufferGetBaseAddressOfPlane(nv12, 1));
    const auto cs {CVPixelBufferGetBytesPerRowOfPlane(nv12, 1)};
    for (const auto [x, y] : {std::pair {0, 0}, std::pair {width - 2, 0}, std::pair {0, height - 2}, std::pair {width - 2, height - 2}}) {
      output_ok = output_ok && yp[y * ys + x] == 235 && yp[(y + 1) * ys + x + 1] == 235 && cp[(y / 2) * cs + x] == 128 && cp[(y / 2) * cs + x + 1] == 128;
    }
    CVPixelBufferUnlockBaseAddress(nv12, kCVPixelBufferLock_ReadOnly);
    release();
    if (!output_ok) {
      BOOST_LOG(error) << "Sharp YUV: the GPU conversion ran but produced wrong output for a white frame"sv;
      return fail();
    }
    return true;
  }
}  // namespace platf

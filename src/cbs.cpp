/**
 * @file src/cbs.cpp
 * @brief Definitions for FFmpeg Coded Bitstream API.
 */
#include <algorithm>
#include <array>
#include <cstring>
extern "C" {
// lib includes
#include <libavcodec/avcodec.h>
#include <libavcodec/cbs_h264.h>
#include <libavcodec/cbs_h265.h>
#include <libavcodec/h264_levels.h>
#include <libavutil/pixdesc.h>
}

// local includes
#include "cbs.h"
#include "logging.h"
#include "utility.h"

using namespace std::literals;

namespace cbs {
  /**
   * @brief Release an FFmpeg coded bitstream context.
   *
   * @param c Context pointer owned by the safe pointer wrapper.
   */
  void close(CodedBitstreamContext *c) {
    ff_cbs_close(&c);
  }

  /**
   * @brief Owning coded bitstream context pointer that calls ff_cbs_close.
   */
  using ctx_t = util::safe_ptr<CodedBitstreamContext, &close>;

  /**
   * @brief Owns an FFmpeg coded bitstream fragment and frees fragment buffers on destruction.
   */
  class frag_t: public CodedBitstreamFragment {
  public:
    /**
     * @brief Move-construct a coded bitstream fragment and transfer FFmpeg-owned buffers.
     *
     * @param o Fragment whose allocated buffers are transferred to this instance.
     */
    frag_t(frag_t &&o) {
      std::copy((std::uint8_t *) &o, (std::uint8_t *) (&o + 1), (std::uint8_t *) this);

      o.data = nullptr;
      o.units = nullptr;
    };

    frag_t() {
      std::fill_n((std::uint8_t *) this, sizeof(*this), 0);
    }

    /**
     * @brief Move-assign a coded bitstream fragment and transfer FFmpeg-owned buffers.
     *
     * @param o Fragment whose allocated buffers are transferred to this instance.
     * @return Reference to this fragment.
     */
    frag_t &operator=(frag_t &&o) {
      std::copy((std::uint8_t *) &o, (std::uint8_t *) (&o + 1), (std::uint8_t *) this);

      o.data = nullptr;
      o.units = nullptr;

      return *this;
    };

    ~frag_t() {
      if (data || units) {
        ff_cbs_fragment_free(this);
      }
    }
  };

  /**
   * @brief Serialize a mutable copy of a coded bitstream unit without modifying its source.
   *
   * @param cbs_ctx Coded bitstream context initialized for the codec.
   * @param nal NAL unit type to insert into the fragment.
   * @tparam Unit Complete codec-specific parameter-set type.
   * @param unit Parameter set to copy for FFmpeg's mutable writer interface.
   * @param codec_id FFmpeg codec identifier used by the context.
   * @return Serialized NAL unit bytes, or an empty buffer if FFmpeg rejects the fragment.
   */
  template<class Unit>
  util::buffer_t<std::uint8_t> write(cbs::ctx_t &cbs_ctx, std::uint8_t nal, const Unit &unit, AVCodecID codec_id) {
    // Parameter sets can be too large for the stack, and the fragment borrows this mutable copy.
    auto content = std::make_unique<Unit>(unit);
    cbs::frag_t frag;
    auto err = ff_cbs_insert_unit_content(&frag, -1, nal, content.get(), nullptr);
    if (err < 0) {
      std::array<char, AV_ERROR_MAX_STRING_SIZE> err_str {0};
      BOOST_LOG(error) << "Could not insert NAL unit SPS: "sv << av_make_error_string(err_str.data(), AV_ERROR_MAX_STRING_SIZE, err);

      return {};
    }

    err = ff_cbs_write_fragment_data(cbs_ctx.get(), &frag);
    if (err < 0) {
      std::array<char, AV_ERROR_MAX_STRING_SIZE> err_str {0};
      BOOST_LOG(error) << "Could not write fragment data: "sv << av_make_error_string(err_str.data(), AV_ERROR_MAX_STRING_SIZE, err);

      return {};
    }

    // frag.data_size * 8 - frag.data_bit_padding == bits in fragment
    util::buffer_t<std::uint8_t> data {frag.data_size};
    std::copy_n(frag.data, frag.data_size, std::begin(data));

    return data;
  }

  /**
   * @brief Serialize a prepared coded bitstream unit with a temporary context.
   *
   * @param nal NAL unit type to insert into the fragment.
   * @tparam Unit Complete codec-specific parameter-set type.
   * @param unit Parameter set to copy for FFmpeg's mutable writer interface.
   * @param codec_id FFmpeg codec identifier used to initialize the temporary context.
   * @return Serialized NAL unit bytes, or an empty buffer if FFmpeg rejects the fragment.
   */
  template<class Unit>
  util::buffer_t<std::uint8_t> write(std::uint8_t nal, const Unit &unit, AVCodecID codec_id) {
    cbs::ctx_t cbs_ctx;
    ff_cbs_init(&cbs_ctx, codec_id, nullptr);

    return write(cbs_ctx, nal, unit, codec_id);
  }

  namespace {
    /**
     * @brief Serialize one decomposed coded bitstream unit into raw NAL bytes without an Annex-B start code.
     *
     * @tparam Unit Codec-specific raw unit type (`H264RawSPS`, `H265RawVPS`, `H265RawSPS`).
     * @param cbs_ctx Initialized coded bitstream writer context.
     * @param nal NAL unit type number.
     * @param unit Unit structure to serialize.
     * @return Raw EBSP NAL bytes without start code, or empty vector on failure.
     */
    template<class Unit>
    std::vector<std::uint8_t> write_raw_nal(cbs::ctx_t &cbs_ctx, std::uint8_t nal, const Unit &unit) {
      auto content = std::make_unique<Unit>(unit);
      cbs::frag_t frag;
      auto err = ff_cbs_insert_unit_content(&frag, -1, nal, content.get(), nullptr);
      if (err < 0) {
        std::array<char, AV_ERROR_MAX_STRING_SIZE> err_str {0};
        BOOST_LOG(error) << "Could not insert raw NAL unit: "sv << av_make_error_string(err_str.data(), AV_ERROR_MAX_STRING_SIZE, err);
        return {};
      }

      err = ff_cbs_write_fragment_data(cbs_ctx.get(), &frag);
      if (err < 0 || frag.nb_units < 1 || !frag.units[0].data || frag.units[0].data_size == 0) {
        std::array<char, AV_ERROR_MAX_STRING_SIZE> err_str {0};
        BOOST_LOG(error) << "Could not serialize raw NAL unit: "sv << av_make_error_string(err_str.data(), AV_ERROR_MAX_STRING_SIZE, err);
        return {};
      }

      return std::vector<std::uint8_t>(frag.units[0].data, frag.units[0].data + frag.units[0].data_size);
    }

    /**
     * @brief Populate low-latency zero-reorder VUI and reference buffering fields on an H.264 SPS.
     *
     * @param sps Mutable H.264 SPS copy to update.
     * @param orig_sps Original H.264 SPS read from the encoder.
     * @param color_range FFmpeg full/limited color range.
     * @param color_primaries FFmpeg color primaries.
     * @param color_trc FFmpeg transfer characteristic.
     * @param colorspace FFmpeg YCbCr matrix coefficients.
     * @param requested_refs Explicit encoder reference count when positive, or 0 to preserve `sps.max_num_ref_frames`.
     */
    void populate_h264_sps_vui(
      H264RawSPS &sps,
      const H264RawSPS &orig_sps,
      AVColorRange color_range,
      AVColorPrimaries color_primaries,
      AVColorTransferCharacteristic color_trc,
      AVColorSpace colorspace,
      int requested_refs
    ) {
      if (requested_refs > 0) {
        sps.max_num_ref_frames = std::max<std::uint8_t>(sps.max_num_ref_frames, static_cast<std::uint8_t>(requested_refs));
      }

      auto &vui = sps.vui;
      std::memset(&vui, 0, sizeof(vui));

      if (orig_sps.vui_parameters_present_flag) {
        vui.aspect_ratio_info_present_flag = orig_sps.vui.aspect_ratio_info_present_flag;
        vui.aspect_ratio_idc = orig_sps.vui.aspect_ratio_idc;
        vui.sar_width = orig_sps.vui.sar_width;
        vui.sar_height = orig_sps.vui.sar_height;
        vui.chroma_loc_info_present_flag = orig_sps.vui.chroma_loc_info_present_flag;
        vui.chroma_sample_loc_type_top_field = orig_sps.vui.chroma_sample_loc_type_top_field;
        vui.chroma_sample_loc_type_bottom_field = orig_sps.vui.chroma_sample_loc_type_bottom_field;
        vui.timing_info_present_flag = orig_sps.vui.timing_info_present_flag;
        vui.num_units_in_tick = orig_sps.vui.num_units_in_tick;
        vui.time_scale = orig_sps.vui.time_scale;
        vui.fixed_frame_rate_flag = orig_sps.vui.fixed_frame_rate_flag;
      }

      sps.vui_parameters_present_flag = 1;
      vui.video_format = 5;
      vui.colour_description_present_flag = 1;
      vui.video_signal_type_present_flag = 1;
      vui.video_full_range_flag = color_range == AVCOL_RANGE_JPEG;
      vui.colour_primaries = color_primaries;
      vui.transfer_characteristics = color_trc;
      vui.matrix_coefficients = colorspace;

      vui.low_delay_hrd_flag = 1 - vui.fixed_frame_rate_flag;

      vui.bitstream_restriction_flag = 1;
      vui.motion_vectors_over_pic_boundaries_flag = 1;
      vui.log2_max_mv_length_horizontal = 16;
      vui.log2_max_mv_length_vertical = 16;
      vui.max_num_reorder_frames = 0;
      vui.max_dec_frame_buffering = std::max<std::uint8_t>(sps.max_num_ref_frames, 1);
    }

    /**
     * @brief Populate low-latency zero-reorder ordering and VUI fields on an HEVC VPS/SPS pair.
     *
     * @param vps Mutable HEVC VPS copy to update.
     * @param sps Mutable HEVC SPS copy to update.
     * @param orig_sps Original HEVC SPS read from the encoder.
     * @param color_range FFmpeg full/limited color range.
     * @param color_primaries FFmpeg color primaries.
     * @param color_trc FFmpeg transfer characteristic.
     * @param colorspace FFmpeg YCbCr matrix coefficients.
     */
    void populate_hevc_vps_sps_vui(
      H265RawVPS &vps,
      H265RawSPS &sps,
      const H265RawSPS &orig_sps,
      AVColorRange color_range,
      AVColorPrimaries color_primaries,
      AVColorTransferCharacteristic color_trc,
      AVColorSpace colorspace
    ) {
      vps.profile_tier_level.general_profile_compatibility_flag[4] = 1;
      sps.profile_tier_level.general_profile_compatibility_flag[4] = 1;

      for (std::uint8_t i = 0; i <= vps.vps_max_sub_layers_minus1 && i < HEVC_MAX_SUB_LAYERS; ++i) {
        vps.vps_max_num_reorder_pics[i] = 0;
        vps.vps_max_latency_increase_plus1[i] = 1;
      }
      for (std::uint8_t i = 0; i <= sps.sps_max_sub_layers_minus1 && i < HEVC_MAX_SUB_LAYERS; ++i) {
        sps.sps_max_num_reorder_pics[i] = 0;
        sps.sps_max_latency_increase_plus1[i] = 1;
      }

      auto &vui = sps.vui;
      std::memset(&vui, 0, sizeof(vui));

      if (orig_sps.vui_parameters_present_flag) {
        vui.aspect_ratio_info_present_flag = orig_sps.vui.aspect_ratio_info_present_flag;
        vui.aspect_ratio_idc = orig_sps.vui.aspect_ratio_idc;
        vui.sar_width = orig_sps.vui.sar_width;
        vui.sar_height = orig_sps.vui.sar_height;
        vui.chroma_loc_info_present_flag = orig_sps.vui.chroma_loc_info_present_flag;
        vui.chroma_sample_loc_type_top_field = orig_sps.vui.chroma_sample_loc_type_top_field;
        vui.chroma_sample_loc_type_bottom_field = orig_sps.vui.chroma_sample_loc_type_bottom_field;
        vui.default_display_window_flag = orig_sps.vui.default_display_window_flag;
        vui.def_disp_win_left_offset = orig_sps.vui.def_disp_win_left_offset;
        vui.def_disp_win_right_offset = orig_sps.vui.def_disp_win_right_offset;
        vui.def_disp_win_top_offset = orig_sps.vui.def_disp_win_top_offset;
        vui.def_disp_win_bottom_offset = orig_sps.vui.def_disp_win_bottom_offset;
      }

      sps.vui_parameters_present_flag = 1;

      vui.video_format = 5;
      vui.colour_description_present_flag = 1;
      vui.video_signal_type_present_flag = 1;
      vui.video_full_range_flag = color_range == AVCOL_RANGE_JPEG;
      vui.colour_primaries = color_primaries;
      vui.transfer_characteristics = color_trc;
      vui.matrix_coefficients = colorspace;

      if (vps.vps_timing_info_present_flag) {
        vui.vui_timing_info_present_flag = 1;
        vui.vui_num_units_in_tick = vps.vps_num_units_in_tick;
        vui.vui_time_scale = vps.vps_time_scale;
        vui.vui_poc_proportional_to_timing_flag = vps.vps_poc_proportional_to_timing_flag;
        vui.vui_num_ticks_poc_diff_one_minus1 = vps.vps_num_ticks_poc_diff_one_minus1;
      } else if (orig_sps.vui_parameters_present_flag && orig_sps.vui.vui_timing_info_present_flag) {
        vui.vui_timing_info_present_flag = 1;
        vui.vui_num_units_in_tick = orig_sps.vui.vui_num_units_in_tick;
        vui.vui_time_scale = orig_sps.vui.vui_time_scale;
        vui.vui_poc_proportional_to_timing_flag = orig_sps.vui.vui_poc_proportional_to_timing_flag;
        vui.vui_num_ticks_poc_diff_one_minus1 = orig_sps.vui.vui_num_ticks_poc_diff_one_minus1;
      }
      vui.vui_hrd_parameters_present_flag = 0;

      vui.bitstream_restriction_flag = 1;
      vui.motion_vectors_over_pic_boundaries_flag = 1;
      vui.restricted_ref_pic_lists_flag = 1;
      vui.max_bytes_per_pic_denom = 0;
      vui.max_bits_per_min_cu_denom = 0;
      vui.log2_max_mv_length_horizontal = 15;
      vui.log2_max_mv_length_vertical = 15;
    }
  }  // namespace

  /**
   * @brief Build replacement H.264 SPS bytes with Sunshine-required VUI fields.
   */
  h264_t make_sps_h264(const AVCodecContext *avctx, const AVPacket *packet) {
    cbs::ctx_t ctx;
    if (ff_cbs_init(&ctx, AV_CODEC_ID_H264, nullptr)) {
      return {};
    }

    cbs::frag_t frag;

    int err = ff_cbs_read_packet(ctx.get(), &frag, packet);
    if (err < 0) {
      std::array<char, AV_ERROR_MAX_STRING_SIZE> err_str {0};
      BOOST_LOG(error) << "Couldn't read packet: "sv << av_make_error_string(err_str.data(), AV_ERROR_MAX_STRING_SIZE, err);

      return {};
    }

    auto sps_p = ((CodedBitstreamH264Context *) ctx->priv_data)->active_sps;

    // This is a very large struct that cannot safely be stored on the stack
    auto sps = std::make_unique<H264RawSPS>(*sps_p);
    populate_h264_sps_vui(*sps, *sps_p, avctx->color_range, avctx->color_primaries, avctx->color_trc, avctx->colorspace, avctx->refs);

    cbs::ctx_t write_ctx;
    ff_cbs_init(&write_ctx, AV_CODEC_ID_H264, nullptr);

    return h264_t {
      write(write_ctx, sps->nal_unit_header.nal_unit_type, *sps, AV_CODEC_ID_H264),
      write(ctx, sps_p->nal_unit_header.nal_unit_type, *sps_p, AV_CODEC_ID_H264)
    };
  }

  /**
   * @brief Build replacement HEVC VPS/SPS bytes with Sunshine-required VUI fields.
   */
  hevc_t make_sps_hevc(const AVCodecContext *avctx, const AVPacket *packet) {
    cbs::ctx_t ctx;
    if (ff_cbs_init(&ctx, AV_CODEC_ID_H265, nullptr)) {
      return {};
    }

    cbs::frag_t frag;

    int err = ff_cbs_read_packet(ctx.get(), &frag, packet);
    if (err < 0) {
      std::array<char, AV_ERROR_MAX_STRING_SIZE> err_str {0};
      BOOST_LOG(error) << "Couldn't read packet: "sv << av_make_error_string(err_str.data(), AV_ERROR_MAX_STRING_SIZE, err);

      return {};
    }

    auto vps_p = ((CodedBitstreamH265Context *) ctx->priv_data)->active_vps;
    auto sps_p = ((CodedBitstreamH265Context *) ctx->priv_data)->active_sps;

    // These are very large structs that cannot safely be stored on the stack
    auto sps = std::make_unique<H265RawSPS>(*sps_p);
    auto vps = std::make_unique<H265RawVPS>(*vps_p);
    populate_hevc_vps_sps_vui(*vps, *sps, *sps_p, avctx->color_range, avctx->color_primaries, avctx->color_trc, avctx->colorspace);

    cbs::ctx_t write_ctx;
    ff_cbs_init(&write_ctx, AV_CODEC_ID_H265, nullptr);

    return hevc_t {
      nal_t {
        write(write_ctx, vps->nal_unit_header.nal_unit_type, *vps, AV_CODEC_ID_H265),
        write(ctx, vps_p->nal_unit_header.nal_unit_type, *vps_p, AV_CODEC_ID_H265),
      },

      nal_t {
        write(write_ctx, sps->nal_unit_header.nal_unit_type, *sps, AV_CODEC_ID_H265),
        write(ctx, sps_p->nal_unit_header.nal_unit_type, *sps_p, AV_CODEC_ID_H265),
      },
    };
  }

  /**
   * @brief Check whether an encoded H.264 or HEVC packet contains active SPS VUI metadata.
   *
   * @param packet Encoded packet to parse with FFmpeg's coded bitstream reader.
   * @param codec_id FFmpeg codec identifier; expected to be AV_CODEC_ID_H264 or AV_CODEC_ID_H265.
   * @return `true` when the packet's active SPS advertises VUI parameters.
   */
  bool validate_sps(const AVPacket *packet, int codec_id) {
    cbs::ctx_t ctx;
    if (ff_cbs_init(&ctx, (AVCodecID) codec_id, nullptr)) {
      return false;
    }

    cbs::frag_t frag;

    int err = ff_cbs_read_packet(ctx.get(), &frag, packet);
    if (err < 0) {
      std::array<char, AV_ERROR_MAX_STRING_SIZE> err_str {0};
      BOOST_LOG(error) << "Couldn't read packet: "sv << av_make_error_string(err_str.data(), AV_ERROR_MAX_STRING_SIZE, err);

      return false;
    }

    if (codec_id == AV_CODEC_ID_H264) {
      auto h264 = (CodedBitstreamH264Context *) ctx->priv_data;

      if (!h264->active_sps->vui_parameters_present_flag) {
        return false;
      }

      return true;
    }

    return ((CodedBitstreamH265Context *) ctx->priv_data)->active_sps->vui_parameters_present_flag;
  }

  std::vector<std::uint8_t> rewrite_h264_sps_nal(
    std::span<const std::uint8_t> sps_nal,
    const video::sunshine_colorspace_t &colorspace
  ) {
    if (sps_nal.empty()) {
      return {};
    }

    cbs::ctx_t ctx;
    if (ff_cbs_init(&ctx, AV_CODEC_ID_H264, nullptr)) {
      return {};
    }

    std::vector<std::uint8_t> annexb = {0x00, 0x00, 0x00, 0x01};
    annexb.insert(annexb.end(), sps_nal.begin(), sps_nal.end());

    cbs::frag_t frag;
    if (ff_cbs_read(ctx.get(), &frag, nullptr, annexb.data(), annexb.size()) < 0) {
      return {};
    }

    const H264RawSPS *orig_sps = nullptr;
    for (int i = 0; i < frag.nb_units; ++i) {
      if (frag.units[i].type == H264_NAL_SPS && frag.units[i].content) {
        orig_sps = static_cast<const H264RawSPS *>(frag.units[i].content);
        break;
      }
    }
    if (!orig_sps) {
      return {};
    }

    const auto av_cs = video::avcodec_colorspace_from_sunshine_colorspace(colorspace);
    auto sps = std::make_unique<H264RawSPS>(*orig_sps);
    populate_h264_sps_vui(*sps, *orig_sps, av_cs.range, av_cs.primaries, av_cs.transfer_function, av_cs.matrix, 0);

    cbs::ctx_t write_ctx;
    if (ff_cbs_init(&write_ctx, AV_CODEC_ID_H264, nullptr)) {
      return {};
    }
    return write_raw_nal(write_ctx, sps->nal_unit_header.nal_unit_type, *sps);
  }

  bool rewrite_hevc_vps_sps_nals(
    std::span<const std::uint8_t> vps_nal,
    std::span<const std::uint8_t> sps_nal,
    const video::sunshine_colorspace_t &colorspace,
    std::vector<std::uint8_t> &out_vps_nal,
    std::vector<std::uint8_t> &out_sps_nal
  ) {
    if (vps_nal.empty() || sps_nal.empty()) {
      return false;
    }

    cbs::ctx_t ctx;
    if (ff_cbs_init(&ctx, AV_CODEC_ID_H265, nullptr)) {
      return false;
    }

    std::vector<std::uint8_t> annexb = {0x00, 0x00, 0x00, 0x01};
    annexb.insert(annexb.end(), vps_nal.begin(), vps_nal.end());
    annexb.insert(annexb.end(), {0x00, 0x00, 0x00, 0x01});
    annexb.insert(annexb.end(), sps_nal.begin(), sps_nal.end());

    cbs::frag_t frag;
    if (ff_cbs_read(ctx.get(), &frag, nullptr, annexb.data(), annexb.size()) < 0) {
      return false;
    }

    const H265RawVPS *orig_vps = nullptr;
    const H265RawSPS *orig_sps = nullptr;
    for (int i = 0; i < frag.nb_units; ++i) {
      if (frag.units[i].type == HEVC_NAL_VPS && frag.units[i].content && !orig_vps) {
        orig_vps = static_cast<const H265RawVPS *>(frag.units[i].content);
      } else if (frag.units[i].type == HEVC_NAL_SPS && frag.units[i].content && !orig_sps) {
        orig_sps = static_cast<const H265RawSPS *>(frag.units[i].content);
      }
    }
    if (!orig_vps || !orig_sps) {
      return false;
    }

    const auto av_cs = video::avcodec_colorspace_from_sunshine_colorspace(colorspace);
    auto vps = std::make_unique<H265RawVPS>(*orig_vps);
    auto sps = std::make_unique<H265RawSPS>(*orig_sps);
    populate_hevc_vps_sps_vui(*vps, *sps, *orig_sps, av_cs.range, av_cs.primaries, av_cs.transfer_function, av_cs.matrix);

    cbs::ctx_t write_ctx;
    if (ff_cbs_init(&write_ctx, AV_CODEC_ID_H265, nullptr)) {
      return false;
    }
    auto rewritten_vps = write_raw_nal(write_ctx, vps->nal_unit_header.nal_unit_type, *vps);
    auto rewritten_sps = write_raw_nal(write_ctx, sps->nal_unit_header.nal_unit_type, *sps);
    if (rewritten_vps.empty() || rewritten_sps.empty()) {
      return false;
    }

    out_vps_nal = std::move(rewritten_vps);
    out_sps_nal = std::move(rewritten_sps);
    return true;
  }

  sps_latency_info_t inspect_sps_nal(
    std::span<const std::uint8_t> sps_nal,
    bool hevc,
    std::span<const std::uint8_t> vps_nal
  ) {
    sps_latency_info_t info {};
    if (sps_nal.empty()) {
      return info;
    }

    cbs::ctx_t ctx;
    if (ff_cbs_init(&ctx, hevc ? AV_CODEC_ID_H265 : AV_CODEC_ID_H264, nullptr)) {
      return info;
    }

    std::vector<std::uint8_t> annexb;
    if (hevc && !vps_nal.empty()) {
      annexb.insert(annexb.end(), {0x00, 0x00, 0x00, 0x01});
      annexb.insert(annexb.end(), vps_nal.begin(), vps_nal.end());
    }
    annexb.insert(annexb.end(), {0x00, 0x00, 0x00, 0x01});
    annexb.insert(annexb.end(), sps_nal.begin(), sps_nal.end());

    cbs::frag_t frag;
    if (ff_cbs_read(ctx.get(), &frag, nullptr, annexb.data(), annexb.size()) < 0) {
      return info;
    }

    if (!hevc) {
      for (int i = 0; i < frag.nb_units; ++i) {
        if (frag.units[i].type == H264_NAL_SPS && frag.units[i].content) {
          const auto *sps = static_cast<const H264RawSPS *>(frag.units[i].content);
          info.valid = true;
          info.vui_present = sps->vui_parameters_present_flag != 0;
          if (info.vui_present) {
            info.full_range = sps->vui.video_full_range_flag != 0;
            info.colour_primaries = sps->vui.colour_primaries;
            info.transfer_characteristics = sps->vui.transfer_characteristics;
            info.matrix_coefficients = sps->vui.matrix_coefficients;
            if (sps->vui.bitstream_restriction_flag) {
              info.max_num_reorder = sps->vui.max_num_reorder_frames;
              info.max_dec_buffering = sps->vui.max_dec_frame_buffering;
            }
          }
          return info;
        }
      }
      return info;
    }

    for (int i = 0; i < frag.nb_units; ++i) {
      if (frag.units[i].type == HEVC_NAL_SPS && frag.units[i].content) {
        const auto *sps = static_cast<const H265RawSPS *>(frag.units[i].content);
        info.valid = true;
        info.vui_present = sps->vui_parameters_present_flag != 0;
        int max_reorder = 0;
        for (std::uint8_t layer = 0; layer <= sps->sps_max_sub_layers_minus1 && layer < HEVC_MAX_SUB_LAYERS; ++layer) {
          max_reorder = std::max<int>(max_reorder, sps->sps_max_num_reorder_pics[layer]);
        }
        info.max_num_reorder = max_reorder;
        info.max_dec_buffering = static_cast<int>(sps->sps_max_dec_pic_buffering_minus1[0]) + 1;
        if (info.vui_present) {
          info.full_range = sps->vui.video_full_range_flag != 0;
          info.colour_primaries = sps->vui.colour_primaries;
          info.transfer_characteristics = sps->vui.transfer_characteristics;
          info.matrix_coefficients = sps->vui.matrix_coefficients;
        }
        return info;
      }
    }
    return info;
  }
}  // namespace cbs

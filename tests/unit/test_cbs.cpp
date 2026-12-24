/**
 * @file tests/unit/test_cbs.cpp
 * @brief Regression tests for typed H.264 and HEVC parameter-set serialization.
 */

// test includes
#include "../tests_common.h"

// standard includes
#include <algorithm>
#include <memory>
#include <span>
#include <vector>

// local includes
#include <src/cbs.h>
#include <src/video.h>

namespace {
  /**
   * @brief Release a packet allocated by FFmpeg.
   * @param packet Packet whose encoded payload is released.
   */
  void release_packet(AVPacket *packet) {
    av_packet_free(&packet);
  }

  /**
   * @brief Verify parameter-set rewriting with real software-encoder output.
   */
  struct CodedBitstreamTest: testing::TestWithParam<AVCodecID> {};
}  // namespace

TEST_P(CodedBitstreamTest, RewrittenParameterSetsRetainValidVuiMetadata) {
  const auto codec_id = GetParam();
  const auto *codec = avcodec_find_encoder_by_name(codec_id == AV_CODEC_ID_H264 ? "libx264" : "libx265");
  ASSERT_NE(codec, nullptr);
  video::avcodec_ctx_t context {avcodec_alloc_context3(codec)};
  ASSERT_NE(context.get(), nullptr);
  context->width = 64;
  context->height = 64;
  context->pix_fmt = AV_PIX_FMT_YUV420P;
  context->time_base = {1, 30};
  context->framerate = {30, 1};
  context->gop_size = 1;
  context->max_b_frames = 0;
  context->refs = 1;
  context->color_range = AVCOL_RANGE_MPEG;
  context->color_primaries = AVCOL_PRI_BT709;
  context->color_trc = AVCOL_TRC_BT709;
  context->colorspace = AVCOL_SPC_BT709;

  AVDictionary *options = nullptr;
  auto free_options = util::fail_guard([&options] {
    av_dict_free(&options);
  });
  av_dict_set(&options, "preset", "ultrafast", 0);
  av_dict_set(&options, "tune", "zerolatency", 0);
  if (codec_id == AV_CODEC_ID_H264) {
    av_dict_set(&options, "x264-params", "repeat-headers=1:threads=1", 0);
  } else {
    av_dict_set(&options, "x265-params", "repeat-headers=1:pools=none:frame-threads=1", 0);
  }
  ASSERT_EQ(avcodec_open2(context.get(), codec, &options), 0);

  video::avcodec_frame_t frame {av_frame_alloc()};
  ASSERT_NE(frame.get(), nullptr);
  frame->width = context->width;
  frame->height = context->height;
  frame->format = context->pix_fmt;
  frame->pts = 0;
  ASSERT_EQ(av_frame_get_buffer(frame.get(), 0), 0);
  for (int plane = 0; plane < 3; ++plane) {
    const auto height = plane == 0 ? frame->height : frame->height / 2;
    std::fill_n(frame->data[plane], frame->linesize[plane] * height, plane == 0 ? 16 : 128);
  }
  ASSERT_EQ(avcodec_send_frame(context.get(), frame.get()), 0);
  util::safe_ptr<AVPacket, &release_packet> packet {av_packet_alloc()};
  ASSERT_NE(packet.get(), nullptr);
  ASSERT_EQ(avcodec_receive_packet(context.get(), packet.get()), 0);
  ASSERT_TRUE(cbs::validate_sps(packet.get(), codec_id));

  const std::vector<std::uint8_t> original_packet(packet->data, packet->data + packet->size);
  std::vector<std::uint8_t> rewritten(packet->data, packet->data + packet->size);
  const auto replace_unit = [&rewritten](const cbs::nal_t &unit) {
    const auto original = std::ranges::search(rewritten, unit.old);
    if (original.empty()) {
      return false;
    }
    const auto position = rewritten.erase(original.begin(), original.end());
    rewritten.insert(position, unit._new.begin(), unit._new.end());
    return true;
  };
  if (codec_id == AV_CODEC_ID_H264) {
    const auto result = cbs::make_sps_h264(context.get(), packet.get());
    ASSERT_GT(result.sps.old.size(), 0U);
    ASSERT_GT(result.sps._new.size(), 0U);
    ASSERT_TRUE(replace_unit(result.sps));
  } else {
    const auto result = cbs::make_sps_hevc(context.get(), packet.get());
    ASSERT_GT(result.vps.old.size(), 0U);
    ASSERT_GT(result.vps._new.size(), 0U);
    ASSERT_GT(result.sps.old.size(), 0U);
    ASSERT_GT(result.sps._new.size(), 0U);
    ASSERT_TRUE(replace_unit(result.vps));
    ASSERT_TRUE(replace_unit(result.sps));
  }
  EXPECT_TRUE(std::ranges::equal(original_packet, std::span(packet->data, packet->size)));
  util::safe_ptr<AVPacket, &release_packet> rewritten_packet {av_packet_alloc()};
  ASSERT_NE(rewritten_packet.get(), nullptr);
  ASSERT_EQ(av_new_packet(rewritten_packet.get(), static_cast<int>(rewritten.size())), 0);
  std::ranges::copy(rewritten, rewritten_packet->data);
  EXPECT_TRUE(cbs::validate_sps(rewritten_packet.get(), codec_id));
}

INSTANTIATE_TEST_SUITE_P(SoftwareCodecs, CodedBitstreamTest, testing::Values(AV_CODEC_ID_H264, AV_CODEC_ID_HEVC));

TEST(CodedBitstreamRawNalTest, RewritesHardwareVideoToolboxH264AndHevcSpsToZeroReorder) {
  // Captured hardware VideoToolbox 64x64 parameter sets: H.264 has max_num_ref_frames=10 and vui=0;
  // HEVC has sps_max_dec_pic_buffering=5, sps_max_num_reorder_pics=2, and vui=0.
  const std::vector<std::uint8_t> vt_h264_sps = {0x27, 0x64, 0x00, 0x0b, 0xac, 0x56, 0x2c, 0x30, 0xde, 0x04, 0x18, 0x45};
  const std::vector<std::uint8_t> vt_hevc_vps = {
    0x40,
    0x01,
    0x0c,
    0x01,
    0xff,
    0xff,
    0x01,
    0x60,
    0x00,
    0x00,
    0x03,
    0x00,
    0xb0,
    0x00,
    0x00,
    0x03,
    0x00,
    0x00,
    0x03,
    0x00,
    0x1e,
    0x15,
    0xc0,
    0x90
  };
  const std::vector<std::uint8_t> vt_hevc_sps = {
    0x42,
    0x01,
    0x01,
    0x01,
    0x60,
    0x00,
    0x00,
    0x03,
    0x00,
    0xb0,
    0x00,
    0x00,
    0x03,
    0x00,
    0x00,
    0x03,
    0x00,
    0x1e,
    0xa0,
    0x14,
    0x20,
    0x41,
    0xc1,
    0x8f,
    0x88,
    0x15,
    0xee,
    0x45,
    0x95,
    0x10
  };

  const auto orig_h264_info = cbs::inspect_sps_nal(vt_h264_sps, false);
  ASSERT_TRUE(orig_h264_info.valid);
  EXPECT_FALSE(orig_h264_info.vui_present);
  EXPECT_EQ(orig_h264_info.max_num_reorder, -1);

  const video::sunshine_colorspace_t rec709_full {video::colorspace_e::rec709, true, 8};
  const auto rewritten_h264 = cbs::rewrite_h264_sps_nal(vt_h264_sps, rec709_full);
  ASSERT_FALSE(rewritten_h264.empty());
  const auto h264_info = cbs::inspect_sps_nal(rewritten_h264, false);
  ASSERT_TRUE(h264_info.valid);
  EXPECT_TRUE(h264_info.vui_present);
  EXPECT_EQ(h264_info.max_num_reorder, 0);
  EXPECT_EQ(h264_info.max_dec_buffering, 10);
  EXPECT_TRUE(h264_info.full_range);
  EXPECT_EQ(h264_info.colour_primaries, AVCOL_PRI_BT709);
  EXPECT_EQ(h264_info.transfer_characteristics, AVCOL_TRC_BT709);
  EXPECT_EQ(h264_info.matrix_coefficients, AVCOL_SPC_BT709);

  const auto orig_hevc_info = cbs::inspect_sps_nal(vt_hevc_sps, true, vt_hevc_vps);
  ASSERT_TRUE(orig_hevc_info.valid);
  EXPECT_FALSE(orig_hevc_info.vui_present);
  EXPECT_EQ(orig_hevc_info.max_num_reorder, 2);
  EXPECT_EQ(orig_hevc_info.max_dec_buffering, 5);

  const video::sunshine_colorspace_t hdr_pq {video::colorspace_e::bt2020, false, 10};
  std::vector<std::uint8_t> rewritten_vps;
  std::vector<std::uint8_t> rewritten_sps;
  ASSERT_TRUE(cbs::rewrite_hevc_vps_sps_nals(vt_hevc_vps, vt_hevc_sps, hdr_pq, rewritten_vps, rewritten_sps));
  const auto hevc_info = cbs::inspect_sps_nal(rewritten_sps, true, rewritten_vps);
  ASSERT_TRUE(hevc_info.valid);
  EXPECT_TRUE(hevc_info.vui_present);
  EXPECT_EQ(hevc_info.max_num_reorder, 0);
  EXPECT_EQ(hevc_info.max_dec_buffering, 5);
  EXPECT_FALSE(hevc_info.full_range);
  EXPECT_EQ(hevc_info.colour_primaries, AVCOL_PRI_BT2020);
  EXPECT_EQ(hevc_info.transfer_characteristics, AVCOL_TRC_SMPTE2084);
  EXPECT_EQ(hevc_info.matrix_coefficients, AVCOL_SPC_BT2020_NCL);

  // Malformed or empty NAL inputs fail cleanly without crashing.
  EXPECT_TRUE(cbs::rewrite_h264_sps_nal({}, rec709_full).empty());
  EXPECT_FALSE(cbs::rewrite_hevc_vps_sps_nals({}, vt_hevc_sps, hdr_pq, rewritten_vps, rewritten_sps));
}

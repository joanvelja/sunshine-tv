/**
 * @file tests/unit/platform/macos/test_virtual_display.mm
 * @brief Unit tests for macOS virtual TV display layout resolution, display prioritization, and config options.
 */
#ifdef __APPLE__
  // test includes
  #include "../../../tests_common.h"

  // standard includes
  #include <filesystem>
  #include <string>
  #include <vector>

  // local includes
  #include <src/config.h>
  #include <src/file_handler.h>
  #include <src/platform/common.h>
  #include <src/platform/macos/virtual_display.h>
  #include <src/utility.h>

namespace {
  using scale_e = config::video_t::virtual_display_scale_e;
}

TEST(MacosVirtualDisplayLayoutTest, AutoUses2xRetinaFor4KAnd1xForSub3200Streams) {
  const auto original_video = config::video;
  const auto restore = util::fail_guard([original_video]() {
    config::video = original_video;
  });
  config::video.max_stream_width = 0;
  config::video.max_stream_height = 0;

  const auto uhd = platf::resolve_virtual_display_layout(3840, 2160, 60, false, scale_e::automatic, true);
  EXPECT_EQ(uhd.pixel_width, 3840U);
  EXPECT_EQ(uhd.pixel_height, 2160U);
  EXPECT_EQ(uhd.logical_width, 1920U);
  EXPECT_EQ(uhd.logical_height, 1080U);
  EXPECT_DOUBLE_EQ(uhd.refresh_hz, 60.0);
  EXPECT_TRUE(uhd.hidpi);
  EXPECT_FALSE(uhd.hdr);

  const auto qhd = platf::resolve_virtual_display_layout(2560, 1440, 120, true, scale_e::automatic, true);
  EXPECT_EQ(qhd.pixel_width, 2560U);
  EXPECT_EQ(qhd.pixel_height, 1440U);
  EXPECT_EQ(qhd.logical_width, 2560U);
  EXPECT_EQ(qhd.logical_height, 1440U);
  EXPECT_DOUBLE_EQ(qhd.refresh_hz, 120.0);
  EXPECT_FALSE(qhd.hidpi);
  EXPECT_TRUE(qhd.hdr);

  const auto fhd = platf::resolve_virtual_display_layout(1920, 1080, 60, false, scale_e::automatic, false);
  EXPECT_EQ(fhd.pixel_width, 1920U);
  EXPECT_EQ(fhd.pixel_height, 1080U);
  EXPECT_EQ(fhd.logical_width, 1920U);
  EXPECT_EQ(fhd.logical_height, 1080U);
  EXPECT_FALSE(fhd.hidpi);
}

TEST(MacosVirtualDisplayLayoutTest, ExplicitHiDpiAndNativePoliciesHonorBoundsAndFractionalFps) {
  const auto original_video = config::video;
  const auto restore = util::fail_guard([original_video]() {
    config::video = original_video;
  });
  config::video.max_stream_width = 0;
  config::video.max_stream_height = 0;

  const auto qhd_hidpi = platf::resolve_virtual_display_layout(2560, 1440, 5994, true, scale_e::hidpi, false);
  EXPECT_EQ(qhd_hidpi.pixel_width, 2560U);
  EXPECT_EQ(qhd_hidpi.pixel_height, 1440U);
  EXPECT_EQ(qhd_hidpi.logical_width, 1280U);
  EXPECT_EQ(qhd_hidpi.logical_height, 720U);
  EXPECT_NEAR(qhd_hidpi.refresh_hz, 59.94, 1e-6);
  EXPECT_TRUE(qhd_hidpi.hidpi);
  EXPECT_FALSE(qhd_hidpi.hdr);

  const auto uhd_native = platf::resolve_virtual_display_layout(3840, 2160, 2398, false, scale_e::native, true);
  EXPECT_EQ(uhd_native.pixel_width, 3840U);
  EXPECT_EQ(uhd_native.pixel_height, 2160U);
  EXPECT_EQ(uhd_native.logical_width, 3840U);
  EXPECT_EQ(uhd_native.logical_height, 2160U);
  EXPECT_NEAR(uhd_native.refresh_hz, 23.98, 1e-6);
  EXPECT_FALSE(uhd_native.hidpi);

  // 720p cannot halve below 960x540 even when hidpi is requested.
  const auto hd_hidpi = platf::resolve_virtual_display_layout(1280, 720, 60, false, scale_e::hidpi, true);
  EXPECT_EQ(hd_hidpi.logical_width, 1280U);
  EXPECT_EQ(hd_hidpi.logical_height, 720U);
  EXPECT_FALSE(hd_hidpi.hidpi);
}

TEST(MacosVirtualDisplayLayoutTest, RespectsMaxStreamResolutionCap) {
  const auto original_video = config::video;
  const auto restore = util::fail_guard([original_video]() {
    config::video = original_video;
  });
  config::video.max_stream_width = 2560;
  config::video.max_stream_height = 1440;

  const auto capped = platf::resolve_virtual_display_layout(3840, 2160, 60, false, scale_e::automatic, true);
  EXPECT_EQ(capped.pixel_width, 2560U);
  EXPECT_EQ(capped.pixel_height, 1440U);
  EXPECT_EQ(capped.logical_width, 2560U);
  EXPECT_EQ(capped.logical_height, 1440U);
  EXPECT_FALSE(capped.hidpi);
}

TEST(MacosVirtualDisplayPrioritizationTest, PromotesVirtualAndMainDisplaysAheadOfBuiltinOrder) {
  const std::vector<std::string> hardware_order {"1", "42", "99"};

  const auto with_virtual = platf::prioritize_display_names(hardware_order, 99U, 42U);
  EXPECT_EQ(with_virtual, (std::vector<std::string> {"99", "42", "1"}));

  const auto virtual_is_main = platf::prioritize_display_names(hardware_order, 99U, 99U);
  EXPECT_EQ(virtual_is_main, (std::vector<std::string> {"99", "1", "42"}));

  const auto main_only = platf::prioritize_display_names(hardware_order, std::nullopt, 42U);
  EXPECT_EQ(main_only, (std::vector<std::string> {"42", "1", "99"}));
}

TEST(MacosVirtualDisplayConfigTest, DefaultsToEnabledAndParsesOverridesWithoutSideEffects) {
  const auto original_video = config::video;
  const auto original_nvhttp = config::nvhttp;
  const auto original_sunshine = config::sunshine;
  const auto original_apps = config::stream.file_apps;
  const auto temp_dir = std::filesystem::temp_directory_path() / "sunshine_test_virtual_display_cfg";
  const auto temp_apps = temp_dir / "apps.json";
  const auto restore = util::fail_guard([original_video, original_nvhttp, original_sunshine, original_apps, temp_dir]() {
    config::video = original_video;
    config::nvhttp = original_nvhttp;
    config::sunshine = original_sunshine;
    config::stream.file_apps = original_apps;
    std::error_code ec;
    std::filesystem::remove_all(temp_dir, ec);
  });

  std::filesystem::create_directories(temp_dir);
  ASSERT_EQ(file_handler::write_file(temp_apps.string().c_str(), "{}"), 0);
  config::stream.file_apps = temp_apps.string();
  config::nvhttp.pkey = (temp_dir / "cakey.pem").string();
  config::nvhttp.cert = (temp_dir / "cacert.pem").string();
  config::nvhttp.file_state = (temp_dir / "state.json").string();
  config::sunshine.log_file = (temp_dir / "sunshine.log").string();

  EXPECT_TRUE(original_video.macos_virtual_display);
  EXPECT_EQ(original_video.macos_virtual_display_scale, scale_e::automatic);
  EXPECT_TRUE(original_video.macos_blank_builtin_display);

  config::apply_config_for_test(
    "macos_virtual_display = disabled\n"
    "macos_virtual_display_scale = hidpi\n"
    "macos_blank_builtin_display = disabled\n"
  );
  EXPECT_FALSE(config::video.macos_virtual_display);
  EXPECT_EQ(config::video.macos_virtual_display_scale, scale_e::hidpi);
  EXPECT_FALSE(config::video.macos_blank_builtin_display);

  config::apply_config_for_test("macos_virtual_display_scale = unknown_mode\n");
  EXPECT_EQ(config::video.macos_virtual_display_scale, scale_e::hidpi);

  config::apply_config_for_test("macos_virtual_display_scale = native\n");
  EXPECT_EQ(config::video.macos_virtual_display_scale, scale_e::native);
}

TEST(MacosVirtualDisplayLifecycleTest, StreamingCallbacksManageActivityCleanlyWithoutBlankingInTests) {
  const auto original_video = config::video;
  const auto restore = util::fail_guard([original_video]() {
    config::video = original_video;
    platf::streaming_will_stop();
  });

  config::video.macos_blank_builtin_display = false;
  platf::streaming_will_start();
  platf::streaming_will_stop();
  EXPECT_FALSE(platf::active_virtual_display_id().has_value());
}
#endif

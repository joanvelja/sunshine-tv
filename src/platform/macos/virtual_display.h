/**
 * @file src/platform/macos/virtual_display.h
 * @brief Native stream-managed CGVirtualDisplay and built-in display backlight control on macOS.
 */
#pragma once

// standard includes
#include <cstdint>
#include <optional>
#include <string>
#include <vector>

// local includes
#include "src/config.h"
#include "src/rtsp.h"

namespace platf {
  /**
   * @brief Vendor ID (`"tv"`) shared by Sunshine's virtual TV display and `tools/tvscreen`.
   */
  inline constexpr std::uint32_t k_virtual_tv_vendor_id = 0x7476;

  /**
   * @brief Resolved logical points, backing pixel dimensions, refresh rate, and HDR state for a virtual TV display.
   */
  struct virtual_display_layout_t {
    unsigned int logical_width {1920};  ///< Logical macOS UI width in points.
    unsigned int logical_height {1080};  ///< Logical macOS UI height in points.
    unsigned int pixel_width {3840};  ///< Backing framebuffer width in pixels.
    unsigned int pixel_height {2160};  ///< Backing framebuffer height in pixels.
    double refresh_hz {60.0};  ///< Target display refresh rate in Hz.
    bool hidpi {true};  ///< `true` when `pixel_width == 2 * logical_width` (2x Retina scaling).
    bool hdr {false};  ///< `true` when PQ HDR10 transfer function and Rec. 2020 primaries are requested.
  };

  /**
   * @brief Compute the virtual display layout for a Moonlight stream request.
   *
   * - `automatic`: uses 2x HiDPI (`width/2 x height/2` logical UI rendered into `width x height` pixels)
   *   when `width >= 3200` and both dimensions are even (e.g. 4K `3840x2160` -> `1920x1080` Retina UI),
   *   and 1x native points below `3200` wide (`1920x1080`, `2560x1440`).
   * - `hidpi`: uses 2x HiDPI for any even resolution `>= 1920x1080`.
   * - `native`: uses 1x native logical dimensions equal to pixel dimensions.
   *
   * @param client_width Requested stream width in pixels.
   * @param client_height Requested stream height in pixels.
   * @param client_fps Requested stream frame rate (or hundredths of Hz when `>= 1000`, e.g. `5994` -> `59.94`).
   * @param client_hdr Whether the Moonlight client requested HDR.
   * @param scale_mode Configured `macos_virtual_display_scale` policy.
   * @param allow_hdr Whether the host macOS runtime and configuration permit HDR virtual displays.
   * @return Resolved virtual display layout.
   */
  virtual_display_layout_t resolve_virtual_display_layout(
    int client_width,
    int client_height,
    int client_fps,
    bool client_hdr,
    config::video_t::virtual_display_scale_e scale_mode,
    bool allow_hdr
  );

  /**
   * @brief Reorder enumerated macOS display IDs so the active virtual display and main display appear first.
   *
   * @param names Display ID strings returned by `display_device::enumerate_devices()`.
   * @param virtual_display_id Active stream-managed virtual display ID, when online.
   * @param main_display_id Current `CGMainDisplayID()`.
   * @return Reordered display ID strings without duplicates.
   */
  std::vector<std::string> prioritize_display_names(
    std::vector<std::string> names,
    std::optional<std::uint32_t> virtual_display_id,
    std::uint32_t main_display_id
  );

  /**
   * @brief Create or update the stream-managed virtual TV display before encoder probing when enabled.
   *
   * Does nothing when `macos_virtual_display` is disabled, when the user explicitly configured
   * `output_name`, or when an external `tvscreen` virtual display (`vendorID == 0x7476`) is already online.
   *
   * @param video_config Active Sunshine video configuration.
   * @param session Moonlight launch/resume session parameters.
   * @return `true` when the requested virtual display is active (or intentionally skipped); `false` on creation failure.
   */
  bool prepare_virtual_display(const config::video_t &video_config, const rtsp_stream::launch_session_t &session);

  /**
   * @brief Destroy the stream-managed virtual TV display if Sunshine created one, restoring the physical main display.
   */
  void teardown_virtual_display();

  /**
   * @brief Query the CoreGraphics display ID of Sunshine's active stream-managed virtual display, if online.
   *
   * @return Online `CGDirectDisplayID` owned by Sunshine, or `std::nullopt` when none is active.
   */
  std::optional<std::uint32_t> active_virtual_display_id();

  /**
   * @brief Blank the built-in MacBook display backlight (`0.0f`) when another display is active.
   *
   * Saves the previous brightness both in memory and in `~/Library/Caches/sunshine-tv-brightness.state`
   * so brightness is restored on stream stop, process exit, or recovery after an unexpected kill.
   *
   * @return `true` when the built-in display brightness was dimmed.
   */
  bool blank_builtin_display_for_stream();

  /**
   * @brief Restore the built-in MacBook display backlight if Sunshine dimmed it for streaming.
   */
  void restore_builtin_display_brightness();

  /**
   * @brief Recover built-in display brightness on startup if a prior process terminated while dimmed.
   */
  void recover_stale_builtin_brightness();
}  // namespace platf

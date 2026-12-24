/**
 * @file src/platform/macos/virtual_display.mm
 * @brief Native stream-managed CGVirtualDisplay and built-in display backlight control on macOS.
 */
// header include
#include "src/platform/macos/virtual_display.h"

// standard includes
#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <dlfcn.h>
#include <filesystem>
#include <fstream>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

// platform includes
#import <AppKit/AppKit.h>
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import <objc/message.h>
#import <objc/runtime.h>

// local includes
#include "src/logging.h"
#include "src/platform/macos/display_helpers.h"

/**
 * @brief Minimal private CoreGraphics `CGVirtualDisplayDescriptor` interface declaration.
 */
@interface SunshineCGVirtualDisplayDescriptor: NSObject
@property (retain, nonatomic) dispatch_queue_t queue;
@property (retain, nonatomic) NSString *name;
@property (nonatomic) unsigned int maxPixelsWide;
@property (nonatomic) unsigned int maxPixelsHigh;
@property (nonatomic) CGSize sizeInMillimeters;
@property (nonatomic) unsigned int vendorID;
@property (nonatomic) unsigned int productID;
@property (nonatomic) unsigned int serialNum;
@property (nonatomic) CGPoint redPrimary;
@property (nonatomic) CGPoint greenPrimary;
@property (nonatomic) CGPoint bluePrimary;
@property (nonatomic) CGPoint whitePoint;
@property (copy, nonatomic) void (^terminationHandler)(id, id);
@end

/**
 * @brief Minimal private CoreGraphics `CGVirtualDisplayMode` interface declaration.
 */
@interface SunshineCGVirtualDisplayMode: NSObject
- (instancetype)initWithWidth:(unsigned int)width height:(unsigned int)height refreshRate:(double)refreshRate;
- (instancetype)initWithWidth:(unsigned int)width height:(unsigned int)height refreshRate:(double)refreshRate transferFunction:(unsigned int)transferFunction;
@end

/**
 * @brief Minimal private CoreGraphics `CGVirtualDisplaySettings` interface declaration.
 */
@interface SunshineCGVirtualDisplaySettings: NSObject
@property (retain, nonatomic) NSArray *modes;
@property (nonatomic) unsigned int hiDPI;
@end

/**
 * @brief Minimal private CoreGraphics `CGVirtualDisplay` interface declaration.
 */
@interface SunshineCGVirtualDisplay: NSObject
- (instancetype)initWithDescriptor:(id)descriptor;
- (BOOL)applySettings:(id)settings;
@property (readonly, nonatomic) CGDirectDisplayID displayID;
@end

namespace platf {
  using namespace std::literals;

  namespace {
    constexpr std::uint32_t k_sunshine_virtual_product_id = 0x5456;  ///< `"TV"` product ID.
    constexpr std::uint32_t k_sunshine_virtual_serial = 0x53545601;  ///< `"STV\x01"` monitor-sized serial.
    constexpr std::uint32_t k_max_online_displays = 32;

    using ds_get_brightness_fn = int (*)(CGDirectDisplayID, float *);
    using ds_set_brightness_fn = int (*)(CGDirectDisplayID, float);
    using ds_can_change_fn = bool (*)(CGDirectDisplayID);

    /**
     * @brief Dynamically resolved `DisplayServices.framework` entry points for backlight control.
     */
    struct display_services_api_t {
      ds_get_brightness_fn get_brightness {nullptr};  ///< `DisplayServicesGetBrightness`.
      ds_set_brightness_fn set_brightness {nullptr};  ///< `DisplayServicesSetBrightness`.
      ds_can_change_fn can_change {nullptr};  ///< `DisplayServicesCanChangeBrightness`.

      /**
       * @brief Load `DisplayServices.framework` lazily once per process.
       *
       * @return Singleton table of resolved function pointers.
       */
      static const display_services_api_t &instance() {
        static const display_services_api_t api = []() {
          display_services_api_t loaded {};
          void *handle = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY | RTLD_LOCAL);
          if (handle) {
            loaded.get_brightness = reinterpret_cast<ds_get_brightness_fn>(dlsym(handle, "DisplayServicesGetBrightness"));
            loaded.set_brightness = reinterpret_cast<ds_set_brightness_fn>(dlsym(handle, "DisplayServicesSetBrightness"));
            loaded.can_change = reinterpret_cast<ds_can_change_fn>(dlsym(handle, "DisplayServicesCanChangeBrightness"));
          }
          return loaded;
        }();
        return api;
      }
    };

    /**
     * @brief Return the path of the crash-recovery brightness state file in `~/Library/Caches`.
     *
     * @return Filesystem path used to persist pre-stream built-in display brightness.
     */
    std::filesystem::path brightness_state_path() {
      const char *home = std::getenv("HOME");
      if (home && *home) {
        return std::filesystem::path(home) / "Library" / "Caches" / "sunshine-tv-brightness.state";
      }
      return std::filesystem::path("/tmp/sunshine-tv-brightness.state");
    }

    /**
     * @brief Ensure a CoreGraphics reconfiguration callback is registered so this process observes online display updates.
     */
    void ensure_reconfiguration_callback_registered() {
      static std::once_flag once;
      std::call_once(once, []() {
        CGDisplayRegisterReconfigurationCallback(
          [](CGDirectDisplayID, CGDisplayChangeSummaryFlags, void *) {
          },
          nullptr
        );
      });
    }

    /**
     * @brief Query all currently online CoreGraphics displays.
     *
     * @return Vector of online `CGDirectDisplayID` handles.
     */
    std::vector<CGDirectDisplayID> online_displays() {
      CGDirectDisplayID ids[k_max_online_displays] {};
      std::uint32_t count = 0;
      if (CGGetOnlineDisplayList(k_max_online_displays, ids, &count) != kCGErrorSuccess) {
        return {};
      }
      return std::vector<CGDirectDisplayID>(ids, ids + count);
    }

    /**
     * @brief Check whether a specific display ID is currently online.
     *
     * @param display_id Display ID to check.
     * @return `true` when `display_id` is present in `CGGetOnlineDisplayList`.
     */
    bool is_display_online(CGDirectDisplayID display_id) {
      if (display_id == 0) {
        return false;
      }
      const auto displays = online_displays();
      return std::find(displays.begin(), displays.end(), display_id) != displays.end();
    }

    /**
     * @brief Allocate one `CGVirtualDisplayMode` instance via runtime lookup, optionally requesting PQ HDR10 (`transferFunction = 1`).
     *
     * @param mode_cls Runtime `CGVirtualDisplayMode` class.
     * @param width Logical mode width in points.
     * @param height Logical mode height in points.
     * @param refresh_hz Refresh rate in Hz.
     * @param hdr Whether to request PQ HDR10 (`transferFunction = 1`) when supported by macOS.
     * @return Retained mode object (`+1`), or `nil` on failure.
     */
    id create_virtual_mode(Class mode_cls, unsigned int width, unsigned int height, double refresh_hz, bool hdr) {
      id allocated = [mode_cls alloc];
      if (!allocated) {
        return nil;
      }
      const SEL tf_sel = @selector(initWithWidth:height:refreshRate:transferFunction:);
      if (hdr && [mode_cls instancesRespondToSelector:tf_sel]) {
        return [(SunshineCGVirtualDisplayMode *) allocated initWithWidth:width height:height refreshRate:refresh_hz transferFunction:1];
      }
      return [(SunshineCGVirtualDisplayMode *) allocated initWithWidth:width height:height refreshRate:refresh_hz];
    }

    /**
     * @brief Select the best `CGDisplayModeRef` on `display_id` matching the target logical/pixel geometry and refresh rate.
     *
     * @param display_id Online virtual display ID.
     * @param layout Target virtual display layout.
     * @return Retained `CGDisplayModeRef` (`+1`), or `nullptr` if no matching mode is advertised.
     */
    CGDisplayModeRef copy_matching_display_mode(CGDirectDisplayID display_id, const virtual_display_layout_t &layout) {
      NSDictionary *opts = @{
        (__bridge NSString *) kCGDisplayShowDuplicateLowResolutionModes: @YES,
      };
      CFArrayRef modes = CGDisplayCopyAllDisplayModes(display_id, (__bridge CFDictionaryRef) opts);
      if (!modes) {
        return nullptr;
      }

      CGDisplayModeRef best = nullptr;
      double best_rate_diff = 1e9;
      const CFIndex count = CFArrayGetCount(modes);
      for (CFIndex i = 0; i < count; ++i) {
        auto *candidate = const_cast<CGDisplayModeRef>(static_cast<const CGDisplayMode *>(CFArrayGetValueAtIndex(modes, i)));
        if (!candidate) {
          continue;
        }
        const auto lw = static_cast<unsigned int>(CGDisplayModeGetWidth(candidate));
        const auto lh = static_cast<unsigned int>(CGDisplayModeGetHeight(candidate));
        const auto pw = static_cast<unsigned int>(CGDisplayModeGetPixelWidth(candidate));
        const auto ph = static_cast<unsigned int>(CGDisplayModeGetPixelHeight(candidate));
        if (lw != layout.logical_width || lh != layout.logical_height || pw != layout.pixel_width || ph != layout.pixel_height) {
          continue;
        }
        const double rate = CGDisplayModeGetRefreshRate(candidate);
        const double diff = rate > 0.0 ? std::abs(rate - layout.refresh_hz) : 1e6;
        if (diff < best_rate_diff) {
          best = candidate;
          best_rate_diff = diff;
        }
      }

      if (best) {
        CGDisplayModeRetain(best);
      }
      CFRelease(modes);
      return best;
    }

    /**
     * @brief Process-global state owning Sunshine's stream-managed virtual display and dimmed backlight state.
     */
    struct virtual_display_state_t {
      std::mutex mutex;  ///< Synchronizes virtual display and backlight transitions.
      id display_obj {nil};  ///< Retained `CGVirtualDisplay` instance while active.
      dispatch_queue_t display_queue {nullptr};  ///< Serial queue assigned to the virtual display descriptor.
      CGDirectDisplayID display_id {0};  ///< CoreGraphics ID of `display_obj`, or 0.
      virtual_display_layout_t active_layout {};  ///< Layout of the currently active virtual display.

      bool brightness_saved {false};  ///< Whether `saved_builtin_brightness` holds a dimmed display to restore.
      CGDirectDisplayID dimmed_builtin_id {0};  ///< Built-in display ID whose backlight was dimmed.
      float saved_builtin_brightness {0.5f};  ///< Pre-stream brightness in `[0.0, 1.0]`.
    };

    virtual_display_state_t &vd_state() {
      // Intentionally heap-allocated so `state.mutex` outlives static destructors and `std::atexit` handlers.
      static auto *state = new virtual_display_state_t();
      return *state;
    }
  }  // namespace

  virtual_display_layout_t resolve_virtual_display_layout(
    int client_width,
    int client_height,
    int client_fps,
    bool client_hdr,
    config::video_t::virtual_display_scale_e scale_mode,
    bool allow_hdr
  ) {
    int capped_w = std::max(client_width, 640);
    int capped_h = std::max(client_height, 360);
    config::cap_stream_resolution(capped_w, capped_h);
    // Ensure even pixel dimensions for 4:2:0 encoders.
    const unsigned int pixel_w = static_cast<unsigned int>((capped_w / 2) * 2);
    const unsigned int pixel_h = static_cast<unsigned int>((capped_h / 2) * 2);

    double hz = 60.0;
    if (client_fps >= 1000) {
      hz = static_cast<double>(client_fps) / 100.0;
    } else if (client_fps > 0) {
      hz = static_cast<double>(client_fps);
    }
    hz = std::clamp(hz, 23.0, 240.0);

    const bool can_halve = (pixel_w % 2 == 0) && (pixel_h % 2 == 0) && (pixel_w / 2 >= 960) && (pixel_h / 2 >= 540);
    bool use_hidpi = false;
    switch (scale_mode) {
      case config::video_t::virtual_display_scale_e::automatic:
        use_hidpi = can_halve && pixel_w >= 3200;
        break;
      case config::video_t::virtual_display_scale_e::hidpi:
        use_hidpi = can_halve;
        break;
      case config::video_t::virtual_display_scale_e::native:
        use_hidpi = false;
        break;
    }

    virtual_display_layout_t layout {};
    layout.pixel_width = pixel_w;
    layout.pixel_height = pixel_h;
    layout.logical_width = use_hidpi ? (pixel_w / 2) : pixel_w;
    layout.logical_height = use_hidpi ? (pixel_h / 2) : pixel_h;
    layout.refresh_hz = hz;
    layout.hidpi = use_hidpi;
    layout.hdr = client_hdr && allow_hdr;
    return layout;
  }

  std::vector<std::string> prioritize_display_names(
    std::vector<std::string> names,
    std::optional<std::uint32_t> virtual_display_id,
    std::uint32_t main_display_id
  ) {
    auto promote = [&names](std::uint32_t id, std::size_t insert_pos) -> bool {
      if (id == 0) {
        return false;
      }
      const std::string target = std::to_string(id);
      const auto it = std::find(names.begin(), names.end(), target);
      if (it == names.end()) {
        return false;
      }
      if (static_cast<std::size_t>(std::distance(names.begin(), it)) > insert_pos) {
        std::rotate(names.begin() + static_cast<std::ptrdiff_t>(insert_pos), it, it + 1);
      }
      return true;
    };

    std::size_t next_slot = 0;
    if (virtual_display_id && promote(*virtual_display_id, next_slot)) {
      ++next_slot;
    }
    if (!virtual_display_id || *virtual_display_id != main_display_id) {
      (void) promote(main_display_id, next_slot);
    }
    return names;
  }

  bool prepare_virtual_display(const config::video_t &video_config, const rtsp_stream::launch_session_t &session) {
    if (!video_config.macos_virtual_display) {
      teardown_virtual_display();
      return true;
    }
    if (!video_config.output_name.empty()) {
      BOOST_LOG(info) << "Virtual display skipped because output_name ["sv << video_config.output_name << "] is explicitly configured"sv;
      return true;
    }

    auto &state = vd_state();
    std::lock_guard lock {state.mutex};

    // Respect an externally running `tvscreen` virtual display if one is already online.
    for (const auto id : online_displays()) {
      if (id != state.display_id && CGDisplayVendorNumber(id) == k_virtual_tv_vendor_id) {
        BOOST_LOG(info) << "External tvscreen virtual display ("sv << id << ") is already online; adopting it"sv;
        return true;
      }
    }

    const bool allow_hdr = display_helpers::supports_hdr_capture() &&
                           video_config.dd.hdr_option != config::video_t::dd_t::hdr_option_e::disabled;
    const auto layout = resolve_virtual_display_layout(
      session.width,
      session.height,
      session.fps,
      session.enable_hdr,
      video_config.macos_virtual_display_scale,
      allow_hdr
    );

    if (state.display_obj && is_display_online(state.display_id) && state.active_layout.logical_width == layout.logical_width && state.active_layout.logical_height == layout.logical_height && state.active_layout.pixel_width == layout.pixel_width && state.active_layout.pixel_height == layout.pixel_height && std::abs(state.active_layout.refresh_hz - layout.refresh_hz) < 0.05 && state.active_layout.hdr == layout.hdr) {
      return true;
    }

    // Tear down any prior virtual display with different geometry/HDR before creating the replacement.
    if (state.display_obj) {
      [state.display_obj release];
      state.display_obj = nil;
      state.display_id = 0;
    }
    if (state.display_queue) {
      dispatch_release(state.display_queue);
      state.display_queue = nullptr;
    }

    Class desc_cls = objc_getClass("CGVirtualDisplayDescriptor");
    Class mode_cls = objc_getClass("CGVirtualDisplayMode");
    Class settings_cls = objc_getClass("CGVirtualDisplaySettings");
    Class display_cls = objc_getClass("CGVirtualDisplay");
    if (!desc_cls || !mode_cls || !settings_cls || !display_cls) {
      BOOST_LOG(error) << "CGVirtualDisplay classes are unavailable on this macOS build"sv;
      return false;
    }

    ensure_reconfiguration_callback_registered();
    const CGDirectDisplayID previous_main = CGMainDisplayID();

    @autoreleasepool {
      dispatch_queue_t queue = dispatch_queue_create("dev.sunshine.virtual-display", DISPATCH_QUEUE_SERIAL);
      auto *desc = (SunshineCGVirtualDisplayDescriptor *) [[[desc_cls alloc] init] autorelease];
      desc.queue = queue;
      desc.name = @"Sunshine TV";
      desc.maxPixelsWide = layout.pixel_width;
      desc.maxPixelsHigh = layout.pixel_height;
      // 27-inch physical monitor dimensions prevent macOS 26 Control Center from treating the
      // virtual screen as an unknown living-room TV gated behind a Mirror/Extend prompt shield.
      desc.sizeInMillimeters = CGSizeMake(597.0, 336.0);
      desc.vendorID = k_virtual_tv_vendor_id;
      desc.productID = k_sunshine_virtual_product_id;
      desc.serialNum = k_sunshine_virtual_serial;
      if (layout.hdr) {
        desc.redPrimary = CGPointMake(0.708, 0.292);
        desc.greenPrimary = CGPointMake(0.170, 0.797);
        desc.bluePrimary = CGPointMake(0.131, 0.046);
      } else {
        desc.redPrimary = CGPointMake(0.640, 0.330);
        desc.greenPrimary = CGPointMake(0.300, 0.600);
        desc.bluePrimary = CGPointMake(0.150, 0.060);
      }
      desc.whitePoint = CGPointMake(0.3127, 0.3290);

      auto *vd = (SunshineCGVirtualDisplay *) [[display_cls alloc] initWithDescriptor:desc];
      if (!vd) {
        BOOST_LOG(error) << "CGVirtualDisplay initWithDescriptor failed"sv;
        dispatch_release(queue);
        return false;
      }

      NSMutableArray *modes = [NSMutableArray array];
      std::vector<double> rates = {layout.refresh_hz, 60.0, 59.94, 120.0, 30.0, 24.0, 23.976};
      std::vector<double> unique_rates;
      for (const double r : rates) {
        if (std::none_of(unique_rates.begin(), unique_rates.end(), [r](double existing) {
              return std::abs(existing - r) < 0.02;
            })) {
          unique_rates.push_back(r);
        }
      }

      for (const double rate : unique_rates) {
        if (id m = create_virtual_mode(mode_cls, layout.logical_width, layout.logical_height, rate, layout.hdr)) {
          [modes addObject:m];
          [m release];
        }
        if (layout.hidpi) {
          if (id m1x = create_virtual_mode(mode_cls, layout.pixel_width, layout.pixel_height, rate, layout.hdr)) {
            [modes addObject:m1x];
            [m1x release];
          }
        }
      }

      auto *settings = (SunshineCGVirtualDisplaySettings *) [[[settings_cls alloc] init] autorelease];
      settings.hiDPI = layout.hidpi ? 1u : 0u;
      settings.modes = modes;

      if (![vd applySettings:settings] || vd.displayID == 0) {
        BOOST_LOG(error) << "CGVirtualDisplay applySettings failed"sv;
        [vd release];
        dispatch_release(queue);
        return false;
      }

      const CGDirectDisplayID vid = vd.displayID;
      const auto deadline = std::chrono::steady_clock::now() + 10s;
      while (!is_display_online(vid)) {
        if (std::chrono::steady_clock::now() >= deadline) {
          BOOST_LOG(error) << "Virtual TV display ("sv << vid << ") did not come online within 10 s"sv;
          [vd release];
          dispatch_release(queue);
          return false;
        }
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.05, false);
      }

      CGDisplayModeRef target_mode = copy_matching_display_mode(vid, layout);
      CGDisplayConfigRef cfg = nullptr;
      if (CGBeginDisplayConfiguration(&cfg) == kCGErrorSuccess && cfg) {
        if (target_mode) {
          CGConfigureDisplayWithDisplayMode(cfg, vid, target_mode, nullptr);
        }
        CGConfigureDisplayOrigin(cfg, vid, 0, 0);
        if (previous_main != 0 && previous_main != vid) {
          CGConfigureDisplayOrigin(cfg, previous_main, static_cast<std::int32_t>(layout.logical_width), 0);
        }
        const auto cfg_status = CGCompleteDisplayConfiguration(cfg, kCGConfigureForSession);
        if (cfg_status != kCGErrorSuccess) {
          BOOST_LOG(warning) << "CGCompleteDisplayConfiguration for virtual display returned "sv << cfg_status;
        }
      }
      if (target_mode) {
        CGDisplayModeRelease(target_mode);
      }

      state.display_obj = vd;
      state.display_queue = queue;
      state.display_id = vid;
      state.active_layout = layout;

      BOOST_LOG(info) << "Virtual TV display ("sv << vid << ") active at "sv
                      << layout.pixel_width << 'x' << layout.pixel_height
                      << " ("sv << layout.logical_width << 'x' << layout.logical_height
                      << (layout.hidpi ? " @ 2x HiDPI"sv : " @ 1x"sv) << ") @ "sv << layout.refresh_hz << " Hz"sv
                      << (layout.hdr ? " [HDR10]"sv : " [SDR]"sv);
      return true;
    }
  }

  void teardown_virtual_display() {
    auto &state = vd_state();
    id old_display = nil;
    dispatch_queue_t old_queue = nullptr;
    CGDirectDisplayID old_id = 0;
    {
      std::lock_guard lock {state.mutex};
      old_display = state.display_obj;
      old_queue = state.display_queue;
      old_id = state.display_id;
      state.display_obj = nil;
      state.display_queue = nullptr;
      state.display_id = 0;
    }
    if (old_display) {
      [old_display release];
      BOOST_LOG(info) << "Virtual TV display ("sv << old_id << ") torn down; physical display restored"sv;
    }
    if (old_queue) {
      dispatch_release(old_queue);
    }
  }

  std::optional<std::uint32_t> active_virtual_display_id() {
    auto &state = vd_state();
    std::lock_guard lock {state.mutex};
    if (state.display_obj && is_display_online(state.display_id)) {
      return state.display_id;
    }
    return std::nullopt;
  }

  bool blank_builtin_display_for_stream() {
    const auto &api = display_services_api_t::instance();
    if (!api.get_brightness || !api.set_brightness) {
      return false;
    }

    auto &state = vd_state();
    std::lock_guard lock {state.mutex};
    if (state.brightness_saved) {
      return true;
    }

    const auto displays = online_displays();
    // Never blank the built-in panel if it is the sole display without a virtual/external screen.
    if (displays.size() < 2) {
      return false;
    }

    CGDirectDisplayID builtin_id = 0;
    for (const auto id : displays) {
      if (CGDisplayIsBuiltin(id)) {
        builtin_id = id;
        break;
      }
    }
    if (builtin_id == 0 || (api.can_change && !api.can_change(builtin_id))) {
      return false;
    }

    float current = 0.0f;
    if (api.get_brightness(builtin_id, &current) != 0 || current <= 0.01f) {
      return false;
    }

    // Write recovery state to disk BEFORE dimming so even SIGKILL recovers on next start.
    const auto path = brightness_state_path();
    std::error_code ec;
    std::filesystem::create_directories(path.parent_path(), ec);
    {
      std::ofstream out(path, std::ios::trunc);
      if (out) {
        out << builtin_id << ' ' << current << '\n';
      }
    }

    if (api.set_brightness(builtin_id, 0.0f) != 0) {
      std::filesystem::remove(path, ec);
      return false;
    }

    state.brightness_saved = true;
    state.dimmed_builtin_id = builtin_id;
    state.saved_builtin_brightness = current;
    BOOST_LOG(info) << "Dimmed built-in display ("sv << builtin_id << ") backlight from "sv << current << " to 0.0 while streaming"sv;
    return true;
  }

  void restore_builtin_display_brightness() {
    const auto &api = display_services_api_t::instance();
    auto &state = vd_state();
    std::lock_guard lock {state.mutex};
    if (!state.brightness_saved) {
      return;
    }

    if (api.set_brightness && state.dimmed_builtin_id != 0) {
      (void) api.set_brightness(state.dimmed_builtin_id, std::clamp(state.saved_builtin_brightness, 0.05f, 1.0f));
      BOOST_LOG(info) << "Restored built-in display ("sv << state.dimmed_builtin_id << ") backlight to "sv << state.saved_builtin_brightness;
    }
    state.brightness_saved = false;
    state.dimmed_builtin_id = 0;

    std::error_code ec;
    std::filesystem::remove(brightness_state_path(), ec);
  }

  void recover_stale_builtin_brightness() {
    const auto path = brightness_state_path();
    std::error_code ec;
    if (!std::filesystem::exists(path, ec)) {
      return;
    }

    std::uint32_t saved_id = 0;
    float saved_brightness = 0.0f;
    {
      std::ifstream in(path);
      if (!(in >> saved_id >> saved_brightness)) {
        std::filesystem::remove(path, ec);
        return;
      }
    }

    const auto &api = display_services_api_t::instance();
    if (api.get_brightness && api.set_brightness && saved_id != 0 && saved_brightness > 0.01f) {
      float current = 1.0f;
      if (api.get_brightness(saved_id, &current) == 0 && current <= 0.01f) {
        (void) api.set_brightness(saved_id, std::clamp(saved_brightness, 0.1f, 1.0f));
        BOOST_LOG(info) << "Recovered built-in display ("sv << saved_id << ") brightness to "sv << saved_brightness << " from previous session"sv;
      }
    }
    std::filesystem::remove(path, ec);
  }
}  // namespace platf

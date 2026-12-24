/**
 * @file src/platform/macos/sc_await.h
 * @brief Bounded waits for ScreenCaptureKit completion handlers.
 */
#pragma once

// standard includes
#include <chrono>
#include <memory>
#include <mutex>
#include <string>

// platform includes
#import <Foundation/Foundation.h>

// local includes
#include "src/logging.h"

namespace platf {
  /**
   * @brief How long to wait for a ScreenCaptureKit completion handler before giving up.
   */
  constexpr std::chrono::milliseconds sc_completion_timeout {5000};

  /**
   * @brief Completion block handed to a ScreenCaptureKit call; invoke it with the call's result and error.
   */
  using sc_completion_t = void (^)(id result, NSError *error);

  /**
   * @brief Run an asynchronous ScreenCaptureKit call and wait a bounded time for its completion handler.
   *
   * A handler that fires after the timeout is ignored and its result is not retained, so callers can
   * give up without leaking or racing with a late completion.
   *
   * @param start Starts the call, passing it the completion block to invoke.
   * @param timeout How long to wait for the completion block.
   * @param what Description of the call, used in log messages.
   * @param result_out When non-null and the call succeeds, receives the result retained (+1).
   * @return `true` when the completion fired within the timeout without an error.
   */
  inline bool sc_await_completion(void (^start)(sc_completion_t done), std::chrono::milliseconds timeout, const std::string &what, id *result_out) {
    using namespace std::literals;

    /**
     * @brief Shared completion state surviving across early caller timeout.
     */
    struct state_t {
      std::mutex mutex;  ///< Synchronizes completion delivery against caller timeout.
      dispatch_semaphore_t done {dispatch_semaphore_create(0)};  ///< Signalled when the handler completes in time.
      std::string what;  ///< Operation label used in diagnostic logs.
      bool finished {false};  ///< Set once the completion block runs.
      bool abandoned {false};  ///< Set when the caller timed out before completion.
      id result {nil};  ///< Retained result object when completed in time.
      NSError *error {nil};  ///< Retained error object when completed in time.

      ~state_t() {
        [result release];
        [error release];
        dispatch_release(done);
      }
    };

    auto state {std::make_shared<state_t>()};
    state->what = what;

    start(^(id result, NSError *error) {
      std::lock_guard lock {state->mutex};
      if (state->finished) {
        return;
      }
      state->finished = true;
      if (state->abandoned) {
        BOOST_LOG(warning) << state->what << " completed after the timeout; ignoring its result"sv;
        return;
      }
      state->result = [result retain];
      state->error = [error retain];
      dispatch_semaphore_signal(state->done);
    });

    dispatch_semaphore_wait(state->done, dispatch_time(DISPATCH_TIME_NOW, std::chrono::duration_cast<std::chrono::nanoseconds>(timeout).count()));

    std::lock_guard lock {state->mutex};
    if (!state->finished) {
      state->abandoned = true;
      BOOST_LOG(error) << what << " did not complete within "sv << timeout.count() << " ms"sv;
      return false;
    }
    if (state->error) {
      BOOST_LOG(error) << what << " failed: "sv << (state->error.localizedDescription ? state->error.localizedDescription.UTF8String : "unknown error");
      return false;
    }
    if (result_out) {
      *result_out = [state->result retain];
    }
    return true;
  }
}  // namespace platf

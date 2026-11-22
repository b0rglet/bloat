#include "app_quit_deadline.h"

#include <system_error>
#include <utility>

namespace bloat {

constexpr std::chrono::milliseconds AppQuitDeadline::kDelay;

AppQuitDeadline::AppQuitDeadline(std::function<void()> terminate, std::function<void()> cleanup,
                                 std::function<bool()> needs_cleanup)
    : terminate_(std::move(terminate)), cleanup_(std::move(cleanup)),
      needs_cleanup_(std::move(needs_cleanup)), worker_([this] { Run(); }) {}

AppQuitDeadline::~AppQuitDeadline() {
  {
    std::lock_guard<std::mutex> lock(mutex_);
    stopped_ = true;
  }
  changed_.notify_one();
  worker_.join();
}

void AppQuitDeadline::Arm() {
  std::lock_guard<std::mutex> lock(mutex_);
  if (armed_) return;
  armed_ = true;
  deadline_ = std::chrono::steady_clock::now() + kDelay;
  changed_.notify_one();
}

bool AppQuitDeadline::Cancel() {
  std::lock_guard<std::mutex> lock(mutex_);
  if (committed_) return false;
  armed_ = false;
  changed_.notify_one();
  return true;
}

bool AppQuitDeadline::armed() {
  std::lock_guard<std::mutex> lock(mutex_);
  return armed_;
}

void AppQuitDeadline::Run() {
  std::unique_lock<std::mutex> lock(mutex_);
  while (!stopped_) {
    if (!armed_) {
      changed_.wait(lock, [this] { return stopped_ || armed_; });
      continue;
    }
    const auto deadline = deadline_;
    const auto superseded = [this, deadline] {
      return stopped_ || !armed_ || deadline_ != deadline;
    };
    if (cleanup_) {
      if (changed_.wait_until(lock, deadline - std::chrono::milliseconds(50), superseded)) continue;
      if (std::chrono::steady_clock::now() < deadline && (!needs_cleanup_ || needs_cleanup_())) {
        // Keep cancellable quits from touching active exports. Once committed,
        // give cleanup the remaining budget. Filesystem I/O may block forever.
        committed_ = true;
        try {
          std::thread(cleanup_).detach();
        } catch (const std::system_error&) {
          // Even if a cleanup thread cannot start, enforce the hard deadline.
        }
      }
    }
    if (changed_.wait_until(lock, deadline, superseded)) continue;
    armed_ = false;
    terminate_();
    committed_ = false;
  }
}

}  // namespace bloat

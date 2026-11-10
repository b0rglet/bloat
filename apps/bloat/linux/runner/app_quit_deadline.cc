#include "app_quit_deadline.h"

#include <utility>

namespace bloat {

constexpr std::chrono::milliseconds AppQuitDeadline::kDelay;

AppQuitDeadline::AppQuitDeadline(std::function<void()> terminate)
    : terminate_(std::move(terminate)), worker_([this] { Run(); }) {}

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

void AppQuitDeadline::Cancel() {
  std::lock_guard<std::mutex> lock(mutex_);
  armed_ = false;
  changed_.notify_one();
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
    changed_.wait_until(lock, deadline, [this, deadline] {
      return stopped_ || !armed_ || deadline_ != deadline;
    });
    if (!stopped_ && armed_ && deadline_ == deadline &&
        std::chrono::steady_clock::now() >= deadline) {
      // Serialize the final decision with explicit reopen. The production
      // callback exits the entire process without platform/VM teardown.
      armed_ = false;
      terminate_();
    }
  }
}

}  // namespace bloat

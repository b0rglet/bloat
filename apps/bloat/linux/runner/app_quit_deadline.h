#ifndef BLOAT_APP_QUIT_DEADLINE_H_
#define BLOAT_APP_QUIT_DEADLINE_H_

#include <chrono>
#include <condition_variable>
#include <functional>
#include <mutex>
#include <thread>

namespace bloat {

// Bloat's explicit-quit policy runs on a thread independent of GTK, Dart and
// secure-storage callbacks. No helper process survives the UI process.
class AppQuitDeadline {
 public:
  static constexpr std::chrono::milliseconds kDelay{200};
  explicit AppQuitDeadline(std::function<void()> terminate, std::function<void()> cleanup = {},
                           std::function<bool()> needs_cleanup = {});
  ~AppQuitDeadline();
  AppQuitDeadline(const AppQuitDeadline&) = delete;
  AppQuitDeadline& operator=(const AppQuitDeadline&) = delete;

  // Repeated quit requests preserve the first deadline.
  void Arm();
  // Once final cleanup starts, the quit has committed.
  bool Cancel();
  bool armed();

 private:
  void Run();
  std::function<void()> terminate_;
  std::function<void()> cleanup_;
  std::function<bool()> needs_cleanup_;
  std::mutex mutex_;
  std::condition_variable changed_;
  bool stopped_ = false;
  bool armed_ = false;
  bool committed_ = false;
  std::chrono::steady_clock::time_point deadline_;
  std::thread worker_;
};

}  // namespace bloat

#endif  // BLOAT_APP_QUIT_DEADLINE_H_

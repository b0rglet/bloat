#ifndef DESKTOP_SERVICES_WINDOWS_FILE_OPERATION_QUEUE_H_
#define DESKTOP_SERVICES_WINDOWS_FILE_OPERATION_QUEUE_H_

#include <deque>
#include <optional>
#include <utility>
#include <vector>

namespace desktop_services {

// Platform-thread FIFO. An active worker is owned by WindowsFiles; this queue
// owns waiting closures (including marshalled COM producers) until launch or
// cancellation. Resource cleanup remains admissible while normal work pauses.
template <class Operation, class Completion>
class FileOperationQueue {
 public:
  struct Entry {
    Operation operation;
    Completion completion;
    bool cleanup;
  };

  bool Allows(bool cleanup) const {
    return !closed_ && (!suspended_ || cleanup);
  }
  bool Push(Operation operation, Completion completion, bool cleanup) {
    if (!Allows(cleanup)) return false;
    entries_.push_back({std::move(operation), std::move(completion), cleanup});
    return true;
  }
  std::optional<Entry> Next() {
    if (entries_.empty()) return std::nullopt;
    auto entry = std::move(entries_.front());
    entries_.pop_front();
    return entry;
  }
  std::vector<Completion> Suspend(bool suspended) {
    suspended_ = suspended;
    std::vector<Completion> cancelled;
    if (!suspended) return cancelled;
    for (auto entry = entries_.begin(); entry != entries_.end();) {
      if (entry->cleanup) {
        ++entry;
      } else {
        cancelled.push_back(std::move(entry->completion));
        entry = entries_.erase(entry);
      }
    }
    return cancelled;
  }
  std::vector<Completion> Close() {
    closed_ = true;
    std::vector<Completion> cancelled;
    for (auto& entry : entries_)
      cancelled.push_back(std::move(entry.completion));
    entries_.clear();
    return cancelled;
  }

 private:
  std::deque<Entry> entries_;
  bool suspended_ = false, closed_ = false;
};
}  // namespace desktop_services
#endif

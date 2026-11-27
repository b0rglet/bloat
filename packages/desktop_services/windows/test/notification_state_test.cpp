#include "../notification_state.h"

#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstdlib>
#include <iostream>
#include <mutex>
#include <stdexcept>

using namespace desktop_services;
namespace {
void Check(bool value, const char* message) {
  if (!value) {
    std::cerr << "Notification state fixture failed: " << message << '\n';
    std::exit(1);
  }
}

// In-memory test double only; this is NOT encryption. NotificationState uses
// it from its worker thread, so every member is guarded. Publish can be held
// to stand in for a slow DPAPI write and flush, or made to fail.
struct Memory {
  std::mutex mutex;
  std::condition_variable changed;
  std::optional<StoreBytes> committed;
  int publications = 0, fail_next = 0, failures = 0;
  bool hold = false, held = false;
};
struct Backend final : ProtectedStoreBackend {
  explicit Backend(Memory& memory) : memory(memory) {}
  Memory& memory;
  std::unique_ptr<StoreLease> Acquire() override {
    return std::make_unique<StoreLease>();
  }
  std::optional<StoreBytes> Read() override {
    std::lock_guard<std::mutex> lock(memory.mutex);
    return memory.committed;
  }
  StoreBytes Protect(const StoreBytes& bytes) override { return bytes; }
  StoreBytes Unprotect(const StoreBytes& bytes) override { return bytes; }
  void Publish(const StoreBytes& bytes) override {
    std::unique_lock<std::mutex> lock(memory.mutex);
    memory.held = true;
    memory.changed.notify_all();
    memory.changed.wait(lock, [&] { return !memory.hold; });
    memory.held = false;
    memory.changed.notify_all();
    if (memory.fail_next > 0) {
      --memory.fail_next;
      ++memory.failures;
      memory.changed.notify_all();
      throw StoreFailure(StoreError::kUnavailable);
    }
    memory.committed = bytes;
    ++memory.publications;
  }
};
NotificationState::Backend On(Memory& memory) {
  return [&memory] { return std::make_unique<Backend>(memory); };
}
std::optional<std::string> Stored(Memory& memory, const char* key) {
  Backend backend(memory);
  return ProtectedStore(backend).Get(key);
}
void Hold(Memory& memory, bool hold) {
  std::lock_guard<std::mutex> lock(memory.mutex);
  memory.hold = hold;
  memory.changed.notify_all();
}
void WaitHeld(Memory& memory) {
  std::unique_lock<std::mutex> lock(memory.mutex);
  Check(memory.changed.wait_for(lock, std::chrono::seconds(10),
                                [&] { return memory.held; }),
        "the worker never started its write");
}
int Publications(Memory& memory) {
  std::lock_guard<std::mutex> lock(memory.mutex);
  return memory.publications;
}
void FailNext(Memory& memory, int count) {
  std::lock_guard<std::mutex> lock(memory.mutex);
  memory.fail_next = count;
}
void WaitFailures(Memory& memory, int count) {
  std::unique_lock<std::mutex> lock(memory.mutex);
  Check(memory.changed.wait_for(lock, std::chrono::seconds(10),
                                [&] { return memory.failures >= count; }),
        "the injected write failure did not happen");
}
}  // namespace

int main() {
  constexpr auto kSeen = NotificationState::kSeen;
  constexpr auto kDelivered = NotificationState::kDelivered;
  {
    // Saved values are loaded before the constructor returns.
    Memory memory;
    {
      Backend backend(memory);
      ProtectedStore(backend).PutAll({{kSeen, "s0"}, {kDelivered, "d0"}});
    }
    NotificationState state(On(memory));
    Check(state.seen() == "s0" && state.delivered() == "d0",
          "saved values were not loaded");
  }
  {
    // Saving never waits for the write: while one is held, later values
    // replace each other and go out in a single further write.
    Memory memory;
    NotificationState state(On(memory));
    Hold(memory, true);
    state.Save("s1", "d1");
    WaitHeld(memory);
    const auto started = std::chrono::steady_clock::now();
    state.Save("s2", std::nullopt);
    state.Save("s3", std::nullopt);
    state.Save(std::nullopt, "d3");
    Check(std::chrono::steady_clock::now() - started < std::chrono::seconds(1),
          "Save waited for a write in progress");
    Check(state.seen() == "s3" && state.delivered() == "d3",
          "newest values are not reported");
    Hold(memory, false);
    Check(state.Flush(), "queued values were not written");
    Check(Publications(memory) == 2, "queued values were not coalesced");
    Check(Stored(memory, kSeen) == "s3" && Stored(memory, kDelivered) == "d3",
          "the newest values were not stored");
  }
  {
    // A failed write keeps its values queued; a newer value for one key does
    // not discard the other, and the next attempt writes both.
    Memory memory;
    NotificationState state(On(memory));
    FailNext(memory, 1);
    state.Save("s1", "d1");
    WaitFailures(memory, 1);
    Check(!Stored(memory, kSeen), "a failed write stored a value");
    state.Save(std::nullopt, "d2");
    Check(state.Flush(), "a failed write was not tried again");
    Check(Stored(memory, kSeen) == "s1" && Stored(memory, kDelivered) == "d2",
          "a retried write lost a value or kept an old one");
    // Flush reports values it could not write, and keeps them.
    FailNext(memory, 1000);
    state.Save("s3", std::nullopt);
    Check(!state.Flush(), "a failed write was reported as written");
    FailNext(memory, 0);
    Check(state.Flush() && Stored(memory, kSeen) == "s3",
          "values kept after a failed Flush were not written later");
  }
  {
    // Shutdown writes what is still queued, including a failed write.
    Memory memory;
    {
      NotificationState state(On(memory));
      Hold(memory, true);
      state.Save("s1", std::nullopt);
      WaitHeld(memory);
      state.Save("s2", "d2");
      Hold(memory, false);
    }
    Check(Stored(memory, kSeen) == "s2" && Stored(memory, kDelivered) == "d2",
          "shutdown did not write queued values");
    {
      NotificationState state(On(memory));
      Check(state.seen() == "s2", "a restart did not load the written values");
      FailNext(memory, 1000);
      state.Save("s3", std::nullopt);
      Check(!state.Flush(), "the injected failure did not happen");
      FailNext(memory, 0);
    }
    Check(Stored(memory, kSeen) == "s3",
          "shutdown did not retry a failed write");
  }
  {
    // A store that cannot be opened fails construction.
    bool failed = false;
    try {
      NotificationState state([]() -> std::unique_ptr<ProtectedStoreBackend> {
        throw StoreFailure(StoreError::kBusy);
      });
    } catch (const StoreFailure& error) {
      failed = error.code() == StoreError::kBusy;
    }
    Check(failed, "an unavailable store was not reported");
  }
  return 0;
}

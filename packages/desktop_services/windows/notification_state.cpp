#include "notification_state.h"

#include <condition_variable>
#include <cstdint>
#include <exception>
#include <map>
#include <mutex>
#include <thread>
#include <utility>

namespace desktop_services {

struct NotificationState::Impl {
  Backend factory;
  mutable std::mutex mutex;
  std::condition_variable changed;
  // Newest values, as reported by seen() and delivered().
  std::optional<std::string> current_seen, current_delivered;
  // Values not yet written.
  std::optional<std::string> queued_seen, queued_delivered;
  // A write is wanted: new values, a Flush, or shutdown.
  bool requested = false, stopping = false, ready = false, writing = false;
  std::uint64_t attempts = 0;
  std::exception_ptr open_error;
  std::thread worker;

  bool Pending() const { return queued_seen || queued_delivered; }

  void Run() {
    std::unique_ptr<ProtectedStoreBackend> backend;
    std::unique_ptr<ProtectedStore> store;
    try {
      backend = factory();
      store = std::make_unique<ProtectedStore>(*backend);
      auto seen = store->Get(kSeen);
      auto delivered = store->Get(kDelivered);
      std::lock_guard<std::mutex> lock(mutex);
      current_seen = std::move(seen);
      current_delivered = std::move(delivered);
    } catch (...) {
      std::lock_guard<std::mutex> lock(mutex);
      open_error = std::current_exception();
    }
    {
      std::lock_guard<std::mutex> lock(mutex);
      ready = true;
    }
    changed.notify_all();
    if (!store) return;
    std::unique_lock<std::mutex> lock(mutex);
    for (;;) {
      changed.wait(lock, [this] { return stopping || requested; });
      // At shutdown, one last attempt for anything still unwritten.
      if (!requested && !Pending()) break;
      const bool last = stopping;
      requested = false;
      auto seen = std::move(queued_seen);
      auto delivered = std::move(queued_delivered);
      queued_seen.reset();
      queued_delivered.reset();
      writing = true;
      lock.unlock();
      bool written = true;
      try {
        std::map<std::string, std::string> values;
        if (seen) values.emplace(kSeen, *seen);
        if (delivered) values.emplace(kDelivered, *delivered);
        if (!values.empty()) store->PutAll(values);
      } catch (...) {
        written = false;
      }
      lock.lock();
      writing = false;
      // Keep failed values queued unless newer ones arrived meanwhile. They
      // are tried again with the next change, Flush or shutdown.
      if (!written) {
        if (!queued_seen) queued_seen = std::move(seen);
        if (!queued_delivered) queued_delivered = std::move(delivered);
      }
      ++attempts;
      changed.notify_all();
      if (last) break;
    }
    lock.unlock();
    store.reset();
    backend.reset();
  }
};

NotificationState::NotificationState(Backend backend)
    : impl_(std::make_unique<Impl>()) {
  impl_->factory = std::move(backend);
  impl_->worker = std::thread([impl = impl_.get()] { impl->Run(); });
  std::exception_ptr error;
  {
    std::unique_lock<std::mutex> lock(impl_->mutex);
    impl_->changed.wait(lock, [this] { return impl_->ready; });
    error = impl_->open_error;
  }
  if (error) {
    impl_->worker.join();
    std::rethrow_exception(error);
  }
}

NotificationState::~NotificationState() {
  {
    std::lock_guard<std::mutex> lock(impl_->mutex);
    impl_->stopping = true;
  }
  impl_->changed.notify_all();
  if (impl_->worker.joinable()) impl_->worker.join();
}

std::optional<std::string> NotificationState::seen() const {
  std::lock_guard<std::mutex> lock(impl_->mutex);
  return impl_->current_seen;
}

std::optional<std::string> NotificationState::delivered() const {
  std::lock_guard<std::mutex> lock(impl_->mutex);
  return impl_->current_delivered;
}

void NotificationState::Save(std::optional<std::string> seen,
                             std::optional<std::string> delivered) {
  {
    std::lock_guard<std::mutex> lock(impl_->mutex);
    if (seen) {
      impl_->current_seen = *seen;
      impl_->queued_seen = std::move(seen);
    }
    if (delivered) {
      impl_->current_delivered = *delivered;
      impl_->queued_delivered = std::move(delivered);
    }
    impl_->requested = true;
  }
  impl_->changed.notify_all();
}

bool NotificationState::Flush() {
  std::unique_lock<std::mutex> lock(impl_->mutex);
  if (impl_->open_error || impl_->stopping) return false;
  // A write already in progress may have started before the latest values;
  // wait for the attempt that begins after this request.
  const auto target = impl_->attempts + (impl_->writing ? 2 : 1);
  impl_->requested = true;
  impl_->changed.notify_all();
  impl_->changed.wait(lock, [&] { return impl_->attempts >= target; });
  return !impl_->Pending();
}

}  // namespace desktop_services

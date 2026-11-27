#ifndef DESKTOP_SERVICES_WINDOWS_NOTIFICATION_STATE_H_
#define DESKTOP_SERVICES_WINDOWS_NOTIFICATION_STATE_H_

#include <functional>
#include <memory>
#include <optional>
#include <string>

#include "protected_store.h"

namespace desktop_services {

// Seen markers and delivered-toast records of Windows notifications. They are
// kept in a protected store of their own, apart from the credential vault, and
// written on a worker thread, so that a toast does not wait on the platform
// thread for DPAPI and a flushed write, and the vault is not rewritten for
// every toast.
//
// Writes are coalesced: newer values replace queued ones. A failed write keeps
// its values queued and is tried again with the next change, with Flush and
// at shutdown. A toast can therefore appear before its marker is on disk; if
// the process is killed in that moment, the event can be announced once more
// after a restart.
class NotificationState {
 public:
  using Backend = std::function<std::unique_ptr<ProtectedStoreBackend>()>;
  static constexpr const char* kSeen = "desktop_services.notifications.seen.v1";
  static constexpr const char* kDelivered =
      "desktop_services.notifications.delivered.v1";

  // The backend is created, used and destroyed on the worker thread. The
  // constructor waits for the saved values and rethrows a failure to open or
  // read the store.
  explicit NotificationState(Backend backend);
  // Writes what is queued, then stops the worker.
  ~NotificationState();
  NotificationState(const NotificationState&) = delete;
  NotificationState& operator=(const NotificationState&) = delete;

  // The newest values: saved ones, or those passed to Save since.
  std::optional<std::string> seen() const;
  std::optional<std::string> delivered() const;
  // Queues values for writing; a value that is not given is left as it is.
  void Save(std::optional<std::string> seen,
            std::optional<std::string> delivered);
  // Writes everything queued, retrying a failed write once, and waits for
  // it. True when nothing remains unwritten.
  bool Flush();

 private:
  struct Impl;
  std::unique_ptr<Impl> impl_;
};

}  // namespace desktop_services
#endif

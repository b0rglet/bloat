#ifndef DESKTOP_SERVICES_WINDOWS_STARTUP_ROUTER_H_
#define DESKTOP_SERVICES_WINDOWS_STARTUP_ROUTER_H_

#include "notification_gate.h"

namespace desktop_services {
enum class ActivationKind : std::uint32_t { kShow = 1, kNotification = 2, kBrowser = 3 };
struct Activation {
  ActivationKind kind;
  std::string scope, target, marker, uri;
};

// Versioned bounded frames for a future current-user-only IPC transport. They
// are data, never shell command lines, and must never be persisted or logged.
constexpr std::size_t kMaxActivationBytes = 16 * 1024;
std::optional<std::vector<std::uint8_t>> EncodeActivation(const Activation& value);
std::optional<Activation> DecodeActivation(const std::vector<std::uint8_t>& frame);

enum class ActivationResult { kAccepted, kRejected, kUnavailable, kNotPrimary };

// All methods run on the owner platform thread. Claim the native instance
// lease BEFORE constructing a primary router or starting Flutter/Matrix.
class StartupRouter {
 public:
  StartupRouter(NotificationGate& notifications, bool primary)
      : notifications_(notifications), primary_(primary) {}
  ~StartupRouter() { Dispose(); }
  StartupRouter(const StartupRouter&) = delete;
  StartupRouter& operator=(const StartupRouter&) = delete;
  void EngineReady();
  void BindScope(std::optional<std::string> scope);
  ActivationResult Receive(const Activation& activation);
  bool TakeShow();
  std::vector<NotificationAction> TakeNotifications();
  // Transport route matching only. The SDK still validates OAuth state/PKCE
  // and performs token exchange. URLs cannot create a pending auth request.
  bool BeginBrowser(const std::string& registered_callback);
  std::optional<std::string> TakeBrowser();
  void CancelBrowser();
  void BeginQuit();
  void CancelQuit();
  void Dispose();
 private:
  bool Ready() const { return primary_ && engine_ready_ && !quitting_ && !disposed_; }
  NotificationGate& notifications_;
  const bool primary_;
  bool engine_ready_ = false, scope_known_ = false, show_ = false;
  bool quitting_ = false, disposed_ = false;
  std::optional<std::string> callback_route_, browser_result_;
};
}  // namespace desktop_services
#endif

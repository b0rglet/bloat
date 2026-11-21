#ifndef DESKTOP_SERVICES_WINDOWS_STARTUP_ROUTER_H_
#define DESKTOP_SERVICES_WINDOWS_STARTUP_ROUTER_H_

#include "notification_gate.h"
#include <array>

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

// The scheme, optional host and path of a private-use callback URI, for exact
// route comparison; nullopt if outside the strict supported subset. A
// registration may not carry a query or fragment. Shared with Linux.
std::optional<std::string> CallbackRoute(const std::string& uri, bool registration);

enum class ActivationResult { kAccepted, kRejected, kUnavailable, kNotPrimary };

// Uncertain is a local outcome after a write with no valid reply. Never retry
// that attempt automatically: the primary may already have accepted it.
enum class HandoffStatus { kAccepted, kRejected, kUnavailable, kUncertain };
std::array<std::uint8_t, 8> EncodeHandoffReply(ActivationResult result);
std::optional<HandoffStatus> DecodeHandoffReply(const std::vector<std::uint8_t>& frame);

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
  void BindScopes(std::set<std::string> scopes);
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

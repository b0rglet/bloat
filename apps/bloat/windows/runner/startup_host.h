#ifndef BLOAT_WINDOWS_STARTUP_HOST_H_
#define BLOAT_WINDOWS_STARTUP_HOST_H_
#include <stdexcept>
#include <vector>
#include "notification_state.h"
#include "windows_activation.h"
#include "windows_shell.h"
#include "windows_store.h"

namespace bloat {
// Registration failed because the Start Menu already holds something else
// under the application's shortcut name. Retrying cannot help until the user
// renames or removes it, so the registration command reports it separately.
struct RegistrationConflict final : std::runtime_error {
  RegistrationConflict()
      : std::runtime_error("Another shortcut uses the application's name.") {}
};
constexpr int kRegistrationConflictExit = 3;
// The primary lease is acquired before Flutter and retained through teardown.
class StartupHost {
 public:
  StartupHost();
  // Explicit identities support isolated native acceptance without touching
  // the application's directory or shell registration. Identity is app policy.
  // The legacy root stands in for the roaming-profile directory that held
  // account stores before the private local root; empty means the real one.
  // A throwaway identity lets a test drive ChangeRegistration.
  StartupHost(std::wstring directory, std::wstring activation_namespace,
              std::wstring legacy_root = {},
              std::optional<desktop_services::WindowsIdentity> identity =
                  std::nullopt);
  ~StartupHost();
  // nullopt means primary; any value means exit without creating an engine.
  std::optional<desktop_services::HandoffStatus> Start(
      const desktop_services::Activation& activation);
  void EngineReady(void* window);
  void Poll();
  void BeginQuit();
  void CancelQuit();
  void Stop();
  void* WaitEvent() const;
  std::uint32_t WaitMilliseconds() const;
  desktop_services::ProtectedStore& store() { return *store_; }
  desktop_services::NotificationState& notification_state() {
    return *notification_state_;
  }
  desktop_services::NotificationGate& notifications() {
    return *notifications_;
  }
  desktop_services::StartupRouter& router() { return *router_; }
  desktop_services::WindowsShell& shell() { return *shell_; }
  std::vector<std::string> AccountDirectories();
  std::string DataPath(const std::string& store_id);
  void ChangeRegistration(bool remove);
  void PrepareInstallation();
  std::function<void()> on_poll, on_quit;
  std::function<void(bool new_action)> on_actions;

 private:
  desktop_services::ActivationResult Receive(
      const desktop_services::Activation& activation);
  std::wstring LegacyRoot() const;
  void MoveNotificationState();
  std::wstring directory_, namespace_, legacy_;
  // Reverse destruction keeps the lease until router and pipe teardown finish.
  std::unique_ptr<desktop_services::WindowsStoreBackend> owner_;
  std::unique_ptr<desktop_services::StoreLease> application_files_;
  std::unique_ptr<desktop_services::ProtectedStore> store_;
  // Writes its last queued values when destroyed, before the lease goes.
  std::unique_ptr<desktop_services::NotificationState> notification_state_;
  std::unique_ptr<desktop_services::NotificationGate> notifications_;
  std::unique_ptr<desktop_services::StartupRouter> router_;
  std::unique_ptr<desktop_services::WindowsActivationServer> pipe_;
  std::optional<desktop_services::WindowsIdentity> identity_;
  // What a primary launch does with the per-user registration; the explicit
  // --register command always writes it, except in development builds.
  desktop_services::WindowsRegistration registration_ =
      desktop_services::WindowsRegistration::kKeepOtherCopies;
  std::unique_ptr<desktop_services::WindowsShell> shell_;
  void* window_ = nullptr;
};
}  // namespace bloat
#endif

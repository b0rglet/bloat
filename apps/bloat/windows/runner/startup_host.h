#ifndef BLOAT_WINDOWS_STARTUP_HOST_H_
#define BLOAT_WINDOWS_STARTUP_HOST_H_
#include <vector>
#include "windows_activation.h"
#include "windows_shell.h"
#include "windows_store.h"

namespace bloat {
// The primary lease is acquired before Flutter and retained through teardown.
class StartupHost {
 public:
  StartupHost();
  // Explicit identities support isolated native acceptance without touching
  // the application's directory or shell registration. Identity is app policy.
  // The legacy root stands in for the roaming-profile directory that held
  // account stores before the private local root; empty means the real one.
  StartupHost(std::wstring directory, std::wstring activation_namespace,
              std::wstring legacy_root = {});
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
  std::wstring directory_, namespace_, legacy_;
  // Reverse destruction keeps the lease until router and pipe teardown finish.
  std::unique_ptr<desktop_services::WindowsStoreBackend> owner_;
  std::unique_ptr<desktop_services::StoreLease> application_files_;
  std::unique_ptr<desktop_services::ProtectedStore> store_;
  std::unique_ptr<desktop_services::NotificationGate> notifications_;
  std::unique_ptr<desktop_services::StartupRouter> router_;
  std::unique_ptr<desktop_services::WindowsActivationServer> pipe_;
  std::optional<desktop_services::WindowsIdentity> identity_;
  std::unique_ptr<desktop_services::WindowsShell> shell_;
  void* window_ = nullptr;
};
}  // namespace bloat
#endif

#ifndef BLOAT_WINDOWS_STARTUP_HOST_H_
#define BLOAT_WINDOWS_STARTUP_HOST_H_
#include "windows_activation.h"
#include "windows_store.h"

namespace bloat {
// Experimental app wiring. The runner constructs this before Flutter and keeps
// it until after engine teardown. No credential or Matrix store is opened here.
class StartupHost {
 public:
  StartupHost() = default;
  // Explicit identities support isolated native acceptance without touching
  // the default WIP directory. Paths and identity remain app-owned policy.
  StartupHost(std::wstring directory, std::wstring activation_namespace);
  ~StartupHost();
  // nullopt means primary; any value means exit without creating an engine.
  std::optional<desktop_services::HandoffStatus> Start(const desktop_services::Activation& activation);
  void EngineReady(void* window);
  void Poll();
  void BeginQuit();
  void CancelQuit();
  void Stop();
  void* WaitEvent() const;
  std::uint32_t WaitMilliseconds() const;
 private:
  desktop_services::ActivationResult Receive(const desktop_services::Activation& activation);
  std::wstring directory_, namespace_;
  // Reverse destruction keeps the lease until router and pipe teardown finish.
  std::unique_ptr<desktop_services::WindowsStoreBackend> owner_;
  std::unique_ptr<desktop_services::NotificationGate> notifications_;
  std::unique_ptr<desktop_services::StartupRouter> router_;
  std::unique_ptr<desktop_services::WindowsActivationServer> pipe_;
  void* window_ = nullptr;
};
}  // namespace bloat
#endif

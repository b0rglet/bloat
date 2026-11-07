#ifndef DESKTOP_SERVICES_WINDOWS_WINDOWS_ACTIVATION_H_
#define DESKTOP_SERVICES_WINDOWS_WINDOWS_ACTIVATION_H_

#include "startup_router.h"
#include <functional>
#include <memory>

namespace desktop_services {

// Same user AND logon session only; namespace is an app-owned identifier,
// not a path. Separate installs sharing data must use the same ownership lease.
std::wstring WindowsActivationPipeName(const std::wstring& name_space);

// A secondary process may retry connection until the deadline, but never
// resends a frame. No Flutter engine or Matrix store may be opened on failure.
HandoffStatus ForwardWindowsActivation(const std::wstring& name_space,
    const Activation& activation, std::uint32_t timeout_ms = 3000);

// Owner-thread, bounded, overlapped pipe server. Construct only after claiming
// the native instance lease. Handler must be fast, synchronous, and must not
// stop/destroy the server reentrantly. It acknowledges routing, not OS delivery.
// Poll on the owner thread when WaitEvent signals or WaitMilliseconds expires.
// Stop prevents new dispatch; I/O memory remains alive until cancellation ends.
class WindowsActivationServer {
 public:
  using Handler = std::function<ActivationResult(const Activation&)>;
  WindowsActivationServer(const std::wstring& name_space, Handler handler,
                          std::uint32_t client_timeout_ms = 1000);
  ~WindowsActivationServer();
  WindowsActivationServer(const WindowsActivationServer&) = delete;
  WindowsActivationServer& operator=(const WindowsActivationServer&) = delete;
  void Poll();
  void Stop();
  void* WaitEvent() const;
  std::uint32_t WaitMilliseconds() const;
  bool running() const;
 private:
  struct Impl;
  std::unique_ptr<Impl> impl_;
};
}  // namespace desktop_services
#endif

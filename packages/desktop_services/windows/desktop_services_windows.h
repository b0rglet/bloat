#ifndef DESKTOP_SERVICES_WINDOWS_DESKTOP_SERVICES_WINDOWS_H_
#define DESKTOP_SERVICES_WINDOWS_DESKTOP_SERVICES_WINDOWS_H_
#include "notification_state.h"
#include "windows_files.h"
#include "windows_shell.h"
#include <flutter/binary_messenger.h>
namespace desktop_services {
// Explicit host registration shares the pre-engine primary lease/router.
// No second DLL singleton or alternate store owner is created by Flutter.
// `store` serves Bloat's protected values; notification markers and delivery
// records go to `state`, outside that vault.
class WindowsDesktopServices {
 public:
  WindowsDesktopServices(flutter::BinaryMessenger* messenger, void* parent,
                         void* view, ProtectedStore& store,
                         NotificationState& state, NotificationGate& gate,
                         StartupRouter& router, WindowsShell& shell);
  ~WindowsDesktopServices();
  void Poll();
  void ActionsAvailable(bool new_action = true);
  void BeginQuit();
  void CancelQuit();
  void WindowMessage(unsigned int message);
  void Dispose();

 private:
  struct Impl;
  std::unique_ptr<Impl> impl_;
};
}  // namespace desktop_services
#endif

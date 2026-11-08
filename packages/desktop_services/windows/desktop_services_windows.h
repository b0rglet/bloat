#ifndef DESKTOP_SERVICES_WINDOWS_DESKTOP_SERVICES_WINDOWS_H_
#define DESKTOP_SERVICES_WINDOWS_DESKTOP_SERVICES_WINDOWS_H_
#include "windows_files.h"
#include "windows_shell.h"
#include <flutter/binary_messenger.h>
namespace desktop_services {
// Explicit host registration shares the pre-engine primary lease/router.
// No second DLL singleton or alternate store owner is created by Flutter.
class WindowsDesktopServices {
 public:
  WindowsDesktopServices(flutter::BinaryMessenger* messenger, void* parent,
                         void* view, ProtectedStore& store,
                         NotificationGate& gate, StartupRouter& router,
                         WindowsShell& shell);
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

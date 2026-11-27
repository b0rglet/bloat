#ifndef DESKTOP_SERVICES_WINDOWS_WINDOWS_SHELL_H_
#define DESKTOP_SERVICES_WINDOWS_WINDOWS_SHELL_H_
#include "desktop_codec.h"
#include <functional>
#include <memory>
namespace desktop_services {
struct WindowsIdentity {
  std::wstring app_id, display_name, protocol, activator_clsid;
  std::wstring show_argument, callback_argument;
};
std::wstring Wide(const std::string& text);
std::string Utf8(const std::wstring& text);
std::wstring KnownFolder(bool roaming);
void OpenBrowser(const std::string& url);
void UnregisterWindowsApplication(const WindowsIdentity& identity);
// Whether the application's Start Menu shortcut path is taken by something
// that is not its own shortcut. Registration leaves it alone and therefore
// cannot provide notifications until the user renames or removes it.
bool ForeignWindowsShortcut(const WindowsIdentity& identity);

// What a WindowsShell does with the per-user registration (URL handler, toast
// activator COM class and Start menu shortcut).
enum class WindowsRegistration {
  // Point every item at this executable: the explicit registration command.
  kWrite,
  // Leave an item that already points at another existing copy of the
  // application; write it only when it is missing or its executable is gone.
  // A primary launch, so that running another copy does not take over the
  // installed one's registration.
  kKeepOtherCopies,
  // Write nothing. Without registration there are no toasts and no browser
  // callbacks; for development builds that must not touch the installation.
  kNone,
};

// App identity is supplied by the host, never inferred from an account.
class WindowsShell {
 public:
  WindowsShell(WindowsIdentity identity,
               std::function<ActivationResult(const Activation&)> receive,
               WindowsRegistration registration = WindowsRegistration::kWrite);
  virtual ~WindowsShell();
  WindowsShell(const WindowsShell&) = delete;
  WindowsShell& operator=(const WindowsShell&) = delete;
  void Attach(void* window);
  void WindowMessage(unsigned int message);
  // OS delivery boundary: native adapter tests can inject failures without
  // posting real notifications or depending on the user's permission setting.
  virtual std::optional<bool> NotificationsAllowed();
  bool HasNotifications() const;
  bool HasAuthentication() const;
  // Calls before_submit once after preparation, immediately before Show. It
  // commits delivery metadata and returns whether submission is still current.
  virtual bool Post(const NotificationPost& post, const std::string& title,
                    const std::string& body, bool sound,
                    const std::function<bool()>& before_submit);
  virtual void Remove(const std::string& identifier);
  virtual void Clear();
  virtual void Badge(int count);
  void OpenNotificationSettings();
  bool AcceptsCallback(const std::string& uri) const;
  void Dispose();

 private:
  struct Impl;
  std::unique_ptr<Impl> impl_;
};
}  // namespace desktop_services
#endif

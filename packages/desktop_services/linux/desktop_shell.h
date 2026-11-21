#ifndef DESKTOP_SERVICES_LINUX_DESKTOP_SHELL_H_
#define DESKTOP_SERVICES_LINUX_DESKTOP_SHELL_H_

#include <gio/gio.h>

#include <cstdint>
#include <string>
#include <vector>

namespace desktop_services {

// Unread counts through the Unity LauncherEntry signal, which Ubuntu Dock (Dash
// to Dock), KDE Plasma and Plank display on the launcher of the installed
// desktop entry. Docks drop the count when this connection closes; a desktop
// without such a dock ignores the signal. Runs on the owning GLib context.
class LinuxLauncherBadge {
 public:
  LinuxLauncherBadge(GDBusConnection* connection, std::string desktop_id);
  ~LinuxLauncherBadge();
  LinuxLauncherBadge(const LinuxLauncherBadge&) = delete;
  LinuxLauncherBadge& operator=(const LinuxLauncherBadge&) = delete;

  // Zero hides the count. An unchanged count is not sent again. False means the
  // signal could not be sent; the previous count is then still current.
  bool Set(std::int64_t count);

 private:
  GDBusConnection* connection_;
  std::string uri_;
  std::int64_t count_ = 0;
};

// Desktop entry IDs of the notification settings for each desktop named in an
// XDG_CURRENT_DESKTOP value, in its order and without duplicates.
std::vector<std::string> NotificationSettingsEntries(const char* current_desktop);

enum class SettingsLaunch { kOpened, kUnavailable, kFailed };

// Launches the first installed entry for the current desktop. Unknown desktops
// are unavailable: another desktop's settings application is never guessed.
SettingsLaunch OpenNotificationSettings(GAppLaunchContext* context);

}  // namespace desktop_services
#endif

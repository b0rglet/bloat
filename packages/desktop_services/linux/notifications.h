#ifndef DESKTOP_SERVICES_LINUX_NOTIFICATIONS_H_
#define DESKTOP_SERVICES_LINUX_NOTIFICATIONS_H_

#include <gio/gio.h>

#include <cstdint>
#include <functional>
#include <memory>
#include <optional>
#include <set>
#include <string>
#include <vector>

#include "../common/notification_gate.h"

namespace desktop_services {

enum class LinuxNotificationError { kNone, kUnsupported, kInvalidInput, kNotReady, kFailed };

struct LinuxNotificationSettings {
  bool available = false;
  bool sound = false;
  bool actions = false;
};

// The host supplies its desktop identity. Account/room policy and previews stay
// above this opaque API. All methods and callbacks run on the creating GLib
// main context. The caller retains no ownership of the supplied connection.
class LinuxNotifications {
 public:
  // The standard session bus defaults to 128 pending replies per connection.
  // Keep room for cleanup and other GTK services while bounding retained IDs.
  static constexpr std::size_t kPhysicalLimit = 64;
  // A title or body over kTextLimit UTF-8 bytes, such as a long room or display
  // name, is shortened at a character boundary with an ellipsis; one over
  // kInputLimit is invalid input.
  static constexpr std::size_t kTextLimit = 8192;
  static constexpr std::size_t kInputLimit = 1024 * 1024;
  using Done = std::function<void(LinuxNotificationError)>;
  using BoolReply = std::function<void(LinuxNotificationError, bool)>;
  using RevisionReply = std::function<void(LinuxNotificationError, std::uint64_t)>;
  using SettingsReply = std::function<void(LinuxNotificationError, LinuxNotificationSettings)>;
  using Focused = std::function<bool()>;
  using ActionsAvailable = std::function<void(bool new_action)>;

  LinuxNotifications(GDBusConnection* connection, std::string app_name,
                     std::string desktop_entry, Focused focused,
                     ActionsAvailable actions_available);
  ~LinuxNotifications();
  LinuxNotifications(const LinuxNotifications&) = delete;
  LinuxNotifications& operator=(const LinuxNotifications&) = delete;

  void Settings(SettingsReply reply);
  void Configure(bool enabled, bool sound, bool clear_delivered, RevisionReply reply);
  void ConfigureScope(std::string scope, bool enabled, bool sound,
                      bool clear_delivered, RevisionReply reply);
  void Bind(std::optional<std::string> scope, Done reply);
  void BindScopes(std::set<std::string> scopes, Done reply);
  void UpdateView(std::optional<std::string> scope, std::set<std::string> targets);
  void UpdateFocus();
  void Post(NotificationPost post, std::string title, std::string body,
            bool sound, std::uint64_t configuration, BoolReply reply);
  void MarkViewed(std::optional<std::string> scope, std::string target,
                  std::vector<std::string> markers, Done reply);
  void ClearTarget(std::optional<std::string> scope, std::string target, Done reply);
  void ClearScope(std::string scope, Done reply);
  void ClearAll(Done reply);
  std::vector<NotificationAction> TakeActions();
  // Native-only one-shot focus token for the most recent admitted click. The
  // GTK adapter consumes it immediately before presenting its host window.
  std::optional<std::string> TakeActivationToken();

  // Terminal. Pending Dart-facing callbacks settle once; late OS replies only
  // withdraw their own physical cards. There is no credential/metadata file.
  void Dispose();

 private:
  struct State;
  std::shared_ptr<State> state_;
};

}  // namespace desktop_services
#endif

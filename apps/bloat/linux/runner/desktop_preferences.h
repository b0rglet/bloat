#ifndef BLOAT_DESKTOP_PREFERENCES_H_
#define BLOAT_DESKTOP_PREFERENCES_H_

#include <array>
#include <string>

namespace bloat {

// Only notification toggles belong here. Credentials and account state must
// remain in OS credential storage and the app's encrypted workspace.
using NotificationPreferences = std::array<bool, 5>;
constexpr const char* kNotificationPreferenceNames[] = {
    "enabled", "previews", "sound", "badge", "mentionsOnly"};

class DesktopPreferences {
 public:
  explicit DesktopPreferences(std::string private_directory);
  NotificationPreferences Read() const;
  void Write(const NotificationPreferences& value) const;

 private:
  std::string directory_;
  std::string path_;
};

}  // namespace bloat

#endif  // BLOAT_DESKTOP_PREFERENCES_H_

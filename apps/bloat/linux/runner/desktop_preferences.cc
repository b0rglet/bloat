#include "desktop_preferences.h"

#include <glib.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

#include <cerrno>
#include <stdexcept>
#include <utility>

namespace bloat {
namespace {

class Descriptor {
 public:
  explicit Descriptor(int value) : value_(value) {}
  ~Descriptor() { if (value_ >= 0) close(value_); }
  int get() const { return value_; }
 private:
  int value_;
};

bool Private(const struct stat& value) {
  return value.st_uid == getuid() && (value.st_mode & 0077) == 0;
}

}  // namespace

DesktopPreferences::DesktopPreferences(std::string private_directory)
    : directory_(std::move(private_directory)),
      path_(directory_ + "/notifications.ini") {}

NotificationPreferences DesktopPreferences::Read() const {
  Descriptor directory(open(directory_.c_str(),
                            O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC));
  struct stat status {};
  if (directory.get() < 0 || fstat(directory.get(), &status) != 0 ||
      !S_ISDIR(status.st_mode) || !Private(status))
    throw std::runtime_error("Notification preferences directory is unavailable.");
  Descriptor file(openat(directory.get(), "notifications.ini",
                         O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK));
  if (file.get() < 0) {
    if (errno == ENOENT) return {false, false, true, true, false};
    throw std::runtime_error("Notification preferences are unavailable.");
  }
  if (fstat(file.get(), &status) != 0 || !S_ISREG(status.st_mode) ||
      !Private(status) || status.st_nlink != 1 || status.st_size > 4096)
    throw std::runtime_error("Notification preferences are not a private file.");
  std::string data;
  char buffer[1024];
  for (;;) {
    const auto count = read(file.get(), buffer, sizeof(buffer));
    if (count == 0) break;
    if (count < 0) {
      if (errno == EINTR) continue;
      throw std::runtime_error("Could not read notification preferences.");
    }
    data.append(buffer, count);
    if (data.size() > 4096)
      throw std::runtime_error("Notification preferences are too large.");
  }
  g_autoptr(GKeyFile) file_data = g_key_file_new();
  g_autoptr(GError) error = nullptr;
  if (!g_key_file_load_from_data(file_data, data.data(), data.size(),
                               G_KEY_FILE_NONE, &error))
    throw std::runtime_error("Notification preferences could not be decoded.");
  NotificationPreferences value;
  for (size_t i = 0; i < value.size(); ++i) {
    value[i] = g_key_file_get_boolean(file_data, "notifications",
                                     kNotificationPreferenceNames[i], &error);
    if (error)
      throw std::runtime_error("Notification preferences contain an invalid toggle.");
  }
  return value;
}

void DesktopPreferences::Write(const NotificationPreferences& value) const {
  // Refuse unsafe/corrupt existing state instead of silently replacing it.
  Read();
  g_autoptr(GKeyFile) file_data = g_key_file_new();
  for (size_t i = 0; i < value.size(); ++i)
    g_key_file_set_boolean(file_data, "notifications",
                           kNotificationPreferenceNames[i], value[i]);
  gsize length = 0;
  g_autofree gchar* data = g_key_file_to_data(file_data, &length, nullptr);
  g_autoptr(GError) error = nullptr;
  if (!g_file_set_contents_full(
          path_.c_str(), data, length,
          static_cast<GFileSetContentsFlags>(G_FILE_SET_CONTENTS_CONSISTENT |
                                             G_FILE_SET_CONTENTS_DURABLE),
          0600, &error))
    throw std::runtime_error("Could not save notification preferences.");
}

}  // namespace bloat

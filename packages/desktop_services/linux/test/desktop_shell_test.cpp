// Launcher badges on a private bus and notification settings lookup against
// private desktop entries. Nothing here reaches the user's desktop session.
#undef NDEBUG
#include <glib/gstdio.h>

#include <cassert>
#include <chrono>
#include <cstdio>
#include <functional>
#include <string>
#include <thread>
#include <tuple>
#include <vector>

#include "../desktop_shell.h"

using namespace desktop_services;

namespace {

void Until(const std::function<bool()>& condition) {
  const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(8);
  while (!condition() && std::chrono::steady_clock::now() < deadline) {
    while (g_main_context_iteration(nullptr, FALSE)) {}
    std::this_thread::sleep_for(std::chrono::milliseconds(1));
  }
  assert(condition());
}

using Update = std::tuple<std::string, std::int64_t, bool>;

struct Listener {
  explicit Listener(GDBusConnection* connection) : connection(connection) {
    subscription = g_dbus_connection_signal_subscribe(connection, nullptr,
        "com.canonical.Unity.LauncherEntry", "Update", nullptr, nullptr,
        G_DBUS_SIGNAL_FLAGS_NONE,
        [](GDBusConnection*, const char*, const char*, const char*, const char*,
           GVariant* parameters, gpointer data) {
          const char* uri = nullptr;
          g_autoptr(GVariant) properties = nullptr;
          g_variant_get(parameters, "(&s@a{sv})", &uri, &properties);
          gint64 count = -1;
          gboolean visible = FALSE;
          assert(g_variant_lookup(properties, "count", "x", &count));
          assert(g_variant_lookup(properties, "count-visible", "b", &visible));
          static_cast<Listener*>(data)->updates.emplace_back(uri, count, visible);
        },
        this, nullptr);
  }
  ~Listener() { g_dbus_connection_signal_unsubscribe(connection, subscription); }
  // A method round trip through the bus orders every earlier signal before it.
  void Flush(GDBusConnection* sender) {
    g_autoptr(GVariant) reply = g_dbus_connection_call_sync(sender, "org.freedesktop.DBus",
        "/org/freedesktop/DBus", "org.freedesktop.DBus", "GetId", nullptr, nullptr,
        G_DBUS_CALL_FLAGS_NONE, 5000, nullptr, nullptr);
    assert(reply != nullptr);
    g_autoptr(GVariant) own = g_dbus_connection_call_sync(connection, "org.freedesktop.DBus",
        "/org/freedesktop/DBus", "org.freedesktop.DBus", "GetId", nullptr, nullptr,
        G_DBUS_CALL_FLAGS_NONE, 5000, nullptr, nullptr);
    assert(own != nullptr);
    while (g_main_context_iteration(nullptr, FALSE)) {}
  }
  GDBusConnection* connection;
  guint subscription = 0;
  std::vector<Update> updates;
};

GDBusConnection* Connect(const char* address) {
  g_autoptr(GError) error = nullptr;
  auto* connection = g_dbus_connection_new_for_address_sync(address,
      static_cast<GDBusConnectionFlags>(G_DBUS_CONNECTION_FLAGS_AUTHENTICATION_CLIENT |
                                        G_DBUS_CONNECTION_FLAGS_MESSAGE_BUS_CONNECTION),
      nullptr, nullptr, &error);
  assert(connection != nullptr && error == nullptr);
  return connection;
}

void TestLauncherBadge() {
  g_autoptr(GTestDBus) bus = g_test_dbus_new(G_TEST_DBUS_NONE);
  g_test_dbus_up(bus);
  {
    g_autoptr(GDBusConnection) sender = Connect(g_test_dbus_get_bus_address(bus));
    g_autoptr(GDBusConnection) dock = Connect(g_test_dbus_get_bus_address(bus));
    Listener listener(dock);
    const std::string uri = "application://dev.slopbot.Test.desktop";
    {
      LinuxLauncherBadge badge(sender, "dev.slopbot.Test.desktop");
      assert(badge.Set(0));  // Already hidden: nothing to send.
      assert(badge.Set(3));
      assert(badge.Set(3));  // Unchanged.
      assert(badge.Set(-2));  // Clamped to hidden.
      assert(badge.Set(7));
      listener.Flush(sender);
      assert((listener.updates == std::vector<Update>{
          {uri, 3, true}, {uri, 0, false}, {uri, 7, true}}));
    }
    // Destruction hides a visible count instead of leaving it to the dock.
    listener.Flush(sender);
    assert(listener.updates.size() == 4);
    assert(listener.updates.back() == Update(uri, 0, false));
    {
      LinuxLauncherBadge hidden(sender, "dev.slopbot.Test.desktop");
    }
    listener.Flush(sender);
    assert(listener.updates.size() == 4);
    // A closed connection reports failure and keeps the previous count.
    LinuxLauncherBadge closed(sender, "dev.slopbot.Test.desktop");
    assert(g_dbus_connection_close_sync(sender, nullptr, nullptr));
    assert(!closed.Set(1));
  }
  g_test_dbus_down(bus);
}

void TestSettingsEntries() {
  using Entries = std::vector<std::string>;
  assert(NotificationSettingsEntries(nullptr).empty());
  assert(NotificationSettingsEntries("").empty());
  assert(NotificationSettingsEntries("sway").empty());
  assert((NotificationSettingsEntries("ubuntu:GNOME") == Entries{"gnome-notifications-panel.desktop"}));
  assert((NotificationSettingsEntries("Unity:GNOME") == Entries{"gnome-notifications-panel.desktop"}));
  assert((NotificationSettingsEntries("kde") == Entries{"kcm_notifications.desktop"}));
  assert((NotificationSettingsEntries("Budgie:GNOME") ==
          Entries{"budgie-notifications-panel.desktop", "gnome-notifications-panel.desktop"}));
  assert((NotificationSettingsEntries("X-Cinnamon") == Entries{"cinnamon-settings-notifications.desktop"}));
}

void WriteEntry(const std::string& directory, const char* name, const std::string& exec) {
  const auto path = directory + "/" + name;
  const auto contents = "[Desktop Entry]\nType=Application\nName=Settings fixture\nExec=" + exec + "\n";
  assert(g_file_set_contents(path.c_str(), contents.c_str(), -1, nullptr));
}

void TestOpenSettings(const std::string& root) {
  const auto applications = root + "/data/applications";
  const auto marker = root + "/opened";
  assert(g_mkdir_with_parents(applications.c_str(), 0700) == 0);
  assert(g_mkdir_with_parents((root + "/system").c_str(), 0700) == 0);
  WriteEntry(applications, "gnome-notifications-panel.desktop", "touch " + marker);
  WriteEntry(applications, "kcm_notifications.desktop", root + "/missing-settings-binary");
  g_setenv("XDG_CURRENT_DESKTOP", "ubuntu:GNOME", TRUE);
  assert(OpenNotificationSettings(nullptr) == SettingsLaunch::kOpened);
  Until([&] { return g_file_test(marker.c_str(), G_FILE_TEST_EXISTS); });
  // GIO ignores an entry whose program is not installed.
  g_setenv("XDG_CURRENT_DESKTOP", "KDE", TRUE);
  assert(OpenNotificationSettings(nullptr) == SettingsLaunch::kUnavailable);
  g_setenv("XDG_CURRENT_DESKTOP", "XFCE", TRUE);
  assert(OpenNotificationSettings(nullptr) == SettingsLaunch::kUnavailable);
  g_setenv("XDG_CURRENT_DESKTOP", "sway", TRUE);
  assert(OpenNotificationSettings(nullptr) == SettingsLaunch::kUnavailable);
}

}  // namespace

int main() {
  setvbuf(stdout, nullptr, _IONBF, 0);
  g_autoptr(GError) error = nullptr;
  g_autofree char* root = g_dir_make_tmp("desktop-shell-test-XXXXXX", &error);
  assert(root != nullptr);
  // Desktop entries come only from this private directory. Set before GIO
  // builds its desktop file index.
  g_setenv("XDG_DATA_HOME", (std::string(root) + "/data").c_str(), TRUE);
  g_setenv("XDG_DATA_DIRS", (std::string(root) + "/system").c_str(), TRUE);
  std::puts("Launcher badges");
  TestLauncherBadge();
  std::puts("Notification settings entries");
  TestSettingsEntries();
  std::puts("Notification settings launch");
  TestOpenSettings(root);
  const std::string base(root);
  for (const auto* path : {"/opened", "/data/applications/gnome-notifications-panel.desktop",
                           "/data/applications/kcm_notifications.desktop", "/data/applications",
                           "/data", "/system", ""})
    assert(g_remove((base + path).c_str()) == 0);
  std::puts("Linux desktop shell tests passed");
}

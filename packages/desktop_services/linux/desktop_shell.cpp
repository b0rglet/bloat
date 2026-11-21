#include "desktop_shell.h"

#include <gio/gdesktopappinfo.h>

#include <algorithm>
#include <utility>

namespace desktop_services {
namespace {

constexpr char kLauncherPath[] = "/dev/slopbot/desktop_services/LauncherEntry";
constexpr char kLauncherInterface[] = "com.canonical.Unity.LauncherEntry";

struct DesktopSettings {
  const char* desktop;
  const char* entry;
};

// Desktop names as registered for XDG_CURRENT_DESKTOP.
constexpr DesktopSettings kNotificationSettings[] = {
    {"GNOME", "gnome-notifications-panel.desktop"},
    {"Unity", "gnome-notifications-panel.desktop"},
    {"Budgie", "budgie-notifications-panel.desktop"},
    {"KDE", "kcm_notifications.desktop"},
    {"XFCE", "xfce4-notifyd-config.desktop"},
    {"X-Cinnamon", "cinnamon-settings-notifications.desktop"},
    {"MATE", "mate-notification-properties.desktop"},
    {"LXQt", "lxqt-config-notificationd.desktop"},
};

}  // namespace

LinuxLauncherBadge::LinuxLauncherBadge(GDBusConnection* connection, std::string desktop_id)
    : connection_(G_DBUS_CONNECTION(g_object_ref(connection))),
      uri_("application://" + std::move(desktop_id)) {}

LinuxLauncherBadge::~LinuxLauncherBadge() {
  Set(0);
  g_object_unref(connection_);
}

bool LinuxLauncherBadge::Set(std::int64_t count) {
  count = std::max<std::int64_t>(count, 0);
  if (count == count_) return true;
  GVariantBuilder properties;
  g_variant_builder_init(&properties, G_VARIANT_TYPE("a{sv}"));
  g_variant_builder_add(&properties, "{sv}", "count", g_variant_new_int64(count));
  g_variant_builder_add(&properties, "{sv}", "count-visible", g_variant_new_boolean(count > 0));
  if (!g_dbus_connection_emit_signal(connection_, nullptr, kLauncherPath, kLauncherInterface,
          "Update", g_variant_new("(sa{sv})", uri_.c_str(), &properties), nullptr)) {
    return false;
  }
  count_ = count;
  return true;
}

std::vector<std::string> NotificationSettingsEntries(const char* current_desktop) {
  std::vector<std::string> entries;
  if (current_desktop == nullptr) return entries;
  g_auto(GStrv) desktops = g_strsplit(current_desktop, ":", -1);
  for (auto* desktop = desktops; *desktop != nullptr; ++desktop) {
    for (const auto& settings : kNotificationSettings) {
      if (g_ascii_strcasecmp(*desktop, settings.desktop) != 0) continue;
      if (std::find(entries.begin(), entries.end(), settings.entry) == entries.end())
        entries.emplace_back(settings.entry);
    }
  }
  return entries;
}

SettingsLaunch OpenNotificationSettings(GAppLaunchContext* context) {
  for (const auto& entry : NotificationSettingsEntries(g_getenv("XDG_CURRENT_DESKTOP"))) {
    g_autoptr(GDesktopAppInfo) info = g_desktop_app_info_new(entry.c_str());
    if (info == nullptr) continue;
    return g_app_info_launch(G_APP_INFO(info), nullptr, context, nullptr)
               ? SettingsLaunch::kOpened
               : SettingsLaunch::kFailed;
  }
  return SettingsLaunch::kUnavailable;
}

}  // namespace desktop_services

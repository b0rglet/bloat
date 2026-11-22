// A freedesktop notification server for tests, started by D-Bus activation on
// a private bus. Each Notify and CloseNotification call is appended to the
// record file as one JSON object per line; a test reads it to see exactly what
// the client sent. dev.slopbot.NotificationFixture.Invoke(id, action) emits
// ActionInvoked for a card, as a click would. The process exits when its bus
// closes or after an hour.
//
//   notification_daemon_fixture --record FILE
#include <gio/gio.h>
#include <unistd.h>

#include <cstdio>
#include <cstring>
#include <string>

namespace {

constexpr char kName[] = "org.freedesktop.Notifications";
constexpr char kPath[] = "/org/freedesktop/Notifications";
constexpr char kXml[] = R"(<node>
 <interface name="org.freedesktop.Notifications">
  <method name="GetCapabilities"><arg type="as" direction="out"/></method>
  <method name="GetServerInformation"><arg type="s" direction="out"/><arg type="s" direction="out"/>
   <arg type="s" direction="out"/><arg type="s" direction="out"/></method>
  <method name="Notify"><arg type="s" direction="in"/><arg type="u" direction="in"/>
   <arg type="s" direction="in"/><arg type="s" direction="in"/><arg type="s" direction="in"/>
   <arg type="as" direction="in"/><arg type="a{sv}" direction="in"/><arg type="i" direction="in"/>
   <arg type="u" direction="out"/></method>
  <method name="CloseNotification"><arg type="u" direction="in"/></method>
  <signal name="NotificationClosed"><arg type="u"/><arg type="u"/></signal>
  <signal name="ActionInvoked"><arg type="u"/><arg type="s"/></signal>
 </interface>
 <interface name="dev.slopbot.NotificationFixture">
  <method name="Invoke"><arg type="u" direction="in"/><arg type="s" direction="in"/></method>
 </interface>
</node>)";

std::string record;
guint32 next_id = 1;
GMainLoop* loop = nullptr;

std::string Json(const char* value) {
  std::string out = "\"";
  for (const char* c = value; *c; ++c) {
    switch (*c) {
      case '"': out += "\\\""; break;
      case '\\': out += "\\\\"; break;
      case '\n': out += "\\n"; break;
      default:
        if (static_cast<unsigned char>(*c) < 0x20) {
          char escaped[8];
          std::snprintf(escaped, sizeof escaped, "\\u%04x", *c);
          out += escaped;
        } else {
          out += *c;
        }
    }
  }
  return out + "\"";
}

void Append(const std::string& line) {
  FILE* file = std::fopen(record.c_str(), "a");
  if (file == nullptr) return;
  std::fprintf(file, "%s\n", line.c_str());
  std::fclose(file);
}

void Call(GDBusConnection* connection, const gchar*, const gchar*, const gchar* interface,
          const gchar* method, GVariant* parameters, GDBusMethodInvocation* invocation, gpointer) {
  if (g_str_equal(interface, "dev.slopbot.NotificationFixture")) {
    guint32 id;
    const gchar* action;
    g_variant_get(parameters, "(u&s)", &id, &action);
    g_dbus_connection_emit_signal(connection, nullptr, kPath, kName, "ActionInvoked",
                                  g_variant_new("(us)", id, action), nullptr);
    g_dbus_method_invocation_return_value(invocation, nullptr);
  } else if (g_str_equal(method, "GetCapabilities")) {
    const gchar* items[] = {"actions", "body", "body-markup", "sound", nullptr};
    g_dbus_method_invocation_return_value(invocation, g_variant_new("(^as)", items));
  } else if (g_str_equal(method, "GetServerInformation")) {
    g_dbus_method_invocation_return_value(
        invocation, g_variant_new("(ssss)", "Notification fixture", "Bloat", "1", "1.2"));
  } else if (g_str_equal(method, "Notify")) {
    const gchar *app, *icon, *title, *body;
    guint32 replaces;
    gint32 timeout;
    GVariant *actions, *hints;
    g_variant_get(parameters, "(&su&s&s&s@as@a{sv}i)", &app, &replaces, &icon, &title, &body,
                  &actions, &hints, &timeout);
    const gchar* sound = nullptr;
    const gchar* entry = "";
    gboolean suppress = false, transient = false;
    g_variant_lookup(hints, "sound-name", "&s", &sound);
    g_variant_lookup(hints, "desktop-entry", "&s", &entry);
    g_variant_lookup(hints, "suppress-sound", "b", &suppress);
    g_variant_lookup(hints, "transient", "b", &transient);
    std::string names;
    GVariantIter iterator;
    const gchar* name;
    g_variant_iter_init(&iterator, actions);
    while (g_variant_iter_next(&iterator, "&s", &name)) names += (names.empty() ? "" : ",") + Json(name);
    const auto id = next_id++;
    Append("{\"notify\":" + std::to_string(id) + ",\"pid\":" + std::to_string(getpid()) +
           ",\"app\":" + Json(app) + ",\"replaces\":" + std::to_string(replaces) +
           ",\"title\":" + Json(title) + ",\"body\":" + Json(body) +
           ",\"actions\":[" + names + "],\"desktop_entry\":" + Json(entry) +
           ",\"sound_name\":" + (sound ? Json(sound) : "null") +
           ",\"suppress_sound\":" + (suppress ? "true" : "false") +
           ",\"transient\":" + (transient ? "true" : "false") + "}");
    g_variant_unref(actions);
    g_variant_unref(hints);
    g_dbus_method_invocation_return_value(invocation, g_variant_new("(u)", id));
  } else if (g_str_equal(method, "CloseNotification")) {
    guint32 id;
    g_variant_get(parameters, "(u)", &id);
    Append("{\"close\":" + std::to_string(id) + ",\"pid\":" + std::to_string(getpid()) + "}");
    g_dbus_connection_emit_signal(connection, nullptr, kPath, kName, "NotificationClosed",
                                  g_variant_new("(uu)", id, 3u), nullptr);
    g_dbus_method_invocation_return_value(invocation, nullptr);
  } else {
    g_dbus_method_invocation_return_dbus_error(invocation, "org.freedesktop.DBus.Error.UnknownMethod",
                                               "Unknown method.");
  }
}

}  // namespace

int main(int argc, char** argv) {
  if ((argc != 3 && !(argc == 5 && std::strcmp(argv[3], "--fail-once") == 0)) ||
      std::strcmp(argv[1], "--record") != 0) {
    std::fputs("Usage: notification_daemon_fixture --record FILE [--fail-once MARKER]\n", stderr);
    return 2;
  }
  if (argc == 5 && unlink(argv[4]) == 0) return 1;
  record = argv[2];
  const char* address = g_getenv("DBUS_STARTER_ADDRESS");
  if (address == nullptr) address = g_getenv("DBUS_SESSION_BUS_ADDRESS");
  if (address == nullptr) return 2;
  g_autoptr(GError) error = nullptr;
  GDBusConnection* connection = g_dbus_connection_new_for_address_sync(
      address,
      static_cast<GDBusConnectionFlags>(G_DBUS_CONNECTION_FLAGS_AUTHENTICATION_CLIENT |
                                       G_DBUS_CONNECTION_FLAGS_MESSAGE_BUS_CONNECTION),
      nullptr, nullptr, &error);
  if (connection == nullptr) return 3;
  GDBusNodeInfo* introspection = g_dbus_node_info_new_for_xml(kXml, &error);
  static const GDBusInterfaceVTable vtable = {Call, nullptr, nullptr, {nullptr}};
  for (int i = 0; introspection->interfaces[i] != nullptr; ++i) {
    if (g_dbus_connection_register_object(connection, kPath, introspection->interfaces[i], &vtable,
                                          nullptr, nullptr, &error) == 0)
      return 3;
  }
  g_autoptr(GVariant) owned = g_dbus_connection_call_sync(
      connection, "org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus",
      "RequestName", g_variant_new("(su)", kName, 4u /* DO_NOT_QUEUE */), G_VARIANT_TYPE("(u)"),
      G_DBUS_CALL_FLAGS_NONE, 5000, nullptr, &error);
  guint32 result = 0;
  if (owned) g_variant_get(owned, "(u)", &result);
  if (result != 1) return 4;
  loop = g_main_loop_new(nullptr, false);
  g_signal_connect(connection, "closed", G_CALLBACK(+[](GDBusConnection*, gboolean, GError*, gpointer) {
    g_main_loop_quit(loop);
  }), nullptr);
  g_timeout_add_seconds(3600, [](gpointer) -> gboolean {
    g_main_loop_quit(loop);
    return G_SOURCE_REMOVE;
  }, nullptr);
  g_main_loop_run(loop);
  return 0;
}

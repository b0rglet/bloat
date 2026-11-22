#include "../notifications.h"

#include <glib/gstdio.h>
#include <signal.h>

#include <algorithm>
#include <cstdlib>
#include <functional>
#include <iostream>
#include <map>
#include <memory>
#include <stdexcept>
#include <string>
#include <utility>
#include <vector>

using desktop_services::LinuxNotificationError;
using desktop_services::LinuxNotificationSettings;
using desktop_services::LinuxNotifications;
using desktop_services::NotificationPost;

namespace {
#define CHECK(condition) do { if (!(condition)) throw std::runtime_error(std::string("Check failed at line ") + std::to_string(__LINE__) + ": " #condition); } while (false)

void Until(const std::function<bool()>& ready, int milliseconds = 5000) {
  const auto deadline = g_get_monotonic_time() + milliseconds * 1000LL;
  while (!ready()) {
    while (g_main_context_iteration(nullptr, false)) {}
    if (g_get_monotonic_time() >= deadline) throw std::runtime_error("GLib fixture timed out");
    g_usleep(1000);
  }
}

void Drain(int milliseconds = 40) {
  const auto deadline = g_get_monotonic_time() + milliseconds * 1000LL;
  Until([&] { return g_get_monotonic_time() >= deadline; }, milliseconds + 1000);
}

GDBusConnection* Connect(const char* address) {
  g_autoptr(GError) error = nullptr;
  auto* connection = g_dbus_connection_new_for_address_sync(address,
      static_cast<GDBusConnectionFlags>(G_DBUS_CONNECTION_FLAGS_AUTHENTICATION_CLIENT |
                                       G_DBUS_CONNECTION_FLAGS_MESSAGE_BUS_CONNECTION),
      nullptr, nullptr, &error);
  CHECK(connection != nullptr);
  g_dbus_connection_set_exit_on_close(connection, false);
  return connection;
}

const char* kXml = R"(<node><interface name="org.freedesktop.Notifications">
 <method name="GetCapabilities"><arg type="as" direction="out"/></method>
 <method name="Notify"><arg type="s" direction="in"/><arg type="u" direction="in"/>
 <arg type="s" direction="in"/><arg type="s" direction="in"/><arg type="s" direction="in"/>
 <arg type="as" direction="in"/><arg type="a{sv}" direction="in"/><arg type="i" direction="in"/>
 <arg type="u" direction="out"/></method>
 <method name="CloseNotification"><arg type="u" direction="in"/></method>
 <signal name="NotificationClosed"><arg type="u"/><arg type="u"/></signal>
 <signal name="ActionInvoked"><arg type="u"/><arg type="s"/></signal>
 <signal name="ActivationToken"><arg type="u"/><arg type="s"/></signal>
</interface></node>)";

struct Card {
  guint32 id;
  std::string title, body, desktop_entry;
  bool suppress_sound;
};

class Daemon {
 public:
  explicit Daemon(const char* address) : address_(address) { Start(); }
  ~Daemon() { Stop(); }
  bool hold_notify = false;
  bool hold_close = false;
  bool markup = true;
  bool sound = true;
  bool actions = true;
  bool fail_notify = false;
  bool fail_close = false;
  std::vector<Card> posts;
  std::map<guint32, Card> visible;
  std::vector<guint32> closed;
  std::vector<guint32> close_calls;
  std::vector<std::pair<guint32, GDBusMethodInvocation*>> pending_notify;
  std::vector<GDBusMethodInvocation*> pending_close;

  void Reply(std::size_t index = 0) {
    CHECK(index < pending_notify.size());
    const auto item = pending_notify[index];
    pending_notify.erase(pending_notify.begin() + static_cast<std::ptrdiff_t>(index));
    g_dbus_method_invocation_return_value(item.second, g_variant_new("(u)", item.first));
    g_object_unref(item.second);
  }
  void ReplyCloses() {
    for (auto* invocation : pending_close) {
      g_dbus_method_invocation_return_value(invocation, g_variant_new("()"));
      g_object_unref(invocation);
    }
    pending_close.clear();
  }
  void Activate(guint32 id, const char* action = "default", GDBusConnection* sender = nullptr) {
    g_autoptr(GError) error = nullptr;
    CHECK(g_dbus_connection_emit_signal(sender ? sender : connection_, nullptr,
        "/org/freedesktop/Notifications", "org.freedesktop.Notifications", "ActionInvoked",
        g_variant_new("(us)", id, action), &error));
  }
  void Token(guint32 id, const std::string& token, GDBusConnection* sender = nullptr) {
    g_autoptr(GError) error = nullptr;
    CHECK(g_dbus_connection_emit_signal(sender ? sender : connection_, nullptr,
        "/org/freedesktop/Notifications", "org.freedesktop.Notifications", "ActivationToken",
        g_variant_new("(us)", id, token.c_str()), &error));
  }
  void Dismiss(guint32 id) {
    visible.erase(id);
    CHECK(g_dbus_connection_emit_signal(connection_, nullptr,
        "/org/freedesktop/Notifications", "org.freedesktop.Notifications", "NotificationClosed",
        g_variant_new("(uu)", id, 2u), nullptr));
  }
  void Restart() { Stop(); Start(); }
  void Disconnect() { Stop(); }
  void ReleaseName() {
    g_autoptr(GVariant) reply = g_dbus_connection_call_sync(connection_, "org.freedesktop.DBus",
        "/org/freedesktop/DBus", "org.freedesktop.DBus", "ReleaseName",
        g_variant_new("(s)", "org.freedesktop.Notifications"), G_VARIANT_TYPE("(u)"),
        G_DBUS_CALL_FLAGS_NONE, 2000, nullptr, nullptr);
    CHECK(reply != nullptr);
    guint32 result;
    g_variant_get(reply, "(u)", &result);
    CHECK(result == 1);
  }
  void AcquireName() {
    g_autoptr(GVariant) reply = g_dbus_connection_call_sync(connection_, "org.freedesktop.DBus",
        "/org/freedesktop/DBus", "org.freedesktop.DBus", "RequestName",
        g_variant_new("(su)", "org.freedesktop.Notifications", 0u), G_VARIANT_TYPE("(u)"),
        G_DBUS_CALL_FLAGS_NONE, 2000, nullptr, nullptr);
    CHECK(reply != nullptr);
    guint32 result;
    g_variant_get(reply, "(u)", &result);
    CHECK(result == 1);
  }

 private:
  std::string address_;
  GDBusConnection* connection_ = nullptr;
  GDBusNodeInfo* introspection_ = nullptr;
  guint registration_ = 0;
  guint32 next_id_ = 1;

  void Start() {
    connection_ = Connect(address_.c_str());
    g_autoptr(GError) error = nullptr;
    introspection_ = g_dbus_node_info_new_for_xml(kXml, &error);
    CHECK(introspection_ != nullptr);
    static const GDBusInterfaceVTable vtable = {Call, nullptr, nullptr, {nullptr}};
    registration_ = g_dbus_connection_register_object(connection_, "/org/freedesktop/Notifications",
        introspection_->interfaces[0], &vtable, this, nullptr, &error);
    CHECK(registration_ != 0);
    AcquireName();
  }
  void Stop() {
    if (!connection_) return;
    for (const auto& [_, invocation] : pending_notify) {
      g_dbus_method_invocation_return_dbus_error(invocation, "org.freedesktop.Notifications.Failed", "Fixture stopped.");
      g_object_unref(invocation);
    }
    pending_notify.clear();
    ReplyCloses();
    visible.clear();
    g_dbus_connection_unregister_object(connection_, registration_);
    g_dbus_node_info_unref(introspection_);
    g_dbus_connection_close_sync(connection_, nullptr, nullptr);
    g_object_unref(connection_);
    connection_ = nullptr;
  }
  static void Call(GDBusConnection*, const gchar*, const gchar*, const gchar*, const gchar* method,
                   GVariant* parameters, GDBusMethodInvocation* invocation, gpointer data) {
    auto* self = static_cast<Daemon*>(data);
    if (g_str_equal(method, "GetCapabilities")) {
      GVariantBuilder builder;
      g_variant_builder_init(&builder, G_VARIANT_TYPE("as"));
      if (self->actions) g_variant_builder_add(&builder, "s", "actions");
      if (self->sound) g_variant_builder_add(&builder, "s", "sound");
      if (self->markup) g_variant_builder_add(&builder, "s", "body-markup");
      g_dbus_method_invocation_return_value(invocation, g_variant_new("(@as)", g_variant_builder_end(&builder)));
    } else if (g_str_equal(method, "Notify")) {
      if (self->fail_notify) {
        g_dbus_method_invocation_return_dbus_error(invocation, "org.freedesktop.Notifications.Failed", "Fixture delivery failure.");
        return;
      }
      const gchar *app, *icon, *title, *body;
      guint32 replaces;
      gint32 timeout;
      GVariant *actions, *hints;
      g_variant_get(parameters, "(&su&s&s&s@as@a{sv}i)", &app, &replaces, &icon, &title, &body,
                    &actions, &hints, &timeout);
      CHECK(replaces == 0);
      CHECK(std::string(app) == "Synthetic desktop app");
      CHECK(std::string(icon) == "org.example.DesktopFixture");
      const gchar* desktop_entry = nullptr;
      gboolean suppress_sound = false, transient = false;
      const gchar* sound_name = nullptr;
      CHECK(g_variant_lookup(hints, "desktop-entry", "&s", &desktop_entry));
      CHECK(g_variant_lookup(hints, "suppress-sound", "b", &suppress_sound));
      // A sound that is not suppressed is named, as GNOME Shell requires.
      const bool named = g_variant_lookup(hints, "sound-name", "&s", &sound_name);
      CHECK(named == !suppress_sound);
      CHECK(!named || std::string(sound_name) == "message-new-instant");
      CHECK(g_variant_lookup(hints, "transient", "b", &transient) && transient);
      Card value{self->next_id_++, title, body, desktop_entry, suppress_sound != false};
      self->posts.push_back(value);
      self->visible[value.id] = value;
      g_variant_unref(actions);
      g_variant_unref(hints);
      if (self->hold_notify) self->pending_notify.emplace_back(value.id, G_DBUS_METHOD_INVOCATION(g_object_ref(invocation)));
      else g_dbus_method_invocation_return_value(invocation, g_variant_new("(u)", value.id));
    } else if (g_str_equal(method, "CloseNotification")) {
      guint32 id;
      g_variant_get(parameters, "(u)", &id);
      self->close_calls.push_back(id);
      if (self->fail_close) {
        g_dbus_method_invocation_return_dbus_error(invocation, "org.freedesktop.Notifications.Failed", "Fixture withdrawal failure.");
        return;
      }
      self->visible.erase(id);
      self->closed.push_back(id);
      g_dbus_connection_emit_signal(self->connection_, nullptr, "/org/freedesktop/Notifications",
          "org.freedesktop.Notifications", "NotificationClosed", g_variant_new("(uu)", id, 3u), nullptr);
      if (self->hold_close) self->pending_close.push_back(G_DBUS_METHOD_INVOCATION(g_object_ref(invocation)));
      else g_dbus_method_invocation_return_value(invocation, g_variant_new("()"));
    }
  }
};

NotificationPost Post(const std::string& marker, const std::string& scope = "account-a",
                      const std::string& identifier = "card", const std::string& target = "room",
                      const std::string& visibility = "conversation") {
  return {identifier, scope, target, marker, visibility};
}

void Run(const char* address) {
  Daemon daemon(address);
  g_autoptr(GDBusConnection) client = Connect(address);
  bool focused = false;
  int new_actions = 0;
  LinuxNotifications notifications(client, "Synthetic desktop app", "org.example.DesktopFixture",
      [&] { return focused; }, [&](bool is_new) { if (is_new) ++new_actions; });
  bool settings_done = false;
  notifications.Settings([&](auto error, LinuxNotificationSettings settings) {
    CHECK(error == LinuxNotificationError::kNone && settings.available && settings.actions && settings.sound);
    settings_done = true;
  });
  Until([&] { return settings_done; });
  bool bound = false;
  notifications.BindScopes({"account-a", "account-b"}, [&](auto error) {
    CHECK(error == LinuxNotificationError::kNone); bound = true;
  });
  Until([&] { return bound; });
  std::uint64_t configuration = 0;
  notifications.Configure(true, true, false, [&](auto error, auto revision) {
    CHECK(error == LinuxNotificationError::kNone); configuration = revision;
  });
  CHECK(configuration != 0);

  auto post = [&](NotificationPost value, std::uint64_t revision, bool expected = true) {
    bool done = false;
    notifications.Post(std::move(value), "Fixture <title>", "<b>literal & body</b>", true, revision,
        [&](auto error, bool accepted) {
          CHECK(error == LinuxNotificationError::kNone && accepted == expected);
          done = true;
        });
    Until([&] { return done; });
  };

  post(Post("first"), configuration);
  CHECK(daemon.posts.back().title == "Fixture <title>");
  CHECK(daemon.posts.back().body == "&lt;b&gt;literal &amp; body&lt;/b&gt;");
  CHECK(!daemon.posts.back().suppress_sound);
  const auto first = daemon.posts.back().id;
  post(Post("first"), configuration, false);
  CHECK(daemon.posts.size() == 1);
  daemon.Token(first, "synthetic-activation");
  daemon.Activate(first);
  Until([&] { return new_actions == 1; });
  const auto actions = notifications.TakeActions();
  CHECK(actions.size() == 1 && actions.front().scope == "account-a" && actions.front().marker == "first");
  CHECK(notifications.TakeActivationToken() == "synthetic-activation");
  CHECK(!notifications.TakeActivationToken());
  daemon.Token(first, "replayed-activation");
  daemon.Activate(first);
  Drain();
  CHECK(new_actions == 1 && notifications.TakeActions().empty() && !notifications.TakeActivationToken());
  g_autoptr(GDBusConnection) attacker = Connect(address);
  daemon.Activate(first, "default", attacker);
  Drain();
  CHECK(new_actions == 1);

  // Permanent focused visibility suppression, including a later loss of focus.
  focused = true;
  notifications.UpdateView("account-a", {"conversation"});
  post(Post("seen-on-screen"), configuration, false);
  focused = false;
  notifications.UpdateFocus();
  post(Post("seen-on-screen"), configuration, false);
  CHECK(daemon.posts.size() == 1);

  // A failed older asynchronous delivery may not close a newer replacement.
  daemon.hold_notify = true;
  bool older_done = false, newer_done = false;
  notifications.Post(Post("older"), "Older", "Older body", false, configuration,
      [&](auto error, bool accepted) { CHECK(error == LinuxNotificationError::kNone && !accepted); older_done = true; });
  notifications.Post(Post("newer"), "Newer", "Newer body", false, configuration,
      [&](auto error, bool accepted) { CHECK(error == LinuxNotificationError::kNone && accepted); newer_done = true; });
  Until([&] { return daemon.pending_notify.size() == 2; });
  const auto older_id = daemon.pending_notify[0].first;
  const auto newer_id = daemon.pending_notify[1].first;
  daemon.Reply(1);
  Until([&] { return newer_done; });
  daemon.Reply(0);
  Until([&] { return older_done; });
  CHECK(daemon.visible.count(newer_id) == 1 && daemon.visible.count(older_id) == 0);
  CHECK(daemon.visible.count(first) == 0);

  // Privacy cleanup waits for in-flight Notify and its exact Close reply.
  bool private_done = false, clear_done = false;
  notifications.Post(Post("private", "account-a", "private-card"), "Private", "Preview", true, configuration,
      [&](auto error, bool accepted) { CHECK(error == LinuxNotificationError::kNone && !accepted); private_done = true; });
  Until([&] { return daemon.pending_notify.size() == 1; });
  const auto private_id = daemon.pending_notify.front().first;
  daemon.hold_close = true;
  notifications.Configure(true, false, true, [&](auto error, auto revision) {
    CHECK(error == LinuxNotificationError::kNone); configuration = revision; clear_done = true;
  });
  Drain();
  CHECK(!private_done && !clear_done);
  daemon.Reply();
  Until([&] { return daemon.pending_close.size() >= 2; });
  CHECK(!clear_done && daemon.visible.count(private_id) == 0);
  daemon.hold_close = false;
  daemon.ReplyCloses();
  Until([&] { return private_done && clear_done; });
  CHECK(daemon.visible.empty());
  daemon.hold_notify = false;

  // Per-account settings do not invalidate another owner's request.
  std::uint64_t account_revision = 0;
  notifications.ConfigureScope("account-a", true, true, false, [&](auto error, auto revision) {
    CHECK(error == LinuxNotificationError::kNone); account_revision = revision;
  });
  post(Post("scope-a", "account-a", "a-card"), account_revision);
  CHECK(daemon.posts.back().suppress_sound);  // Global sound remains off.
  post(Post("scope-b", "account-b", "b-card"), configuration);
  const auto b_card = daemon.posts.back().id;
  daemon.Token(b_card, "forged-activation", attacker);
  daemon.Activate(b_card);
  Until([&] { return new_actions == 2; });
  CHECK(notifications.TakeActions().size() == 1 && !notifications.TakeActivationToken());
  bool read_done = false;
  notifications.MarkViewed("account-a", "room", {"scope-a"}, [&](auto error) {
    CHECK(error == LinuxNotificationError::kNone); read_done = true;
  });
  Until([&] { return read_done; });
  CHECK(daemon.visible.size() == 1 && daemon.visible.count(b_card));
  post(Post("scope-a", "account-a", "a-card"), account_revision, false);

  // Read tracking invalidates delayed delivery permanently.
  daemon.hold_notify = true;
  bool viewed_post_done = false, viewed_clear_done = false;
  notifications.Post(Post("read-pending", "account-a", "read-card"), "Title", "Body", false, account_revision,
      [&](auto error, bool accepted) { CHECK(error == LinuxNotificationError::kNone && !accepted); viewed_post_done = true; });
  Until([&] { return daemon.pending_notify.size() == 1; });
  notifications.MarkViewed("account-a", "room", {"read-pending"}, [&](auto error) {
    CHECK(error == LinuxNotificationError::kNone); viewed_clear_done = true;
  });
  CHECK(!viewed_clear_done);
  daemon.Reply();
  Until([&] { return viewed_post_done && viewed_clear_done; });
  CHECK(daemon.visible.size() == 1 && daemon.visible.count(b_card));
  daemon.hold_notify = false;

  // Unregistering an account clears cards and rejects late activations.
  bool unbound = false;
  notifications.BindScopes({"account-a"}, [&](auto error) { CHECK(error == LinuxNotificationError::kNone); unbound = true; });
  Until([&] { return unbound; });
  CHECK(daemon.visible.empty());
  daemon.Activate(b_card);
  Drain();
  CHECK(notifications.TakeActions().empty());

  // Changing the daemon owner invalidates physical IDs/capability cache.
  daemon.markup = false;
  daemon.sound = false;
  daemon.Restart();
  Drain();
  settings_done = false;
  notifications.Settings([&](auto error, LinuxNotificationSettings settings) {
    CHECK(error == LinuxNotificationError::kNone && settings.available && !settings.sound);
    settings_done = true;
  });
  Until([&] { return settings_done; });
  post(Post("after-restart", "account-a", "restart-card"), account_revision);
  CHECK(daemon.posts.back().body == "<b>literal & body</b>");

  // Input bounds fail before sending any message, without consuming the marker.
  bool invalid_done = false;
  auto invalid = Post("invalid", "account-a", "invalid-card");
  invalid.target = std::string(4097, 'a');
  notifications.Post(invalid, "Title", "Body", false, account_revision, [&](auto error, bool accepted) {
    CHECK(error == LinuxNotificationError::kInvalidInput && !accepted); invalid_done = true;
  });
  CHECK(invalid_done);
  post(Post("invalid", "account-a", "invalid-card"), account_revision);

  // Unknown/oversized tokens are ignored; clearing an admitted click's scope
  // removes its unconsumed token before any later generic window presentation.
  daemon.Token(daemon.posts.back().id, std::string(4097, 'x'));
  daemon.Token(0xffffffffu, "unknown-card-activation");
  daemon.Activate(daemon.posts.back().id);
  Until([&] { return new_actions == 3; });
  CHECK(notifications.TakeActions().size() == 1 && !notifications.TakeActivationToken());
  post(Post("activation-clear", "account-a", "activation-card"), account_revision);
  daemon.Token(daemon.posts.back().id, "scope-activation");
  daemon.Activate(daemon.posts.back().id);
  Until([&] { return new_actions == 4; });
  CHECK(notifications.TakeActions().size() == 1);
  bool token_clear_done = false;
  notifications.ClearTarget("account-a", "room", [&](auto error) {
    CHECK(error == LinuxNotificationError::kNone); token_clear_done = true;
  });
  CHECK(!notifications.TakeActivationToken());
  Until([&] { return token_clear_done; });
  post(Post("retry-preview", "account-a", "retry-card"), account_revision);

  // A daemon failure is reported, and failed privacy cleanup remains retryable.
  daemon.fail_notify = true;
  bool failed_done = false;
  notifications.Post(Post("failed", "account-a", "failed-card"), "Title", "Body", false, account_revision,
      [&](auto error, bool accepted) { CHECK(error == LinuxNotificationError::kFailed && !accepted); failed_done = true; });
  Until([&] { return failed_done; });
  daemon.fail_notify = false;
  daemon.fail_close = true;
  failed_done = false;
  notifications.ClearAll([&](auto error) { CHECK(error == LinuxNotificationError::kFailed); failed_done = true; });
  Until([&] { return failed_done; });
  CHECK(!daemon.visible.empty());
  daemon.Activate(daemon.visible.begin()->first);
  Drain();
  CHECK(notifications.TakeActions().empty());
  daemon.fail_close = false;
  daemon.hold_close = true;
  const auto retry_count = daemon.visible.size();
  int repeated_clears = 0;
  for (int index = 0; index < 8; ++index)
    notifications.ClearAll([&](auto error) { CHECK(error == LinuxNotificationError::kNone); ++repeated_clears; });
  Until([&] { return daemon.pending_close.size() == retry_count; });
  CHECK(repeated_clears == 0);
  daemon.hold_close = false;
  daemon.ReplyCloses();
  Until([&] { return repeated_clears == 8; });
  CHECK(daemon.visible.empty());

  // Disposal settles the caller immediately; a late accepted physical card is withdrawn.
  daemon.hold_notify = true;
  int dispose_callbacks = 0;
  notifications.Post(Post("disposed", "account-a", "dispose-card"), "Title", "Body", false, account_revision,
      [&](auto error, bool accepted) { CHECK(error == LinuxNotificationError::kNotReady && !accepted); ++dispose_callbacks; });
  Until([&] { return daemon.pending_notify.size() == 1; });
  notifications.Dispose();
  CHECK(dispose_callbacks == 1);
  daemon.Reply();
  Until([&] { return daemon.visible.empty(); });
  Drain();
  CHECK(dispose_callbacks == 1);
  settings_done = false;
  notifications.Settings([&](auto error, LinuxNotificationSettings) {
    CHECK(error == LinuxNotificationError::kNotReady); settings_done = true;
  });
  CHECK(settings_done);
  g_dbus_connection_close_sync(attacker, nullptr, nullptr);
  g_dbus_connection_close_sync(client, nullptr, nullptr);
}

void RunUnavailable(const char* address) {
  g_autoptr(GDBusConnection) client = Connect(address);
  LinuxNotifications notifications(client, "Synthetic desktop app", "org.example.DesktopFixture", [] { return false; }, [](bool) {});
  bool done = false;
  notifications.Settings([&](auto error, auto settings) {
    CHECK(error == LinuxNotificationError::kNone && !settings.available && !settings.sound && !settings.actions);
    done = true;
  });
  Until([&] { return done; });
  notifications.Dispose();
  int callbacks = 0;
  {
    LinuxNotifications disposed(client, "Synthetic desktop app", "org.example.DesktopFixture", [] { return false; }, [](bool) {});
    disposed.Settings([&](auto error, auto settings) {
      CHECK(error == LinuxNotificationError::kNotReady && !settings.available);
      ++callbacks;
    });
    disposed.Dispose();
    CHECK(callbacks == 1);
  }
  Drain();
  CHECK(callbacks == 1);
  g_dbus_connection_close_sync(client, nullptr, nullptr);
}

void RunBackpressure(const char* address) {
  Daemon daemon(address);
  daemon.hold_notify = true;
  g_autoptr(GDBusConnection) client = Connect(address);
  bool focused = false;
  LinuxNotifications notifications(client, "Synthetic desktop app", "org.example.DesktopFixture", [&] { return focused; }, [](bool) {});
  bool ready = false;
  notifications.Settings([&](auto error, auto settings) {
    CHECK(error == LinuxNotificationError::kNone && settings.available); ready = true;
  });
  Until([&] { return ready; });
  notifications.Bind("account-a", [](auto error) { CHECK(error == LinuxNotificationError::kNone); });
  std::uint64_t configuration = 0;
  notifications.Configure(true, false, false, [&](auto error, auto revision) {
    CHECK(error == LinuxNotificationError::kNone); configuration = revision;
  });
  int completed = 0;
  // The same logical card can have many outstanding replacement requests;
  // the transport's bound must count physical attempts, not just logical IDs.
  for (std::size_t index = 0; index < LinuxNotifications::kPhysicalLimit; ++index) {
    notifications.Post(Post("pending-" + std::to_string(index)), "Title", "Body", false, configuration,
        [&](auto error, bool accepted) { CHECK(error == LinuxNotificationError::kNone && !accepted); ++completed; });
  }
  Until([&] { return daemon.pending_notify.size() == LinuxNotifications::kPhysicalLimit; });
  bool rejected = false;
  notifications.Post(Post("admission-retry"), "Title", "Body", false, configuration,
      [&](auto error, bool accepted) { CHECK(error == LinuxNotificationError::kNotReady && !accepted); rejected = true; });
  CHECK(rejected);
  focused = true;
  notifications.UpdateView("account-a", {"conversation"});
  while (!daemon.pending_notify.empty()) daemon.Reply();
  Until([&] { return completed == static_cast<int>(LinuxNotifications::kPhysicalLimit); });
  CHECK(daemon.visible.empty());
  focused = false;
  notifications.UpdateFocus();
  daemon.hold_notify = false;
  ready = false;
  notifications.Post(Post("admission-retry"), "Title", "Body", false, configuration,
      [&](auto error, bool accepted) { CHECK(error == LinuxNotificationError::kNone && accepted); ready = true; });
  Until([&] { return ready; });
  CHECK(daemon.visible.size() == 1);
  notifications.Dispose();
  Until([&] { return daemon.visible.empty(); });
  Drain();
  g_dbus_connection_close_sync(client, nullptr, nullptr);
}

void RunReentrantLifecycle(const char* address) {
  Daemon daemon(address);
  g_autoptr(GDBusConnection) client = Connect(address);
  std::unique_ptr<LinuxNotifications> notifications;
  auto guard = std::make_shared<int>(17);
  const std::weak_ptr<int> alive = guard;
  bool destroy_on_click = false;
  int actions = 0;
  notifications = std::make_unique<LinuxNotifications>(client, "Synthetic desktop app", "org.example.DesktopFixture",
      [] { return false; }, [&, guard = std::move(guard)](bool fresh) {
        if (!fresh) return;
        if (destroy_on_click) {
          notifications->Dispose();
          notifications.reset();
          CHECK(!alive.expired() && *guard == 17);
        }
        ++actions;
      });
  auto configure = [&](LinuxNotifications& owner) {
    bool ready = false;
    owner.Settings([&](auto error, auto settings) { CHECK(error == LinuxNotificationError::kNone && settings.available); ready = true; });
    Until([&] { return ready; });
    owner.Bind("account-a", [](auto error) { CHECK(error == LinuxNotificationError::kNone); });
    std::uint64_t configuration = 0;
    owner.Configure(true, false, false, [&](auto error, auto revision) { CHECK(error == LinuxNotificationError::kNone); configuration = revision; });
    return configuration;
  };
  const auto configuration = configure(*notifications);
  auto post = [&](const std::string& marker) {
    bool done = false;
    notifications->Post(Post(marker, "account-a", marker), "Title", "Body", false, configuration,
        [&](auto error, bool accepted) { CHECK(error == LinuxNotificationError::kNone && accepted); done = true; });
    Until([&] { return done; });
    return daemon.posts.back().id;
  };
  const auto first = post("token-card");
  const auto other = post("unrelated-card");
  daemon.Token(first, "delayed-route-token");
  daemon.Dismiss(other);
  daemon.Activate(first);
  daemon.Dismiss(first);
  Until([&] { return actions == 1; });
  Drain();
  CHECK(notifications->TakeActions().size() == 1);
  // Daemons commonly close the clicked card before Dart finishes routing.
  CHECK(notifications->TakeActivationToken() == "delayed-route-token");
  CHECK(!notifications->TakeActivationToken());

  const auto click = post("dispose-from-click");
  daemon.hold_notify = true;
  int pending_callbacks = 0;
  notifications->Post(Post("pending-dispose", "account-a", "pending-card"), "Title", "Body", false, configuration,
      [&](auto error, bool accepted) { CHECK(error == LinuxNotificationError::kNotReady && !accepted); ++pending_callbacks; });
  Until([&] { return daemon.pending_notify.size() == 1; });
  destroy_on_click = true;
  daemon.Activate(click);
  Until([&] { return actions == 2; });
  CHECK(!notifications && alive.expired() && pending_callbacks == 1);
  daemon.Reply();
  Until([&] { return daemon.visible.empty(); });
  Drain();
  CHECK(pending_callbacks == 1);

  // Focus callbacks have the same reentrancy contract, even when no native
  // operation remains to keep State alive after the public owner is deleted.
  bool destroy_on_focus = false;
  auto focus_guard = std::make_shared<int>(23);
  const std::weak_ptr<int> focus_alive = focus_guard;
  notifications = std::make_unique<LinuxNotifications>(client, "Synthetic desktop app", "org.example.DesktopFixture",
      [&, guard = std::move(focus_guard)] {
        if (destroy_on_focus) {
          notifications.reset();
          CHECK(!focus_alive.expired() && *guard == 23);
        }
        return false;
      }, [](bool) {});
  const auto focus_configuration = configure(*notifications);
  destroy_on_focus = true;
  bool rejected = false;
  notifications->Post(Post("focus-dispose"), "Title", "Body", false, focus_configuration,
      [&](auto error, bool accepted) { CHECK(error == LinuxNotificationError::kNone && !accepted); rejected = true; });
  CHECK(!notifications && rejected && focus_alive.expired());
  Drain();
  g_dbus_connection_close_sync(client, nullptr, nullptr);
}

void Ready(LinuxNotifications& notifications) {
  const auto deadline = g_get_monotonic_time() + 5000000;
  bool available = false;
  do {
    bool done = false;
    notifications.Settings([&](auto error, auto settings) {
      CHECK(error == LinuxNotificationError::kNone || error == LinuxNotificationError::kNotReady);
      available = error == LinuxNotificationError::kNone && settings.available;
      done = true;
    });
    Until([&] { return done; });
    if (!available) {
      CHECK(g_get_monotonic_time() < deadline);
      Drain(1);  // RequestName replies before the client's owner-change signal.
    }
  } while (!available);
}

void RunRetiredOwners(const char* address, bool late_notify) {
  Daemon original(address);
  g_autoptr(GDBusConnection) client = Connect(address);
  LinuxNotifications notifications(client, "Synthetic desktop app", "org.example.DesktopFixture",
      [] { return false; }, [](bool) {});
  Ready(notifications);
  notifications.BindScopes({"account-a", "account-b"}, [](auto error) { CHECK(error == LinuxNotificationError::kNone); });
  std::uint64_t configuration = 0;
  notifications.Configure(true, false, false, [&](auto error, auto revision) {
    CHECK(error == LinuxNotificationError::kNone); configuration = revision;
  });
  auto post = [&](const std::string& marker, const std::string& scope) {
    bool done = false;
    notifications.Post(Post(marker, scope), "Title", "Private preview", false, configuration,
        [&](auto error, bool accepted) { CHECK(error == LinuxNotificationError::kNone && accepted); done = true; });
    Until([&] { return done; });
  };
  auto clear_scope = [&](const std::string& scope, LinuxNotificationError expected) {
    bool done = false;
    notifications.ClearScope(scope, [&](auto error) { CHECK(error == expected); done = true; });
    Until([&] { return done; });
  };
  auto clear_all = [&](LinuxNotificationError expected) {
    bool done = false;
    notifications.ClearAll([&](auto error) { CHECK(error == expected); done = true; });
    Until([&] { return done; });
  };

  original.hold_notify = late_notify;
  int original_callbacks = 0;
  notifications.Post(Post("original"), "Title", "Private preview", false, configuration,
      [&](auto error, bool accepted) {
        CHECK(error == (late_notify ? LinuxNotificationError::kFailed : LinuxNotificationError::kNone));
        CHECK(accepted == !late_notify);
        ++original_callbacks;
      });
  Until([&] { return original.visible.size() == 1 && (late_notify || original_callbacks == 1); });
  original.fail_close = true;
  original.ReleaseName();
  Drain();
  Daemon replacement(address);
  Ready(notifications);
  post("replacement", "account-b");
  CHECK(original.posts.front().id == replacement.posts.front().id);
  if (late_notify) original.Reply();
  Until([&] { return original_callbacks == 1 && !original.close_calls.empty(); });

  // A live retired daemon's failure is still a failure, and a later scoped
  // clear must retry it without touching the current owner's same physical ID.
  clear_scope("account-a", LinuxNotificationError::kFailed);
  CHECK(original.close_calls.size() >= 2 && original.visible.size() == 1);
  CHECK(replacement.visible.size() == 1);
  original.fail_close = false;
  clear_scope("account-a", LinuxNotificationError::kNone);
  CHECK(original.visible.empty() && replacement.visible.size() == 1);
  original.Activate(original.posts.front().id);
  Drain();
  CHECK(notifications.TakeActions().empty());
  replacement.Activate(replacement.posts.front().id);
  Drain();
  const auto actions = notifications.TakeActions();
  CHECK(actions.size() == 1 && actions.front().scope == "account-b");
  // Removing the retired card must not erase the replacement's logical index.
  post("replacement-update", "account-b");
  CHECK(replacement.visible.size() == 1 && replacement.visible.count(replacement.posts.back().id));

  // The original unique connection can acquire the service name again. Its
  // active ID may equal a failed retired ID belonging to the other connection.
  replacement.fail_close = true;
  replacement.ReleaseName();
  Drain();
  original.AcquireName();
  original.hold_notify = false;
  Ready(notifications);
  post("reacquired", "account-a");
  CHECK(original.posts.back().id == replacement.posts.back().id);
  clear_all(LinuxNotificationError::kFailed);
  CHECK(original.visible.empty() && replacement.visible.size() == 1);
  replacement.Disconnect();
  // Explicit absence of the old unique name resolves the retained cleanup.
  clear_all(LinuxNotificationError::kNone);
  post("after-retired-exit", "account-a");
  CHECK(original.visible.size() == 1 && original_callbacks == 1);
  clear_all(LinuxNotificationError::kNone);
  notifications.Dispose();
  Drain();
  g_dbus_connection_close_sync(client, nullptr, nullptr);
}

void RunFailedReplacementCleanup(const char* address) {
  Daemon daemon(address);
  g_autoptr(GDBusConnection) client = Connect(address);
  int action_wakeups = 0;
  LinuxNotifications notifications(client, "Synthetic desktop app", "org.example.DesktopFixture",
      [] { return false; }, [&](bool fresh) { if (fresh) ++action_wakeups; });
  Ready(notifications);
  bool bound = false;
  notifications.Bind("account-a", [&](auto error) {
    CHECK(error == LinuxNotificationError::kNone); bound = true;
  });
  Until([&] { return bound; });
  std::uint64_t configuration = 0;
  notifications.Configure(true, false, false, [&](auto error, auto revision) {
    CHECK(error == LinuxNotificationError::kNone); configuration = revision;
  });
  CHECK(configuration != 0);
  auto post = [&](const char* marker) {
    bool done = false, posted = false;
    auto result = LinuxNotificationError::kNotReady;
    notifications.Post(Post(marker), "Title", "Private preview", false, configuration,
        [&](auto error, bool accepted) { result = error; posted = accepted; done = true; });
    Until([&] { return done; });
    CHECK(result == LinuxNotificationError::kNone && posted);
    return daemon.posts.back().id;
  };
  const auto original = post("original-preview");
  daemon.fail_close = true;
  const auto replacement = post("replacement-preview");
  CHECK(original != replacement && daemon.visible.size() == 2);
  CHECK(daemon.visible.count(original) && daemon.visible.count(replacement));
  CHECK(daemon.close_calls == std::vector<guint32>{original});

  // These signals share one sender: observing the replacement action also
  // establishes that the obsolete card's earlier action has been processed.
  daemon.Activate(original);
  daemon.Activate(replacement);
  Until([&] { return action_wakeups != 0; });
  const auto actions = notifications.TakeActions();
  CHECK(action_wakeups == 1 && actions.size() == 1);
  CHECK(actions.front().marker == "replacement-preview");

  auto clear = [&](LinuxNotificationError expected) {
    bool done = false;
    notifications.ClearAll([&](auto error) { CHECK(error == expected); done = true; });
    Until([&] { return done; });
  };
  clear(LinuxNotificationError::kFailed);
  CHECK(daemon.visible.size() == 2);
  CHECK(std::count(daemon.close_calls.begin(), daemon.close_calls.end(), original) == 2);
  CHECK(std::count(daemon.close_calls.begin(), daemon.close_calls.end(), replacement) == 1);
  daemon.fail_close = false;
  clear(LinuxNotificationError::kNone);
  CHECK(daemon.visible.empty());
  CHECK(std::count(daemon.closed.begin(), daemon.closed.end(), original) == 1);
  CHECK(std::count(daemon.closed.begin(), daemon.closed.end(), replacement) == 1);
  notifications.Dispose();
  Drain();
  g_dbus_connection_close_sync(client, nullptr, nullptr);
}

void RunRetiredBackpressure(const char* address) {
  Daemon original(address);
  g_autoptr(GDBusConnection) client = Connect(address);
  LinuxNotifications notifications(client, "Synthetic desktop app", "org.example.DesktopFixture",
      [] { return false; }, [](bool) {});
  Ready(notifications);
  notifications.Bind("account-a", [](auto error) { CHECK(error == LinuxNotificationError::kNone); });
  std::uint64_t configuration = 0;
  notifications.Configure(true, false, false, [&](auto error, auto revision) {
    CHECK(error == LinuxNotificationError::kNone); configuration = revision;
  });
  auto post = [&](std::string marker, LinuxNotificationError expected, bool accepted) {
    bool done = false;
    notifications.Post(Post(marker, "account-a", marker), "Title", "Preview", false, configuration,
        [&](auto error, bool value) { CHECK(error == expected && value == accepted); done = true; });
    Until([&] { return done; });
  };
  for (std::size_t index = 0; index < LinuxNotifications::kPhysicalLimit; ++index)
    post("retained-" + std::to_string(index), LinuxNotificationError::kNone, true);
  original.fail_close = true;
  original.ReleaseName();
  Until([&] { return original.close_calls.size() == LinuxNotifications::kPhysicalLimit; });
  Daemon replacement(address);
  Ready(notifications);
  post("retry-admission", LinuxNotificationError::kNotReady, false);
  bool cleared = false;
  notifications.ClearAll([&](auto error) { CHECK(error == LinuxNotificationError::kFailed); cleared = true; });
  Until([&] { return cleared; });
  // Finished but failed close requests must not free retained-card capacity.
  post("retry-admission", LinuxNotificationError::kNotReady, false);
  CHECK(original.visible.size() == LinuxNotifications::kPhysicalLimit && replacement.posts.empty());
  original.Disconnect();
  cleared = false;
  notifications.ClearAll([&](auto error) { CHECK(error == LinuxNotificationError::kNone); cleared = true; });
  Until([&] { return cleared; });
  post("retry-admission", LinuxNotificationError::kNone, true);
  CHECK(replacement.visible.size() == 1);
  notifications.Dispose();
  Until([&] { return replacement.visible.empty(); });
  Drain();
  g_dbus_connection_close_sync(client, nullptr, nullptr);
}
}  // namespace

#ifdef __linux__
// The activatable daemon: a separate process the bus starts on demand. It
// records each card's title and exits when its connection is closed or killed.
int ActivatableDaemon(const char* record) {
  const char* address = g_getenv("DBUS_STARTER_ADDRESS");
  if (address == nullptr) return 2;
  GDBusConnection* connection = Connect(address);
  g_autoptr(GError) error = nullptr;
  GDBusNodeInfo* introspection = g_dbus_node_info_new_for_xml(kXml, &error);
  static std::string path;
  path = record;
  static const GDBusInterfaceVTable vtable = {
      [](GDBusConnection*, const gchar*, const gchar*, const gchar*, const gchar* method,
         GVariant* parameters, GDBusMethodInvocation* invocation, gpointer) {
        static guint32 next = 1;
        if (g_str_equal(method, "GetCapabilities")) {
          const gchar* items[] = {"actions", "sound", "body-markup", nullptr};
          g_dbus_method_invocation_return_value(invocation, g_variant_new("(^as)", items));
        } else if (g_str_equal(method, "Notify")) {
          const gchar* title;
          g_variant_get_child(parameters, 3, "&s", &title);
          FILE* file = std::fopen(path.c_str(), "a");
          std::fprintf(file, "%s\n", title);
          std::fclose(file);
          g_dbus_method_invocation_return_value(invocation, g_variant_new("(u)", next++));
        } else {
          g_dbus_method_invocation_return_value(invocation, nullptr);
        }
      }, nullptr, nullptr, {nullptr}};
  if (g_dbus_connection_register_object(connection, "/org/freedesktop/Notifications",
          introspection->interfaces[0], &vtable, nullptr, nullptr, nullptr) == 0)
    return 3;
  g_autoptr(GVariant) owned = g_dbus_connection_call_sync(connection, "org.freedesktop.DBus",
      "/org/freedesktop/DBus", "org.freedesktop.DBus", "RequestName",
      g_variant_new("(su)", "org.freedesktop.Notifications", 0u), G_VARIANT_TYPE("(u)"),
      G_DBUS_CALL_FLAGS_NONE, 2000, nullptr, nullptr);
  if (owned == nullptr) return 4;
  GMainLoop* loop = g_main_loop_new(nullptr, false);
  g_timeout_add_seconds(30, [](gpointer loop) -> gboolean {
    g_main_loop_quit(static_cast<GMainLoop*>(loop));
    return G_SOURCE_REMOVE;
  }, loop);
  g_main_loop_run(loop);
  return 0;
}

// A lazily launched daemon (dunst, mako, an idle-exiting server) is started by
// the first request, and started again after it exits.
void RunActivation() {
  g_autofree char* directory = g_dir_make_tmp("notifications-activation-XXXXXX", nullptr);
  CHECK(directory != nullptr);
  const std::string root = directory, services = root + "/services", record = root + "/posts";
  CHECK(g_mkdir(services.c_str(), 0700) == 0);
  g_autofree char* self = g_file_read_link("/proc/self/exe", nullptr);
  CHECK(self != nullptr);
  const auto service = "[D-BUS Service]\nName=org.freedesktop.Notifications\nExec=" + std::string(self) +
                       " --activatable-daemon " + record + "\n";
  CHECK(g_file_set_contents((services + "/org.freedesktop.Notifications.service").c_str(),
                            service.c_str(), -1, nullptr));
  auto* bus = g_test_dbus_new(G_TEST_DBUS_NONE);
  g_test_dbus_add_service_dir(bus, services.c_str());
  g_test_dbus_up(bus);
  const char* address = g_test_dbus_get_bus_address(bus);
  {
    g_autoptr(GDBusConnection) client = Connect(address);
    auto posts = [&] {
      gchar* contents = nullptr;
      std::string value;
      if (g_file_get_contents(record.c_str(), &contents, nullptr, nullptr)) value = contents;
      g_free(contents);
      return value;
    };
    auto owner_pid = [&]() -> guint32 {
      g_autoptr(GVariant) reply = g_dbus_connection_call_sync(client, "org.freedesktop.DBus",
          "/org/freedesktop/DBus", "org.freedesktop.DBus", "GetConnectionUnixProcessID",
          g_variant_new("(s)", "org.freedesktop.Notifications"), G_VARIANT_TYPE("(u)"),
          G_DBUS_CALL_FLAGS_NONE, 2000, nullptr, nullptr);
      guint32 pid = 0;
      if (reply) g_variant_get(reply, "(u)", &pid);
      return pid;
    };
    LinuxNotifications notifications(client, "Synthetic desktop app", "org.example.DesktopFixture",
        [] { return false; }, [](bool) {});
    // Nothing owns the name: the first request starts the daemon.
    CHECK(owner_pid() == 0);
    Ready(notifications);
    notifications.BindScopes({"account-a"}, [](auto error) { CHECK(error == LinuxNotificationError::kNone); });
    std::uint64_t configuration = 0;
    notifications.Configure(true, true, false, [&](auto error, auto revision) {
      CHECK(error == LinuxNotificationError::kNone); configuration = revision;
    });
    auto post = [&](const std::string& marker) {
      bool done = false;
      notifications.Post(Post(marker, "account-a", marker), marker, "Private preview", true, configuration,
          [&](auto error, bool accepted) { CHECK(error == LinuxNotificationError::kNone && accepted); done = true; });
      Until([&] { return done; });
    };
    post("first");
    Until([&] { return posts() == "first\n"; });
    const auto started = owner_pid();
    CHECK(started != 0);
    // The daemon exits, as after `killall dunst` or an idle timeout.
    CHECK(kill(static_cast<pid_t>(started), SIGTERM) == 0);
    Until([&] { return owner_pid() == 0; });
    Drain();
    post("second");
    Until([&] { return posts() == "first\nsecond\n"; });
    const auto restarted = owner_pid();
    CHECK(restarted != 0 && restarted != started);
    notifications.Dispose();
    CHECK(kill(static_cast<pid_t>(restarted), SIGTERM) == 0);
    g_dbus_connection_close_sync(client, nullptr, nullptr);
  }
  g_test_dbus_down(bus);
  g_object_unref(bus);
  g_remove(record.c_str());
  g_remove((services + "/org.freedesktop.Notifications.service").c_str());
  g_rmdir(services.c_str());
  g_rmdir(root.c_str());
}
#endif

int main(int argc, char** argv) {
#ifdef __linux__
  if (argc == 3 && std::string(argv[1]) == "--activatable-daemon") return ActivatableDaemon(argv[2]);
#else
  (void)argc;
  (void)argv;
#endif
  auto* bus = g_test_dbus_new(G_TEST_DBUS_NONE);
  g_test_dbus_up(bus);
  int status = 0;
  try {
    Run(g_test_dbus_get_bus_address(bus));
    RunUnavailable(g_test_dbus_get_bus_address(bus));
    RunBackpressure(g_test_dbus_get_bus_address(bus));
    RunReentrantLifecycle(g_test_dbus_get_bus_address(bus));
    RunFailedReplacementCleanup(g_test_dbus_get_bus_address(bus));
    RunRetiredOwners(g_test_dbus_get_bus_address(bus), false);
    RunRetiredOwners(g_test_dbus_get_bus_address(bus), true);
    RunRetiredBackpressure(g_test_dbus_get_bus_address(bus));
#ifdef __linux__
    RunActivation();
#endif
    std::cout << "Linux notification protocol and lifecycle checks passed.\n";
  } catch (const std::exception& error) {
    std::cerr << error.what() << '\n';
    status = 1;
  }
  Drain();
  g_test_dbus_down(bus);
  g_object_unref(bus);
  return status;
}

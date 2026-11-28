#include "notifications.h"

#include <algorithm>
#include <deque>
#include <map>
#include <stdexcept>
#include <utility>

#include "desktop_codec.h"

namespace desktop_services {
namespace {
constexpr const char* kName = "org.freedesktop.Notifications";
constexpr const char* kPath = "/org/freedesktop/Notifications";
constexpr int kCallTimeoutMs = 2000;
constexpr std::size_t kFieldLimit = 4096;
constexpr std::size_t kScopeLimit = 4096;
constexpr std::size_t kTargetLimit = 1000;

bool ValidText(const std::string& value, std::size_t limit = kFieldLimit,
               bool empty = false) {
  return (empty || !value.empty()) && value.size() <= limit &&
         value.find('\0') == std::string::npos &&
         g_utf8_validate(value.data(), static_cast<gssize>(value.size()), nullptr);
}

template <typename T>
bool ValidFields(const T& values, std::size_t limit) {
  return values.size() <= limit &&
         std::all_of(values.begin(), values.end(), [](const auto& value) {
           return ValidText(value);
         });
}

struct Barrier : std::enable_shared_from_this<Barrier> {
  explicit Barrier(LinuxNotifications::Done callback) : callback(std::move(callback)) {}
  std::size_t remaining = 1;
  LinuxNotificationError error = LinuxNotificationError::kNone;
  LinuxNotifications::Done callback;
  LinuxNotifications::Done Add() {
    ++remaining;
    return [self = shared_from_this()](LinuxNotificationError value) { self->Finish(value); };
  }
  void Finish(LinuxNotificationError value = LinuxNotificationError::kNone) {
    if (value != LinuxNotificationError::kNone) error = value;
    if (--remaining == 0) {
      auto done = std::move(callback);
      if (done) done(error);
    }
  }
};
}  // namespace

struct LinuxNotifications::State : std::enable_shared_from_this<State> {
  struct Attempt {
    NotificationTicket ticket;
    std::uint64_t sequence;
    BoolReply reply;
    std::vector<Done> cleanup_waiters;
    bool cleaned = false;
  };
  struct Delivered {
    NotificationPost post;
    std::string owner;
    std::uint32_t id;
    std::uint64_t sequence;
    bool withdrawing = false;
    std::optional<std::string> activation_token;
  };
  using Predicate = std::function<bool(const NotificationPost&)>;
  using PhysicalKey = std::pair<std::string, std::uint32_t>;

  GDBusConnection* connection;
  GDBusProxy* proxy = nullptr;
  GCancellable* initialization_cancel = nullptr;
  GSource* initialization_deadline = nullptr;
  std::string app_name;
  std::string desktop_entry;
  Focused focused;
  ActionsAvailable actions_available;
  NotificationGate gate;
  bool disposed = false;
  bool initialized = false;
  bool sound = true;
  std::optional<std::string> single_scope;
  std::string owner;
  std::uint64_t owner_epoch = 0;
  std::uint64_t sequence = 0;
  bool capabilities_ready = false;
  bool capabilities_loading = false;
  // A StartServiceByName request is outstanding.
  bool activating = false;
  gint64 retry_activation_after = 0;
  bool body_markup = false;
  LinuxNotificationSettings settings;
  std::vector<SettingsReply> settings_waiters;
  std::map<std::uint64_t, std::shared_ptr<Attempt>> pending;
  std::map<PhysicalKey, Delivered> delivered;
  std::map<std::string, PhysicalKey> identifiers;
  std::map<PhysicalKey, std::vector<Done>> closing;
  std::optional<std::pair<NotificationPost, std::string>> activation;

  State(GDBusConnection* bus, std::string name, std::string entry, Focused focus,
        ActionsAvailable actions)
      : connection(G_DBUS_CONNECTION(g_object_ref(bus))),
        app_name(std::move(name)), desktop_entry(std::move(entry)),
        focused(std::move(focus)), actions_available(std::move(actions)) {}

  ~State() {
    EndInitialization();
    if (proxy) {
      g_signal_handlers_disconnect_by_data(proxy, this);
      g_object_unref(proxy);
    }
    g_object_unref(connection);
  }

  bool IsFocused() const {
    // Host callbacks may dispose the service synchronously. Keep their target
    // alive until the call returns, even when Dispose clears the stored copy.
    const auto callback = focused;
    return callback && callback();
  }

  void AnnounceActions(bool fresh) {
    const auto callback = actions_available;
    if (callback) callback(fresh);
  }

  void EndInitialization() {
    if (initialization_deadline) {
      g_source_destroy(initialization_deadline);
      g_clear_pointer(&initialization_deadline, g_source_unref);
    }
    g_clear_object(&initialization_cancel);
  }

  void Initialize() {
    initialized = false;
    initialization_cancel = g_cancellable_new();
    initialization_deadline = g_timeout_source_new(kCallTimeoutMs);
    g_source_set_callback(initialization_deadline, [](gpointer data) -> gboolean {
      g_cancellable_cancel(static_cast<State*>(data)->initialization_cancel);
      return G_SOURCE_REMOVE;
    }, this, nullptr);
    g_source_attach(initialization_deadline, g_main_context_get_thread_default());
    auto* keep = new std::shared_ptr<State>(shared_from_this());
    // Standard D-Bus activation starts lazily launched desktop daemons. The
    // deadline also bounds a broken activation service without blocking GTK.
    g_dbus_proxy_new(connection,
        G_DBUS_PROXY_FLAGS_DO_NOT_LOAD_PROPERTIES,
        nullptr, kName, kPath, kName, initialization_cancel,
        [](GObject*, GAsyncResult* result, gpointer data) {
          std::unique_ptr<std::shared_ptr<State>> keep(static_cast<std::shared_ptr<State>*>(data));
          const auto self = *keep;
          self->EndInitialization();
          g_autoptr(GError) error = nullptr;
          auto* value = g_dbus_proxy_new_finish(result, &error);
          if (self->disposed) {
            if (value) g_object_unref(value);
            return;
          }
          self->initialized = true;
          self->proxy = value;
          if (!value) {
            self->CompleteSettings(LinuxNotificationError::kFailed, {});
            return;
          }
          g_autofree gchar* owner = g_dbus_proxy_get_name_owner(value);
          self->owner = owner ? owner : "";
          g_signal_connect(value, "notify::g-name-owner", G_CALLBACK(OwnerChanged), self.get());
          g_signal_connect(value, "g-signal", G_CALLBACK(Signal), self.get());
          self->LoadCapabilities();
        }, keep);
  }

  static void OwnerChanged(GObject* object, GParamSpec*, gpointer data) {
    const auto self = static_cast<State*>(data)->shared_from_this();
    if (self->disposed) return;
    g_autofree gchar* value = g_dbus_proxy_get_name_owner(G_DBUS_PROXY(object));
    const std::string next = value ? value : "";
    if (next == self->owner) return;
    const auto abandoned = self->delivered;
    const bool replaced = !self->owner.empty();
    self->owner = next;
    self->retry_activation_after = 0;
    ++self->owner_epoch;
    // Requests made while no daemon ran (and started it) belong to the first
    // owner; only a departing daemon's requests and actions are invalid.
    if (replaced) self->gate.Clear();
    self->identifiers.clear();
    self->activation.reset();
    self->capabilities_ready = false;
    self->capabilities_loading = false;
    self->settings = {};
    // A service can give up its well-known name without exiting. Address its
    // previous unique owner so its old cards cannot affect the replacement.
    // Retain failed withdrawals in the same bounded physical-card map: losing
    // the well-known name does not mean that daemon or its previews disappeared.
    for (const auto& [_, card] : abandoned)
      self->Withdraw(card, [](LinuxNotificationError) {});
    // Answer pending requests from the new owner. With none, the daemon is
    // started again on demand, as a lazily launched daemon expects.
    if (!self->settings_waiters.empty()) self->LoadCapabilities();
  }

  static void Signal(GDBusProxy*, gchar* sender, gchar* name, GVariant* parameters,
                     gpointer data) {
    const auto self = static_cast<State*>(data)->shared_from_this();
    if (self->disposed || !sender || self->owner != sender) return;
    if (g_str_equal(name, "ActivationToken") &&
        g_variant_is_of_type(parameters, G_VARIANT_TYPE("(us)"))) {
      guint32 id;
      const gchar* token;
      g_variant_get(parameters, "(u&s)", &id, &token);
      g_autoptr(GVariant) raw_token = g_variant_get_child_value(parameters, 1);
      gsize token_size = 0;
      g_variant_get_string(raw_token, &token_size);
      const auto found = self->delivered.find({sender, id});
      if (found != self->delivered.end() && !found->second.withdrawing &&
          token_size <= kFieldLimit && ValidText(token))
        found->second.activation_token = token;
    } else if (g_str_equal(name, "NotificationClosed") &&
        g_variant_is_of_type(parameters, G_VARIANT_TYPE("(uu)"))) {
      guint32 id, reason;
      g_variant_get(parameters, "(uu)", &id, &reason);
      (void)reason;
      self->RemoveRecord({sender, id});
    } else if (g_str_equal(name, "ActionInvoked") &&
               g_variant_is_of_type(parameters, G_VARIANT_TYPE("(us)"))) {
      guint32 id;
      const gchar* action;
      g_variant_get(parameters, "(u&s)", &id, &action);
      const auto found = self->delivered.find({sender, id});
      if (!g_str_equal(action, "default") || found == self->delivered.end() ||
          found->second.withdrawing) return;
      const auto post = found->second.post;
      const auto token = std::exchange(found->second.activation_token, {});
      if (self->gate.Enqueue({post.scope, post.target, post.marker})) {
        self->activation = token ? std::make_optional(std::make_pair(post, *token)) : std::nullopt;
        self->AnnounceActions(true);
      }
    }
  }

  // No daemon owns the name: one that exited or idled out, or a lazily
  // launched daemon not yet started. Ask the bus to start it, bounded like
  // every other call. Coalesce requests and rate-limit failed starts.
  void Activate() {
    if (activating) return;
    if (g_get_monotonic_time() < retry_activation_after) {
      CompleteSettings(LinuxNotificationError::kNone, {});
      return;
    }
    activating = true;
    auto* keep = new std::shared_ptr<State>(shared_from_this());
    g_dbus_connection_call(connection, "org.freedesktop.DBus", "/org/freedesktop/DBus",
        "org.freedesktop.DBus", "StartServiceByName", g_variant_new("(su)", kName, 0u),
        G_VARIANT_TYPE("(u)"), G_DBUS_CALL_FLAGS_NONE, kCallTimeoutMs, nullptr,
        [](GObject* object, GAsyncResult* result, gpointer data) {
          std::unique_ptr<std::shared_ptr<State>> keep(static_cast<std::shared_ptr<State>*>(data));
          const auto self = *keep;
          g_autoptr(GVariant) value = g_dbus_connection_call_finish(G_DBUS_CONNECTION(object), result, nullptr);
          self->activating = false;
          if (self->disposed) return;
          // The bus announces the new owner before replying; apply it now in
          // case the proxy has not yet processed that signal.
          if (value && self->proxy) OwnerChanged(G_OBJECT(self->proxy), nullptr, self.get());
          if (self->capabilities_loading) return;
          if (!self->owner.empty()) {
            if (!self->settings_waiters.empty()) self->LoadCapabilities();
            return;
          }
          self->retry_activation_after = g_get_monotonic_time() + G_TIME_SPAN_SECOND;
          self->CompleteSettings(LinuxNotificationError::kNone, {});
        }, keep);
  }

  void CompleteSettings(LinuxNotificationError error, LinuxNotificationSettings value) {
    auto waiters = std::move(settings_waiters);
    settings_waiters.clear();
    for (auto& callback : waiters) callback(error, value);
  }

  void Settings(SettingsReply reply) {
    if (disposed) { reply(LinuxNotificationError::kNotReady, {}); return; }
    if (settings_waiters.size() >= NotificationGate::kPendingLimit) {
      reply(LinuxNotificationError::kNotReady, {});
      return;
    }
    if (initialized && capabilities_ready) {
      reply(LinuxNotificationError::kNone, settings);
      return;
    }
    settings_waiters.push_back(std::move(reply));
    if (initialized) {
      if (proxy) LoadCapabilities();
      else Initialize();
    }
  }

  void LoadCapabilities() {
    if (disposed || capabilities_loading) return;
    if (!proxy) { CompleteSettings(LinuxNotificationError::kFailed, {}); return; }
    if (owner.empty()) {
      Activate();
      return;
    }
    capabilities_loading = true;
    struct Context { std::shared_ptr<State> self; std::uint64_t epoch; };
    auto* context = new Context{shared_from_this(), owner_epoch};
    g_dbus_connection_call(connection, owner.c_str(), kPath, kName, "GetCapabilities",
        nullptr, G_VARIANT_TYPE("(as)"), G_DBUS_CALL_FLAGS_NO_AUTO_START,
        kCallTimeoutMs, nullptr,
        [](GObject* object, GAsyncResult* result, gpointer data) {
          std::unique_ptr<Context> context(static_cast<Context*>(data));
          const auto self = context->self;
          g_autoptr(GError) error = nullptr;
          g_autoptr(GVariant) value = g_dbus_connection_call_finish(G_DBUS_CONNECTION(object), result, &error);
          if (self->disposed || context->epoch != self->owner_epoch) return;
          self->capabilities_loading = false;
          if (!value) { self->CompleteSettings(LinuxNotificationError::kFailed, {}); return; }
          g_autoptr(GVariant) items = g_variant_get_child_value(value, 0);
          if (g_variant_n_children(items) > 64) {
            self->CompleteSettings(LinuxNotificationError::kFailed, {});
            return;
          }
          self->settings = {true, false, false};
          self->body_markup = false;
          GVariantIter iterator;
          const gchar* item;
          g_variant_iter_init(&iterator, items);
          while (g_variant_iter_next(&iterator, "&s", &item)) {
            if (g_str_equal(item, "sound")) self->settings.sound = true;
            if (g_str_equal(item, "actions")) self->settings.actions = true;
            if (g_str_equal(item, "body-markup")) self->body_markup = true;
          }
          self->capabilities_ready = true;
          self->CompleteSettings(LinuxNotificationError::kNone, self->settings);
        }, context);
  }

  void RemoveRecord(const PhysicalKey& key) {
    const auto found = delivered.find(key);
    if (found == delivered.end()) return;
    const auto logical = identifiers.find(found->second.post.identifier);
    if (logical != identifiers.end() && logical->second == key) identifiers.erase(logical);
    delivered.erase(found);
  }

  void FinishClose(const PhysicalKey& key, LinuxNotificationError error) {
    auto callbacks = std::move(closing.at(key));
    closing.erase(key);
    for (auto& callback : callbacks) callback(error);
  }

  void Close(const std::string& destination, std::uint32_t id, Done reply) {
    const auto key = std::make_pair(destination, id);
    const auto found = closing.find(key);
    if (found != closing.end()) {
      if (found->second.size() >= NotificationGate::kPendingLimit)
        reply(LinuxNotificationError::kNotReady);
      else found->second.push_back(std::move(reply));
      return;
    }
    closing[key].push_back(std::move(reply));
    struct Context { std::shared_ptr<State> self; PhysicalKey key; };
    auto* context = new Context{shared_from_this(), key};
    g_dbus_connection_call(connection, destination.c_str(), kPath, kName,
        "CloseNotification", g_variant_new("(u)", id), G_VARIANT_TYPE_UNIT,
        G_DBUS_CALL_FLAGS_NO_AUTO_START, kCallTimeoutMs, nullptr,
        [](GObject* object, GAsyncResult* result, gpointer data) {
          std::unique_ptr<Context> context(static_cast<Context*>(data));
          g_autoptr(GError) error = nullptr;
          g_autoptr(GVariant) value = g_dbus_connection_call_finish(G_DBUS_CONNECTION(object), result, &error);
          if (value) {
            context->self->FinishClose(context->key, LinuxNotificationError::kNone);
            return;
          }
          // Only the bus can establish that this unique connection is gone.
          // A live daemon may relinquish the well-known name but retain cards.
          auto* check = context.release();
          g_dbus_connection_call(check->self->connection, "org.freedesktop.DBus",
              "/org/freedesktop/DBus", "org.freedesktop.DBus", "NameHasOwner",
              g_variant_new("(s)", check->key.first.c_str()), G_VARIANT_TYPE("(b)"),
              G_DBUS_CALL_FLAGS_NO_AUTO_START, kCallTimeoutMs, nullptr,
              [](GObject* bus, GAsyncResult* result, gpointer data) {
                std::unique_ptr<Context> check(static_cast<Context*>(data));
                g_autoptr(GError) error = nullptr;
                g_autoptr(GVariant) value = g_dbus_connection_call_finish(G_DBUS_CONNECTION(bus), result, &error);
                gboolean present = true;
                if (value) g_variant_get(value, "(b)", &present);
                check->self->FinishClose(check->key, value && !present
                    ? LinuxNotificationError::kNone : LinuxNotificationError::kFailed);
              }, check);
        }, context);
  }

  void Finish(const std::shared_ptr<Attempt>& attempt, LinuxNotificationError error, bool posted) {
    if (attempt->cleaned) return;
    attempt->cleaned = true;
    gate.Finish(attempt->ticket);
    pending.erase(attempt->sequence);
    auto callback = std::exchange(attempt->reply, {});
    auto waiters = std::move(attempt->cleanup_waiters);
    if (callback) callback(error, posted);
    for (auto& waiter : waiters) waiter(error);
  }

  void Withdraw(const Delivered& card, Done reply) {
    const PhysicalKey key{card.owner, card.id};
    const auto found = delivered.find(key);
    if (found != delivered.end() && found->second.owner == card.owner &&
        found->second.sequence == card.sequence) {
      found->second.withdrawing = true;
      const auto logical = identifiers.find(card.post.identifier);
      if (logical != identifiers.end() && logical->second == key) identifiers.erase(logical);
    }
    Close(card.owner, card.id, [self = shared_from_this(), card, key, reply = std::move(reply)](auto error) {
      const auto retained = self->delivered.find(key);
      if (error == LinuxNotificationError::kNone && retained != self->delivered.end() &&
          retained->second.owner == card.owner && retained->second.sequence == card.sequence)
        self->RemoveRecord(key);
      // Keep failed withdrawals so a later privacy clear can retry them. They
      // no longer route actions and count against the bounded admission limit.
      reply(error);
    });
  }

  void Reject(const std::shared_ptr<Attempt>& attempt, const std::string& destination,
              std::uint32_t id) {
    const PhysicalKey key{destination, id};
    if (delivered.count(key)) {
      Finish(attempt, LinuxNotificationError::kFailed, false);
      return;
    }
    delivered[key] = {attempt->ticket.post, destination, id, attempt->sequence, true, {}};
    const Delivered card{attempt->ticket.post, destination, id, attempt->sequence, true, {}};
    Withdraw(card, [self = shared_from_this(), attempt](auto error) { self->Finish(attempt, error, false); });
  }

  void ClearMatching(const Predicate& predicate, Done done) {
    if (activation && predicate(activation->first)) activation.reset();
    const auto barrier = std::make_shared<Barrier>(std::move(done));
    for (const auto& [_, attempt] : pending) {
      if (predicate(attempt->ticket.post)) attempt->cleanup_waiters.push_back(barrier->Add());
    }
    std::vector<Delivered> remove;
    for (const auto& [_, value] : delivered) if (predicate(value.post)) remove.push_back(value);
    for (const auto& value : remove) {
      Withdraw(value, barrier->Add());
    }
    barrier->Finish();
  }

  void Post(NotificationPost post, std::string title, std::string body,
            bool request_sound, std::uint64_t configuration, BoolReply reply) {
    if (disposed) { reply(LinuxNotificationError::kNotReady, false); return; }
    if (!ValidText(post.identifier) || !ValidText(post.scope) || !ValidText(post.target) ||
        !ValidText(post.marker) || !ValidText(post.visibility_target, kFieldLimit, true) ||
        !ValidText(title, kInputLimit, true) || !ValidText(body, kInputLimit, true)) {
      reply(LinuxNotificationError::kInvalidInput, false);
      return;
    }
    // One long room or display name must not stop every notification from
    // that room or sender. Escaping, if any, applies to the shortened text.
    title = ClipUtf8(title, kTextLimit);
    body = ClipUtf8(body, kTextLimit);
    if (pending.size() + delivered.size() + closing.size() >= kPhysicalLimit) {
      reply(LinuxNotificationError::kNotReady, false);
      return;
    }
    const auto ticket = gate.Begin(std::move(post), configuration, IsFocused());
    if (!ticket) { reply(LinuxNotificationError::kNone, false); return; }
    const auto attempt = std::make_shared<Attempt>(Attempt{*ticket, ++sequence, std::move(reply), {}, false});
    pending[attempt->sequence] = attempt;
    Settings([self = shared_from_this(), attempt, title = std::move(title), body = std::move(body),
              request_sound](LinuxNotificationError error, LinuxNotificationSettings capabilities) {
      if (self->disposed || !self->gate.Current(attempt->ticket, self->IsFocused())) {
        self->Finish(attempt, LinuxNotificationError::kNone, false);
        return;
      }
      if (error != LinuxNotificationError::kNone || !capabilities.available) {
        self->Finish(attempt, error != LinuxNotificationError::kNone ? error : LinuxNotificationError::kUnsupported, false);
        return;
      }
      self->Submit(attempt, title, body, request_sound);
    });
  }

  void Submit(const std::shared_ptr<Attempt>& attempt, const std::string& title,
              const std::string& body, bool request_sound) {
    GVariantBuilder actions, hints;
    g_variant_builder_init(&actions, G_VARIANT_TYPE("as"));
    if (settings.actions) {
      g_variant_builder_add(&actions, "s", "default");
      g_variant_builder_add(&actions, "s", "Open");
    }
    g_variant_builder_init(&hints, G_VARIANT_TYPE_VARDICT);
    g_variant_builder_add(&hints, "{sv}", "desktop-entry", g_variant_new_string(desktop_entry.c_str()));
    const bool play = sound && request_sound && gate.AllowsSound(attempt->ticket.post.scope);
    g_variant_builder_add(&hints, "{sv}", "suppress-sound", g_variant_new_boolean(!play));
    // Servers such as GNOME Shell play a sound only for a named or file sound;
    // this is the sound theme's entry for an incoming instant message.
    if (play) g_variant_builder_add(&hints, "{sv}", "sound-name", g_variant_new_string("message-new-instant"));
    // This standard protocol only routes actions to a running client. Do not
    // leave an inert card in a persistent history after the client exits.
    g_variant_builder_add(&hints, "{sv}", "transient", g_variant_new_boolean(true));
    g_autofree gchar* escaped = body_markup ? g_markup_escape_text(body.c_str(), static_cast<gssize>(body.size())) : nullptr;
    struct Context { std::shared_ptr<State> self; std::shared_ptr<Attempt> attempt; std::string owner; std::uint64_t epoch; };
    auto* context = new Context{shared_from_this(), attempt, owner, owner_epoch};
    // Each asynchronous attempt gets a distinct physical card. Reusing the old
    // ID lets a late invalidated reply accidentally close a newer replacement.
    g_dbus_connection_call(connection, owner.c_str(), kPath, kName, "Notify",
        g_variant_new("(susss@as@a{sv}i)", app_name.c_str(), 0u, desktop_entry.c_str(), title.c_str(),
                      escaped ? escaped : body.c_str(), g_variant_builder_end(&actions),
                      g_variant_builder_end(&hints), -1),
        G_VARIANT_TYPE("(u)"), G_DBUS_CALL_FLAGS_NO_AUTO_START, kCallTimeoutMs, nullptr,
        [](GObject* object, GAsyncResult* result, gpointer data) {
          std::unique_ptr<Context> context(static_cast<Context*>(data));
          const auto self = context->self;
          const auto attempt = context->attempt;
          g_autoptr(GError) error = nullptr;
          g_autoptr(GVariant) value = g_dbus_connection_call_finish(G_DBUS_CONNECTION(object), result, &error);
          if (!value) {
            self->Finish(attempt, self->disposed ? LinuxNotificationError::kNotReady : LinuxNotificationError::kFailed, false);
            return;
          }
          guint32 id;
          g_variant_get(value, "(u)", &id);
          if (id == 0) { self->Finish(attempt, LinuxNotificationError::kFailed, false); return; }
          if (self->disposed || context->epoch != self->owner_epoch ||
              !self->gate.Current(attempt->ticket, self->IsFocused())) {
            self->Reject(attempt, context->owner, id);
            return;
          }
          self->Accept(attempt, context->owner, id);
        }, context);
  }

  void Accept(const std::shared_ptr<Attempt>& attempt, const std::string& destination,
              std::uint32_t id) {
    const PhysicalKey key{destination, id};
    if (delivered.count(key)) {
      // A conforming server never reuses an ID while that card is active. Do
      // not withdraw an unrelated retained card if a malformed server does so.
      Finish(attempt, LinuxNotificationError::kFailed, false);
      return;
    }
    const auto& post = attempt->ticket.post;
    std::optional<Delivered> remove;
    const auto prior = identifiers.find(post.identifier);
    if (prior != identifiers.end()) remove = delivered.at(prior->second);
    delivered[key] = {post, destination, id, attempt->sequence, false, {}};
    identifiers[post.identifier] = key;
    auto complete = [self = shared_from_this(), attempt, key](LinuxNotificationError error) {
      if (self->disposed || !self->gate.Current(attempt->ticket, self->IsFocused())) {
        const auto retained = self->delivered.find(key);
        if (retained != self->delivered.end() && retained->second.sequence == attempt->sequence) {
          self->Withdraw(retained->second, [self, attempt](LinuxNotificationError status) {
            self->Finish(attempt, status, false);
          });
        } else {
          self->Finish(attempt, error, false);
        }
        return;
      }
      // Notify accepted this current card. Failed cleanup of its predecessor
      // does not undo delivery; the retained old card still belongs to later
      // privacy-clear attempts and cannot route actions.
      self->Finish(attempt, LinuxNotificationError::kNone, true);
    };
    if (remove) Withdraw(*remove, std::move(complete));
    else complete(LinuxNotificationError::kNone);
  }

  void Dispose() {
    if (disposed) return;
    disposed = true;
    if (initialization_cancel) g_cancellable_cancel(initialization_cancel);
    gate.Dispose();
    activation.reset();
    actions_available = {};
    focused = {};
    if (proxy) g_signal_handlers_disconnect_by_data(proxy, this);
    CompleteSettings(LinuxNotificationError::kNotReady, {});
    for (const auto& [_, attempt] : pending) {
      auto callback = std::exchange(attempt->reply, {});
      if (callback) callback(LinuxNotificationError::kNotReady, false);
    }
    ClearMatching([](const auto&) { return true; }, [](LinuxNotificationError) {});
  }
};

LinuxNotifications::LinuxNotifications(GDBusConnection* connection, std::string app_name,
    std::string desktop_entry, Focused focused, ActionsAvailable actions_available) {
  if (!G_IS_DBUS_CONNECTION(connection) || !ValidText(app_name, 256) ||
      !ValidText(desktop_entry, 255) || desktop_entry.find('/') != std::string::npos)
    throw std::invalid_argument("Invalid native notification host identity.");
  state_ = std::make_shared<State>(connection, std::move(app_name), std::move(desktop_entry),
                                 std::move(focused), std::move(actions_available));
  state_->Initialize();
}

LinuxNotifications::~LinuxNotifications() { Dispose(); }
void LinuxNotifications::Settings(SettingsReply reply) {
  const auto self = state_;
  self->Settings(std::move(reply));
}

void LinuxNotifications::Configure(bool enabled, bool sound, bool clear_delivered, RevisionReply reply) {
  const auto self = state_;
  if (self->disposed) { reply(LinuxNotificationError::kNotReady, 0); return; }
  self->sound = sound;
  const auto revision = self->gate.Configure(enabled);
  if (clear_delivered) self->ClearMatching([](const auto&) { return true; },
      [reply = std::move(reply), revision](LinuxNotificationError error) { reply(error, revision); });
  else reply(LinuxNotificationError::kNone, revision);
}

void LinuxNotifications::ConfigureScope(std::string scope, bool enabled, bool sound,
    bool clear_delivered, RevisionReply reply) {
  const auto self = state_;
  if (self->disposed) { reply(LinuxNotificationError::kNotReady, 0); return; }
  if (!ValidText(scope) || !self->gate.HasScope(scope)) {
    reply(LinuxNotificationError::kInvalidInput, 0); return;
  }
  const auto revision = self->gate.ConfigureScope(scope, enabled, sound);
  if (clear_delivered) self->ClearMatching([scope](const auto& post) { return post.scope == scope; },
      [reply = std::move(reply), revision](LinuxNotificationError error) { reply(error, revision); });
  else reply(LinuxNotificationError::kNone, revision);
}

void LinuxNotifications::Bind(std::optional<std::string> scope, Done reply) {
  const auto self = state_;
  if (self->disposed) { reply(LinuxNotificationError::kNotReady); return; }
  if (scope && !ValidText(*scope)) { reply(LinuxNotificationError::kInvalidInput); return; }
  self->single_scope = scope;
  self->gate.Bind(scope);
  self->ClearMatching([scope](const auto& post) { return !scope || post.scope != *scope; }, std::move(reply));
  self->AnnounceActions(false);
}

void LinuxNotifications::BindScopes(std::set<std::string> scopes, Done reply) {
  const auto self = state_;
  if (self->disposed) { reply(LinuxNotificationError::kNotReady); return; }
  if (!ValidFields(scopes, kScopeLimit)) { reply(LinuxNotificationError::kInvalidInput); return; }
  self->single_scope = scopes.size() == 1 ? std::optional<std::string>(*scopes.begin()) : std::nullopt;
  self->gate.BindScopes(scopes);
  self->ClearMatching([scopes](const auto& post) { return !scopes.count(post.scope); }, std::move(reply));
  self->AnnounceActions(false);
}

void LinuxNotifications::UpdateView(std::optional<std::string> scope, std::set<std::string> targets) {
  const auto self = state_;
  if (self->disposed || !ValidFields(targets, kTargetLimit) || (scope && !ValidText(*scope))) return;
  const auto selected = scope ? scope : self->single_scope;
  if (selected) self->gate.UpdateView(*selected, std::move(targets), self->IsFocused());
}

void LinuxNotifications::UpdateFocus() {
  const auto self = state_;
  if (!self->disposed) self->gate.UpdateFocus(self->IsFocused());
}

void LinuxNotifications::Post(NotificationPost post, std::string title, std::string body,
    bool sound, std::uint64_t configuration, BoolReply reply) {
  const auto self = state_;
  self->Post(std::move(post), std::move(title), std::move(body), sound, configuration, std::move(reply));
}

void LinuxNotifications::MarkViewed(std::optional<std::string> scope, std::string target,
    std::vector<std::string> markers, Done reply) {
  const auto self = state_;
  if (self->disposed) { reply(LinuxNotificationError::kNotReady); return; }
  if (!ValidText(target) || !ValidFields(markers, kTargetLimit) || (scope && !ValidText(*scope))) {
    reply(LinuxNotificationError::kInvalidInput); return;
  }
  const auto selected = scope ? scope : self->single_scope;
  if (!selected) { reply(LinuxNotificationError::kNone); return; }
  self->gate.MarkViewed(*selected, markers);
  const std::set<std::string> read(markers.begin(), markers.end());
  self->ClearMatching([selected, target, read](const auto& post) {
    return post.scope == *selected && post.target == target && read.count(post.marker);
  }, std::move(reply));
}

void LinuxNotifications::ClearTarget(std::optional<std::string> scope, std::string target, Done reply) {
  const auto self = state_;
  if (self->disposed) { reply(LinuxNotificationError::kNotReady); return; }
  if (!ValidText(target) || (scope && !ValidText(*scope))) { reply(LinuxNotificationError::kInvalidInput); return; }
  const auto selected = scope ? scope : self->single_scope;
  if (!selected) { reply(LinuxNotificationError::kNone); return; }
  self->gate.Forget(*selected, target);
  self->ClearMatching([selected, target](const auto& post) { return post.scope == *selected && post.target == target; }, std::move(reply));
}

void LinuxNotifications::ClearScope(std::string scope, Done reply) {
  const auto self = state_;
  if (self->disposed) { reply(LinuxNotificationError::kNotReady); return; }
  if (!ValidText(scope)) { reply(LinuxNotificationError::kInvalidInput); return; }
  self->gate.ClearScope(scope);
  self->ClearMatching([scope](const auto& post) { return post.scope == scope; }, std::move(reply));
}

void LinuxNotifications::ClearAll(Done reply) {
  if (state_->disposed) { reply(LinuxNotificationError::kNotReady); return; }
  state_->gate.Clear();
  state_->ClearMatching([](const auto&) { return true; }, std::move(reply));
}

std::vector<NotificationAction> LinuxNotifications::TakeActions() { return state_->gate.TakeActions(); }
std::optional<std::string> LinuxNotifications::TakeActivationToken() {
  const auto selected = std::exchange(state_->activation, {});
  if (!selected || state_->disposed || !state_->gate.HasScope(selected->first.scope)) return std::nullopt;
  return selected->second;
}
void LinuxNotifications::Dispose() {
  const auto self = state_;
  if (self) self->Dispose();
}
}  // namespace desktop_services

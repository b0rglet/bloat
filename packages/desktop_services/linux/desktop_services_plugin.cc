#include "include/desktop_services/desktop_services_plugin.h"

#include <algorithm>
#include <cstdint>
#include <cstring>
#include <deque>
#include <exception>
#include <map>
#include <memory>
#include <mutex>
#include <optional>
#include <set>
#include <stdexcept>
#include <string>
#include <utility>
#include <vector>

#include "desktop_shell.h"
#include "linux_browser.h"
#include "linux_files.h"
#include "notifications.h"
#include "secret_store.h"

namespace desktop_services {
namespace {

// Account identifiers are opaque; all native ingress remains bounded even if
// the caller bypasses the public Dart wrapper.
constexpr std::size_t kMaximumPending = 128;
constexpr std::size_t kMaximumText = 65536;

FlValue* Field(FlValue* args, const char* name) {
  return args != nullptr && fl_value_get_type(args) == FL_VALUE_TYPE_MAP
             ? fl_value_lookup_string(args, name)
             : nullptr;
}

bool Text(FlValue* value, std::string& result, std::size_t maximum = 4096,
          bool allow_empty = false) {
  if (value == nullptr || fl_value_get_type(value) != FL_VALUE_TYPE_STRING) return false;
  const char* text = fl_value_get_string(value);
  const auto size = std::strlen(text);
  if ((!allow_empty && size == 0) || size > maximum ||
      !g_utf8_validate(text, static_cast<gssize>(size), nullptr)) return false;
  result.assign(text, size);
  return true;
}

bool Boolean(FlValue* value, bool& result) {
  if (value == nullptr || fl_value_get_type(value) != FL_VALUE_TYPE_BOOL) return false;
  result = fl_value_get_bool(value);
  return true;
}

bool OptionalScope(FlValue* args, std::optional<std::string>& result) {
  auto* value = Field(args, "scope");
  if (value == nullptr || fl_value_get_type(value) == FL_VALUE_TYPE_NULL) {
    result.reset();
    return true;
  }
  std::string scope;
  if (!Text(value, scope)) return false;
  result = std::move(scope);
  return true;
}

bool Strings(FlValue* value, std::vector<std::string>& result, std::size_t maximum) {
  if (value == nullptr || fl_value_get_type(value) != FL_VALUE_TYPE_LIST ||
      fl_value_get_length(value) > maximum) return false;
  for (std::size_t i = 0; i < fl_value_get_length(value); ++i) {
    std::string text;
    if (!Text(fl_value_get_list_value(value, i), text)) return false;
    result.push_back(std::move(text));
  }
  return true;
}

bool Bounded(FlValue* value, std::size_t& remaining, int depth = 0) {
  if (value == nullptr) return true;
  if (depth > 4 || remaining == 0) return false;
  --remaining;
  switch (fl_value_get_type(value)) {
    case FL_VALUE_TYPE_NULL:
    case FL_VALUE_TYPE_BOOL:
    case FL_VALUE_TYPE_INT: return true;
    case FL_VALUE_TYPE_STRING: {
      const auto length = std::strlen(fl_value_get_string(value));
      if (length > kMaximumText || length > remaining) return false;
      remaining -= length;
      return true;
    }
    case FL_VALUE_TYPE_LIST:
      if (fl_value_get_length(value) > 1000) return false;
      for (std::size_t i = 0; i < fl_value_get_length(value); ++i) {
        if (!Bounded(fl_value_get_list_value(value, i), remaining, depth + 1)) return false;
      }
      return true;
    case FL_VALUE_TYPE_MAP:
      if (fl_value_get_length(value) > 32) return false;
      for (std::size_t i = 0; i < fl_value_get_length(value); ++i) {
        if (!Bounded(fl_value_get_map_key(value, i), remaining, depth + 1) ||
            !Bounded(fl_value_get_map_value(value, i), remaining, depth + 1)) return false;
      }
      return true;
    default: return false;
  }
}

void Set(FlValue* map, const char* key, FlValue* value) {
  fl_value_set_string_take(map, key, value);
}

bool Integer(FlValue* value, std::int64_t minimum, std::int64_t maximum, std::int64_t& result) {
  if (value == nullptr || fl_value_get_type(value) != FL_VALUE_TYPE_INT) return false;
  result = fl_value_get_int(value);
  return result >= minimum && result <= maximum;
}

// The FlView with `id` inside `widget`, without descending into Flutter views.
FlView* FindView(GtkWidget* widget, std::int64_t id) {
  if (FL_IS_VIEW(widget)) return fl_view_get_id(FL_VIEW(widget)) == id ? FL_VIEW(widget) : nullptr;
  if (!GTK_IS_CONTAINER(widget)) return nullptr;
  FlView* found = nullptr;
  GList* children = gtk_container_get_children(GTK_CONTAINER(widget));
  for (GList* child = children; child != nullptr && found == nullptr; child = child->next)
    found = FindView(GTK_WIDGET(child->data), id);
  g_list_free(children);
  return found;
}

bool Bytes(FlValue* value, std::size_t maximum, std::vector<std::uint8_t>& result) {
  if (value == nullptr || fl_value_get_type(value) != FL_VALUE_TYPE_UINT8_LIST) return false;
  const auto length = fl_value_get_length(value);
  if (length == 0 || length > maximum) return false;
  const auto* bytes = fl_value_get_uint8_list(value);
  result.assign(bytes, bytes + length);
  return true;
}

FlValue* FileValues(const std::vector<LinuxFile>& files) {
  auto* values = fl_value_new_list();
  for (const auto& file : files) {
    auto* value = fl_value_new_map();
    Set(value, "name", fl_value_new_string(file.name.c_str()));
    Set(value, "mime", fl_value_new_string(file.mime.c_str()));
    if (file.id.empty()) {
      Set(value, "bytes", fl_value_new_uint8_list(file.bytes.data(), file.bytes.size()));
    } else {
      Set(value, "id", fl_value_new_string(file.id.c_str()));
      Set(value, "size", fl_value_new_int(static_cast<std::int64_t>(file.size)));
    }
    fl_value_append_take(values, value);
  }
  return values;
}

// Every engine in the process shares one storage thread, which serializes all
// Secret Service access. It is never destroyed: process exit ends it, even if
// it is waiting for the user to answer a keyring prompt.
LinuxStorageWorker* SharedStorage(const char* application_id, const char* name) {
  static LinuxStorageWorker* worker = nullptr;
  static std::string owner;
  if (worker == nullptr) {
    owner = application_id;
    worker = new LinuxStorageWorker(NewSecretServiceStore(owner, name == nullptr ? "" : name));
  }
  return owner == application_id ? worker : nullptr;
}

const char* StorageErrorCode(StoreError error) {
  return error == StoreError::kInvalid || error == StoreError::kLimit ? "invalidInput" : "failed";
}

const char* ErrorCode(LinuxNotificationError error) {
  switch (error) {
    case LinuxNotificationError::kNone: return nullptr;
    case LinuxNotificationError::kUnsupported: return "unsupported";
    case LinuxNotificationError::kInvalidInput: return "invalidInput";
    case LinuxNotificationError::kNotReady: return "notReady";
    case LinuxNotificationError::kFailed: return "failed";
  }
  return "failed";
}

class Services : public std::enable_shared_from_this<Services> {
 public:
  explicit Services(FlView* view) {
    g_weak_ref_init(&engine_, view != nullptr && FL_IS_VIEW(view)
                                  ? G_OBJECT(fl_view_get_engine(view)) : nullptr);
    GtkWidget* top = view == nullptr ? nullptr : gtk_widget_get_toplevel(GTK_WIDGET(view));
    g_weak_ref_init(&window_, top != nullptr && GTK_IS_WINDOW(top) ? G_OBJECT(top) : nullptr);
    g_weak_ref_init(&events_, nullptr);
    if (top != nullptr && GTK_IS_WINDOW(top)) {
      focus_handler_ = g_signal_connect(top, "notify::is-active", G_CALLBACK(FocusChanged), this);
      destroy_handler_ = g_signal_connect(top, "destroy", G_CALLBACK(WindowDestroyed), this);
    }
    // An approved quit exits during GApplication shutdown without disposing
    // plugins. Its handlers run before the host's own shutdown, so a named
    // export staging file is removed first.
    static std::once_flag shutdown_hook;
    std::call_once(shutdown_hook, [] {
      if (auto* application = g_application_get_default()) {
        g_signal_connect(application, "shutdown",
                         G_CALLBACK(+[](GApplication*, gpointer) { DiscardUnpublishedExports(); }),
                         nullptr);
      }
    });
    // Files are disposed with this object, so the drop callback cannot outlive it.
    files_ = std::make_unique<LinuxFiles>(
        top != nullptr && GTK_IS_WINDOW(top) ? GTK_WINDOW(top) : nullptr,
        view == nullptr ? nullptr : GTK_WIDGET(view),
        [this](LinuxFileResult result, LinuxDropContext context) {
          FilesDropped(std::move(result), std::move(context));
        });
  }

  ~Services() {
    Dispose();
    g_autoptr(GObject) window = G_OBJECT(g_weak_ref_get(&window_));
    if (window != nullptr) {
      if (focus_handler_ != 0) g_signal_handler_disconnect(window, focus_handler_);
      if (destroy_handler_ != 0) g_signal_handler_disconnect(window, destroy_handler_);
    }
    g_weak_ref_clear(&events_);
    g_weak_ref_clear(&window_);
    g_weak_ref_clear(&engine_);
    g_clear_object(&connection_cancel_);
  }

  void SetEvents(FlEventChannel* channel) { g_weak_ref_set(&events_, G_OBJECT(channel)); }
  void SetNotificationOwner(bool owner) { notification_owner_ = owner; }

  FlMethodErrorResponse* Listen(bool listening) {
    if (disposed_) return fl_method_error_response_new("notReady", "Desktop services have closed.", nullptr);
    listening_ = listening;
    if (listening) {
      PublishFocus();
      // A stream can be attached after an OS action arrived. Announce the
      // existing queue without granting it a new navigation intent.
      PublishActions(false);
    }
    return nullptr;
  }

  void Handle(FlMethodCall* call) {
    const std::string method = fl_method_call_get_name(call);
    auto* args = fl_method_call_get_args(call);
    if (disposed_) {
      fl_method_call_respond_error(call, "notReady", "Desktop services have closed.", nullptr, nullptr);
      return;
    }
    if (method == "files.copyImage") {
      auto* width = Field(args, "width");
      auto* height = Field(args, "height");
      auto* pixels = Field(args, "rgba");
      const auto w = width && fl_value_get_type(width) == FL_VALUE_TYPE_INT ? fl_value_get_int(width) : 0;
      const auto h = height && fl_value_get_type(height) == FL_VALUE_TYPE_INT ? fl_value_get_int(height) : 0;
      if (w <= 0 || h <= 0 || w > 8192 || h > 8192 || w * h > 16777216 ||
          !pixels || fl_value_get_type(pixels) != FL_VALUE_TYPE_UINT8_LIST ||
          fl_value_get_length(pixels) != static_cast<std::size_t>(w * h * 4)) {
        fl_method_call_respond_error(call, "invalidInput", "Invalid clipboard image.", nullptr, nullptr);
        return;
      }
      std::int64_t view = 0;
      if (Field(args, "viewId") != nullptr && !Integer(Field(args, "viewId"), 0, INT64_MAX, view)) {
        fl_method_call_respond_error(call, "invalidInput", "Invalid desktop view identifier.", nullptr, nullptr);
        return;
      }
      if (!gdk_display_get_default()) {
        fl_method_call_respond_error(call, "notReady", "A desktop clipboard is required.", nullptr, nullptr);
        return;
      }
      g_autoptr(GBytes) bytes = g_bytes_new(fl_value_get_uint8_list(pixels), w * h * 4);
      g_autoptr(GdkPixbuf) image = gdk_pixbuf_new_from_bytes(bytes, GDK_COLORSPACE_RGB, TRUE,
          8, static_cast<int>(w), static_cast<int>(h), static_cast<int>(w * 4));
      auto* clipboard = gtk_clipboard_get(GDK_SELECTION_CLIPBOARD);
      gtk_clipboard_set_image(clipboard, image);
      gtk_clipboard_set_can_store(clipboard, nullptr, 0);
      fl_method_call_respond_success(call, nullptr, nullptr);
      return;
    }
    // Storage values may exceed the notification/control request budget.
    if (method.rfind("storage.", 0) == 0) {
      Storage(call, method, args);
      return;
    }
    // File payloads are outside the notification/control request budget.
    if (method.rfind("files.", 0) == 0) {
      Files(call, method, args);
      return;
    }
    std::size_t bytes = 256 * 1024;
    if (!Bounded(args, bytes)) {
      fl_method_call_respond_error(call, "invalidInput", "Invalid or oversized desktop request.", nullptr, nullptr);
      return;
    }
    if (Field(args, "viewId") != nullptr) {
      fl_method_call_respond_error(call, "unsupported", "Explicit windows are not supported on Linux.", nullptr, nullptr);
      return;
    }
    // Teardown must remain admissible when all asynchronous request slots are
    // occupied; it settles those callers instead of joining their queue.
    if (method == "dispose") {
      g_autoptr(GError) error = nullptr;
      fl_method_call_respond_success(call, nullptr, &error);
      Dispose();
      return;
    }
    if (pending_.size() >= kMaximumPending) {
      fl_method_call_respond_error(call, "notReady", "Too many desktop requests are pending.", nullptr, nullptr);
      return;
    }
    const auto id = ++next_request_;
    pending_.emplace(id, FL_METHOD_CALL(g_object_ref(call)));
    if (method == "capabilities") {
      g_autoptr(GObject) window = G_OBJECT(g_weak_ref_get(&window_));
      g_autoptr(FlValue) value = fl_value_new_map();
      Set(value, "notifications", fl_value_new_bool(notification_owner_));
      Set(value, "window", fl_value_new_bool(window != nullptr));
      Set(value, "files", fl_value_new_bool(gdk_display_get_default() != nullptr));
      Set(value, "authentication", fl_value_new_bool(Browser().Available()));
      Finish(id, value);
    } else if (method.rfind("authentication.", 0) == 0) {
      Authentication(id, method, args);
    } else if (method.rfind("window.", 0) == 0) {
      Window(id, method, args);
    } else if (method == "notifications.openSettings") {
      OpenSettings(id);
    } else if (method.rfind("notifications.", 0) == 0) {
      if (!notification_owner_) {
        Fail(id, "notReady", "Another engine owns desktop notifications.");
      } else if (notifications_) {
        Notification(id, method, args);
      } else {
        waiting_.push_back(id);
        Connect();
      }
    } else {
      Fail(id, "unsupported", "This desktop operation is not implemented on Linux.");
    }
  }

 private:
  GWeakRef window_, events_, engine_;
  gulong focus_handler_ = 0, destroy_handler_ = 0;
  GCancellable* connection_cancel_ = nullptr;
  guint connection_timeout_ = 0;
  bool connecting_ = false, disposed_ = false, listening_ = false, notification_owner_ = false;
  // The user's badge preference; the count is hidden while it is off.
  bool badge_enabled_ = false;
  std::uint64_t next_request_ = 0;
  std::map<std::uint64_t, FlMethodCall*> pending_;
  std::deque<std::uint64_t> waiting_;
  std::unique_ptr<LinuxNotifications> notifications_;
  std::unique_ptr<LinuxLauncherBadge> badge_;
  std::unique_ptr<LinuxFiles> files_;
  std::unique_ptr<LinuxBrowserSignIn> browser_;

  static void FocusChanged(GObject*, GParamSpec*, gpointer data) {
    auto* self = static_cast<Services*>(data);
    if (self->notifications_) self->notifications_->UpdateFocus();
    self->PublishFocus();
  }
  static void WindowDestroyed(GtkWidget*, gpointer data) {
    static_cast<Services*>(data)->Dispose();
  }

  bool Focused() {
    g_autoptr(GObject) window = G_OBJECT(g_weak_ref_get(&window_));
    return window != nullptr && gtk_window_is_active(GTK_WINDOW(window)) &&
           gtk_widget_get_visible(GTK_WIDGET(window));
  }

  void Event(FlValue* event) {
    if (disposed_ || !listening_) return;
    g_autoptr(GObject) channel = G_OBJECT(g_weak_ref_get(&events_));
    if (channel != nullptr) {
      g_autoptr(GError) error = nullptr;
      fl_event_channel_send(FL_EVENT_CHANNEL(channel), event, nullptr, &error);
    }
  }
  void PublishFocus() {
    g_autoptr(FlValue) event = fl_value_new_map();
    Set(event, "type", fl_value_new_string("focus"));
    Set(event, "focused", fl_value_new_bool(Focused()));
    Event(event);
  }
  void PublishActions(bool fresh) {
    // An admitted OS click must reveal the host even while Dart waits for
    // account/room readiness. Replaying a queued-action wakeup is not a click.
    if (fresh && !disposed_) ShowWindow();
    g_autoptr(FlValue) event = fl_value_new_map();
    Set(event, "type", fl_value_new_string("actionsAvailable"));
    Set(event, "newAction", fl_value_new_bool(fresh));
    Event(event);
  }

  void ShowWindow() {
    g_autoptr(GObject) object = G_OBJECT(g_weak_ref_get(&window_));
    if (object == nullptr) return;
    auto* window = GTK_WINDOW(object);
    if (notifications_) {
      if (auto token = notifications_->TakeActivationToken())
        gtk_window_set_startup_id(window, token->c_str());
    }
    if (auto* app = gtk_window_get_application(window)) {
      // The host also cancels a pending quit and restores its Dart owners.
      g_application_activate(G_APPLICATION(app));
    } else {
      gtk_window_deiconify(window);
      gtk_window_present(window);
    }
  }

  void Finish(std::uint64_t id, FlValue* value = nullptr, const char* code = nullptr,
              const char* message = nullptr) {
    const auto found = pending_.find(id);
    if (found == pending_.end()) return;
    g_autoptr(FlMethodCall) call = found->second;
    pending_.erase(found);
    g_autoptr(GError) error = nullptr;
    if (code == nullptr) fl_method_call_respond_success(call, value, &error);
    else fl_method_call_respond_error(call, code, message, nullptr, &error);
  }
  void Fail(std::uint64_t id, const char* code, const char* message) {
    Finish(id, nullptr, code, message);
  }
  void Invalid(std::uint64_t id) { Fail(id, "invalidInput", "Invalid desktop request."); }
  LinuxNotifications::Done Done(std::uint64_t id) {
    return [weak = weak_from_this(), id](LinuxNotificationError error) {
      if (auto self = weak.lock()) self->Finish(id, nullptr, ErrorCode(error), "The notification operation failed.");
    };
  }
  LinuxNotifications::RevisionReply Revision(std::uint64_t id) {
    return [weak = weak_from_this(), id](LinuxNotificationError error, std::uint64_t revision) {
      if (auto self = weak.lock()) {
        g_autoptr(FlValue) value = fl_value_new_int(static_cast<std::int64_t>(revision));
        self->Finish(id, value, ErrorCode(error), "The notification configuration could not be updated.");
      }
    };
  }

  void Dispose() {
    if (disposed_) return;
    disposed_ = true;
    if (connection_timeout_ != 0) { g_source_remove(connection_timeout_); connection_timeout_ = 0; }
    if (connection_cancel_) g_cancellable_cancel(connection_cancel_);
    if (notifications_) notifications_->Dispose();
    badge_.reset();
    // Settles every file request (as cancelled) and removes unfinished exports.
    if (files_) files_->Dispose();
    if (browser_) browser_->Dispose();
    while (!pending_.empty()) Fail(pending_.begin()->first, "notReady", "Desktop services have closed.");
    waiting_.clear();
    if (listening_) {
      g_autoptr(GObject) channel = G_OBJECT(g_weak_ref_get(&events_));
      if (channel != nullptr) {
        g_autoptr(GError) error = nullptr;
        fl_event_channel_send_end_of_stream(FL_EVENT_CHANNEL(channel), nullptr, &error);
      }
    }
    listening_ = false;
  }

  void Connect() {
    if (connecting_ || disposed_) return;
    connecting_ = true;
    g_clear_object(&connection_cancel_);
    connection_cancel_ = g_cancellable_new();
    auto* weak = new std::weak_ptr<Services>(weak_from_this());
    connection_timeout_ = g_timeout_add_full(G_PRIORITY_DEFAULT, 5000,
        [](gpointer data) -> gboolean {
          if (auto self = static_cast<std::weak_ptr<Services>*>(data)->lock()) {
            self->connection_timeout_ = 0;
            g_cancellable_cancel(self->connection_cancel_);
          }
          return G_SOURCE_REMOVE;
        }, new std::weak_ptr<Services>(weak_from_this()),
        [](gpointer data) { delete static_cast<std::weak_ptr<Services>*>(data); });
    g_bus_get(G_BUS_TYPE_SESSION, connection_cancel_, [](GObject*, GAsyncResult* result, gpointer data) {
      std::unique_ptr<std::weak_ptr<Services>> weak(static_cast<std::weak_ptr<Services>*>(data));
      g_autoptr(GError) error = nullptr;
      g_autoptr(GDBusConnection) connection = g_bus_get_finish(result, &error);
      if (auto self = weak->lock()) {
        if (self->connection_timeout_ != 0) { g_source_remove(self->connection_timeout_); self->connection_timeout_ = 0; }
        self->connecting_ = false;
        if (self->disposed_) return;
        auto waiting = std::move(self->waiting_);
        self->waiting_.clear();
        if (connection == nullptr) {
          for (auto id : waiting) self->Fail(id, "notReady", "The desktop session bus is unavailable.");
          return;
        }
        auto* application = g_application_get_default();
        const char* identifier = application == nullptr ? nullptr : g_application_get_application_id(application);
        const char* name = g_get_application_name();
        if (identifier == nullptr || name == nullptr) {
          for (auto id : waiting) self->Fail(id, "notReady", "The host application identity is unavailable.");
          return;
        }
        try {
          self->notifications_ = std::make_unique<LinuxNotifications>(connection, name, identifier,
              [owner = self->weak_from_this()] { auto live = owner.lock(); return live && live->Focused(); },
              [owner = self->weak_from_this()](bool fresh) { if (auto live = owner.lock()) live->PublishActions(fresh); });
          self->badge_ = std::make_unique<LinuxLauncherBadge>(connection, std::string(identifier) + ".desktop");
        } catch (const std::exception&) {
          for (auto id : waiting) self->Fail(id, "notReady", "The host notification service could not be initialized.");
          return;
        }
        for (auto id : waiting) {
          const auto found = self->pending_.find(id);
          if (found != self->pending_.end()) self->Notification(id,
              fl_method_call_get_name(found->second), fl_method_call_get_args(found->second));
        }
      }
    }, weak);
  }

  // Opaque records in the Secret Service, unscoped like Windows. Libsecret and
  // any unlock prompt run on the storage thread; this thread only validates and
  // later delivers the reply.
  void Storage(FlMethodCall* call, const std::string& method, FlValue* args) {
    const bool read = method == "storage.read", write = method == "storage.write";
    if (!read && !write && method != "storage.delete") {
      fl_method_call_respond_error(call, "unsupported", "This storage operation is not implemented on Linux.", nullptr, nullptr);
      return;
    }
    auto* scope = Field(args, "scope");
    if (scope != nullptr && fl_value_get_type(scope) != FL_VALUE_TYPE_NULL) {
      fl_method_call_respond_error(call, "unsupported", "Scoped secure storage is not supported on Linux.", nullptr, nullptr);
      return;
    }
    std::string key, value;
    if (!Text(Field(args, "key"), key, ProtectedStore::kMaxKey) ||
        key.rfind("desktop_services.", 0) == 0 ||
        (write && !Text(Field(args, "value"), value, ProtectedStore::kMaxValue, true))) {
      Wipe(value.data(), value.size());
      fl_method_call_respond_error(call, "invalidInput", "Invalid secure storage request.", nullptr, nullptr);
      return;
    }
    auto* application = g_application_get_default();
    const char* identifier = application == nullptr ? nullptr : g_application_get_application_id(application);
    auto* storage = identifier == nullptr ? nullptr : SharedStorage(identifier, g_get_application_name());
    if (storage == nullptr) {
      Wipe(value.data(), value.size());
      fl_method_call_respond_error(call, "notReady", "The host application identity is unavailable.", nullptr, nullptr);
      return;
    }
    if (pending_.size() >= kMaximumPending) {
      Wipe(value.data(), value.size());
      fl_method_call_respond_error(call, "notReady", "Too many desktop requests are pending.", nullptr, nullptr);
      return;
    }
    const auto id = ++next_request_;
    pending_.emplace(id, FL_METHOD_CALL(g_object_ref(call)));
    storage->Submit(read ? LinuxStoreOperation::kRead
                         : write ? LinuxStoreOperation::kWrite : LinuxStoreOperation::kDelete,
        std::move(key), std::move(value),
        [weak = weak_from_this(), id](std::optional<StoreError> error,
                                      const std::optional<std::string>& result) {
          auto self = weak.lock();
          if (!self) return;
          if (error) {
            self->Fail(id, StorageErrorCode(*error), StoreFailure(*error).what());
          } else if (result) {
            g_autoptr(FlValue) text = fl_value_new_string(result->c_str());
            self->Finish(id, text);
          } else {
            self->Finish(id);
          }
        });
  }

  // The host application exists by the time Dart can ask for sign-in.
  LinuxBrowserSignIn& Browser() {
    if (!browser_) browser_ = std::make_unique<LinuxBrowserSignIn>(g_application_get_default());
    return *browser_;
  }

  void Authentication(std::uint64_t id, const std::string& method, FlValue* args) {
    if (method == "authentication.cancel") {
      Browser().Cancel();
      Finish(id);
      return;
    }
    if (method != "authentication.start") {
      Fail(id, "unsupported", "This authentication operation is not implemented on Linux.");
      return;
    }
    std::string url, callback;
    if (!Text(Field(args, "url"), url, 16384) || !Text(Field(args, "callback"), callback, 16384)) {
      Invalid(id);
      return;
    }
    auto* display = gdk_display_get_default();
    g_autoptr(GdkAppLaunchContext) context =
        display == nullptr ? nullptr : gdk_display_get_app_launch_context(display);
    Browser().Start(url, callback, context == nullptr ? nullptr : G_APP_LAUNCH_CONTEXT(context),
        [weak = weak_from_this(), id](std::optional<std::string> uri, const char* code,
                                      const char* message) {
          auto self = weak.lock();
          if (uri) {
            if (self) {
              g_autoptr(FlValue) value = fl_value_new_string(uri->c_str());
              self->Finish(id, value);
            }
            Wipe(uri->data(), uri->size());
          } else if (self) {
            self->Fail(id, code, message);
          }
        });
  }

  void FilesDropped(LinuxFileResult result, LinuxDropContext context) {
    g_autoptr(FlValue) event = fl_value_new_map();
    auto* captured = fl_value_new_map();
    Set(captured, "context", fl_value_new_string(context.context.c_str()));
    Set(captured, "epoch", fl_value_new_int(context.epoch));
    Set(event, "context", captured);
    if (result.status == LinuxFileResult::Status::kFailed) {
      Set(event, "type", fl_value_new_string("dropError"));
      Set(event, "message", fl_value_new_string(result.error.c_str()));
    } else {
      Set(event, "type", fl_value_new_string("files"));
      Set(event, "files", FileValues(result.files));
    }
    Event(event);
  }

  // Dialogs, clipboard files and exports. Validation happens here; LinuxFiles
  // runs one operation at a time and performs file I/O off this thread.
  void Files(FlMethodCall* call, const std::string& method, FlValue* args) {
    auto refuse = [call](const char* code, const char* message) {
      fl_method_call_respond_error(call, code, message, nullptr, nullptr);
    };
    // A window of this engine (Settings, About) may make the request; its
    // dialogs belong to that window. Drops target the main window only.
    GtkWindow* requester = nullptr;
    if (auto* field = Field(args, "viewId")) {
      std::int64_t view = 0;
      if (!Integer(field, 0, INT64_MAX, view)) {
        refuse("invalidInput", "Invalid desktop view identifier.");
        return;
      }
      if (method == "files.dropContext") {
        refuse("unsupported", "On Linux only the main window accepts file drops.");
        return;
      }
      requester = ViewWindow(view);
    }
    if (method == "files.dropContext") {
      auto* value = Field(args, "context");
      std::string context;
      std::int64_t epoch = 0;
      if (value == nullptr || fl_value_get_type(value) == FL_VALUE_TYPE_NULL) {
        files_->SetDropContext(std::nullopt);
      } else if (fl_value_get_type(value) == FL_VALUE_TYPE_MAP &&
                 Text(Field(value, "context"), context) &&
                 Integer(Field(value, "epoch"), 0, INT64_MAX, epoch)) {
        files_->SetDropContext(LinuxDropContext{std::move(context), epoch});
      } else {
        refuse("invalidInput", "Invalid file drop context.");
        return;
      }
      fl_method_call_respond_success(call, nullptr, nullptr);
      return;
    }
    enum class Kind { kSelect, kSave, kBegin, kUpdate, kRead, kClose } kind;
    if (method == "files.pick" || method == "files.paste") kind = Kind::kSelect;
    else if (method == "files.save") kind = Kind::kSave;
    else if (method == "files.beginSave") kind = Kind::kBegin;
    else if (method == "files.writeSave" || method == "files.commitSave" || method == "files.cancelSave")
      kind = Kind::kUpdate;
    else if (method == "files.read") kind = Kind::kRead;
    else if (method == "files.closeRead") kind = Kind::kClose;
    else {
      refuse("unsupported", "This file operation is not implemented on Linux.");
      return;
    }
    std::string text;
    std::vector<std::uint8_t> bytes;
    std::int64_t offset = 0, length = 0;
    const bool valid = [&] {
      switch (kind) {
        case Kind::kSelect: return true;
        case Kind::kSave:
          return Text(Field(args, "name"), text, 1024) &&
                 Bytes(Field(args, "bytes"), LinuxFiles::kMaxBytes, bytes);
        case Kind::kBegin: return Text(Field(args, "name"), text, 1024);
        case Kind::kUpdate:
          return Text(Field(args, "id"), text, 1024) &&
                 (method != "files.writeSave" || Bytes(Field(args, "bytes"), LinuxFiles::kMaxChunk, bytes));
        case Kind::kRead:
          return Text(Field(args, "id"), text, 128) && Integer(Field(args, "offset"), 0, INT64_MAX, offset) &&
                 Integer(Field(args, "length"), 1, LinuxFiles::kMaxChunk, length);
        case Kind::kClose: return Text(Field(args, "id"), text, 128);
      }
      return false;
    }();
    if (!valid) {
      refuse("invalidInput", "Invalid file request.");
      return;
    }
    const bool interactive = kind == Kind::kSelect || kind == Kind::kSave || kind == Kind::kBegin;
    if (interactive && gdk_display_get_default() == nullptr) {
      refuse("notReady", "File dialogs and the clipboard require a desktop session.");
      return;
    }
    if (pending_.size() >= kMaximumPending) {
      refuse("notReady", "Too many desktop requests are pending.");
      return;
    }
    const auto id = ++next_request_;
    pending_.emplace(id, FL_METHOD_CALL(g_object_ref(call)));
    auto done = [weak = weak_from_this(), id, kind](LinuxFileResult result) {
      auto self = weak.lock();
      if (!self) return;
      using Status = LinuxFileResult::Status;
      if (result.status == Status::kFailed) {
        self->Fail(id, "failed", result.error.c_str());
      } else if (kind == Kind::kSave) {
        g_autoptr(FlValue) saved = fl_value_new_bool(result.status == Status::kSucceeded);
        self->Finish(id, saved);
      } else if (kind == Kind::kBegin) {
        g_autoptr(FlValue) transfer = result.status == Status::kSucceeded
            ? fl_value_new_string(result.transfer.c_str()) : fl_value_new_null();
        self->Finish(id, transfer);
      } else if (result.status == Status::kCancelled) {
        self->Fail(id, "cancelled", kind == Kind::kSelect ? "File selection was cancelled."
                                                          : "The file operation was cancelled.");
      } else if (kind == Kind::kSelect) {
        g_autoptr(FlValue) files = FileValues(result.files);
        self->Finish(id, files);
      } else if (kind == Kind::kRead) {
        if (result.files.empty()) {
          self->Fail(id, "failed", "The file source could not be read.");
          return;
        }
        const auto& chunk = result.files.front().bytes;
        g_autoptr(FlValue) value = fl_value_new_uint8_list(chunk.data(), chunk.size());
        self->Finish(id, value);
      } else {
        self->Finish(id);
      }
    };
    bool started = false;
    try {
      switch (kind) {
        case Kind::kSelect:
          started = method == "files.pick" ? files_->Pick(done, requester) : files_->Paste(done);
          break;
        case Kind::kSave: started = files_->Save(std::move(text), std::move(bytes), done, requester); break;
        case Kind::kBegin: started = files_->BeginSave(std::move(text), done, requester); break;
        case Kind::kUpdate:
          started = files_->UpdateSave(method == "files.writeSave" ? LinuxSaveOperation::kWrite
                                       : method == "files.commitSave" ? LinuxSaveOperation::kCommit
                                                                      : LinuxSaveOperation::kCancel,
                                       std::move(text), std::move(bytes), done);
          break;
        case Kind::kRead:
        case Kind::kClose:
          started = files_->ReadSource(std::move(text), static_cast<std::uint64_t>(offset),
                                       static_cast<std::uint32_t>(length), kind == Kind::kClose, done);
          break;
      }
    } catch (const std::invalid_argument& error) {
      Fail(id, "invalidInput", error.what());
      return;
    } catch (const std::exception&) {
      Fail(id, "failed", "The file operation could not start.");
      return;
    }
    if (!started) Fail(id, "notReady", "File operations are unavailable.");
  }

  // The toplevel of this engine's Flutter view `id`, or null when that window
  // has closed (a streamed save can outlive it) or is not this engine's.
  GtkWindow* ViewWindow(std::int64_t id) {
    g_autoptr(GObject) engine = G_OBJECT(g_weak_ref_get(&engine_));
    if (engine == nullptr) return nullptr;
    g_autoptr(GList) toplevels = gtk_window_list_toplevels();
    for (GList* item = toplevels; item != nullptr; item = item->next) {
      FlView* view = FindView(GTK_WIDGET(item->data), id);
      if (view != nullptr && G_OBJECT(fl_view_get_engine(view)) == engine)
        return GTK_WINDOW(item->data);
    }
    return nullptr;
  }

  // Notification presentation (banners, lock screen, sound) belongs to the
  // desktop. Open its notification settings for the current desktop only.
  void OpenSettings(std::uint64_t id) {
    auto* display = gdk_display_get_default();
    g_autoptr(GdkAppLaunchContext) context =
        display == nullptr ? nullptr : gdk_display_get_app_launch_context(display);
    switch (OpenNotificationSettings(context == nullptr ? nullptr : G_APP_LAUNCH_CONTEXT(context))) {
      case SettingsLaunch::kOpened: Finish(id); break;
      case SettingsLaunch::kUnavailable:
        Fail(id, "unsupported", "Open notification settings in your desktop's settings application.");
        break;
      case SettingsLaunch::kFailed:
        Fail(id, "failed", "The desktop's notification settings could not be opened.");
        break;
    }
  }

  void Window(std::uint64_t id, const std::string& method, FlValue* args) {
    g_autoptr(GObject) object = G_OBJECT(g_weak_ref_get(&window_));
    if (object == nullptr) { Fail(id, "notReady", "The desktop window is unavailable."); return; }
    auto* window = GTK_WINDOW(object);
    if (method == "window.state") {
      g_autoptr(FlValue) value = fl_value_new_map();
      Set(value, "focused", fl_value_new_bool(Focused()));
      Set(value, "visible", fl_value_new_bool(gtk_widget_get_visible(GTK_WIDGET(window))));
      Finish(id, value);
    } else if (method == "window.show") {
      ShowWindow();
      Finish(id);
    } else if (method == "window.close") {
      Finish(id);
      gtk_window_close(window);
    } else if (method == "window.appearance") {
      bool dark = false;
      auto* color = Field(args, "backgroundArgb");
      if (!Boolean(Field(args, "dark"), dark) || color == nullptr ||
          fl_value_get_type(color) != FL_VALUE_TYPE_INT ||
          fl_value_get_int(color) < 0xff000000LL || fl_value_get_int(color) > 0xffffffffLL) {
        Invalid(id); return;
      }
      // GTK owns title-bar drawing. This setting affects this process, never
      // the user's desktop theme; Flutter paints its own opaque content.
      g_object_set(gtk_widget_get_settings(GTK_WIDGET(window)),
                   "gtk-application-prefer-dark-theme", dark, nullptr);
      Finish(id);
    } else Fail(id, "unsupported", "This window operation is not implemented on Linux.");
  }

  void Notification(std::uint64_t id, const std::string& method, FlValue* args) {
    if (disposed_ || !pending_.contains(id)) return;
    if (method == "notifications.settings" || method == "notifications.requestAuthorization") {
      notifications_->Settings([weak = weak_from_this(), id](LinuxNotificationError error, LinuxNotificationSettings settings) {
        if (auto self = weak.lock()) {
          g_autoptr(FlValue) value = fl_value_new_map();
          Set(value, "permission", fl_value_new_string(settings.available ? "authorized" : "unsupported"));
          Set(value, "alerts", fl_value_new_bool(settings.available));
          Set(value, "sound", fl_value_new_bool(settings.sound));
          // Docks that implement launcher entries show the count; others
          // ignore it, so a badge is never a delivery guarantee.
          Set(value, "badge", fl_value_new_bool(true));
          self->Finish(id, value, ErrorCode(error), "Desktop notification settings are unavailable.");
        }
      });
    } else if (method == "notifications.configure" || method == "notifications.configureScope") {
      bool enabled, sound, badge, clear;
      if (!Boolean(Field(args, "enabled"), enabled) || !Boolean(Field(args, "sound"), sound) ||
          !Boolean(Field(args, "badge"), badge) || !Boolean(Field(args, "clearDelivered"), clear)) {
        Invalid(id); return;
      }
      if (method == "notifications.configure") {
        badge_enabled_ = enabled && badge;
        if (!badge_enabled_) badge_->Set(0);
        notifications_->Configure(enabled, sound, clear, Revision(id));
      }
      else {
        std::string scope;
        if (!Text(Field(args, "scope"), scope)) { Invalid(id); return; }
        notifications_->ConfigureScope(std::move(scope), enabled, sound, clear, Revision(id));
      }
    } else if (method == "notifications.scope") {
      std::optional<std::string> scope;
      if (!OptionalScope(args, scope)) { Invalid(id); return; }
      // The new owner publishes its own count, as on Windows.
      badge_->Set(0);
      notifications_->Bind(std::move(scope), Done(id));
    } else if (method == "notifications.scopes") {
      std::vector<std::string> scopes;
      if (!Strings(Field(args, "scopes"), scopes, 64)) { Invalid(id); return; }
      notifications_->BindScopes({scopes.begin(), scopes.end()}, Done(id));
    } else if (method == "notifications.view") {
      std::optional<std::string> scope;
      std::vector<std::string> targets;
      if (!OptionalScope(args, scope) || !Strings(Field(args, "targets"), targets, 64)) { Invalid(id); return; }
      notifications_->UpdateView(std::move(scope), {targets.begin(), targets.end()});
      Finish(id);
    } else if (method == "notifications.post") {
      NotificationPost post;
      std::string title, body;
      bool sound;
      auto* revision = Field(args, "configuration");
      if (!Text(Field(args, "identifier"), post.identifier) || !Text(Field(args, "scope"), post.scope) ||
          !Text(Field(args, "target"), post.target) || !Text(Field(args, "marker"), post.marker) ||
          !Text(Field(args, "visibilityTarget"), post.visibility_target) ||
          !Text(Field(args, "title"), title, 8192, true) || !Text(Field(args, "body"), body, kMaximumText, true) ||
          !Boolean(Field(args, "sound"), sound) || revision == nullptr ||
          fl_value_get_type(revision) != FL_VALUE_TYPE_INT || fl_value_get_int(revision) < 0) {
        Invalid(id); return;
      }
      notifications_->Post(std::move(post), std::move(title), std::move(body), sound,
          static_cast<std::uint64_t>(fl_value_get_int(revision)),
          [weak = weak_from_this(), id](LinuxNotificationError error, bool accepted) {
            if (auto self = weak.lock()) {
              g_autoptr(FlValue) value = fl_value_new_bool(accepted);
              self->Finish(id, value, ErrorCode(error), "The notification could not be delivered.");
            }
          });
    } else if (method == "notifications.markViewed" || method == "notifications.clearTarget") {
      std::optional<std::string> scope;
      std::string target;
      if (!OptionalScope(args, scope) || !Text(Field(args, "target"), target)) { Invalid(id); return; }
      if (method == "notifications.clearTarget") notifications_->ClearTarget(std::move(scope), std::move(target), Done(id));
      else {
        std::vector<std::string> markers;
        if (!Strings(Field(args, "markers"), markers, 1000)) { Invalid(id); return; }
        notifications_->MarkViewed(std::move(scope), std::move(target), std::move(markers), Done(id));
      }
    } else if (method == "notifications.clearScope") {
      std::string scope;
      if (!Text(Field(args, "scope"), scope)) { Invalid(id); return; }
      notifications_->ClearScope(std::move(scope), Done(id));
    } else if (method == "notifications.clearAll") notifications_->ClearAll(Done(id));
    else if (method == "notifications.badge") {
      auto* count = Field(args, "count");
      if (count == nullptr || fl_value_get_type(count) != FL_VALUE_TYPE_INT ||
          fl_value_get_int(count) < 0 || fl_value_get_int(count) > 2147483647) {
        Invalid(id); return;
      }
      if (badge_->Set(badge_enabled_ ? fl_value_get_int(count) : 0)) Finish(id);
      else Fail(id, "failed", "The application badge could not be updated.");
    }
    else if (method == "notifications.takeActions") {
      g_autoptr(FlValue) value = fl_value_new_list();
      for (const auto& action : notifications_->TakeActions()) {
        auto* entry = fl_value_new_map();
        Set(entry, "scope", fl_value_new_string(action.scope.c_str()));
        Set(entry, "target", fl_value_new_string(action.target.c_str()));
        Set(entry, "marker", fl_value_new_string(action.marker.c_str()));
        fl_value_append_take(value, entry);
      }
      Finish(id, value);
    } else Fail(id, "unsupported", "This notification operation is not implemented on Linux.");
  }
};

std::weak_ptr<Services> notification_owner;
using Owner = std::shared_ptr<Services>;
void DeleteOwner(gpointer data) { delete static_cast<Owner*>(data); }

}  // namespace
}  // namespace desktop_services

void desktop_services_plugin_discard_unpublished_exports() {
  desktop_services::DiscardUnpublishedExports(false);
}

void desktop_services_plugin_register_with_registrar(FlPluginRegistrar* registrar) {
  using namespace desktop_services;
  auto owner = std::make_shared<Services>(fl_plugin_registrar_get_view(registrar));
  const bool first = notification_owner.expired();
  owner->SetNotificationOwner(first);
  if (first) notification_owner = owner;
  auto* messenger = fl_plugin_registrar_get_messenger(registrar);
  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  g_autoptr(FlMethodChannel) methods = fl_method_channel_new(messenger,
      "dev.slopbot.desktop_services/methods", FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(methods,
      [](FlMethodChannel*, FlMethodCall* call, gpointer data) {
        auto owner = *static_cast<Owner*>(data);
        owner->Handle(call);
      }, new Owner(owner), DeleteOwner);
  g_autoptr(FlEventChannel) events = fl_event_channel_new(messenger,
      "dev.slopbot.desktop_services/events", FL_METHOD_CODEC(codec));
  owner->SetEvents(events);
  fl_event_channel_set_stream_handlers(events,
      [](FlEventChannel*, FlValue*, gpointer data) { return (*static_cast<Owner*>(data))->Listen(true); },
      [](FlEventChannel*, FlValue*, gpointer data) { return (*static_cast<Owner*>(data))->Listen(false); },
      new Owner(owner), DeleteOwner);
}

#include <flutter_linux/flutter_linux.h>
#include <glib/gstdio.h>
#include "flutter/shell/platform/linux/fl_method_codec_private.h"

#include <cassert>
#include <chrono>
#include <cstdio>
#include <cstring>
#include <functional>
#include <map>
#include <memory>
#include <string>
#include <thread>
#include <utility>
#include <vector>

#include "../include/desktop_services/desktop_services_plugin.h"

// Only the engine transport/registrar are fakes. Values, standard encoding,
// method/event channels, plugin registration and the notification backend are
// the production implementations, compiled from the pinned Flutter checkout.
G_DEFINE_INTERFACE(FlBinaryMessenger, fl_binary_messenger, G_TYPE_OBJECT)
static void fl_binary_messenger_default_init(FlBinaryMessengerInterface*) {}
G_DEFINE_TYPE(FlBinaryMessengerResponseHandle,
              fl_binary_messenger_response_handle, G_TYPE_OBJECT)
static void fl_binary_messenger_response_handle_class_init(
    FlBinaryMessengerResponseHandleClass*) {}
static void fl_binary_messenger_response_handle_init(FlBinaryMessengerResponseHandle*) {}
G_DEFINE_INTERFACE(FlPluginRegistrar, fl_plugin_registrar, G_TYPE_OBJECT)
static void fl_plugin_registrar_default_init(FlPluginRegistrarInterface*) {}

void fl_binary_messenger_set_message_handler_on_channel(FlBinaryMessenger* self,
    const gchar* name, FlBinaryMessengerMessageHandler callback, gpointer data,
    GDestroyNotify destroy) {
  FL_BINARY_MESSENGER_GET_IFACE(self)->set_message_handler_on_channel(
      self, name, callback, data, destroy);
}
gboolean fl_binary_messenger_send_response(FlBinaryMessenger* self,
    FlBinaryMessengerResponseHandle* handle, GBytes* response, GError** error) {
  return FL_BINARY_MESSENGER_GET_IFACE(self)->send_response(self, handle, response, error);
}
void fl_binary_messenger_send_on_channel(FlBinaryMessenger* self, const gchar* name,
    GBytes* message, GCancellable* cancel, GAsyncReadyCallback callback, gpointer data) {
  FL_BINARY_MESSENGER_GET_IFACE(self)->send_on_channel(self, name, message, cancel, callback, data);
}
GBytes* fl_binary_messenger_send_on_channel_finish(FlBinaryMessenger* self,
    GAsyncResult* result, GError** error) {
  return FL_BINARY_MESSENGER_GET_IFACE(self)->send_on_channel_finish(self, result, error);
}
FlBinaryMessenger* fl_plugin_registrar_get_messenger(FlPluginRegistrar* self) {
  return FL_PLUGIN_REGISTRAR_GET_IFACE(self)->get_messenger(self);
}
FlView* fl_plugin_registrar_get_view(FlPluginRegistrar* self) {
  return FL_PLUGIN_REGISTRAR_GET_IFACE(self)->get_view(self);
}

namespace {
constexpr const char* kMethods = "dev.slopbot.desktop_services/methods";
constexpr const char* kEvents = "dev.slopbot.desktop_services/events";

struct Response {
  int replies = 0;
  GBytes* value = nullptr;
  ~Response() { if (value) g_bytes_unref(value); }
};
struct Handler {
  FlBinaryMessengerMessageHandler callback;
  gpointer data;
  GDestroyNotify destroy;
};
struct TransportState {
  std::map<std::string, Handler> handlers;
  std::vector<GBytes*> events;
  GtkWidget* view = nullptr;
  ~TransportState() {
    assert(handlers.empty());
    for (auto* event : events) if (event) g_bytes_unref(event);
  }
};

}  // namespace

G_DECLARE_FINAL_TYPE(TestTransport, test_transport, TEST, TRANSPORT, GObject)
struct _TestTransport { GObject parent; TransportState* state; };
static void messenger_interface(FlBinaryMessengerInterface*);
static void registrar_interface(FlPluginRegistrarInterface*);
G_DEFINE_TYPE_WITH_CODE(TestTransport, test_transport, G_TYPE_OBJECT,
    G_IMPLEMENT_INTERFACE(fl_binary_messenger_get_type(), messenger_interface)
    G_IMPLEMENT_INTERFACE(fl_plugin_registrar_get_type(), registrar_interface))

static void test_transport_finalize(GObject* object) {
  delete TEST_TRANSPORT(object)->state;
  G_OBJECT_CLASS(test_transport_parent_class)->finalize(object);
}
static void test_transport_class_init(TestTransportClass* klass) {
  G_OBJECT_CLASS(klass)->finalize = test_transport_finalize;
}
static void test_transport_init(TestTransport* self) { self->state = new TransportState(); }

static void messenger_interface(FlBinaryMessengerInterface* interface) {
  interface->set_message_handler_on_channel = [](FlBinaryMessenger* transport,
      const gchar* name, FlBinaryMessengerMessageHandler callback, gpointer data,
      GDestroyNotify destroy) {
    auto& handlers = TEST_TRANSPORT(transport)->state->handlers;
    const auto previous = handlers.find(name);
    if (previous != handlers.end()) {
      const auto old = previous->second;
      handlers.erase(previous);
      if (old.destroy) old.destroy(old.data);
    }
    if (callback) handlers.emplace(name, Handler{callback, data, destroy});
  };
  interface->send_response = [](FlBinaryMessenger*,
      FlBinaryMessengerResponseHandle* handle, GBytes* bytes, GError**) -> gboolean {
    const auto response = *static_cast<std::shared_ptr<Response>*>(
        g_object_get_data(G_OBJECT(handle), "response"));
    ++response->replies;
    assert(response->replies == 1);
    response->value = bytes ? g_bytes_ref(bytes) : nullptr;
    return TRUE;
  };
  interface->send_on_channel = [](FlBinaryMessenger* transport, const gchar* name,
      GBytes* bytes, GCancellable* cancel, GAsyncReadyCallback callback, gpointer data) {
    assert(std::string(name) == kEvents);
    TEST_TRANSPORT(transport)->state->events.push_back(bytes ? g_bytes_ref(bytes) : nullptr);
    if (callback) {
      g_autoptr(GTask) task = g_task_new(transport, cancel, callback, data);
      g_task_return_pointer(task, nullptr, nullptr);
    }
  };
  interface->send_on_channel_finish = [](FlBinaryMessenger*, GAsyncResult* result,
      GError** error) -> GBytes* {
    return static_cast<GBytes*>(g_task_propagate_pointer(G_TASK(result), error));
  };
}
static void registrar_interface(FlPluginRegistrarInterface* interface) {
  interface->get_messenger = [](FlPluginRegistrar* self) { return FL_BINARY_MESSENGER(self); };
  interface->get_view = [](FlPluginRegistrar* self) -> FlView* {
    // The optional display fixture supplies a real GTK child as the registrar's
    // view. The plugin only asks GTK for its toplevel; no Flutter engine is created.
    return reinterpret_cast<FlView*>(TEST_TRANSPORT(self)->state->view);
  };
  interface->get_texture_registrar = [](FlPluginRegistrar*) -> FlTextureRegistrar* { return nullptr; };
}

namespace {

void Drain() { while (g_main_context_iteration(nullptr, FALSE)) {} }
void Until(const std::function<bool()>& condition) {
  const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(8);
  while (!condition() && std::chrono::steady_clock::now() < deadline) {
    Drain();
    std::this_thread::sleep_for(std::chrono::milliseconds(1));
  }
  assert(condition());
}

class Engine {
 public:
  explicit Engine(GtkWidget* view = nullptr) {
    transport = TEST_TRANSPORT(g_object_new(test_transport_get_type(), nullptr));
    transport->state->view = view;
    codec = fl_standard_method_codec_new();
    desktop_services_plugin_register_with_registrar(FL_PLUGIN_REGISTRAR(transport));
  }
  ~Engine() {
    auto& handlers = transport->state->handlers;
    while (!handlers.empty()) {
      const auto handler = handlers.begin()->second;
      handlers.erase(handlers.begin());
      if (handler.destroy) handler.destroy(handler.data);
    }
    g_object_unref(codec);
    g_object_unref(transport);
    Drain();
  }
  std::shared_ptr<Response> Call(const char* method, FlValue* args = nullptr,
                                  const char* channel = kMethods) {
    g_autoptr(GError) error = nullptr;
    g_autoptr(GBytes) data = fl_method_codec_encode_method_call(
        FL_METHOD_CODEC(codec), method, args, &error);
    assert(data && !error);
    auto response = std::make_shared<Response>();
    g_autoptr(FlBinaryMessengerResponseHandle) handle =
        FL_BINARY_MESSENGER_RESPONSE_HANDLE(g_object_new(
            fl_binary_messenger_response_handle_get_type(), nullptr));
    g_object_set_data_full(G_OBJECT(handle), "response",
        new std::shared_ptr<Response>(response), [](gpointer value) {
          delete static_cast<std::shared_ptr<Response>*>(value);
        });
    const auto handler = transport->state->handlers.at(channel);
    handler.callback(FL_BINARY_MESSENGER(transport), channel, data, handle, handler.data);
    return response;
  }
  FlMethodResponse* Decode(const std::shared_ptr<Response>& response) {
    Until([&] { return response->replies == 1; });
    assert(response->value);
    g_autoptr(GError) error = nullptr;
    auto* result = fl_method_codec_decode_response(FL_METHOD_CODEC(codec), response->value, &error);
    assert(result && !error);
    return result;
  }
  void Success(const std::shared_ptr<Response>& response) {
    g_autoptr(FlMethodResponse) value = Decode(response);
    if (FL_IS_METHOD_ERROR_RESPONSE(value))
      std::fprintf(stderr, "Unexpected native error: %s\n",
          fl_method_error_response_get_code(FL_METHOD_ERROR_RESPONSE(value)));
    assert(FL_IS_METHOD_SUCCESS_RESPONSE(value));
  }
  void Error(const std::shared_ptr<Response>& response, const char* code) {
    g_autoptr(FlMethodResponse) value = Decode(response);
    assert(FL_IS_METHOD_ERROR_RESPONSE(value));
    const auto actual = std::string(fl_method_error_response_get_code(FL_METHOD_ERROR_RESPONSE(value)));
    if (actual != code) std::fprintf(stderr, "Expected native error %s, received %s\n", code, actual.c_str());
    assert(actual == code);
  }
  TestTransport* transport;
  FlStandardMethodCodec* codec;
};

void TestWireValidation() {
  Engine engine;
  g_autoptr(FlMethodResponse) response = engine.Decode(engine.Call("capabilities"));
  assert(FL_IS_METHOD_SUCCESS_RESPONSE(response));
  auto* capabilities = fl_method_success_response_get_result(FL_METHOD_SUCCESS_RESPONSE(response));
  assert(fl_value_get_bool(fl_value_lookup_string(capabilities, "notifications")));
  assert(!fl_value_get_bool(fl_value_lookup_string(capabilities, "window")));
  // These tests have no display, so file dialogs are unavailable.
  assert(!fl_value_get_bool(fl_value_lookup_string(capabilities, "files")));
  assert(!fl_value_get_bool(fl_value_lookup_string(capabilities, "authentication")));
  for (const auto* method : {"window.state", "window.show", "window.close", "window.appearance"})
    engine.Error(engine.Call(method), "notReady");
  engine.Error(engine.Call("files.copyImage"), "invalidInput");
  engine.Error(engine.Call("unknown.operation"), "unsupported");
  // main() names a desktop without a known notification settings entry.
  engine.Error(engine.Call("notifications.openSettings"), "unsupported");
  g_autoptr(FlValue) explicit_window = fl_value_new_map();
  fl_value_set_string_take(explicit_window, "viewId", fl_value_new_int(12));
  engine.Error(engine.Call("capabilities", explicit_window), "unsupported");
  g_autoptr(FlValue) oversized = fl_value_new_string(std::string(65537, 'x').c_str());
  engine.Error(engine.Call("unknown.operation", oversized), "invalidInput");
  g_autoptr(FlValue) invalid_list = fl_value_new_list();
  for (int i = 0; i < 1001; ++i) fl_value_append_take(invalid_list, fl_value_new_null());
  engine.Error(engine.Call("unknown.operation", invalid_list), "invalidInput");
}

void TestUnsupportedServices() {
  Engine engine;
  for (const auto* method : {"files.unknown", "authentication.unknown", "storage.list"}) {
    engine.Error(engine.Call(method), "unsupported");
  }
  // Browser sign-in validates its request, and needs a host application whose
  // desktop entry handles the callback scheme; this test has neither.
  engine.Error(engine.Call("authentication.start"), "invalidInput");
  g_autoptr(FlValue) sign_in = fl_value_new_map();
  fl_value_set_string_take(sign_in, "url", fl_value_new_string("https://auth.example/authorize"));
  fl_value_set_string_take(sign_in, "callback", fl_value_new_string("dev.slopbot.bloat:/auth/callback"));
  engine.Error(engine.Call("authentication.start", sign_in), "failed");
  g_autoptr(FlValue) insecure = fl_value_new_map();
  fl_value_set_string_take(insecure, "url", fl_value_new_string("http://auth.example/authorize"));
  fl_value_set_string_take(insecure, "callback", fl_value_new_string("dev.slopbot.bloat:/auth/callback"));
  engine.Error(engine.Call("authentication.start", insecure), "invalidInput");
  engine.Success(engine.Call("authentication.cancel"));
  // Real StandardMethodCodec Uint8Lists: both are valid file exports. The
  // larger payload exceeds the unrelated notification/control request budget.
  // Without a display there is no save dialog.
  for (const auto size : {std::size_t{1}, std::size_t{256 * 1024 + 1}}) {
    const std::vector<guint8> bytes(size, 0x42);
    g_autoptr(FlValue) args = fl_value_new_map();
    fl_value_set_string_take(args, "name", fl_value_new_string("synthetic.bin"));
    fl_value_set_string_take(args, "bytes", fl_value_new_uint8_list(bytes.data(), bytes.size()));
    engine.Error(engine.Call("files.save", args), "notReady");
    // Bypassing argument validation is confined to unimplemented services.
    engine.Error(engine.Call("notifications.configure", args), "invalidInput");
    engine.Error(engine.Call("unknown.operation", args), "invalidInput");
  }
  engine.Success(engine.Call("dispose"));
  const std::vector<guint8> bytes(256 * 1024 + 1, 0x42);
  g_autoptr(FlValue) args = fl_value_new_map();
  fl_value_set_string_take(args, "name", fl_value_new_string("synthetic.bin"));
  fl_value_set_string_take(args, "bytes", fl_value_new_uint8_list(bytes.data(), bytes.size()));
  engine.Error(engine.Call("files.save", args), "notReady");
  engine.Error(engine.Call("authentication.start"), "notReady");
  engine.Error(engine.Call("storage.read"), "notReady");
}

FlValue* FileArgs(std::initializer_list<std::pair<const char*, FlValue*>> fields) {
  auto* args = fl_value_new_map();
  for (const auto& [name, value] : fields) fl_value_set_string_take(args, name, value);
  return args;
}

FlValue* Uint8s(std::size_t size) {
  const std::vector<guint8> bytes(size, 0x5a);
  return fl_value_new_uint8_list(bytes.data(), bytes.size());
}

// Request validation and the non-interactive file operations. Dialogs, the
// clipboard and drops are covered by linux_files_test.
void TestFileRequests() {
  Engine engine;
  const std::vector<std::pair<const char*, FlValue*>> invalid = {
      {"files.save", FileArgs({{"name", fl_value_new_string("a.bin")}})},
      {"files.save", FileArgs({{"name", fl_value_new_string("a.bin")}, {"bytes", Uint8s(0)}})},
      {"files.save", FileArgs({{"name", fl_value_new_string("a.bin")}, {"bytes", Uint8s(16 * 1024 * 1024 + 1)}})},
      {"files.save", FileArgs({{"name", fl_value_new_string("")}, {"bytes", Uint8s(1)}})},
      {"files.beginSave", FileArgs({})},
      {"files.writeSave", FileArgs({{"id", fl_value_new_string("export")}})},
      {"files.writeSave", FileArgs({{"id", fl_value_new_string("export")}, {"bytes", Uint8s(256 * 1024 + 1)}})},
      {"files.commitSave", FileArgs({})},
      {"files.read", FileArgs({{"id", fl_value_new_string("source")}, {"offset", fl_value_new_int(0)}})},
      {"files.read", FileArgs({{"id", fl_value_new_string("source")}, {"offset", fl_value_new_int(-1)},
                               {"length", fl_value_new_int(1)}})},
      {"files.read", FileArgs({{"id", fl_value_new_string("source")}, {"offset", fl_value_new_int(0)},
                               {"length", fl_value_new_int(256 * 1024 + 1)}})},
      {"files.read", FileArgs({{"id", fl_value_new_string(std::string(129, 'i').c_str())},
                               {"offset", fl_value_new_int(0)}, {"length", fl_value_new_int(1)}})},
      {"files.closeRead", FileArgs({})},
      // Link text is an opt-in reply for clipboard paste only.
      {"files.pick", FileArgs({{"includeText", fl_value_new_bool(true)}})},
      {"files.paste", FileArgs({{"includeText", fl_value_new_string("true")}})},
      {"files.dropContext", FileArgs({{"context", fl_value_new_string("not a map")}})},
      {"files.dropContext", FileArgs({{"context", FileArgs({{"context", fl_value_new_string("composer")},
                                                             {"epoch", fl_value_new_int(-1)}})}})},
  };
  for (const auto& [method, args] : invalid) {
    engine.Error(engine.Call(method, args), "invalidInput");
    fl_value_unref(args);
  }
  g_autoptr(FlValue) window = FileArgs({{"viewId", fl_value_new_int(3)}});
  engine.Error(engine.Call("files.pick", window), "unsupported");
  for (const auto* method : {"files.pick", "files.paste"}) engine.Error(engine.Call(method), "notReady");
  for (const bool include : {true, false}) {
    g_autoptr(FlValue) text = FileArgs({{"includeText", fl_value_new_bool(include)}});
    engine.Error(engine.Call("files.paste", text), "notReady");
  }
  g_autoptr(FlValue) begin = FileArgs({{"name", fl_value_new_string("a.bin")}});
  engine.Error(engine.Call("files.beginSave", begin), "notReady");
  g_autoptr(FlValue) context = FileArgs({{"context", FileArgs({{"context", fl_value_new_string("composer")},
                                                               {"epoch", fl_value_new_int(4)}})}});
  engine.Success(engine.Call("files.dropContext", context));
  g_autoptr(FlValue) cleared = FileArgs({{"context", fl_value_new_null()}});
  engine.Success(engine.Call("files.dropContext", cleared));
  // Unknown sources and exports are closed; closing or cancelling them is idempotent.
  g_autoptr(FlValue) read = FileArgs({{"id", fl_value_new_string("source")}, {"offset", fl_value_new_int(0)},
                                      {"length", fl_value_new_int(1)}});
  engine.Error(engine.Call("files.read", read), "failed");
  g_autoptr(FlValue) source = FileArgs({{"id", fl_value_new_string("source")}});
  engine.Success(engine.Call("files.closeRead", source));
  g_autoptr(FlValue) write = FileArgs({{"id", fl_value_new_string("export")}, {"bytes", Uint8s(256 * 1024)}});
  engine.Error(engine.Call("files.writeSave", write), "failed");
  g_autoptr(FlValue) transfer = FileArgs({{"id", fl_value_new_string("export")}});
  engine.Error(engine.Call("files.commitSave", transfer), "failed");
  engine.Success(engine.Call("files.cancelSave", transfer));
  engine.Success(engine.Call("dispose"));
  engine.Error(engine.Call("files.read", read), "notReady");
}

FlValue* StorageArgs(const char* key, const char* value = nullptr) {
  auto* args = fl_value_new_map();
  if (key != nullptr) fl_value_set_string_take(args, "key", fl_value_new_string(key));
  if (value != nullptr) fl_value_set_string_take(args, "value", fl_value_new_string(value));
  return args;
}

void TestStorageRequests() {
  Engine engine;
  for (const auto* method : {"storage.read", "storage.write", "storage.delete"})
    engine.Error(engine.Call(method), "invalidInput");
  g_autoptr(FlValue) reserved = StorageArgs("desktop_services.legacy-flutter-secure-storage.v1");
  engine.Error(engine.Call("storage.read", reserved), "invalidInput");
  g_autoptr(FlValue) oversized_key = StorageArgs(std::string(1025, 'k').c_str());
  engine.Error(engine.Call("storage.read", oversized_key), "invalidInput");
  g_autoptr(FlValue) missing_value = StorageArgs("record");
  engine.Error(engine.Call("storage.write", missing_value), "invalidInput");
  g_autoptr(FlValue) oversized_value =
      StorageArgs("record", std::string(1024 * 1024 + 1, 'v').c_str());
  engine.Error(engine.Call("storage.write", oversized_value), "invalidInput");
  g_autoptr(FlValue) scoped = StorageArgs("record");
  fl_value_set_string_take(scoped, "scope", fl_value_new_string("scope"));
  engine.Error(engine.Call("storage.read", scoped), "unsupported");

  // Without the host application's identity there is no record owner.
  g_autoptr(FlValue) record = StorageArgs("record");
  engine.Error(engine.Call("storage.read", record), "notReady");

  // With an identity, valid requests reach the storage thread, including values
  // above the notification/control request budget. These tests have no session
  // bus, so the Secret Service is unavailable and each request fails cleanly.
  g_autoptr(GApplication) application = g_application_new(
      "dev.slopbot.desktop-services-channel-test", G_APPLICATION_DEFAULT_FLAGS);
  g_application_set_default(application);
  g_autoptr(FlValue) large = StorageArgs("record", std::string(256 * 1024 + 1, 'v').c_str());
  auto write = engine.Call("storage.write", large);
  auto read = engine.Call("storage.read", record);
  auto erase = engine.Call("storage.delete", record);
  engine.Error(write, "failed");
  engine.Error(read, "failed");
  engine.Error(erase, "failed");
  // A request still on the storage thread is settled by disposal.
  auto pending = engine.Call("storage.read", record);
  engine.Success(engine.Call("dispose"));
  engine.Error(pending, "notReady");
  g_application_set_default(nullptr);
}

void TestEventsAndOwnership() {
  Engine first;
  first.Success(first.Call("listen", nullptr, kEvents));
  assert(first.transport->state->events.size() == 2);
  for (auto* bytes : first.transport->state->events) {
    g_autoptr(GError) error = nullptr;
    g_autoptr(FlMethodResponse) event = fl_method_codec_decode_response(
        FL_METHOD_CODEC(first.codec), bytes, &error);
    assert(event && !error && FL_IS_METHOD_SUCCESS_RESPONSE(event));
    auto* fields = fl_method_success_response_get_result(FL_METHOD_SUCCESS_RESPONSE(event));
    if (std::string(fl_value_get_string(fl_value_lookup_string(fields, "type"))) == "focus")
      assert(!fl_value_get_bool(fl_value_lookup_string(fields, "focused")));
  }
  first.Success(first.Call("cancel", nullptr, kEvents));
  Engine second;
  g_autoptr(FlMethodResponse) response = second.Decode(second.Call("capabilities"));
  auto* capabilities = fl_method_success_response_get_result(FL_METHOD_SUCCESS_RESPONSE(response));
  assert(!fl_value_get_bool(fl_value_lookup_string(capabilities, "notifications")));
  second.Error(second.Call("notifications.settings"), "notReady");
  first.Success(first.Call("dispose"));
  assert(first.transport->state->events.size() == 2);  // Cancelled stream gets no terminal event.
  first.Error(first.Call("capabilities"), "notReady");
}

void TestPendingDispose() {
  Engine engine;
  engine.Success(engine.Call("listen", nullptr, kEvents));
  std::vector<std::shared_ptr<Response>> pending;
  for (int i = 0; i < 128; ++i) pending.push_back(engine.Call("notifications.settings"));
  engine.Error(engine.Call("notifications.settings"), "notReady");
  engine.Error(engine.Call("files.pick"), "notReady");
  // A saturated queue must still permit disposal. The production handler is
  // expected to drain every admitted request exactly once, including the late
  // g_bus_get cancellation callback.
  engine.Success(engine.Call("dispose"));
  for (const auto& request : pending) engine.Error(request, "notReady");
  Until([&] { return !engine.transport->state->events.empty() &&
                      engine.transport->state->events.back() == nullptr; });
  Drain();
  for (const auto& request : pending) assert(request->replies == 1);
}

void TestUnavailableBus() {
  Engine engine;
  auto response = engine.Call("notifications.settings");
  engine.Error(response, "notReady");
  engine.Error(engine.Call("notifications.settings"), "notReady");
  engine.Success(engine.Call("dispose"));
}

void TestMessengerTeardownWithPendingCallback() {
  std::shared_ptr<Response> pending;
  bool finalized = false;
  {
    Engine engine;
    g_object_weak_ref(G_OBJECT(engine.transport), [](gpointer value, GObject*) {
      *static_cast<bool*>(value) = true;
    }, &finalized);
    pending = engine.Call("notifications.settings");
    assert(pending->replies == 0);
    // Destroy the messenger channels without sending an explicit dispose.
  }
  assert(finalized);
  assert(pending->replies == 1);
  Drain();
  assert(pending->replies == 1);
  Engine replacement;
  g_autoptr(FlMethodResponse) response = replacement.Decode(replacement.Call("capabilities"));
  auto* capabilities = fl_method_success_response_get_result(FL_METHOD_SUCCESS_RESPONSE(response));
  assert(fl_value_get_bool(fl_value_lookup_string(capabilities, "notifications")));
}

FlValue* Configuration(bool badge) {
  auto* args = fl_value_new_map();
  fl_value_set_string_take(args, "enabled", fl_value_new_bool(true));
  fl_value_set_string_take(args, "sound", fl_value_new_bool(false));
  fl_value_set_string_take(args, "badge", fl_value_new_bool(badge));
  fl_value_set_string_take(args, "clearDelivered", fl_value_new_bool(false));
  return args;
}

FlValue* BadgeCount(std::int64_t count) {
  auto* args = fl_value_new_map();
  fl_value_set_string_take(args, "count", fl_value_new_int(count));
  return args;
}

// Launcher entry counts follow the user's badge preference. A separate
// connection stands in for the dock.
void TestLauncherBadge(Engine& engine, GTestDBus* bus) {
  g_autoptr(GError) error = nullptr;
  g_autoptr(GDBusConnection) dock = g_dbus_connection_new_for_address_sync(
      g_test_dbus_get_bus_address(bus),
      static_cast<GDBusConnectionFlags>(G_DBUS_CONNECTION_FLAGS_AUTHENTICATION_CLIENT |
                                        G_DBUS_CONNECTION_FLAGS_MESSAGE_BUS_CONNECTION),
      nullptr, nullptr, &error);
  assert(dock && !error);
  using Update = std::pair<std::int64_t, bool>;
  std::vector<Update> updates;
  const auto subscription = g_dbus_connection_signal_subscribe(dock, nullptr,
      "com.canonical.Unity.LauncherEntry", "Update", nullptr, nullptr, G_DBUS_SIGNAL_FLAGS_NONE,
      [](GDBusConnection*, const char*, const char*, const char*, const char*,
         GVariant* parameters, gpointer data) {
        const char* uri = nullptr;
        g_autoptr(GVariant) properties = nullptr;
        g_variant_get(parameters, "(&s@a{sv})", &uri, &properties);
        assert(std::string(uri) == "application://dev.slopbot.desktop_services.Test.desktop");
        gint64 count = -1;
        gboolean visible = FALSE;
        assert(g_variant_lookup(properties, "count", "x", &count));
        assert(g_variant_lookup(properties, "count-visible", "b", &visible));
        static_cast<std::vector<Update>*>(data)->emplace_back(count, visible);
      },
      &updates, nullptr);
  g_autoptr(FlValue) four = BadgeCount(4);
  g_autoptr(FlValue) five = BadgeCount(5);
  g_autoptr(FlValue) nine = BadgeCount(9);
  g_autoptr(FlValue) negative = BadgeCount(-1);
  g_autoptr(FlValue) shown = Configuration(true);
  g_autoptr(FlValue) hidden = Configuration(false);
  engine.Success(engine.Call("notifications.badge", four));  // Preference not yet on.
  engine.Success(engine.Call("notifications.configure", shown));
  engine.Success(engine.Call("notifications.badge", four));
  Until([&] { return updates.size() == 1; });
  assert(updates.back() == Update(4, true));
  engine.Error(engine.Call("notifications.badge", negative), "invalidInput");
  engine.Success(engine.Call("notifications.configure", hidden));
  Until([&] { return updates.size() == 2; });
  assert(updates.back() == Update(0, false));
  engine.Success(engine.Call("notifications.badge", nine));  // Off: stays hidden.
  engine.Success(engine.Call("notifications.configure", shown));
  engine.Success(engine.Call("notifications.badge", five));
  // Signals from one sender stay ordered, so a count of 9 was never shown.
  Until([&] { return updates.size() == 3; });
  assert(updates.back() == Update(5, true));
  g_dbus_connection_signal_unsubscribe(dock, subscription);
}

void TestHeadlessHostWithoutNotificationDaemon() {
  g_autoptr(GTestDBus) bus = g_test_dbus_new(G_TEST_DBUS_NONE);
  g_test_dbus_up(bus);
  {
    // There is deliberately no GtkApplication, view, or notification daemon.
    // A reusable plugin must report an unavailable host without throwing from
    // its GLib callback when there is no desktop application identifier.
    Engine engine;
    engine.Error(engine.Call("notifications.settings"), "notReady");
    g_autoptr(GApplication) application =
        g_application_new("dev.slopbot.desktop_services.Test", G_APPLICATION_NON_UNIQUE);
    g_application_set_default(application);
    g_autoptr(FlMethodResponse) response = engine.Decode(engine.Call("notifications.settings"));
    assert(FL_IS_METHOD_SUCCESS_RESPONSE(response));
    auto* settings = fl_method_success_response_get_result(FL_METHOD_SUCCESS_RESPONSE(response));
    assert(std::string(fl_value_get_string(fl_value_lookup_string(settings, "permission"))) == "unsupported");
    engine.Error(engine.Call("notifications.configure"), "invalidInput");
    TestLauncherBadge(engine, bus);
    g_autoptr(FlValue) bad_scope = fl_value_new_map();
    fl_value_set_string_take(bad_scope, "scope", fl_value_new_int(42));
    engine.Error(engine.Call("notifications.scope", bad_scope), "invalidInput");
    // A long title or body is shortened rather than refused, up to 1 MiB each.
    // With no daemon and no current configuration nothing is delivered here.
    auto long_post = [](std::size_t title, std::size_t body) {
      auto* value = fl_value_new_map();
      for (const auto* field : {"identifier", "scope", "target", "marker", "visibilityTarget"})
        fl_value_set_string_take(value, field, fl_value_new_string("synthetic"));
      fl_value_set_string_take(value, "title", fl_value_new_string(std::string(title, 't').c_str()));
      fl_value_set_string_take(value, "body", fl_value_new_string(std::string(body, 'b').c_str()));
      fl_value_set_string_take(value, "sound", fl_value_new_bool(false));
      fl_value_set_string_take(value, "configuration", fl_value_new_int(0));
      return value;
    };
    g_autoptr(FlValue) shortened = long_post(9000, 70000);
    g_autoptr(FlMethodResponse) undelivered = engine.Decode(engine.Call("notifications.post", shortened));
    assert(FL_IS_METHOD_SUCCESS_RESPONSE(undelivered));
    for (const auto& [title, body] : {std::pair<std::size_t, std::size_t>{1024 * 1024 + 1, 1},
                                      std::pair<std::size_t, std::size_t>{1, 1024 * 1024 + 1}}) {
      g_autoptr(FlValue) oversized = long_post(title, body);
      engine.Error(engine.Call("notifications.post", oversized), "invalidInput");
    }
    engine.Success(engine.Call("dispose"));
    g_application_set_default(nullptr);
  }
  g_test_dbus_down(bus);
}

// An explicit display-only regression. It never talks to the desktop's actual
// notification service, and does not represent a full Flutter engine run.
class WindowNotificationDaemon {
 public:
  explicit WindowNotificationDaemon(const char* address) {
    g_autoptr(GError) error = nullptr;
    connection_ = g_dbus_connection_new_for_address_sync(address,
        static_cast<GDBusConnectionFlags>(G_DBUS_CONNECTION_FLAGS_AUTHENTICATION_CLIENT |
                                         G_DBUS_CONNECTION_FLAGS_MESSAGE_BUS_CONNECTION),
        nullptr, nullptr, &error);
    assert(connection_ && !error);
    g_dbus_connection_set_exit_on_close(connection_, FALSE);
    info_ = g_dbus_node_info_new_for_xml(R"(<node><interface name="org.freedesktop.Notifications">
      <method name="GetCapabilities"><arg type="as" direction="out"/></method>
      <method name="Notify"><arg type="s" direction="in"/><arg type="u" direction="in"/>
      <arg type="s" direction="in"/><arg type="s" direction="in"/><arg type="s" direction="in"/>
      <arg type="as" direction="in"/><arg type="a{sv}" direction="in"/><arg type="i" direction="in"/>
      <arg type="u" direction="out"/></method>
      <method name="CloseNotification"><arg type="u" direction="in"/></method>
      <signal name="ActionInvoked"><arg type="u"/><arg type="s"/></signal>
    </interface></node>)", &error);
    assert(info_ && !error);
    static const GDBusInterfaceVTable vtable = {
      [](GDBusConnection*, const gchar*, const gchar*, const gchar*, const gchar* method,
          GVariant*, GDBusMethodInvocation* invocation, gpointer data) {
        auto* self = static_cast<WindowNotificationDaemon*>(data);
        if (std::strcmp(method, "GetCapabilities") == 0) {
          const char* capabilities[] = {"actions", nullptr};
          g_dbus_method_invocation_return_value(invocation, g_variant_new("(^as)", capabilities));
        } else if (std::strcmp(method, "Notify") == 0) {
          g_dbus_method_invocation_return_value(invocation, g_variant_new("(u)", ++self->last_id));
        } else {
          assert(std::strcmp(method, "CloseNotification") == 0);
          g_dbus_method_invocation_return_value(invocation, g_variant_new("()"));
        }
      }, nullptr, nullptr, {nullptr}
    };
    registration_ = g_dbus_connection_register_object(connection_, "/org/freedesktop/Notifications",
        info_->interfaces[0], &vtable, this, nullptr, &error);
    assert(registration_ && !error);
    g_autoptr(GVariant) requested = g_dbus_connection_call_sync(connection_, "org.freedesktop.DBus",
        "/org/freedesktop/DBus", "org.freedesktop.DBus", "RequestName",
        g_variant_new("(su)", "org.freedesktop.Notifications", 0u), G_VARIANT_TYPE("(u)"),
        G_DBUS_CALL_FLAGS_NONE, 2000, nullptr, &error);
    assert(requested && !error);
  }
  ~WindowNotificationDaemon() {
    g_dbus_connection_unregister_object(connection_, registration_);
    g_dbus_node_info_unref(info_);
    g_dbus_connection_close_sync(connection_, nullptr, nullptr);
    g_object_unref(connection_);
  }
  void Click(guint32 id) {
    assert(g_dbus_connection_emit_signal(connection_, nullptr, "/org/freedesktop/Notifications",
        "org.freedesktop.Notifications", "ActionInvoked", g_variant_new("(us)", id, "default"), nullptr));
  }
  guint32 last_id = 0;
 private:
  GDBusConnection* connection_ = nullptr;
  GDBusNodeInfo* info_ = nullptr;
  guint registration_ = 0;
};

int TestWindowActivation() {
  // Accessibility/settings integration is outside this notification fixture.
  // Keep GTK from retaining or activating unrelated services on its test bus.
  g_setenv("NO_AT_BRIDGE", "1", TRUE);
  g_setenv("GSETTINGS_BACKEND", "memory", TRUE);
  g_autofree gchar* display = g_strdup(g_getenv("DISPLAY"));
  g_autofree gchar* wayland = g_strdup(g_getenv("WAYLAND_DISPLAY"));
  g_autoptr(GTestDBus) bus = g_test_dbus_new(G_TEST_DBUS_NONE);
  g_test_dbus_up(bus);
  if (display) g_setenv("DISPLAY", display, TRUE);
  if (wayland) g_setenv("WAYLAND_DISPLAY", wayland, TRUE);
  if (!gtk_init_check(nullptr, nullptr)) {
    std::fputs("--window-activation requires a working GTK display (for example Xvfb).\n", stderr);
    g_test_dbus_down(bus);
    return 2;
  }
  {
    WindowNotificationDaemon daemon(g_test_dbus_get_bus_address(bus));
    g_autoptr(GtkApplication) app = gtk_application_new("dev.slopbot.desktop_services.WindowTest", G_APPLICATION_NON_UNIQUE);
    g_application_set_default(G_APPLICATION(app));
    // Run GTK's real startup/shutdown lifecycle; manual registration alone
    // leaves its platform integration holding the shared test-bus connection.
    g_signal_connect(app, "activate", G_CALLBACK(+[](GApplication*, gpointer) {}), nullptr);
    g_application_hold(G_APPLICATION(app));
    std::function<void()> checks = [&] {
      auto* window = gtk_application_window_new(app);
      g_object_ref_sink(window);
      auto* child = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0);
      gtk_container_add(GTK_CONTAINER(window), child);
      struct Host { GtkWidget* window; int activations = 0; } host{window};
      const auto activate_handler = g_signal_connect(app, "activate", G_CALLBACK(+[](GApplication*, gpointer data) {
        auto* host = static_cast<Host*>(data);
        ++host->activations;
        gtk_widget_show_all(host->window);
        gtk_window_deiconify(GTK_WINDOW(host->window));
        gtk_window_present(GTK_WINDOW(host->window));
      }), &host);
      {
        Engine engine(child);
        engine.Success(engine.Call("listen", nullptr, kEvents));
        engine.Success(engine.Call("notifications.settings"));
        g_autoptr(FlValue) scope = fl_value_new_map();
        fl_value_set_string_take(scope, "scope", fl_value_new_string("synthetic-account"));
        engine.Success(engine.Call("notifications.scope", scope));
        g_autoptr(FlValue) config = fl_value_new_map();
        for (const auto* field : {"enabled", "sound", "badge", "clearDelivered"})
          fl_value_set_string_take(config, field, fl_value_new_bool(std::strcmp(field, "enabled") == 0));
        g_autoptr(FlMethodResponse) configured = engine.Decode(engine.Call("notifications.configure", config));
        assert(FL_IS_METHOD_SUCCESS_RESPONSE(configured));
        const auto revision = fl_value_get_int(fl_method_success_response_get_result(FL_METHOD_SUCCESS_RESPONSE(configured)));
        auto post = [&](const char* marker) {
          g_autoptr(FlValue) value = fl_value_new_map();
          for (const auto* field : {"identifier", "marker"})
            fl_value_set_string_take(value, field, fl_value_new_string(marker));
          fl_value_set_string_take(value, "scope", fl_value_new_string("synthetic-account"));
          for (const auto* field : {"target", "visibilityTarget", "title", "body"})
            fl_value_set_string_take(value, field, fl_value_new_string("synthetic-target"));
          fl_value_set_string_take(value, "configuration", fl_value_new_int(revision));
          fl_value_set_string_take(value, "sound", fl_value_new_bool(false));
          g_autoptr(FlMethodResponse) response = engine.Decode(engine.Call("notifications.post", value));
          assert(FL_IS_METHOD_SUCCESS_RESPONSE(response));
          assert(fl_value_get_bool(fl_method_success_response_get_result(FL_METHOD_SUCCESS_RESPONSE(response))));
          return daemon.last_id;
        };
        const auto first = post("first-click");
        assert(!gtk_widget_get_visible(window) && host.activations == 0);
        daemon.Click(first);
        Until([&] { return host.activations == 1; });
        assert(gtk_widget_get_visible(window));
        gtk_widget_hide(window);
        daemon.Click(first);  // A duplicate cannot reopen the hidden window.
        engine.Success(engine.Call("cancel", nullptr, kEvents));
        engine.Success(engine.Call("listen", nullptr, kEvents));
        const auto second = post("revoked-click");
        fl_value_set_string_take(scope, "scope", fl_value_new_null());
        engine.Success(engine.Call("notifications.scope", scope));
        daemon.Click(second);
        const auto deadline = std::chrono::steady_clock::now() + std::chrono::milliseconds(80);
        Until([&] { return std::chrono::steady_clock::now() >= deadline; });
        assert(!gtk_widget_get_visible(window) && host.activations == 1);

        // A copied link with no text target: an opted-in paste answers with
        // the links as text, and an ordinary paste with no files.
        static const std::string links =
            "# comment\r\nHTTPS://example.invalid/Page\r\nmailto:someone@example.invalid\r\n";
        GtkTargetEntry uri_list = {const_cast<gchar*>("text/uri-list"), 0, 0};
        auto* clipboard = gtk_clipboard_get(GDK_SELECTION_CLIPBOARD);
        assert(gtk_clipboard_set_with_data(clipboard, &uri_list, 1,
            [](GtkClipboard*, GtkSelectionData* selection, guint, gpointer) {
              gtk_selection_data_set(selection, gdk_atom_intern_static_string("text/uri-list"), 8,
                                     reinterpret_cast<const guchar*>(links.data()),
                                     static_cast<gint>(links.size()));
            }, nullptr, nullptr));
        g_autoptr(FlValue) include_text = fl_value_new_map();
        fl_value_set_string_take(include_text, "includeText", fl_value_new_bool(true));
        g_autoptr(FlMethodResponse) text = engine.Decode(engine.Call("files.paste", include_text));
        assert(FL_IS_METHOD_SUCCESS_RESPONSE(text));
        auto* pasted = fl_method_success_response_get_result(FL_METHOD_SUCCESS_RESPONSE(text));
        assert(fl_value_get_type(pasted) == FL_VALUE_TYPE_STRING);
        assert(std::string(fl_value_get_string(pasted)) ==
               "HTTPS://example.invalid/Page\nmailto:someone@example.invalid");
        g_autoptr(FlMethodResponse) files = engine.Decode(engine.Call("files.paste"));
        assert(FL_IS_METHOD_SUCCESS_RESPONSE(files));
        auto* selected = fl_method_success_response_get_result(FL_METHOD_SUCCESS_RESPONSE(files));
        assert(fl_value_get_type(selected) == FL_VALUE_TYPE_LIST && fl_value_get_length(selected) == 0);

        // Copied image data is marked as a clipboard image; a copied file,
        // even an image file, is not.
        static std::string png;
        {
          g_autoptr(GdkPixbuf) image = gdk_pixbuf_new(GDK_COLORSPACE_RGB, TRUE, 8, 2, 2);
          gdk_pixbuf_fill(image, 0x11223344);
          gchar* buffer = nullptr;
          gsize size = 0;
          assert(gdk_pixbuf_save_to_buffer(image, &buffer, &size, "png", nullptr, nullptr));
          png.assign(buffer, size);
          g_free(buffer);
        }
        GtkTargetEntry png_target = {const_cast<gchar*>("image/png"), 0, 0};
        assert(gtk_clipboard_set_with_data(clipboard, &png_target, 1,
            [](GtkClipboard*, GtkSelectionData* selection, guint, gpointer) {
              gtk_selection_data_set(selection, gdk_atom_intern_static_string("image/png"), 8,
                                     reinterpret_cast<const guchar*>(png.data()),
                                     static_cast<gint>(png.size()));
            }, nullptr, nullptr));
        g_autoptr(FlMethodResponse) image_paste = engine.Decode(engine.Call("files.paste"));
        assert(FL_IS_METHOD_SUCCESS_RESPONSE(image_paste));
        auto* images = fl_method_success_response_get_result(FL_METHOD_SUCCESS_RESPONSE(image_paste));
        assert(fl_value_get_type(images) == FL_VALUE_TYPE_LIST && fl_value_get_length(images) == 1);
        auto* marked = fl_value_lookup_string(fl_value_get_list_value(images, 0), "clipboardImage");
        assert(marked && fl_value_get_type(marked) == FL_VALUE_TYPE_BOOL && fl_value_get_bool(marked));

        g_autofree gchar* folder = g_dir_make_tmp("plugin-paste-XXXXXX", nullptr);
        assert(folder);
        const std::string copied = std::string(folder) + "/copied.png";
        assert(g_file_set_contents(copied.c_str(), "png-bytes", -1, nullptr));
        g_autofree gchar* copied_uri = g_filename_to_uri(copied.c_str(), nullptr, nullptr);
        static std::string copied_list;
        copied_list = std::string(copied_uri) + "\r\n";
        assert(gtk_clipboard_set_with_data(clipboard, &uri_list, 1,
            [](GtkClipboard*, GtkSelectionData* selection, guint, gpointer) {
              gtk_selection_data_set(selection, gdk_atom_intern_static_string("text/uri-list"), 8,
                                     reinterpret_cast<const guchar*>(copied_list.data()),
                                     static_cast<gint>(copied_list.size()));
            }, nullptr, nullptr));
        g_autoptr(FlMethodResponse) file_paste = engine.Decode(engine.Call("files.paste"));
        assert(FL_IS_METHOD_SUCCESS_RESPONSE(file_paste));
        auto* pasted_files = fl_method_success_response_get_result(FL_METHOD_SUCCESS_RESPONSE(file_paste));
        assert(fl_value_get_type(pasted_files) == FL_VALUE_TYPE_LIST && fl_value_get_length(pasted_files) == 1);
        auto* copied_file = fl_value_get_list_value(pasted_files, 0);
        assert(fl_value_lookup_string(copied_file, "clipboardImage") == nullptr);
        auto* copied_id = fl_value_lookup_string(copied_file, "id");
        assert(copied_id && fl_value_get_type(copied_id) == FL_VALUE_TYPE_STRING);
        g_autoptr(FlValue) source = fl_value_new_map();
        fl_value_set_string_take(source, "id", fl_value_ref(copied_id));
        engine.Success(engine.Call("files.closeRead", source));
        assert(g_remove(copied.c_str()) == 0 && g_rmdir(folder) == 0);
        gtk_clipboard_clear(clipboard);
        engine.Success(engine.Call("dispose"));
      }
      gtk_widget_destroy(window);
      g_object_unref(window);
      g_signal_handler_disconnect(app, activate_handler);
      g_application_release(G_APPLICATION(app));
      g_application_quit(G_APPLICATION(app));
    };
    g_idle_add(+[](gpointer value) -> gboolean {
      (*static_cast<std::function<void()>*>(value))();
      return G_SOURCE_REMOVE;
    }, &checks);
    assert(g_application_run(G_APPLICATION(app), 0, nullptr) == 0);
    g_application_set_default(nullptr);
    Drain();
  }
  g_test_dbus_down(bus);
  std::puts("Linux native notification click/window activation and link paste passed");
  return 0;
}

}  // namespace

int main(int argc, char** argv) {
  setvbuf(stdout, nullptr, _IONBF, 0);
  g_set_application_name("Desktop service channel tests");
  if (argc == 2 && std::strcmp(argv[1], "--window-activation") == 0) return TestWindowActivation();
  if (argc != 1) {
    std::fputs("Usage: plugin_channel_test [--window-activation]\n", stderr);
    return 2;
  }
  // Never connect these failure-path tests to the user's real desktop bus.
  g_setenv("DBUS_SESSION_BUS_ADDRESS", "unix:path=/nonexistent/bloat-test-bus", TRUE);
  // Nor launch the user's settings application.
  g_setenv("XDG_CURRENT_DESKTOP", "BloatChannelTest", TRUE);
  std::puts("Plugin channel validation");
  TestWireValidation();
  std::puts("Plugin unsupported services and typed file exports");
  TestUnsupportedServices();
  std::puts("Plugin file requests");
  TestFileRequests();
  std::puts("Plugin secure storage requests");
  TestStorageRequests();
  std::puts("Plugin events and engine ownership");
  TestEventsAndOwnership();
  std::puts("Plugin saturated disposal");
  TestPendingDispose();
  std::puts("Plugin unavailable session bus");
  TestUnavailableBus();
  std::puts("Plugin messenger teardown");
  TestMessengerTeardownWithPendingCallback();
  std::puts("Plugin private session bus and host validation");
  TestHeadlessHostWithoutNotificationDaemon();
  std::puts("Linux plugin channel tests passed");
}

#define WIN32_LEAN_AND_MEAN
#include <windows.h>

#include "../../../../apps/bloat/windows/runner/win32_window.h"
#include "desktop_services_windows.h"
#include <flutter/standard_method_codec.h>
#include <flutter_windows.h>
#include <iostream>
#include <roapi.h>
#include <stdexcept>

// Link the real runner with Flutter's test engine boundary and a fixed DPI.
// Native window creation, messages, cleanup and the channel codec are real.
extern "C" UINT FlutterDesktopGetDpiForMonitor(HMONITOR) { return 96; }

using namespace desktop_services;
namespace {
void Check(bool value, const char* message) {
  if (!value) throw std::runtime_error(message);
}
struct WindowState {
  int created = 0, destroyed = 0;
  bool allow_create = true;
};
class ProbeWindow final : public Win32Window {
 public:
  explicit ProbeWindow(WindowState& state) : state_(state) {}
  ~ProbeWindow() override { Destroy(); }

 protected:
  bool OnCreate() override {
    ++state_.created;
    return state_.allow_create;
  }
  void OnDestroy() override { ++state_.destroyed; }

 private:
  WindowState& state_;
};
void WindowLifecycle() {
  WindowState state;
  {
    ProbeWindow window(state);
    window.Destroy();
    Check(state.destroyed == 0, "Destroy without a window ran cleanup");
    Check(window.Create(L"Runner fixture", {0, 0}, {100, 100}),
          "create failed");
    Check(state.created == 1 && state.destroyed == 0,
          "first Create disposed services before startup");
    window.Destroy();
    window.Destroy();
    Check(!window.GetHandle() && state.destroyed == 1,
          "explicit destruction must clean up exactly once");
    Check(window.Create(L"Runner fixture", {0, 0}, {100, 100}),
          "recreate failed");
    Check(state.created == 2 && state.destroyed == 1,
          "recreation ran cleanup without an existing window");
    Check(window.Create(L"Runner fixture", {0, 0}, {100, 100}),
          "replace failed");
    Check(state.created == 3 && state.destroyed == 2,
          "replacing a window must clean up the old window once");
    SendMessageW(window.GetHandle(), WM_CLOSE, 0, 0);
    Check(!window.GetHandle() && state.destroyed == 3,
          "native close did not clean up once");
    state.allow_create = false;
    Check(!window.Create(L"Runner fixture", {0, 0}, {100, 100}),
          "failed setup was accepted");
    Check(!window.GetHandle() && state.destroyed == 4,
          "failed setup retained a window or missed cleanup");
    state.allow_create = true;
    Check(window.Create(L"Runner fixture", {0, 0}, {100, 100}),
          "create failed");
  }
  Check(state.created == 5 && state.destroyed == 5,
        "destructor did not run derived cleanup while members were alive");
}

using V = flutter::EncodableValue;
constexpr auto kMethods = "dev.slopbot.desktop_services/methods";
constexpr auto kEvents = "dev.slopbot.desktop_services/events";
class Messenger final : public flutter::BinaryMessenger {
 public:
  std::map<std::string, flutter::BinaryMessageHandler> handlers;
  mutable int events = 0, ended = 0;
  void Send(const std::string& channel, const uint8_t* bytes, size_t size,
            flutter::BinaryReply = nullptr) const override {
    Check(channel == kEvents, "unexpected outgoing channel");
    if (!bytes && size == 0)
      ++ended;
    else
      ++events;
  }
  void SetMessageHandler(const std::string& channel,
                         flutter::BinaryMessageHandler handler) override {
    if (handler)
      handlers[channel] = std::move(handler);
    else
      handlers.erase(channel);
  }
  void Call(const std::string& channel, const std::string& method,
            bool success = true, const flutter::EncodableMap& arguments = {}) {
    const auto& codec = flutter::StandardMethodCodec::GetInstance();
    const auto call = codec.EncodeMethodCall(
        flutter::MethodCall<V>(method, std::make_unique<V>(arguments)));
    int replies = 0;
    handlers.at(channel)(call->data(), call->size(),
                         [&](const uint8_t* bytes, size_t size) {
                           ++replies;
                           Check(bytes && size && bytes[0] == (success ? 0 : 1),
                                 "unexpected method envelope");
                         });
    Check(replies == 1, "method did not reply exactly once");
  }
};
// The adapter only reads persisted notification metadata during these tests.
// Any accidental storage write fails; no credentials or plaintext files exist.
class EmptyBackend final : public ProtectedStoreBackend {
 public:
  std::unique_ptr<StoreLease> Acquire() override {
    return std::make_unique<StoreLease>();
  }
  std::optional<StoreBytes> Read() override { return std::nullopt; }
  StoreBytes Protect(const StoreBytes&) override { throw 1; }
  StoreBytes Unprotect(const StoreBytes&) override { throw 1; }
  void Publish(const StoreBytes&) override { throw 1; }
};
struct Registration {
  WindowsIdentity identity;
  bool removed = false;
  Registration() {
    GUID guid{};
    Check(SUCCEEDED(CoCreateGuid(&guid)), "fixture GUID failed");
    wchar_t text[40]{};
    Check(StringFromGUID2(guid, text, 40) != 0, "fixture GUID text failed");
    std::wstring suffix(text + 1, 36);
    for (auto& c : suffix)
      if (c >= L'A' && c <= L'F') c += L'a' - L'A';
    identity = {L"dev.slopbot.fixture." + suffix,
                L"Bloat fixture " + suffix,
                L"bloat-fixture-" + suffix,
                text,
                L"--show",
                L"--callback"};
  }
  void Remove() {
    UnregisterWindowsApplication(identity);
    removed = true;
  }
  ~Registration() {
    if (!removed) try {
        Remove();
      } catch (...) {
      }
  }
};
// Synthetic in-memory protection boundary only, never an application fallback.
// The actual ProtectedStore serialization and transaction path still execute.
class MemoryBackend final : public ProtectedStoreBackend {
 public:
  std::optional<StoreBytes> committed;
  int publications = 0, fail_at = 0;
  std::unique_ptr<StoreLease> Acquire() override {
    return std::make_unique<StoreLease>();
  }
  std::optional<StoreBytes> Read() override { return committed; }
  StoreBytes Protect(const StoreBytes& bytes) override { return bytes; }
  StoreBytes Unprotect(const StoreBytes& bytes) override { return bytes; }
  void Publish(const StoreBytes& bytes) override {
    if (++publications == fail_at) throw StoreFailure(StoreError::kUnavailable);
    committed = bytes;
  }
};
class NotificationShell final : public WindowsShell {
 public:
  explicit NotificationShell(WindowsIdentity id)
      : WindowsShell(std::move(id), nullptr) {}
  std::map<std::string, NotificationPost> visible;
  bool fail_prepare = false, fail_show = false, fail_remove = false;
  std::optional<bool> NotificationsAllowed() override { return true; }
  bool Post(const NotificationPost& post, const std::string&,
            const std::string&, bool,
            const std::function<bool()>& before_submit) override {
    if (fail_prepare) throw StoreFailure(StoreError::kUnavailable);
    if (!before_submit()) return false;
    if (fail_show) throw StoreFailure(StoreError::kUnavailable);
    visible[post.identifier] = post;
    return true;
  }
  void Remove(const std::string& identifier) override {
    if (fail_remove) throw StoreFailure(StoreError::kUnavailable);
    visible.erase(identifier);
  }
  void Clear() override { visible.clear(); }
  void Badge(int) override {}
};
void NotificationFailures() {
  Registration registration;
  constexpr auto key = "desktop_services.notifications.delivered.v1";
  const NotificationPost old{"card", "scope", "room", "old", "room"};
  const std::vector<std::string> old_fields{"card", "scope", "room", "old"};
  for (const auto* mode : {"success", "prepare", "show", "remove", "persist"}) {
    const std::string fault(mode);
    MemoryBackend backend;
    ProtectedStore store(backend);
    store.Put(key, EncodeFields(old_fields));
    NotificationGate gate;
    StartupRouter router(gate, true);
    NotificationShell shell(registration.identity);
    shell.visible[old.identifier] = old;
    WindowState state;
    ProbeWindow window(state);
    Check(window.Create(L"Notification fixture", {0, 0}, {100, 100}),
          "create failed");
    Messenger messenger;
    WindowsDesktopServices services(&messenger, window.GetHandle(),
                                    window.GetHandle(), store, gate, router,
                                    shell);
    using M = flutter::EncodableMap;
    using L = flutter::EncodableList;
    messenger.Call(kMethods, "notifications.scope", true,
                   M{{V("scope"), V("scope")}});
    messenger.Call(kMethods, "notifications.configure", true,
                   M{{V("enabled"), V(true)},
                     {V("sound"), V(false)},
                     {V("badge"), V(false)},
                     {V("clearDelivered"), V(false)}});
    shell.fail_prepare = fault == "prepare";
    shell.fail_show = fault == "show";
    shell.fail_remove = fault == "remove";
    // Seen markers commit first; fail only delivery metadata publication.
    if (fault == "persist") backend.fail_at = backend.publications + 2;
    messenger.Call(kMethods, "notifications.post", fault == "success",
                   M{{V("identifier"), V("card")},
                     {V("scope"), V("scope")},
                     {V("target"), V("room")},
                     {V("visibilityTarget"), V("room")},
                     {V("marker"), V("new")},
                     {V("title"), V("Example")},
                     {V("body"), V("Synthetic")},
                     {V("sound"), V(false)},
                     {V("configuration"),
                      V(static_cast<std::int64_t>(gate.configuration()))}});
    const auto persisted = DecodeFields(store.Get(key).value(), 4);
    if (fault == "prepare" || fault == "remove") {
      Check(shell.visible.at("card").marker == "old" && persisted == old_fields,
            "failure before removal changed the previous delivery record");
      shell.fail_remove = false;
      messenger.Call(
          kMethods, "notifications.markViewed", true,
          M{{V("target"), V("room")}, {V("markers"), V(L{V("old")})}});
      Check(shell.visible.empty(), "previous marker no longer clears its card");
    } else if (fault == "success") {
      Check(
          shell.visible.at("card").marker == "new" && persisted.back() == "new",
          "replacement was not recorded");
      messenger.Call(
          kMethods, "notifications.markViewed", true,
          M{{V("target"), V("room")}, {V("markers"), V(L{V("old")})}});
      Check(shell.visible.at("card").marker == "new",
            "old read removed replacement");
      messenger.Call(
          kMethods, "notifications.markViewed", true,
          M{{V("target"), V("room")}, {V("markers"), V(L{V("new")})}});
      Check(shell.visible.empty(), "new read did not remove replacement");
    } else {
      Check(shell.visible.empty(), "failed replacement stranded an older card");
      Check(persisted.back() == (fault == "persist" ? "old" : "new"),
            "delivery metadata did not follow its storage transaction");
    }
  }
  registration.Remove();
}
void Channels() {
  Registration registration;
  for (const bool explicit_dispose : {true, false}) {
    EmptyBackend backend;
    ProtectedStore store(backend);
    NotificationGate gate;
    StartupRouter router(gate, true);
    WindowsShell shell(registration.identity, nullptr);
    WindowState state;
    ProbeWindow window(state);
    Check(window.Create(L"Channel fixture", {0, 0}, {100, 100}),
          "create failed");
    Messenger messenger;
    {
      WindowsDesktopServices services(&messenger, window.GetHandle(),
                                      window.GetHandle(), store, gate, router,
                                      shell);
      messenger.Call(kMethods, "notifications.settings");
      messenger.Call(kEvents, "listen");
      Check(messenger.events > 0 && messenger.ended == 0, "listen failed");
      messenger.Call(kEvents, "cancel");
      services.ActionsAvailable();
      Check(messenger.ended == 0, "cancelled listener received an end event");
      messenger.Call(kEvents, "listen");
      if (explicit_dispose) {
        messenger.Call(kMethods, "dispose");
        services.Dispose();
        Check(messenger.ended == 1,
              "dispose did not end the active stream once");
        const auto events = messenger.events;
        services.ActionsAvailable();
        services.Poll();
        Check(messenger.events == events, "disposed adapter emitted an event");
        messenger.Call(kMethods, "capabilities", false);
        messenger.Call(kEvents, "listen", false);
      }
    }
    Check(messenger.ended == 1 && messenger.handlers.empty(),
          "adapter teardown left a stream or callback registered");
  }
  registration.Remove();
}
}  // namespace
int main() {
  if (FAILED(OleInitialize(nullptr))) return 1;
  struct Com {
    ~Com() { OleUninitialize(); }
  } com;
  if (FAILED(RoInitialize(RO_INIT_SINGLETHREADED))) return 1;
  struct Runtime {
    ~Runtime() { RoUninitialize(); }
  } runtime;
  try {
    WindowLifecycle();
    Channels();
    NotificationFailures();
  } catch (...) {
    std::cerr << "Native runner/channel lifecycle fixture failed.\n";
    return 1;
  }
  std::cout << "Runner creation, failure, recreation, destruction, channel "
               "disposal and notification failure sequencing passed.\n";
}

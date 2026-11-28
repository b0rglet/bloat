#define WIN32_LEAN_AND_MEAN
#include <windows.h>

#include "../../../../apps/bloat/windows/runner/win32_window.h"
#include "desktop_services_windows.h"
#include <algorithm>
#include <flutter/method_result_functions.h>
#include <flutter/standard_method_codec.h>
#include <flutter_windows.h>
#include <iostream>
#include <roapi.h>
#include <shlobj.h>
#include <stdexcept>
#include <winrt/base.h>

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
  // The decoded reply of one method call. File operations reply after their
  // worker finishes and the adapter is polled, so it may be filled in later.
  struct Reply {
    enum class Kind { kPending, kSuccess, kError, kNotImplemented };
    Kind kind = Kind::kPending;
    V value;
    std::string code, message;
    bool Failed(const char* expected) const {
      return kind == Kind::kError && code == expected;
    }
  };
  std::shared_ptr<Reply> Invoke(const std::string& method,
                                const flutter::EncodableMap& arguments = {}) {
    const auto& codec = flutter::StandardMethodCodec::GetInstance();
    const auto call = codec.EncodeMethodCall(
        flutter::MethodCall<V>(method, std::make_unique<V>(arguments)));
    auto reply = std::make_shared<Reply>();
    handlers.at(kMethods)(
        call->data(), call->size(), [reply](const uint8_t* bytes, size_t size) {
          Check(reply->kind == Reply::Kind::kPending, "method replied twice");
          if (!bytes || !size) {
            reply->kind = Reply::Kind::kNotImplemented;
            return;
          }
          flutter::MethodResultFunctions<V> result(
              [&](const V* value) {
                reply->kind = Reply::Kind::kSuccess;
                if (value) reply->value = *value;
              },
              [&](const std::string& code, const std::string& message,
                  const V*) {
                reply->kind = Reply::Kind::kError;
                reply->code = code;
                reply->message = message;
              },
              [&] { reply->kind = Reply::Kind::kNotImplemented; });
          Check(flutter::StandardMethodCodec::GetInstance()
                    .DecodeAndProcessResponseEnvelope(bytes, size, &result),
                "method reply could not be decoded");
        });
    return reply;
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
// Lets a NotificationState, which owns its backend on its worker thread, write
// to a fixture backend that the test inspects after NotificationState::Flush.
class SharedBackend final : public ProtectedStoreBackend {
 public:
  explicit SharedBackend(ProtectedStoreBackend& target) : target_(target) {}
  std::unique_ptr<StoreLease> Acquire() override { return target_.Acquire(); }
  std::optional<StoreBytes> Read() override { return target_.Read(); }
  StoreBytes Protect(const StoreBytes& bytes) override {
    return target_.Protect(bytes);
  }
  StoreBytes Unprotect(const StoreBytes& bytes) override {
    return target_.Unprotect(bytes);
  }
  void Publish(const StoreBytes& bytes) override { target_.Publish(bytes); }

 private:
  ProtectedStoreBackend& target_;
};
NotificationState::Backend SharedWith(ProtectedStoreBackend& backend) {
  return [&backend] { return std::make_unique<SharedBackend>(backend); };
}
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
  // Fails every publication until cleared. NotificationState writes from its
  // worker thread; the fixture changes this only around Save and Flush, which
  // order it with that thread.
  bool fail_all = false;
  std::unique_ptr<StoreLease> Acquire() override {
    return std::make_unique<StoreLease>();
  }
  std::optional<StoreBytes> Read() override { return committed; }
  StoreBytes Protect(const StoreBytes& bytes) override { return bytes; }
  StoreBytes Unprotect(const StoreBytes& bytes) override { return bytes; }
  void Publish(const StoreBytes& bytes) override {
    if (fail_all || ++publications == fail_at)
      throw StoreFailure(StoreError::kUnavailable);
    committed = bytes;
  }
};
class NotificationShell final : public WindowsShell {
 public:
  explicit NotificationShell(WindowsIdentity id)
      : WindowsShell(std::move(id), nullptr) {}
  std::map<std::string, NotificationPost> visible;
  std::string last_title, last_body;
  bool fail_prepare = false, fail_show = false, fail_remove = false;
  std::optional<bool> NotificationsAllowed() override { return true; }
  bool Post(const NotificationPost& post, const std::string& title,
            const std::string& body, bool,
            const std::function<bool()>& before_submit) override {
    last_title = title;
    last_body = body;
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
    NotificationState records(SharedWith(backend));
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
                                    window.GetHandle(), store, records, gate,
                                    router, shell);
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
    Check(records.Flush(), "earlier notification state was not written");
    // A submitted toast queues its seen marker and its delivery metadata for
    // one publication off the platform thread; fail it. The toast is shown
    // regardless and the write is tried again.
    backend.fail_all = fault == "persist";
    const auto publications = backend.publications;
    messenger.Call(kMethods, "notifications.post",
                   fault == "success" || fault == "persist",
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
    const bool written = records.Flush();
    if (fault == "persist") {
      Check(!written && shell.visible.at("card").marker == "new",
            "a failed state write stopped the toast or was not reported");
      Check(DecodeFields(store.Get(key).value(), 4) == old_fields,
            "a failed state write changed the store");
      backend.fail_all = false;
      Check(records.Flush(), "a failed state write was not tried again");
    } else {
      Check(written, "notification state was not written");
    }
    const auto persisted = DecodeFields(store.Get(key).value(), 4);
    // The marker is recorded after every outcome, so a restart cannot
    // announce the event again; a toast that reached submission cost one
    // publication.
    const auto seen = DecodeFields(
        store.Get("desktop_services.notifications.seen.v1").value(),
        NotificationGate::kSeenLimit * 2);
    Check(std::find(seen.begin(), seen.end(), "new") != seen.end(),
          "the event's marker was not recorded");
    if (fault == "success" || fault == "show")
      Check(backend.publications == publications + 1,
            "a submitted toast rewrote the protected store more than once");
    if (fault == "prepare" || fault == "remove") {
      Check(shell.visible.at("card").marker == "old" && persisted == old_fields,
            "failure before removal changed the previous delivery record");
      shell.fail_remove = false;
      messenger.Call(
          kMethods, "notifications.markViewed", true,
          M{{V("target"), V("room")}, {V("markers"), V(L{V("old")})}});
      Check(shell.visible.empty(), "previous marker no longer clears its card");
    } else if (fault == "success" || fault == "persist") {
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
      Check(persisted.back() == "new",
            "delivery metadata did not follow its storage transaction");
    }
  }
  registration.Remove();
}
// A scope Bloat drops (a signed-out or removed account) takes its seen markers
// out of the protected store; other scopes keep theirs.
void RetiredScopeMarkers() {
  Registration registration;
  constexpr auto key = "desktop_services.notifications.seen.v1";
  MemoryBackend backend;
  ProtectedStore store(backend);
  NotificationState records(SharedWith(backend));
  NotificationGate gate;
  StartupRouter router(gate, true);
  NotificationShell shell(registration.identity);
  WindowState state;
  ProbeWindow window(state);
  Check(window.Create(L"Scope fixture", {0, 0}, {100, 100}), "create failed");
  Messenger messenger;
  WindowsDesktopServices services(&messenger, window.GetHandle(),
                                  window.GetHandle(), store, records, gate,
                                  router, shell);
  using M = flutter::EncodableMap;
  using L = flutter::EncodableList;
  auto bind = [&](L scopes) {
    messenger.Call(kMethods, "notifications.scopes", true,
                   M{{V("scopes"), V(std::move(scopes))}});
  };
  auto post = [&](const char* owner, const char* marker) {
    messenger.Call(
        kMethods, "notifications.post", true,
        M{{V("identifier"), V(std::string("card-") + owner)},
          {V("scope"), V(owner)},
          {V("target"), V("room")},
          {V("visibilityTarget"), V("room")},
          {V("marker"), V(marker)},
          {V("title"), V("Example")},
          {V("body"), V("Synthetic")},
          {V("sound"), V(false)},
          {V("configuration"),
           V(static_cast<std::int64_t>(gate.configuration()))}});
  };
  auto seen = [&] {
    Check(records.Flush(), "notification state was not written");
    return DecodeFields(store.Get(key).value(),
                        NotificationGate::kSeenLimit * 2);
  };
  auto has = [](const std::vector<std::string>& fields, const char* value) {
    return std::find(fields.begin(), fields.end(), value) != fields.end();
  };
  bind(L{V("account-a"), V("account-b")});
  messenger.Call(kMethods, "notifications.configure", true,
                 M{{V("enabled"), V(true)},
                   {V("sound"), V(false)},
                   {V("badge"), V(false)},
                   {V("clearDelivered"), V(false)}});
  post("account-a", "event-a");
  post("account-b", "event-b");
  Check(has(seen(), "event-a") && has(seen(), "event-b"),
        "both scopes' markers were not recorded");
  bind(L{V("account-b")});
  Check(!has(seen(), "account-a") && !has(seen(), "event-a") &&
            has(seen(), "event-b"),
        "a dropped scope's markers stayed in the protected store");
  post("account-b", "event-b2");
  Check(!has(seen(), "event-a") && has(seen(), "event-b2"),
        "a later toast wrote a dropped scope's markers back");
  // Dropping the last scope through the single-scope call retires it too.
  messenger.Call(kMethods, "notifications.scope", true,
                 M{{V("scope"), flutter::EncodableValue()}});
  Check(!has(seen(), "event-b") && !has(seen(), "event-b2"),
        "clearing the single scope kept its markers");
  registration.Remove();
}
// A title or body over the toast budget, such as a long room name with the
// router's " - <user id>" suffix, is shortened and delivered, not refused.
// Toasts also never write the credential vault: here it fails every write,
// and the markers land in the notification store.
void LongNotificationText() {
  Registration registration;
  EmptyBackend vault;
  ProtectedStore store(vault);
  MemoryBackend backend;
  NotificationState records(SharedWith(backend));
  NotificationGate gate;
  StartupRouter router(gate, true);
  NotificationShell shell(registration.identity);
  WindowState state;
  ProbeWindow window(state);
  Check(window.Create(L"Long text fixture", {0, 0}, {100, 100}),
        "create failed");
  Messenger messenger;
  WindowsDesktopServices services(&messenger, window.GetHandle(),
                                  window.GetHandle(), store, records, gate,
                                  router, shell);
  using M = flutter::EncodableMap;
  messenger.Call(kMethods, "notifications.scope", true,
                 M{{V("scope"), V("scope")}});
  messenger.Call(kMethods, "notifications.configure", true,
                 M{{V("enabled"), V(true)},
                   {V("sound"), V(false)},
                   {V("badge"), V(false)},
                   {V("clearDelivered"), V(false)}});
  const std::string ellipsis = "\xe2\x80\xa6";
  const auto title = std::string(8180, 'r') + " \xe2\x80\x94 @user:example.org";
  const auto body = std::string(9000, 'b');
  messenger.Call(kMethods, "notifications.post", true,
                 M{{V("identifier"), V("card")},
                   {V("scope"), V("scope")},
                   {V("target"), V("room")},
                   {V("visibilityTarget"), V("room")},
                   {V("marker"), V("event")},
                   {V("title"), V(title)},
                   {V("body"), V(body)},
                   {V("sound"), V(false)},
                   {V("configuration"),
                    V(static_cast<std::int64_t>(gate.configuration()))}});
  Check(shell.visible.count("card") == 1, "a long title was not delivered");
  Check(records.Flush(), "notification state was not written");
  {
    ProtectedStore notes(backend);
    const auto seen = notes.Get("desktop_services.notifications.seen.v1");
    Check(seen && seen->find("event") != std::string::npos &&
              notes.Get("desktop_services.notifications.delivered.v1"),
          "a toast's state did not reach the notification store");
  }
  Check(shell.last_title.size() <= 8192 && shell.last_body.size() <= 8192,
        "long notification text was not shortened");
  Check(shell.last_title.compare(0, 8180, title, 0, 8180) == 0 &&
            shell.last_title.compare(shell.last_title.size() - 3, 3,
                                     ellipsis) == 0,
        "a shortened title lost its start or its ellipsis");
  // Far larger input is still refused as invalid.
  messenger.Call(kMethods, "notifications.post", false,
                 M{{V("identifier"), V("card")},
                   {V("scope"), V("scope")},
                   {V("target"), V("room")},
                   {V("visibilityTarget"), V("room")},
                   {V("marker"), V("event-2")},
                   {V("title"), V(std::string(1024 * 1024 + 1, 't'))},
                   {V("body"), V("b")},
                   {V("sound"), V(false)},
                   {V("configuration"),
                    V(static_cast<std::int64_t>(gate.configuration()))}});
  registration.Remove();
}
void Channels() {
  Registration registration;
  for (const bool explicit_dispose : {true, false}) {
    EmptyBackend backend;
    ProtectedStore store(backend);
    NotificationState records(SharedWith(backend));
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
                                      window.GetHandle(), store, records, gate,
                                      router, shell);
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
    // The empty backend fails any write, so this also checks none was queued.
    Check(records.Flush(), "the channel fixture wrote notification state");
  }
  registration.Remove();
}
// A launch leaves the registration of another existing copy (the installed
// one) alone and takes it over only once that copy is gone; a development
// build writes no registration at all; the explicit command always writes.
void RegistrationPolicies() {
  Registration registration;
  const auto& id = registration.identity;
  const auto command_key =
      L"Software\\Classes\\" + id.protocol + L"\\shell\\open\\command";
  const auto server_key =
      L"Software\\Classes\\CLSID\\" + id.activator_clsid + L"\\LocalServer32";
  PWSTR programs = nullptr;
  Check(SUCCEEDED(SHGetKnownFolderPath(FOLDERID_Programs, 0, nullptr, &programs)),
        "Start Menu folder unavailable");
  const auto shortcut =
      std::wstring(programs) + L"\\" + id.display_name + L".lnk";
  CoTaskMemFree(programs);
  wchar_t executable[32768]{}, temporary[MAX_PATH + 1]{};
  Check(GetModuleFileNameW(nullptr, executable, 32768) != 0 &&
            GetTempPathW(MAX_PATH + 1, temporary) != 0,
        "fixture paths unavailable");
  // Another copy of the application: a real executable elsewhere.
  const auto other = std::wstring(temporary) + L"bloat-other-copy-" +
                     std::to_wstring(GetCurrentProcessId()) + L".exe";
  // Runs before Registration's cleanup: point any registration back at this
  // executable, which unregistering removes, even after a failed check.
  struct Cleanup {
    std::wstring path;
    WindowsIdentity identity;
    const bool& removed;
    ~Cleanup() {
      if (!removed) try {
          WindowsShell restore(identity, nullptr);
        } catch (...) {
        }
      DeleteFileW(path.c_str());
    }
  } cleanup{other, id, registration.removed};
  Check(CopyFileW(executable, other.c_str(), FALSE) != FALSE,
        "other copy fixture failed");
  auto value = [](const std::wstring& key) {
    wchar_t text[32768]{};
    DWORD size = sizeof(text);
    return RegGetValueW(HKEY_CURRENT_USER, key.c_str(), nullptr, RRF_RT_REG_SZ,
                        nullptr, text, &size) == ERROR_SUCCESS
               ? std::wstring(text)
               : std::wstring();
  };
  auto set = [](const std::wstring& key, const std::wstring& text) {
    Check(RegSetKeyValueW(HKEY_CURRENT_USER, key.c_str(), nullptr, REG_SZ,
                          text.c_str(),
                          static_cast<DWORD>((text.size() + 1) *
                                             sizeof(wchar_t))) == ERROR_SUCCESS,
          "registry fixture write failed");
  };
  auto link = [&](const std::wstring* retarget) {
    winrt::com_ptr<IShellLinkW> shell_link;
    Check(SUCCEEDED(CoCreateInstance(CLSID_ShellLink, nullptr,
                                     CLSCTX_INPROC_SERVER,
                                     IID_PPV_ARGS(shell_link.put()))) &&
              SUCCEEDED(shell_link.as<IPersistFile>()->Load(shortcut.c_str(),
                                                            STGM_READWRITE)),
          "shortcut fixture could not be read");
    if (retarget)
      Check(SUCCEEDED(shell_link->SetPath(retarget->c_str())) &&
                SUCCEEDED(shell_link.as<IPersistFile>()->Save(shortcut.c_str(),
                                                              TRUE)),
            "shortcut fixture could not be changed");
    wchar_t target[32768]{};
    Check(SUCCEEDED(shell_link->GetPath(target, 32768, nullptr, SLGP_RAWPATH)),
          "shortcut fixture target unavailable");
    return std::wstring(target);
  };
  auto starts = [](const std::wstring& text, const std::wstring& path) {
    return text.rfind(L"\"" + path + L"\"", 0) == 0;
  };
  {
    WindowsShell shell(id, nullptr, WindowsRegistration::kNone);
    Check(!shell.HasNotifications() && !shell.HasAuthentication() &&
              value(command_key).empty() && value(server_key).empty() &&
              GetFileAttributesW(shortcut.c_str()) == INVALID_FILE_ATTRIBUTES,
          "a development build wrote registration");
  }
  { WindowsShell shell(id, nullptr); }  // The registration command.
  Check(starts(value(command_key), executable) &&
            starts(value(server_key), executable) && link(nullptr) == executable,
        "the registration command did not register this executable");
  // The installed copy registered itself; this copy is then launched.
  set(command_key, L"\"" + other + L"\" " + id.callback_argument + L" \"%1\"");
  set(server_key, L"\"" + other + L"\" -Embedding");
  link(&other);
  {
    WindowsShell shell(id, nullptr, WindowsRegistration::kKeepOtherCopies);
    Check(shell.HasAuthentication(),
          "keeping another copy's URL handler disabled browser callbacks");
  }
  Check(starts(value(command_key), other) && starts(value(server_key), other) &&
            link(nullptr) == other,
        "a launch took over another existing copy's registration");
  // Once that copy is gone, the launch registers itself.
  Check(DeleteFileW(other.c_str()) != FALSE, "other copy cleanup failed");
  { WindowsShell shell(id, nullptr, WindowsRegistration::kKeepOtherCopies); }
  Check(starts(value(command_key), executable) &&
            starts(value(server_key), executable) && link(nullptr) == executable,
        "a launch kept the registration of a copy that no longer exists");
  registration.Remove();
  Check(GetFileAttributesW(shortcut.c_str()) == INVALID_FILE_ATTRIBUTES,
        "registration fixture left its shortcut");
}
// Another program's shortcut under the application's name is never replaced
// or deleted, and it does not stop registration from being removed: the
// installer rolls back a failed registration by unregistering.
void ForeignShortcut() {
  Registration registration;
  const auto& identity = registration.identity;
  PWSTR programs = nullptr;
  Check(SUCCEEDED(SHGetKnownFolderPath(FOLDERID_Programs, 0, nullptr, &programs)),
        "Start Menu folder unavailable");
  const auto path =
      std::wstring(programs) + L"\\" + identity.display_name + L".lnk";
  CoTaskMemFree(programs);
  struct Cleanup {
    std::wstring path;
    ~Cleanup() { DeleteFileW(path.c_str()); }
  } cleanup{path};
  wchar_t executable[32768]{};
  Check(GetModuleFileNameW(nullptr, executable, 32768) != 0,
        "fixture executable unavailable");
  auto exists = [&] {
    return GetFileAttributesW(path.c_str()) != INVALID_FILE_ATTRIBUTES;
  };
  Check(!exists() && !ForeignWindowsShortcut(identity),
        "the fixture's shortcut name is already in use");
  {
    // It even points at this executable; only the identity makes one ours.
    winrt::com_ptr<IShellLinkW> link;
    Check(SUCCEEDED(CoCreateInstance(CLSID_ShellLink, nullptr,
                                     CLSCTX_INPROC_SERVER,
                                     IID_PPV_ARGS(link.put()))) &&
              SUCCEEDED(link->SetPath(executable)) &&
              SUCCEEDED(link.as<IPersistFile>()->Save(path.c_str(), TRUE)),
          "foreign shortcut fixture failed");
  }
  Check(ForeignWindowsShortcut(identity), "a foreign shortcut was not detected");
  {
    WindowsShell shell(identity, nullptr);
    Check(!shell.HasNotifications(),
          "registration took over another program's shortcut");
  }
  UnregisterWindowsApplication(identity);
  Check(exists() && ForeignWindowsShortcut(identity),
        "removing registration deleted another program's shortcut");
  // Something that is not a shortcut at all is foreign in the same way.
  Check(DeleteFileW(path.c_str()) != FALSE, "foreign shortcut cleanup failed");
  Check(CreateDirectoryW(path.c_str(), nullptr) != FALSE,
        "foreign directory fixture failed");
  Check(ForeignWindowsShortcut(identity), "a foreign directory was not detected");
  UnregisterWindowsApplication(identity);
  Check(RemoveDirectoryW(path.c_str()) != FALSE,
        "removing registration deleted a foreign directory");
  // With the name free, registration writes its own shortcut and removal
  // deletes exactly that one.
  {
    WindowsShell shell(identity, nullptr);
    Check(shell.HasNotifications() && exists() &&
              !ForeignWindowsShortcut(identity),
          "registration did not create the application's shortcut");
  }
  registration.Remove();
  Check(!exists(), "removing registration left the application's shortcut");
}
// Drives the adapter's handlers with the arguments Dart can send: the values
// they accept, the bounds and types they refuse, and the error code each
// refusal maps to. Nothing here shows a dialog, a window or a browser, reads
// or sets the clipboard, or posts a toast; those calls are made only with
// arguments that are refused before the system is asked.
void Handlers() {
  using M = flutter::EncodableMap;
  using L = flutter::EncodableList;
  using Kind = Messenger::Reply::Kind;
  Registration registration;
  MemoryBackend backend;
  ProtectedStore store(backend);
  // Notification state is written on its worker thread while this fixture
  // drives the storage methods, including an injected publication failure,
  // on this thread. Give it a backend of its own, as the app does, so the two
  // never share the unsynchronized fixture backend or its failure counter.
  MemoryBackend notes;
  NotificationState records(SharedWith(notes));
  NotificationGate gate;
  StartupRouter router(gate, true);
  NotificationShell shell(registration.identity);
  WindowState state;
  ProbeWindow window(state);
  Check(window.Create(L"Handler fixture", {0, 0}, {100, 100}), "create failed");
  Messenger messenger;
  WindowsDesktopServices services(&messenger, window.GetHandle(),
                                  window.GetHandle(), store, records, gate,
                                  router, shell);
  router.EngineReady();
  auto call = [&](const char* method, const M& arguments = {}) {
    return messenger.Invoke(method, arguments);
  };
  // Waits for a reply that a file worker delivers through Poll.
  auto settled = [&](const std::shared_ptr<Messenger::Reply>& reply) {
    const auto deadline = GetTickCount64() + 5000;
    while (reply->kind == Kind::kPending && GetTickCount64() < deadline) {
      MSG message{};
      while (PeekMessageW(&message, nullptr, 0, 0, PM_REMOVE)) {
        TranslateMessage(&message);
        DispatchMessageW(&message);
      }
      services.Poll();
      MsgWaitForMultipleObjectsEx(0, nullptr, 5, QS_ALLINPUT,
                                  MWMO_INPUTAVAILABLE);
    }
    Check(reply->kind != Kind::kPending, "a file handler never replied");
    return reply;
  };
  auto succeeds = [&](const char* method, const M& arguments = {}) {
    const auto reply = call(method, arguments);
    Check(reply->kind == Kind::kSuccess, method);
    return reply->value;
  };
  auto invalid = [&](const char* method, const M& arguments = {}) {
    Check(call(method, arguments)->Failed("invalidInput"), method);
  };
  auto flag = [](const V& map, const char* key) {
    return std::get<bool>(std::get<M>(map).at(V(key)));
  };
  const std::string huge(ProtectedStore::kMaxValue + 1, 'v');

  const auto capabilities = succeeds("capabilities");
  Check(flag(capabilities, "window") && flag(capabilities, "files"),
        "capabilities misreport the window or file services");
  const bool can_authenticate = flag(capabilities, "authentication");
  Check(call("bogus")->kind == Kind::kNotImplemented,
        "an unknown method was handled");

  // Storage: opaque application keys only, with the store's own bounds.
  Check(succeeds("storage.read", M{{V("key"), V("account")}}).IsNull(),
        "an absent key did not read as null");
  succeeds("storage.write", M{{V("key"), V("account")}, {V("value"), V("one")}});
  Check(std::get<std::string>(
            succeeds("storage.read", M{{V("key"), V("account")}})) == "one",
        "a stored value did not read back");
  succeeds("storage.write", M{{V("key"), V("account")}, {V("value"), V("")}});
  Check(std::get<std::string>(
            succeeds("storage.read", M{{V("key"), V("account")}})).empty(),
        "an empty value was not stored");
  succeeds("storage.delete", M{{V("key"), V("account")}});
  succeeds("storage.delete", M{{V("key"), V("account")}});
  Check(succeeds("storage.read", M{{V("key"), V("account")}}).IsNull(),
        "a deleted key still reads");
  for (const auto* method : {"storage.read", "storage.write", "storage.delete"}) {
    invalid(method);
    invalid(method, M{{V("key"), V("")}, {V("value"), V("x")}});
    invalid(method, M{{V("key"), V(7)}, {V("value"), V("x")}});
    invalid(method, M{{V("key"), V(std::string(ProtectedStore::kMaxKey + 1, 'k'))},
                      {V("value"), V("x")}});
    invalid(method, M{{V("key"), V(std::string("a\0b", 3))}, {V("value"), V("x")}});
    invalid(method, M{{V("key"), V("bad\xff")}, {V("value"), V("x")}});
    // The adapter's own records are not reachable through the channel.
    invalid(method, M{{V("key"), V("desktop_services.notifications.seen.v1")},
                      {V("value"), V("x")}});
  }
  invalid("storage.write", M{{V("key"), V("account")}});
  invalid("storage.write", M{{V("key"), V("account")}, {V("value"), V(huge)}});
  invalid("storage.write", M{{V("key"), V("account")}, {V("value"), V(1)}});
  Check(call("storage.rename", M{{V("key"), V("account")}})->kind ==
            Kind::kNotImplemented,
        "an unknown storage method was handled");
  backend.fail_at = backend.publications + 1;
  Check(call("storage.write", M{{V("key"), V("account")}, {V("value"), V("x")}})
            ->Failed("failed"),
        "a storage failure was not reported as a failure");
  Check(succeeds("storage.read", M{{V("key"), V("account")}}).IsNull(),
        "a failed write changed the store");

  // Notifications.
  const auto settings = succeeds("notifications.requestAuthorization");
  Check(std::get<std::string>(std::get<M>(settings).at(V("permission"))) ==
            "authorized" && flag(settings, "alerts") && flag(settings, "badge"),
        "authorization did not report the system setting");
  invalid("notifications.configure");
  invalid("notifications.configure",
          M{{V("enabled"), V("yes")}, {V("sound"), V(false)},
            {V("badge"), V(false)}, {V("clearDelivered"), V(false)}});
  succeeds("notifications.configure",
           M{{V("enabled"), V(true)}, {V("sound"), V(true)},
             {V("badge"), V(true)}, {V("clearDelivered"), V(true)}});
  invalid("notifications.scope");
  invalid("notifications.scopes");
  invalid("notifications.scopes", M{{V("scopes"), V("a")}});
  invalid("notifications.scopes", M{{V("scopes"), V(L{V("a"), V(1)})}});
  invalid("notifications.scopes", M{{V("scopes"), V(L(4097, V("a")))}});
  succeeds("notifications.scopes", M{{V("scopes"), V(L{V("a"), V("b")})}});
  invalid("notifications.configureScope",
          M{{V("scope"), V("other")}, {V("enabled"), V(true)},
            {V("sound"), V(true)}, {V("clearDelivered"), V(false)}});
  invalid("notifications.configureScope",
          M{{V("scope"), V("a")}, {V("enabled"), V(true)}});
  const auto first = succeeds(
      "notifications.configureScope",
      M{{V("scope"), V("a")}, {V("enabled"), V(true)}, {V("sound"), V(false)},
        {V("clearDelivered"), V(false)}});
  const auto second = succeeds(
      "notifications.configureScope",
      M{{V("scope"), V("a")}, {V("enabled"), V(false)}, {V("sound"), V(false)},
        {V("clearDelivered"), V(true)}});
  Check(std::get<std::int64_t>(second) > std::get<std::int64_t>(first),
        "a scope change did not advance its revision");
  invalid("notifications.view");
  invalid("notifications.view", M{{V("targets"), V(L(1001, V("room")))}});
  succeeds("notifications.view",
           M{{V("targets"), V(L{V("room")})}, {V("scope"), V("a")}});
  succeeds("notifications.view", M{{V("targets"), V(L{})}});
  invalid("notifications.post");
  invalid("notifications.post",
          M{{V("identifier"), V("card")}, {V("scope"), V("a")},
            {V("target"), V("room")}, {V("visibilityTarget"), V("room")},
            {V("marker"), V("m")}, {V("title"), V("t")}, {V("body"), V("b")},
            {V("sound"), V(false)}, {V("configuration"), V(-1)}});
  invalid("notifications.post",
          M{{V("identifier"), V("")}, {V("scope"), V("a")},
            {V("target"), V("room")}, {V("visibilityTarget"), V("room")},
            {V("marker"), V("m")}, {V("title"), V("t")}, {V("body"), V("b")},
            {V("sound"), V(false)}, {V("configuration"), V(0)}});
  Check(shell.visible.empty(), "a refused post reached the shell");
  invalid("notifications.markViewed", M{{V("target"), V("room")}});
  invalid("notifications.markViewed",
          M{{V("target"), V("room")}, {V("markers"), V(L(1001, V("m")))}});
  invalid("notifications.clearTarget");
  succeeds("notifications.clearTarget",
           M{{V("target"), V("room")}, {V("scope"), V("a")}});
  invalid("notifications.clearScope");
  succeeds("notifications.clearScope", M{{V("scope"), V("a")}});
  shell.visible["stale"] = {"stale", "a", "room", "m", "room"};
  succeeds("notifications.clearAll");
  Check(shell.visible.empty(), "clearing every notification left a card");
  invalid("notifications.badge");
  invalid("notifications.badge", M{{V("count"), V(-1)}});
  invalid("notifications.badge",
          M{{V("count"), V(static_cast<std::int64_t>(2147483648LL))}});
  invalid("notifications.badge", M{{V("count"), V("3")}});
  succeeds("notifications.badge", M{{V("count"), V(3)}});
  succeeds("notifications.badge",
           M{{V("count"), V(static_cast<std::int64_t>(2147483647LL))}});
  Check(std::get<L>(succeeds("notifications.takeActions")).empty(),
        "an action appeared without an activation");

  // Window.
  const auto shown = succeeds("window.state");
  Check(!flag(shown, "visible") && !flag(shown, "focused"),
        "a hidden fixture window reported itself visible or focused");
  invalid("window.appearance");
  invalid("window.appearance", M{{V("dark"), V(1)}, {V("backgroundArgb"), V(0)}});
  for (const auto colour : {static_cast<std::int64_t>(-1),
                            static_cast<std::int64_t>(0x80112233LL),
                            static_cast<std::int64_t>(0x1ff112233LL)})
    invalid("window.appearance",
            M{{V("dark"), V(true)}, {V("backgroundArgb"), V(colour)}});
  // The caption colour needs Windows 11; older systems report a failure.
  const auto appearance = call(
      "window.appearance",
      M{{V("dark"), V(true)},
        {V("backgroundArgb"), V(static_cast<std::int64_t>(0xff112233LL))}});
  Check(appearance->kind == Kind::kSuccess || appearance->Failed("failed"),
        "a valid appearance was refused as invalid");
  succeeds("window.close");
  MSG close{};
  Check(PeekMessageW(&close, window.GetHandle(), WM_CLOSE, WM_CLOSE,
                     PM_REMOVE) != FALSE,
        "window.close did not ask the window to close");

  // Browser sign-in: refused before any browser is opened.
  invalid("authentication.start");
  invalid("authentication.start", M{{V("callback"), V("x")}});
  const auto protocol = Utf8(registration.identity.protocol);
  const auto foreign = call(
      "authentication.start",
      M{{V("callback"), V("https://example.invalid/callback")},
        {V("url"), V("https://example.invalid/")}});
  Check(foreign->Failed(can_authenticate ? "invalidInput" : "failed"),
        "a callback for another scheme was accepted");
  if (can_authenticate) {
    const auto callback = protocol + ":/auth/callback";
    // A callback outside the router's strict route form has no route at all.
    invalid("authentication.start",
            M{{V("callback"), V(protocol + "://callback")},
              {V("url"), V("https://example.invalid/")}});
    for (const auto* url :
         {"file:///C:/Windows/notepad.exe", "http://example.invalid/",
          "https://user@example.invalid/", "ms-settings:notifications"})
      invalid("authentication.start",
              M{{V("callback"), V(callback)}, {V("url"), V(url)}});
    // Each refusal released the pending route for the next attempt.
    Check(router.BeginBrowser(callback),
          "a refused sign-in kept its callback route");
    router.CancelBrowser();
  }
  succeeds("authentication.cancel");

  // Files: argument checks first, then the replies of the worker itself.
  invalid("files.dropContext");
  invalid("files.dropContext", M{{V("context"), V("room")}});
  invalid("files.dropContext",
          M{{V("context"), V(M{{V("context"), V("room")}, {V("epoch"), V(-1)}})}});
  invalid("files.dropContext",
          M{{V("context"), V(M{{V("context"), V("")}, {V("epoch"), V(1)}})}});
  succeeds("files.dropContext",
           M{{V("context"), V(M{{V("context"), V("room")}, {V("epoch"), V(1)}})}});
  succeeds("files.dropContext", M{{V("context"), V()}});
  invalid("files.read");
  invalid("files.read", M{{V("id"), V(std::string(129, 'i'))},
                          {V("offset"), V(0)}, {V("length"), V(1)}});
  for (const auto& range : std::vector<std::pair<int, int>>{
           {-1, 1}, {0, 0}, {0, -1}, {0, 256 * 1024 + 1}})
    invalid("files.read", M{{V("id"), V("source")}, {V("offset"), V(range.first)},
                            {V("length"), V(range.second)}});
  const auto closed = settled(call(
      "files.read",
      M{{V("id"), V("source")}, {V("offset"), V(0)}, {V("length"), V(1)}}));
  Check(closed->Failed("failed") && closed->message == "The file source is closed.",
        "reading an unknown source did not fail as closed");
  invalid("files.closeRead");
  Check(settled(call("files.closeRead", M{{V("id"), V("source")}}))->kind ==
            Kind::kSuccess,
        "closing an unknown source failed");
  invalid("files.writeSave", M{{V("id"), V("export")}});
  invalid("files.writeSave", M{{V("id"), V("export")}, {V("bytes"), V("text")}});
  invalid("files.writeSave",
          M{{V("id"), V("export")}, {V("bytes"), V(StoreBytes{})}});
  invalid("files.writeSave",
          M{{V("id"), V("export")},
            {V("bytes"), V(StoreBytes(256 * 1024 + 1, 0))}});
  const auto unknown = settled(call(
      "files.writeSave", M{{V("id"), V("export")}, {V("bytes"), V(StoreBytes{1})}}));
  Check(unknown->Failed("failed") && unknown->message == "The file export is closed.",
        "writing an unknown export did not fail as closed");
  invalid("files.commitSave");
  Check(settled(call("files.commitSave", M{{V("id"), V("export")}}))
            ->Failed("failed"),
        "committing an unknown export succeeded");
  invalid("files.cancelSave", M{{V("id"), V(std::string(1025, 'i'))}});
  Check(settled(call("files.cancelSave", M{{V("id"), V("export")}}))->kind ==
            Kind::kSuccess,
        "cancelling an unknown export failed");
  // A name that is refused never reaches the Save dialog.
  invalid("files.beginSave");
  invalid("files.beginSave", M{{V("name"), V(std::string(1025, 'n'))}});
  for (const auto* name : {"line\nbreak.txt", "folder\\", "trailing/"}) {
    Check(call("files.beginSave", M{{V("name"), V(name)}})->Failed("failed"),
          "an invalid export name opened a dialog");
    Check(call("files.save", M{{V("name"), V(name)}, {V("bytes"), V(StoreBytes{1})}})
              ->Failed("failed"),
          "an invalid save name opened a dialog");
  }
  invalid("files.save", M{{V("name"), V("a.txt")}});
  invalid("files.save", M{{V("name"), V("a.txt")}, {V("bytes"), V(StoreBytes{})}});
  invalid("files.save", M{{V("bytes"), V(StoreBytes{1})}});
  // A size that is refused never touches the clipboard.
  invalid("files.copyImage");
  for (const auto& size : std::vector<std::pair<int, int>>{
           {0, 1}, {1, 0}, {-1, 1}, {8193, 1}, {2, 2}})
    invalid("files.copyImage",
            M{{V("width"), V(size.first)}, {V("height"), V(size.second)},
              {V("rgba"), V(StoreBytes(4, 0))}});
  invalid("files.copyImage", M{{V("width"), V(1)}, {V("height"), V(1)},
                               {V("rgba"), V("pixels")}});

  // While the application is quitting, new file work is refused, not queued.
  services.BeginQuit();
  Check(call("files.read", M{{V("id"), V("source")}, {V("offset"), V(0)},
                             {V("length"), V(1)}})
            ->Failed("notReady"),
        "a file read started while quitting");
  services.CancelQuit();
  Check(settled(call("files.read", M{{V("id"), V("source")}, {V("offset"), V(0)},
                                     {V("length"), V(1)}}))
            ->Failed("failed"),
        "file reads did not resume after a cancelled quit");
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
    RetiredScopeMarkers();
    LongNotificationText();
    RegistrationPolicies();
    Handlers();
    ForeignShortcut();
  } catch (const std::exception& error) {
    // Fixture messages only: they name a check, never a path or a value.
    std::cerr << "Native runner/channel lifecycle fixture failed: "
              << error.what() << "\n";
    return 1;
  } catch (...) {
    std::cerr << "Native runner/channel lifecycle fixture failed.\n";
    return 1;
  }
  std::cout << "Runner creation, failure, recreation, destruction, channel "
               "disposal, notification failure sequencing, handler argument "
               "checks and foreign shortcut handling passed.\n";
}

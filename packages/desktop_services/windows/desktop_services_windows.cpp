#define WIN32_LEAN_AND_MEAN
#include <windows.h>

#include "desktop_services_windows.h"
#include "windows_file_selection.h"
#include <algorithm>
#include <cstring>
#include <dwmapi.h>
#include <set>
#include <flutter/encodable_value.h>
#include <flutter/event_channel.h>
#include <flutter/event_stream_handler_functions.h>
#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>
namespace desktop_services {
namespace {
using V = flutter::EncodableValue;
using M = flutter::EncodableMap;
using L = flutter::EncodableList;
using R = flutter::MethodResult<V>;
const V& Field(const M& map, const char* key) {
  auto found = map.find(V(key));
  if (found == map.end()) throw StoreFailure(StoreError::kInvalid);
  return found->second;
}
std::string Text(const M& map, const char* key, std::size_t maximum = 4096,
                 bool empty = false) {
  const auto* value = std::get_if<std::string>(&Field(map, key));
  if (!value || (!empty && value->empty()) || value->size() > maximum ||
      value->find('\0') != std::string::npos)
    throw StoreFailure(StoreError::kInvalid);
  Wide(*value);
  return *value;
}
// Toast titles and bodies carry user text such as room and display names. Text
// over the toast budget is shortened at a character boundary instead of being
// refused, so one long name cannot stop every notification from that room or
// sender. A far larger value is still invalid input.
std::string NotificationText(const M& map, const char* key) {
  return ClipUtf8(Text(map, key, 1024 * 1024, true), 8192);
}
bool Bool(const M& map, const char* key) {
  return std::get<bool>(Field(map, key));
}
std::int64_t Number(const M& map, const char* key) {
  const auto& v = Field(map, key);
  if (const auto* n = std::get_if<std::int32_t>(&v)) return *n;
  return std::get<std::int64_t>(v);
}
std::vector<std::string> Strings(const M& map, const char* key,
                                 std::size_t maximum) {
  auto values = std::get<L>(Field(map, key));
  if (values.size() > maximum) throw StoreFailure(StoreError::kLimit);
  std::vector<std::string> out;
  for (const auto& v : values) out.push_back(Text(M{{V("value"), v}}, "value"));
  return out;
}
// A paste marks the entries made from clipboard image data (PNG or a bitmap)
// with "clipboardImage", so that the app can tell a copied picture from a
// copied file. Files from a file list or virtual-file provider carry no mark.
V FileValues(const std::vector<NativeFile>& files, bool paste = false) {
  L values;
  for (const auto& file : files) {
    M value{{V("name"), V(file.name)}, {V("mime"), V(file.mime)}};
    if (file.id.empty()) value[V("bytes")] = V(file.bytes);
    else {
      value[V("id")] = V(file.id);
      value[V("size")] = V(static_cast<std::int64_t>(file.size));
    }
    if (paste && file.clipboard_image) value[V("clipboardImage")] = V(true);
    values.emplace_back(std::move(value));
  }
  return V(values);
}
// CF_DIBV5 carries a top-down BGRA bitmap with explicit alpha and sRGB masks.
bool CopyImage(HWND window, const M& args) {
  const auto width = Number(args, "width"), height = Number(args, "height");
  const auto bitmap = WindowsClipboardBitmap(
      width, height, std::get<StoreBytes>(Field(args, "rgba")));
  const auto storage = GlobalAlloc(GMEM_MOVEABLE, bitmap.size());
  if (!storage) return false;
  auto* bytes = GlobalLock(storage);
  if (!bytes) { GlobalFree(storage); return false; }
  std::memcpy(bytes, bitmap.data(), bitmap.size());
  GlobalUnlock(storage);
  bool written = false;
  if (OpenClipboard(window)) {
    written = EmptyClipboard() && SetClipboardData(CF_DIBV5, storage) != nullptr;
    CloseClipboard();
  }
  if (!written) GlobalFree(storage);
  return written;
}
}  // namespace
struct WindowsDesktopServices::Impl {
  HWND window;
  ProtectedStore& store;
  NotificationState& state;
  NotificationGate& gate;
  StartupRouter& router;
  WindowsShell& shell;
  flutter::MethodChannel<V> methods;
  flutter::EventChannel<V> events;
  std::unique_ptr<flutter::EventSink<V>> sink;
  std::unique_ptr<WindowsFiles> files;
  std::unique_ptr<R> authentication;
  bool disposed = false, focused = false, sound = false, badge = false;
  std::optional<std::string> scope;
  std::map<std::string, NotificationPost> delivered;
  // Scopes Bloat bound, and those it has since dropped (a signed-out or
  // removed account). A dropped scope's seen markers are left out of the
  // protected store; markers of scopes not yet bound since launch are kept.
  std::set<std::string> bound, retired;
  Impl(flutter::BinaryMessenger* messenger, void* parent, ProtectedStore& s,
       NotificationState& n, NotificationGate& g, StartupRouter& r,
       WindowsShell& sh)
      : window(static_cast<HWND>(parent)),
        store(s),
        state(n),
        gate(g),
        router(r),
        shell(sh),
        methods(messenger, "dev.slopbot.desktop_services/methods",
                &flutter::StandardMethodCodec::GetInstance()),
        events(messenger, "dev.slopbot.desktop_services/events",
               &flutter::StandardMethodCodec::GetInstance()) {}
  bool Focused() const {
    return GetForegroundWindow() == window && !IsIconic(window);
  }
  void Emit(M event) {
    if (sink && !disposed) sink->Success(V(event));
  }
  std::string SeenFields() const {
    std::vector<std::string> fields;
    for (const auto& entry : gate.seen()) {
      if (retired.count(entry.first)) continue;
      fields.push_back(entry.first);
      fields.push_back(entry.second);
    }
    return EncodeFields(fields);
  }
  std::string DeliveredFields() const {
    std::vector<std::string> fields;
    for (const auto& entry : delivered) {
      const auto& p = entry.second;
      fields.insert(fields.end(), {p.identifier, p.scope, p.target, p.marker});
    }
    return EncodeFields(fields);
  }
  // Notification state is written by NotificationState's worker thread, in a
  // store of its own; these calls only queue the newest values.
  void PersistSeen() { state.Save(SeenFields(), std::nullopt); }
  void PersistDelivered() { state.Save(std::nullopt, DeliveredFields()); }
  void PersistSeenAndDelivered() { state.Save(SeenFields(), DeliveredFields()); }
  void Clear() {
    shell.Clear();
    delivered.clear();
    PersistDelivered();
    gate.Clear();
  }
  std::optional<std::string> Scope(const M& args) {
    if (args.count(V("scope"))) return Text(args, "scope");
    return scope;
  }
  void ClearScope(const std::string& owner) {
    gate.ClearScope(owner);
    for (auto item = delivered.begin(); item != delivered.end();) {
      if (item->second.scope == owner) {
        shell.Remove(item->first);
        item = delivered.erase(item);
      } else ++item;
    }
    PersistDelivered();
  }
  void CancelAuthentication() {
    router.CancelBrowser();
    auto pending = std::move(authentication);
    if (pending) pending->Error("cancelled", "Browser sign-in was cancelled.");
  }
  void Dispose() {
    if (disposed) return;
    disposed = true;
    CancelAuthentication();
    if (files) files->Dispose();
    gate.Dispose();
    if (sink) sink->EndOfStream();
    sink.reset();
  }
  void Call(const flutter::MethodCall<V>& call, std::unique_ptr<R> result) {
    if (disposed) {
      result->Error("notReady", "Desktop services have been disposed.");
      return;
    }
    const auto& method = call.method_name();
    const M empty;
    const auto* args =
        call.arguments() ? std::get_if<M>(call.arguments()) : nullptr;
    const auto& a = args ? *args : empty;
    try {
      if (method == "capabilities") {
        result->Success(V(M{{V("notifications"), V(shell.HasNotifications())},
                            {V("window"), V(true)},
                            {V("authentication"), V(shell.HasAuthentication())},
                            {V("files"), V(true)}}));
        return;
      }
      if (method == "dispose") {
        Dispose();
        result->Success();
        return;
      }
      if (method.compare(0, 8, "storage.") == 0) {
        auto key = Text(a, "key", ProtectedStore::kMaxKey);
        if (key.compare(0, 17, "desktop_services.") == 0)
          throw StoreFailure(StoreError::kInvalid);
        if (method == "storage.read") {
          const auto value = store.Get(key);
          result->Success(value ? V(*value) : V());
          return;
        }
        if (method == "storage.write") {
          store.Put(key, Text(a, "value", ProtectedStore::kMaxValue, true));
          result->Success();
          return;
        }
        if (method == "storage.delete") {
          store.Erase(key);
          result->Success();
          return;
        }
      }
      if (method == "notifications.settings" ||
          method == "notifications.requestAuthorization") {
        const auto allowed = shell.NotificationsAllowed();
        const char* permission = !allowed.has_value() ? "unknown"
                                 : *allowed ? "authorized" : "denied";
        result->Success(
            V(M{{V("permission"), V(permission)},
                {V("alerts"), V(allowed.value_or(false))},
                {V("sound"), V(allowed.value_or(false))},
                {V("badge"), V(true)}}));
        return;
      }
      if (method == "notifications.openSettings")
        shell.OpenNotificationSettings();
      else if (method == "notifications.configure") {
        const auto enabled = Bool(a, "enabled");
        sound = enabled && Bool(a, "sound");
        badge = enabled && Bool(a, "badge");
        const auto configuration = gate.Configure(enabled);
        if (Bool(a, "clearDelivered")) Clear();
        if (!badge) shell.Badge(0);
        result->Success(V(static_cast<std::int64_t>(configuration)));
        return;
      } else if (method == "notifications.scope" || method == "notifications.scopes") {
        std::set<std::string> next;
        if (method == "notifications.scope") {
          const auto& value = Field(a, "scope");
          scope = value.IsNull() ? std::nullopt : std::optional<std::string>(Text(a, "scope"));
          router.BindScope(scope);
          if (scope) next.insert(*scope);
        } else {
          const auto values = Strings(a, "scopes", 4096);
          scope = values.size() == 1 ? std::optional<std::string>(values.front()) : std::nullopt;
          next = std::set<std::string>(values.begin(), values.end());
          router.BindScopes(next);
        }
        bool dropped = false;
        for (const auto& owner : bound)
          if (!next.count(owner)) dropped |= retired.insert(owner).second;
        for (const auto& owner : next) retired.erase(owner);
        bound = std::move(next);
        for (auto i = delivered.begin(); i != delivered.end();) {
          if (!gate.HasScope(i->second.scope)) {
            shell.Remove(i->first);
            i = delivered.erase(i);
          } else
            ++i;
        }
        // A dropped scope's seen markers leave the protected store with its
        // delivered toasts, in one transaction.
        if (dropped)
          PersistSeenAndDelivered();
        else
          PersistDelivered();
        if (method == "notifications.scope") shell.Badge(0);
        Emit(M{{V("type"), V("actionsAvailable")}, {V("newAction"), V(false)}});
      } else if (method == "notifications.configureScope") {
        const auto owner = Text(a, "scope");
        if (!gate.HasScope(owner)) throw StoreFailure(StoreError::kInvalid);
        const auto revision = gate.ConfigureScope(owner, Bool(a, "enabled"), Bool(a, "sound"));
        if (Bool(a, "clearDelivered")) ClearScope(owner);
        result->Success(V(static_cast<std::int64_t>(revision)));
        return;
      } else if (method == "notifications.view") {
        auto values = Strings(a, "targets", 1000);
        if (const auto owner = Scope(a))
          gate.UpdateView(*owner, std::set<std::string>(values.begin(), values.end()), Focused());
      } else if (method == "notifications.post") {
        NotificationPost post{Text(a, "identifier"), Text(a, "scope"),
                              Text(a, "target"), Text(a, "marker"),
                              Text(a, "visibilityTarget")};
        auto title = NotificationText(a, "title"),
             body = NotificationText(a, "body");
        const auto configuration = Number(a, "configuration");
        if (configuration < 0) throw StoreFailure(StoreError::kInvalid);
        const auto ticket = gate.Begin(
            post, static_cast<std::uint64_t>(configuration), Focused());
        struct Attempt {
          NotificationGate& gate;
          const std::optional<NotificationTicket>& ticket;
          ~Attempt() {
            if (ticket) gate.Finish(*ticket);
          }
        } attempt{gate, ticket};
        // The marker is recorded before a toast can appear, so that a restart
        // does not announce the same event again. A toast that is submitted
        // queues it together with its delivery metadata; every other outcome
        // queues it alone. NotificationState writes it off this thread, so a
        // process killed in that moment can announce the event once more.
        bool seen_saved = false;
        bool posted = false;
        try {
          if (ticket && shell.NotificationsAllowed().value_or(true) &&
              gate.Current(*ticket, Focused())) {
            posted = shell.Post(post, title, body, sound && gate.AllowsSound(post.scope) && Bool(a, "sound"), [&] {
                // Prepare XML/WinRT objects before changing delivery metadata.
                // Remove a previous card before assigning this attempt's
                // marker: if Show fails, an older card must not survive under a
                // newer marker and become impossible to clear when it is read.
                if (!gate.Current(*ticket, Focused())) return false;
                std::optional<std::string> remove;
                if (delivered.count(post.identifier))
                  remove = post.identifier;
                else if (delivered.size() >= NotificationGate::kPendingLimit)
                  remove = delivered.begin()->first;
                if (remove) {
                  shell.Remove(*remove);
                  // WinRT can dispatch apartment calls. Do not retain a map
                  // iterator across that boundary or overwrite a newer attempt.
                  if (!gate.Current(*ticket, Focused())) return false;
                  delivered.erase(*remove);
                }
                delivered[post.identifier] = post;
                PersistSeenAndDelivered();
                seen_saved = true;
                return gate.Current(*ticket, Focused());
              });
          }
        } catch (...) {
          // The attempt is over, but the event has still been seen. Report
          // the original failure, not one from recording the marker.
          if (!seen_saved) try { PersistSeen(); } catch (...) {}
          throw;
        }
        if (!seen_saved) PersistSeen();
        result->Success(V(posted));
        return;
      } else if (method == "notifications.markViewed") {
        auto target = Text(a, "target");
        auto markers = Strings(a, "markers", 1000);
        const auto owner = Scope(a);
        if (owner) gate.MarkViewed(*owner, markers);
        const std::set<std::string> read(markers.begin(), markers.end());
        for (auto i = delivered.begin(); i != delivered.end();) {
          if (owner && i->second.scope == *owner &&
              i->second.target == target && read.count(i->second.marker) &&
              gate.CanRemove(i->first, read)) {
            shell.Remove(i->first);
            i = delivered.erase(i);
          } else
            ++i;
        }
        PersistDelivered();
      } else if (method == "notifications.clearTarget") {
        auto target = Text(a, "target");
        const auto owner = Scope(a);
        if (owner) gate.Forget(*owner, target);
        for (auto i = delivered.begin(); i != delivered.end();) {
          if (owner && i->second.scope == *owner &&
              i->second.target == target) {
            shell.Remove(i->first);
            i = delivered.erase(i);
          } else
            ++i;
        }
        PersistDelivered();
      } else if (method == "notifications.clearScope")
        ClearScope(Text(a, "scope"));
      else if (method == "notifications.clearAll")
        Clear();
      else if (method == "notifications.badge") {
        const auto count = Number(a, "count");
        if (count < 0 || count > 2147483647)
          throw StoreFailure(StoreError::kInvalid);
        shell.Badge(badge ? static_cast<int>(count) : 0);
      } else if (method == "notifications.takeActions") {
        L values;
        for (const auto& action : router.TakeNotifications())
          values.emplace_back(M{{V("scope"), V(action.scope)},
                                {V("target"), V(action.target)},
                                {V("marker"), V(action.marker)}});
        result->Success(V(values));
        return;
      } else if (method == "window.state") {
        result->Success(V(M{{V("focused"), V(Focused())},
                            {V("visible"), V(IsWindowVisible(window) != FALSE &&
                                             !IsIconic(window))}}));
        return;
      } else if (method == "window.show") {
        ShowWindow(window, IsIconic(window) ? SW_RESTORE : SW_SHOW);
        SetForegroundWindow(window);
      } else if (method == "window.close")
        PostMessageW(window, WM_CLOSE, 0, 0);
      else if (method == "window.appearance") {
        BOOL dark = Bool(a, "dark");
        const auto argb = Number(a, "backgroundArgb");
        if (argb < 0 || argb > 0xffffffffLL || (argb >> 24) != 255)
          throw StoreFailure(StoreError::kInvalid);
        const auto rgb = RGB((argb >> 16) & 255, (argb >> 8) & 255, argb & 255);
        if (FAILED(DwmSetWindowAttribute(window, DWMWA_USE_IMMERSIVE_DARK_MODE,
                                         &dark, sizeof(dark))) ||
            FAILED(DwmSetWindowAttribute(window, DWMWA_CAPTION_COLOR, &rgb,
                                         sizeof(rgb))))
          throw StoreFailure(StoreError::kUnavailable);
      } else if (method == "authentication.start") {
        const auto callback = Text(a, "callback", 16384),
                   url = Text(a, "url", 16384);
        if (authentication) {
          result->Error("notReady", "A browser sign-in is already active.");
          return;
        }
        if (!shell.AcceptsCallback(callback) || !router.BeginBrowser(callback))
          throw StoreFailure(StoreError::kInvalid);
        try {
          OpenBrowser(url);
        } catch (...) {
          router.CancelBrowser();
          throw;
        }
        authentication = std::move(result);
        return;
      } else if (method == "authentication.cancel")
        CancelAuthentication();
      else if (method == "files.dropContext") {
        const auto& value = Field(a, "context");
        if (value.IsNull())
          files->SetDropContext(std::nullopt);
        else {
          const auto& context = std::get<M>(value);
          const auto epoch = Number(context, "epoch");
          if (epoch < 0) throw StoreFailure(StoreError::kInvalid);
          files->SetDropContext(DropContext{Text(context, "context"), epoch});
        }
      } else if (method == "files.read" || method == "files.closeRead") {
        const auto id = Text(a, "id", 128);
        const bool close = method == "files.closeRead";
        const auto offset = close ? 0 : Number(a, "offset");
        const auto length = close ? 0 : Number(a, "length");
        if (!close && (offset < 0 || length <= 0 || length > 256 * 1024))
          throw StoreFailure(StoreError::kInvalid);
        auto reply = std::shared_ptr<R>(std::move(result));
        auto completion = [reply, close](FileResult value) {
          if (value.status() == FileResult::Status::kFailed)
            reply->Error("failed", value.error);
          else if (value.status() == FileResult::Status::kCancelled)
            reply->Error("cancelled", "The file operation was cancelled.");
          else if (close) reply->Success();
          else if (!value.files.empty()) reply->Success(V(value.files[0].bytes));
          else reply->Error("failed", "The file source could not be read.");
        };
        try {
          if (!files->ReadSource(id, static_cast<std::uint64_t>(offset),
                static_cast<std::uint32_t>(length), close, completion))
            reply->Error("notReady", "File operations are unavailable.");
        } catch (...) {
          reply->Error("failed", "The file operation could not start.");
        }
        return;
      } else if (method == "files.beginSave" || method == "files.writeSave" ||
                 method == "files.commitSave" || method == "files.cancelSave") {
        const bool begin = method == "files.beginSave";
        const auto key = Text(a, begin ? "name" : "id", 1024);
        StoreBytes bytes;
        if (method == "files.writeSave") {
          bytes = std::get<StoreBytes>(Field(a, "bytes"));
          if (bytes.empty() || bytes.size() > 256 * 1024)
            throw StoreFailure(StoreError::kLimit);
        }
        auto reply = std::shared_ptr<R>(std::move(result));
        auto completion = [reply, begin](FileResult value) {
          if (value.status() == FileResult::Status::kFailed)
            reply->Error("failed", value.error);
          else if (!begin && value.status() == FileResult::Status::kCancelled)
            reply->Error("cancelled", "The file operation was cancelled.");
          else if (begin && value.status() == FileResult::Status::kSucceeded)
            reply->Success(V(value.transfer));
          else reply->Success();
        };
        try {
          const bool started = begin ? files->BeginSave(key, completion)
            : files->UpdateSave(method, key, std::move(bytes), completion);
          if (!started) reply->Error("notReady", "File operations are unavailable.");
        } catch (...) {
          reply->Error("failed", "The file operation could not start.");
        }
        return;
      } else if (method == "files.copyImage") {
        if (CopyImage(window, a)) result->Success();
        else result->Error("failed", "Could not write the image to the clipboard.");
        return;
      } else if (method == "files.pick" || method == "files.paste" ||
                 method == "files.save") {
        // Validate inputs before transferring reply ownership to an operation.
        std::string name;
        StoreBytes bytes;
        const bool save = method == "files.save";
        const bool paste = method == "files.paste";
        if (save) {
          name = Text(a, "name", 1024);
          bytes = std::get<StoreBytes>(Field(a, "bytes"));
          if (bytes.empty() || bytes.size() > 16 * 1024 * 1024)
            throw StoreFailure(StoreError::kLimit);
        }
        auto reply = std::shared_ptr<R>(std::move(result));
        auto completion = [reply, save, paste](FileResult value) {
          if (!value.error.empty())
            reply->Error("failed", value.error);
          else if (save)
            reply->Success(V(!value.cancelled));
          else if (value.cancelled)
            reply->Error("cancelled", "File selection was cancelled.");
          else
            reply->Success(FileValues(value.files, paste));
        };
        try {
          bool started = save ? files->Save(name, std::move(bytes), completion)
                         : paste ? files->Paste(completion)
                                 : files->Pick(completion);
          if (!started)
            reply->Error("notReady", "File operations are unavailable.");
        } catch (...) {
          reply->Error("failed", "The file operation could not start.");
        }
        return;
      } else {
        result->NotImplemented();
        return;
      }
      result->Success();
    } catch (const StoreFailure& error) {
      result->Error(error.code() == StoreError::kInvalid ||
                            error.code() == StoreError::kLimit
                        ? "invalidInput"
                        : "failed",
                    error.what());
    } catch (const std::bad_variant_access&) {
      result->Error("invalidInput", "Invalid desktop service arguments.");
    } catch (...) {
      result->Error("failed", "The Windows desktop operation failed.");
    }
  }
};
WindowsDesktopServices::WindowsDesktopServices(
    flutter::BinaryMessenger* messenger, void* parent, void* view,
    ProtectedStore& store, NotificationState& state, NotificationGate& gate,
    StartupRouter& router, WindowsShell& shell)
    : impl_(std::make_unique<Impl>(messenger, parent, store, state, gate,
                                   router, shell)) {
  if (const auto saved = state.delivered()) {
    const auto fields =
        DecodeFields(*saved, NotificationGate::kPendingLimit * 4);
    if (fields.size() % 4) throw StoreFailure(StoreError::kCorrupt);
    for (std::size_t i = 0; i < fields.size(); i += 4)
      impl_->delivered[fields[i]] = {
          fields[i], fields[i + 1], fields[i + 2], fields[i + 3], {}};
  }
  shell.Attach(parent);
  impl_->files = std::make_unique<WindowsFiles>(
      parent, view, [this](FileResult result, DropContext context) {
        M event{{V("context"), V(M{{V("context"), V(context.context)},
                                   {V("epoch"), V(context.epoch)}})}};
        if (!result.error.empty() || result.cancelled) {
          event[V("type")] = V("dropError");
          event[V("message")] = V(
              result.error.empty() ? "File drop was cancelled." : result.error);
        } else {
          event[V("type")] = V("files");
          event[V("files")] = FileValues(result.files);
        }
        impl_->Emit(std::move(event));
      });
  impl_->focused = impl_->Focused();
  impl_->methods.SetMethodCallHandler([this](const auto& call, auto result) {
    impl_->Call(call, std::move(result));
  });
  impl_->events.SetStreamHandler(
      std::make_unique<flutter::StreamHandlerFunctions<V>>(
          [this](const V*, std::unique_ptr<flutter::EventSink<V>>&& sink)
              -> std::unique_ptr<flutter::StreamHandlerError<V>> {
            if (impl_->disposed)
              return std::make_unique<flutter::StreamHandlerError<V>>(
                  "notReady", "Desktop services have been disposed.", nullptr);
            impl_->sink = std::move(sink);
            impl_->Emit(M{{V("type"), V("focus")},
                          {V("focused"), V(impl_->Focused())}});
            ActionsAvailable(false);
            return nullptr;
          },
          [this](const V*) -> std::unique_ptr<flutter::StreamHandlerError<V>> {
            impl_->sink.reset();
            return nullptr;
          }));
}
WindowsDesktopServices::~WindowsDesktopServices() {
  Dispose();
  impl_->methods.SetMethodCallHandler(nullptr);
  impl_->events.SetStreamHandler(nullptr);
}
void WindowsDesktopServices::Poll() {
  if (impl_->disposed) return;
  const auto focused = impl_->Focused();
  if (focused != impl_->focused) {
    impl_->focused = focused;
    impl_->gate.UpdateFocus(focused);
    impl_->Emit(M{{V("type"), V("focus")}, {V("focused"), V(focused)}});
  }
  if (impl_->authentication)
    if (auto value = impl_->router.TakeBrowser()) {
      auto result = std::move(impl_->authentication);
      result->Success(V(*value));
      Wipe(value->data(), value->size());
    }
  impl_->files->Poll();
}
void WindowsDesktopServices::ActionsAvailable(bool new_action) {
  impl_->Emit(M{{V("type"), V("actionsAvailable")},
               {V("newAction"), V(new_action)}});
}
void WindowsDesktopServices::BeginQuit() {
  impl_->CancelAuthentication();
  if (impl_->files) impl_->files->SetSuspended(true);
}
void WindowsDesktopServices::CancelQuit() {
  if (impl_->files) impl_->files->SetSuspended(false);
}
void WindowsDesktopServices::WindowMessage(unsigned int message) {
  if (!impl_->disposed) impl_->shell.WindowMessage(message);
}
void WindowsDesktopServices::Dispose() {
  if (impl_) impl_->Dispose();
}
}  // namespace desktop_services

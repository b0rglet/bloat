#define WIN32_LEAN_AND_MEAN
#include <windows.h>

#include "windows_shell.h"
#include <algorithm>
#include <atomic>
#include <notificationactivationcallback.h>
#include <propkey.h>
#include <propvarutil.h>
#include <shellapi.h>
#include <shlobj.h>
#include <wincrypt.h>
#include <winrt/Windows.Data.Xml.Dom.h>
#include <winrt/Windows.Foundation.Collections.h>
#include <winrt/Windows.UI.Notifications.h>

namespace desktop_services {
namespace {
void Check(HRESULT hr) {
  if (FAILED(hr)) throw StoreFailure(StoreError::kUnavailable);
}
std::wstring Executable() {
  std::wstring out(32768, L'\0');
  auto size =
      GetModuleFileNameW(nullptr, out.data(), static_cast<DWORD>(out.size()));
  if (!size || size >= out.size()) throw StoreFailure(StoreError::kUnavailable);
  out.resize(size);
  return out;
}
void Registry(const std::wstring& key, const wchar_t* name,
              const std::wstring& value) {
  HKEY handle = nullptr;
  if (RegCreateKeyExW(HKEY_CURRENT_USER, key.c_str(), 0, nullptr, 0,
                      KEY_SET_VALUE, nullptr, &handle,
                      nullptr) != ERROR_SUCCESS)
    throw StoreFailure(StoreError::kUnavailable);
  const auto result = RegSetValueExW(
      handle, name, 0, REG_SZ, reinterpret_cast<const BYTE*>(value.c_str()),
      static_cast<DWORD>((value.size() + 1) * sizeof(wchar_t)));
  RegCloseKey(handle);
  if (result != ERROR_SUCCESS) throw StoreFailure(StoreError::kUnavailable);
}
std::optional<std::wstring> RegistryValue(const std::wstring& key,
                                          const wchar_t* name) {
  DWORD size = 0;
  auto result = RegGetValueW(HKEY_CURRENT_USER, key.c_str(), name,
                             RRF_RT_REG_SZ, nullptr, nullptr, &size);
  if (result == ERROR_FILE_NOT_FOUND || result == ERROR_PATH_NOT_FOUND)
    return std::nullopt;
  if (result != ERROR_SUCCESS || size < sizeof(wchar_t) || size > 65536 ||
      size % sizeof(wchar_t))
    throw StoreFailure(StoreError::kUnavailable);
  std::wstring value(size / sizeof(wchar_t), L'\0');
  if (RegGetValueW(HKEY_CURRENT_USER, key.c_str(), name, RRF_RT_REG_SZ, nullptr,
                   value.data(), &size) != ERROR_SUCCESS)
    throw StoreFailure(StoreError::kUnavailable);
  // The sizing query may reserve an extra terminator. Compare only the bytes
  // returned by the second call when identifying our existing registration.
  value.resize(size / sizeof(wchar_t));
  if (!value.empty() && value.back() == L'\0') value.pop_back();
  return value;
}
void ClaimRegistration(const std::wstring& key, const WindowsIdentity& id) {
  const auto owner = RegistryValue(key, L"DesktopServicesOwner");
  if (owner && *owner != id.app_id)
    throw StoreFailure(StoreError::kUnavailable);
  // An unmarked existing registration is foreign. Do not silently replace it.
  if (!owner) {
    HKEY existing = nullptr;
    const auto status =
        RegOpenKeyExW(HKEY_CURRENT_USER, key.c_str(), 0, KEY_READ, &existing);
    if (existing) RegCloseKey(existing);
    if (status != ERROR_FILE_NOT_FOUND && status != ERROR_PATH_NOT_FOUND)
      throw StoreFailure(StoreError::kUnavailable);
  }
  Registry(key, L"DesktopServicesOwner", id.app_id);
}
// The executable that a registered command line starts: its leading quoted
// path, as this file writes it.
std::optional<std::wstring> CommandExecutable(
    const std::optional<std::wstring>& command) {
  if (!command || command->size() < 3 || (*command)[0] != L'"')
    return std::nullopt;
  const auto end = command->find(L'"', 1);
  if (end == std::wstring::npos || end == 1) return std::nullopt;
  return command->substr(1, end - 1);
}
// Whether `path` is an existing executable other than this process's own.
bool OtherCopy(const std::optional<std::wstring>& path) {
  if (!path || path->empty() || _wcsicmp(path->c_str(), Executable().c_str()) == 0)
    return false;
  const auto attributes = GetFileAttributesW(path->c_str());
  return attributes != INVALID_FILE_ATTRIBUTES &&
         !(attributes & FILE_ATTRIBUTE_DIRECTORY);
}
// Whether this application's registration under `owner_key` already starts
// another copy of it that still exists.
bool RegisteredToOtherCopy(const std::wstring& owner_key,
                           const std::wstring& command_key,
                           const WindowsIdentity& id) {
  const auto owner = RegistryValue(owner_key, L"DesktopServicesOwner");
  return owner && *owner == id.app_id &&
         OtherCopy(CommandExecutable(RegistryValue(command_key, nullptr)));
}
std::wstring Shortcut(const WindowsIdentity& id) {
  PWSTR programs = nullptr;
  Check(SHGetKnownFolderPath(FOLDERID_Programs, 0, nullptr, &programs));
  std::wstring result =
      std::wstring(programs) + L"\\" + id.display_name + L".lnk";
  CoTaskMemFree(programs);
  return result;
}
// What occupies the application's shortcut path. Anything that is not a
// shortcut carrying this application's identity belongs to someone else: a
// shortcut of another program, a directory, a link, or a file that does not
// load as a shortcut. It is never replaced and never deleted.
enum class ShortcutOwner { kNone, kOther, kThisApplication, kThisExecutable };
ShortcutOwner OwnerOfShortcut(const std::wstring& path,
                              const WindowsIdentity& id) {
  const auto attributes = GetFileAttributesW(path.c_str());
  if (attributes == INVALID_FILE_ATTRIBUTES) {
    const auto error = GetLastError();
    if (error == ERROR_FILE_NOT_FOUND || error == ERROR_PATH_NOT_FOUND)
      return ShortcutOwner::kNone;
    throw StoreFailure(StoreError::kUnavailable);
  }
  if (attributes & (FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_REPARSE_POINT))
    return ShortcutOwner::kOther;
  winrt::com_ptr<IShellLinkW> link;
  Check(CoCreateInstance(CLSID_ShellLink, nullptr, CLSCTX_INPROC_SERVER,
                         IID_PPV_ARGS(link.put())));
  if (FAILED(link.as<IPersistFile>()->Load(path.c_str(), STGM_READ)))
    return ShortcutOwner::kOther;
  PROPVARIANT value{};
  if (FAILED(link.as<IPropertyStore>()->GetValue(PKEY_AppUserModel_ID, &value)))
    return ShortcutOwner::kOther;
  const bool owned =
      value.vt == VT_LPWSTR && value.pwszVal && id.app_id == value.pwszVal;
  PropVariantClear(&value);
  if (!owned) return ShortcutOwner::kOther;
  wchar_t target[32768]{};
  return SUCCEEDED(link->GetPath(target, 32768, nullptr, SLGP_RAWPATH)) &&
                 _wcsicmp(target, Executable().c_str()) == 0
             ? ShortcutOwner::kThisExecutable
             : ShortcutOwner::kThisApplication;
}
std::optional<std::wstring> ShortcutTarget(const std::wstring& path) {
  winrt::com_ptr<IShellLinkW> link;
  if (FAILED(CoCreateInstance(CLSID_ShellLink, nullptr, CLSCTX_INPROC_SERVER,
                              IID_PPV_ARGS(link.put()))) ||
      FAILED(link.as<IPersistFile>()->Load(path.c_str(), STGM_READ)))
    return std::nullopt;
  wchar_t target[32768]{};
  if (FAILED(link->GetPath(target, 32768, nullptr, SLGP_RAWPATH)))
    return std::nullopt;
  return std::wstring(target);
}
std::wstring Tag(const std::string& identifier) {
  BYTE digest[32];
  DWORD size = sizeof(digest);
  if (!CryptHashCertificate2(L"SHA256", 0, nullptr,
                             reinterpret_cast<const BYTE*>(identifier.data()),
                             static_cast<DWORD>(identifier.size()), digest,
                             &size))
    throw StoreFailure(StoreError::kUnavailable);
  std::wstring result;
  // Windows limits toast tags to 16 characters. Retain the full identifier in
  // app-protected metadata and compare it before marker-based removal.
  for (int i = 0; i < 8; ++i) {
    result += L"0123456789abcdef"[digest[i] >> 4];
    result += L"0123456789abcdef"[digest[i] & 15];
  }
  return result;
}
struct CallbackState {
  WindowsIdentity identity;
  std::function<ActivationResult(const Activation&)> receive;
};
class Activator final : public INotificationActivationCallback {
 public:
  explicit Activator(std::shared_ptr<CallbackState> state)
      : state_(std::move(state)) {}
  HRESULT STDMETHODCALLTYPE QueryInterface(REFIID id, void** out) override {
    if (!out) return E_POINTER;
    *out = nullptr;
    if (id == IID_IUnknown || id == __uuidof(INotificationActivationCallback)) {
      *out = static_cast<INotificationActivationCallback*>(this);
      AddRef();
      return S_OK;
    }
    return E_NOINTERFACE;
  }
  ULONG STDMETHODCALLTYPE AddRef() override { return ++refs_; }
  ULONG STDMETHODCALLTYPE Release() override {
    auto refs = --refs_;
    if (!refs) delete this;
    return refs;
  }
  HRESULT STDMETHODCALLTYPE Activate(LPCWSTR app, LPCWSTR args,
                                     const NOTIFICATION_USER_INPUT_DATA*,
                                     ULONG count) override {
    try {
      if (!state_->receive || !app || !args || count ||
          wcsnlen(app, 256) >= 256 || state_->identity.app_id != app ||
          wcsnlen(args, kMaxActivationBytes * 2 + 5) >
              kMaxActivationBytes * 2 + 4)
        return E_INVALIDARG;
      const auto value = ParseActivationArgument(Utf8(args));
      if (!value || value->kind != ActivationKind::kNotification)
        return E_INVALIDARG;
      return state_->receive(*value) == ActivationResult::kAccepted ? S_OK
                                                                    : E_FAIL;
    } catch (...) {
      return E_FAIL;
    }
  }

 private:
  std::atomic<ULONG> refs_{1};
  std::shared_ptr<CallbackState> state_;
};
class Factory final : public IClassFactory {
 public:
  explicit Factory(std::shared_ptr<CallbackState> state)
      : state_(std::move(state)) {}
  HRESULT STDMETHODCALLTYPE QueryInterface(REFIID id, void** out) override {
    if (!out) return E_POINTER;
    *out = nullptr;
    if (id == IID_IUnknown || id == IID_IClassFactory) {
      *out = static_cast<IClassFactory*>(this);
      AddRef();
      return S_OK;
    }
    return E_NOINTERFACE;
  }
  ULONG STDMETHODCALLTYPE AddRef() override { return ++refs_; }
  ULONG STDMETHODCALLTYPE Release() override {
    auto refs = --refs_;
    if (!refs) delete this;
    return refs;
  }
  HRESULT STDMETHODCALLTYPE CreateInstance(IUnknown* outer, REFIID id,
                                           void** out) override {
    if (outer) return CLASS_E_NOAGGREGATION;
    auto* instance = new (std::nothrow) Activator(state_);
    if (!instance) return E_OUTOFMEMORY;
    auto result = instance->QueryInterface(id, out);
    instance->Release();
    return result;
  }
  HRESULT STDMETHODCALLTYPE LockServer(BOOL) override { return S_OK; }

 private:
  std::atomic<ULONG> refs_{1};
  std::shared_ptr<CallbackState> state_;
};
}  // namespace
std::wstring Wide(const std::string& text) {
  if (text.empty()) return {};
  if (text.size() > ProtectedStore::kMaxPlaintext)
    throw StoreFailure(StoreError::kLimit);
  const auto count =
      MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, text.data(),
                          static_cast<int>(text.size()), nullptr, 0);
  if (!count) throw StoreFailure(StoreError::kInvalid);
  std::wstring out(count, L'\0');
  MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, text.data(),
                      static_cast<int>(text.size()), out.data(), count);
  return out;
}
std::string Utf8(const std::wstring& text) {
  if (text.empty()) return {};
  if (text.size() > ProtectedStore::kMaxPlaintext)
    throw StoreFailure(StoreError::kLimit);
  const auto count = WideCharToMultiByte(
      CP_UTF8, WC_ERR_INVALID_CHARS, text.data(), static_cast<int>(text.size()),
      nullptr, 0, nullptr, nullptr);
  if (!count) throw StoreFailure(StoreError::kInvalid);
  std::string out(count, '\0');
  WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, text.data(),
                      static_cast<int>(text.size()), out.data(), count, nullptr,
                      nullptr);
  return out;
}
std::wstring KnownFolder(bool roaming) {
  PWSTR value = nullptr;
  Check(SHGetKnownFolderPath(
      roaming ? FOLDERID_RoamingAppData : FOLDERID_LocalAppData, 0, nullptr,
      &value));
  std::wstring path(value);
  CoTaskMemFree(value);
  return path;
}
void OpenBrowser(const std::string& url) {
  // Only network URLs; never pass a callback or an arbitrary file to the shell.
  const auto scheme = url.find("://");
  if (url.size() > 16384 || scheme == std::string::npos ||
      url.find_first_of("\r\n\0", 0, 3) != std::string::npos)
    throw StoreFailure(StoreError::kInvalid);
  const auto host_end = url.find_first_of("/?#", scheme + 3);
  const auto authority = url.substr(scheme + 3, host_end - scheme - 3);
  if (authority.empty() || authority.find('@') != std::string::npos)
    throw StoreFailure(StoreError::kInvalid);
  const auto colon = authority.find(':');
  const auto host = authority[0] == '['
                        ? authority.substr(0, authority.find(']') + 1)
                        : authority.substr(0, colon);
  if (url.substr(0, scheme) != "https" &&
      !(url.substr(0, scheme) == "http" &&
        (host == "localhost" || host == "127.0.0.1" || host == "[::1]")))
    throw StoreFailure(StoreError::kInvalid);
  auto wide = Wide(url);
  SHELLEXECUTEINFOW info{};
  info.cbSize = sizeof(info);
  info.fMask = SEE_MASK_FLAG_NO_UI;
  info.lpVerb = L"open";
  info.lpFile = wide.c_str();
  info.nShow = SW_SHOWNORMAL;
  if (!ShellExecuteExW(&info)) throw StoreFailure(StoreError::kUnavailable);
  Wipe(wide.data(), wide.size() * sizeof(wchar_t));
}
struct WindowsShell::Impl {
  std::shared_ptr<CallbackState> state;
  DWORD cookie = 0;
  HWND window = nullptr;
  winrt::Windows::UI::Notifications::ToastNotifier notifier{nullptr};
  winrt::com_ptr<ITaskbarList3> taskbar;
  bool authentication_registered = false;
  UINT taskbar_message = RegisterWindowMessageW(L"TaskbarButtonCreated");
  bool taskbar_ready = false;
  int badge_count = 0;
};
WindowsShell::WindowsShell(
    WindowsIdentity identity,
    std::function<ActivationResult(const Activation&)> receive,
    WindowsRegistration registration)
    : impl_(std::make_unique<Impl>()) {
  impl_->state = std::make_shared<CallbackState>(
      CallbackState{std::move(identity), std::move(receive)});
  const auto& id = impl_->state->identity;
  if (id.app_id.empty() || id.display_name.empty() || id.protocol.empty() ||
      id.app_id.find_first_not_of(L"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQ"
                                  L"RSTUVWXYZ0123456789.-") !=
          std::wstring::npos ||
      id.display_name.find_first_of(L"\\/:\"") != std::wstring::npos ||
      id.protocol.find_first_not_of(
          L"abcdefghijklmnopqrstuvwxyz0123456789.-") != std::wstring::npos ||
      id.show_argument.empty() || id.callback_argument.empty() ||
      id.show_argument.find_first_not_of(L"abcdefghijklmnopqrstuvwxyz-") !=
          std::wstring::npos ||
      id.callback_argument.find_first_not_of(L"abcdefghijklmnopqrstuvwxyz-") !=
          std::wstring::npos)
    throw StoreFailure(StoreError::kInvalid);
  GUID clsid{};
  Check(CLSIDFromString(id.activator_clsid.c_str(), &clsid));
  const auto executable = Executable();
  Check(SetCurrentProcessExplicitAppUserModelID(id.app_id.c_str()));
  if (registration == WindowsRegistration::kNone) return;
  // Another copy's registration stays as it is while that copy exists: the
  // URL handler and activator start it, and it hands activations to this
  // primary instance over the activation pipe.
  const bool keep = registration == WindowsRegistration::kKeepOtherCopies;
  const auto protocol = L"Software\\Classes\\" + id.protocol;
  try {
    if (!keep || !RegisteredToOtherCopy(
                     protocol, protocol + L"\\shell\\open\\command", id)) {
      ClaimRegistration(protocol, id);
      Registry(protocol, nullptr, L"URL:" + id.display_name);
      Registry(protocol, L"URL Protocol", L"");
      Registry(protocol + L"\\shell\\open\\command", nullptr,
               L"\"" + executable + L"\" " + id.callback_argument + L" \"%1\"");
    }
    impl_->authentication_registered = true;
  } catch (...) { /* Browser methods report the actual registration failure. */
  }
  try {
    const auto com_key = L"Software\\Classes\\CLSID\\" + id.activator_clsid;
    if (!keep ||
        !RegisteredToOtherCopy(com_key, com_key + L"\\LocalServer32", id)) {
      ClaimRegistration(com_key, id);
      Registry(com_key + L"\\LocalServer32", nullptr,
               L"\"" + executable + L"\" -Embedding");
    }
    // Stable per-user shortcut identity, shared across processor architectures.
    const auto shortcut = Shortcut(id);
    const auto owner = OwnerOfShortcut(shortcut, id);
    if (owner == ShortcutOwner::kOther)
      throw StoreFailure(StoreError::kUnavailable);
    if (!keep || owner != ShortcutOwner::kThisApplication ||
        !OtherCopy(ShortcutTarget(shortcut))) {
      winrt::com_ptr<IShellLinkW> link;
      Check(CoCreateInstance(CLSID_ShellLink, nullptr, CLSCTX_INPROC_SERVER,
                             IID_PPV_ARGS(link.put())));
      Check(link->SetPath(executable.c_str()));
      Check(link->SetArguments(id.show_argument.c_str()));
      Check(link->SetIconLocation(executable.c_str(), 0));
      auto properties = link.as<IPropertyStore>();
      PROPVARIANT value{};
      Check(InitPropVariantFromString(id.app_id.c_str(), &value));
      auto hr = properties->SetValue(PKEY_AppUserModel_ID, value);
      PropVariantClear(&value);
      Check(hr);
      Check(InitPropVariantFromCLSID(clsid, &value));
      hr = properties->SetValue(PKEY_AppUserModel_ToastActivatorCLSID, value);
      PropVariantClear(&value);
      Check(hr);
      Check(properties->Commit());
      Check(link.as<IPersistFile>()->Save(shortcut.c_str(), TRUE));
    }
    impl_->notifier = winrt::Windows::UI::Notifications::
        ToastNotificationManager::CreateToastNotifier(id.app_id);
    auto* factory = new Factory(impl_->state);
    auto hr = CoRegisterClassObject(clsid, factory, CLSCTX_LOCAL_SERVER,
                                    REGCLS_MULTIPLEUSE, &impl_->cookie);
    factory->Release();
    Check(hr);
  } catch (...) {
    impl_->notifier = nullptr;
  }
}
WindowsShell::~WindowsShell() { Dispose(); }
void WindowsShell::Attach(void* window) {
  if (!window || impl_->window) throw StoreFailure(StoreError::kNotOwner);
  impl_->window = static_cast<HWND>(window);
}
void WindowsShell::WindowMessage(unsigned int message) {
  if (impl_->taskbar_message && message == impl_->taskbar_message) {
    impl_->taskbar_ready = true;
    impl_->taskbar = nullptr;  // Explorer may have restarted.
    try {
      Badge(impl_->badge_count);
    } catch (...) { /* A later badge update reports failure through its method
                       reply. */
    }
  }
}
bool WindowsShell::HasNotifications() const {
  return impl_->notifier && impl_->cookie;
}
bool WindowsShell::HasAuthentication() const {
  return impl_->authentication_registered;
}
std::optional<bool> WindowsShell::NotificationsAllowed() {
  if (!HasNotifications())
    throw std::runtime_error("Windows toast registration is unavailable.");
  try {
    return impl_->notifier.Setting() ==
           winrt::Windows::UI::Notifications::NotificationSetting::Enabled;
  } catch (const winrt::hresult_error& error) {
    // For an unpackaged app the OS can create the setting on its first Show.
    if (error.code() == HRESULT_FROM_WIN32(ERROR_NOT_FOUND)) return std::nullopt;
    throw;
  }
}
bool WindowsShell::Post(const NotificationPost& post, const std::string& title,
                        const std::string& body, bool sound,
                        const std::function<bool()>& before_submit) {
  if (!HasNotifications()) throw StoreFailure(StoreError::kUnavailable);
  auto argument = ActivationArgument({ActivationKind::kNotification,
                                      post.scope,
                                      post.target,
                                      post.marker,
                                      {}});
  const auto xml = "<toast launch=\"" + argument +
                   "\"><visual><binding template=\"ToastGeneric\"><text>" +
                   XmlText(title) + "</text><text>" + XmlText(body) +
                   "</text></binding></visual>" +
                   (sound ? "" : "<audio silent=\"true\"/>") + "</toast>";
  winrt::Windows::Data::Xml::Dom::XmlDocument document;
  document.LoadXml(Wide(xml));
  winrt::Windows::UI::Notifications::ToastNotification toast(document);
  toast.Tag(Tag(post.identifier));
  toast.Group(L"desktop");
  // Creating WinRT objects can dispatch incoming apartment calls. Recheck
  // account/read/privacy state after preparation, at the submission boundary.
  if (!before_submit()) return false;
  impl_->notifier.Show(toast);
  return true;
}
void WindowsShell::Remove(const std::string& identifier) {
  winrt::Windows::UI::Notifications::ToastNotificationManager::History().Remove(
      Tag(identifier), L"desktop", impl_->state->identity.app_id);
}
void WindowsShell::Clear() {
  winrt::Windows::UI::Notifications::ToastNotificationManager::History().Clear(
      impl_->state->identity.app_id);
}
void WindowsShell::Badge(int count) {
  if (!impl_->window) throw StoreFailure(StoreError::kUnavailable);
  impl_->badge_count = count;
  // The shell owns taskbar-button creation. Retain the current value until its
  // notification arrives, including startup before the first Flutter frame.
  if (!impl_->taskbar_ready) return;
  if (!impl_->taskbar) {
    Check(CoCreateInstance(CLSID_TaskbarList, nullptr, CLSCTX_INPROC_SERVER,
                           IID_PPV_ARGS(impl_->taskbar.put())));
    Check(impl_->taskbar->HrInit());
  }
  if (count <= 0) {
    Check(impl_->taskbar->SetOverlayIcon(impl_->window, nullptr, L""));
    return;
  }
  // Native taskbar overlay. Shell settings can hide overlays; no fake success
  // is inferred from a visual banner or an exact count being visible.
  HDC dc = CreateCompatibleDC(nullptr);
  BITMAPV5HEADER header{};
  header.bV5Size = sizeof(header);
  header.bV5Width = 32;
  header.bV5Height = -32;
  header.bV5Planes = 1;
  header.bV5BitCount = 32;
  header.bV5Compression = BI_BITFIELDS;
  header.bV5RedMask = 0x00ff0000;
  header.bV5GreenMask = 0x0000ff00;
  header.bV5BlueMask = 0x000000ff;
  header.bV5AlphaMask = 0xff000000;
  void* pixels = nullptr;
  HBITMAP bitmap = CreateDIBSection(dc, reinterpret_cast<BITMAPINFO*>(&header),
                                    DIB_RGB_COLORS, &pixels, nullptr, 0);
  const BYTE mask_bits[128]{};
  HBITMAP mask = CreateBitmap(32, 32, 1, 1, mask_bits);
  if (!dc || !bitmap || !mask) {
    if (bitmap) DeleteObject(bitmap);
    if (mask) DeleteObject(mask);
    if (dc) DeleteDC(dc);
    throw StoreFailure(StoreError::kUnavailable);
  }
  auto old = SelectObject(dc, bitmap);
  auto* rgba = static_cast<DWORD*>(pixels);
  std::fill(rgba, rgba + 1024, 0xffb52d38);
  SetBkMode(dc, TRANSPARENT);
  SetTextColor(dc, RGB(255, 255, 255));
  auto font =
      CreateFontW(-22, 0, 0, 0, FW_BOLD, FALSE, FALSE, FALSE, DEFAULT_CHARSET,
                  0, 0, ANTIALIASED_QUALITY, 0, L"Segoe UI");
  auto old_font = SelectObject(dc, font);
  RECT rect{0, 0, 32, 32};
  auto label = count > 99 ? L"+" : std::to_wstring(count);
  DrawTextW(dc, label.c_str(), -1, &rect,
            DT_CENTER | DT_VCENTER | DT_SINGLELINE);
  for (int i = 0; i < 1024; ++i) rgba[i] |= 0xff000000;
  ICONINFO info{TRUE, 0, 0, mask, bitmap};
  HICON icon = CreateIconIndirect(&info);
  SelectObject(dc, old_font);
  SelectObject(dc, old);
  DeleteObject(font);
  DeleteObject(bitmap);
  DeleteObject(mask);
  DeleteDC(dc);
  if (!icon) throw StoreFailure(StoreError::kUnavailable);
  const auto hr =
      impl_->taskbar->SetOverlayIcon(impl_->window, icon, L"Unread messages");
  DestroyIcon(icon);
  Check(hr);
}
void WindowsShell::OpenNotificationSettings() {
  if (reinterpret_cast<INT_PTR>(
          ShellExecuteW(impl_->window, L"open", L"ms-settings:notifications",
                        nullptr, nullptr, SW_SHOWNORMAL)) <= 32)
    throw StoreFailure(StoreError::kUnavailable);
}
bool WindowsShell::AcceptsCallback(const std::string& uri) const {
  if (!HasAuthentication()) throw StoreFailure(StoreError::kUnavailable);
  const auto scheme = uri.find(':');
  return scheme != std::string::npos &&
         Wide(uri.substr(0, scheme)) == impl_->state->identity.protocol;
}
void WindowsShell::Dispose() {
  if (!impl_) return;
  impl_->state->receive = nullptr;
  if (impl_->cookie) {
    CoRevokeClassObject(impl_->cookie);
    impl_->cookie = 0;
  }
  impl_->notifier = nullptr;
  impl_->taskbar = nullptr;
  impl_->window = nullptr;
  impl_->authentication_registered = false;
}
void UnregisterWindowsApplication(const WindowsIdentity& id) {
  const auto executable = Executable();
  const std::pair<std::wstring, std::wstring> registrations[] = {
      {L"Software\\Classes\\" + id.protocol,
       L"\"" + executable + L"\" " + id.callback_argument + L" \"%1\""},
      {L"Software\\Classes\\CLSID\\" + id.activator_clsid,
       L"\"" + executable + L"\" -Embedding"},
  };
  for (std::size_t i = 0; i < 2; ++i) {
    const auto& key = registrations[i].first;
    const auto owner = RegistryValue(key, L"DesktopServicesOwner");
    const auto command = RegistryValue(
        key + (i == 0 ? L"\\shell\\open\\command" : L"\\LocalServer32"),
        nullptr);
    if (owner == id.app_id && command == registrations[i].second &&
        RegDeleteTreeW(HKEY_CURRENT_USER, key.c_str()) != ERROR_SUCCESS)
      throw StoreFailure(StoreError::kUnavailable);
  }
  // Remove only this executable's own shortcut. One that belongs to another
  // program, or to another copy of this application, is not this copy's to
  // delete, and its presence must not make removal fail: an installer rolls
  // back a failed registration by running this.
  const auto shortcut = Shortcut(id);
  if (OwnerOfShortcut(shortcut, id) == ShortcutOwner::kThisExecutable &&
      !DeleteFileW(shortcut.c_str()))
    throw StoreFailure(StoreError::kUnavailable);
}
bool ForeignWindowsShortcut(const WindowsIdentity& id) {
  return OwnerOfShortcut(Shortcut(id), id) == ShortcutOwner::kOther;
}
}  // namespace desktop_services

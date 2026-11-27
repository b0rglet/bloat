#ifndef NOMINMAX
#define NOMINMAX
#endif
#define WIN32_LEAN_AND_MEAN
#include <windows.h>

#include "startup_host.h"
#include <shlobj.h>
#include <stdexcept>
#include <utility>

namespace bloat {
namespace {
std::wstring Directory(const wchar_t* leaf) {
  PWSTR path = nullptr;
  if (FAILED(SHGetKnownFolderPath(FOLDERID_LocalAppData, 0, nullptr, &path))) {
    throw std::runtime_error("Windows startup storage is unavailable.");
  }
  struct Memory {
    PWSTR value;
    ~Memory() { CoTaskMemFree(value); }
  } memory{path};
  return std::wstring(path) + L"\\" + leaf;
}
#ifdef BLOAT_DEVELOPMENT_BUILD
// Debug and profile builds (flutter run, integration tests, development
// entrypoints) keep their own data, vault and activation pipe, and never write
// the per-user registration, so they cannot read the installed app's accounts
// or take over its URL handler, toast activator and shortcut. Without that
// registration they have no toasts and no browser sign-in.
constexpr auto kNamespace = L"dev.slopbot.bloat.development";
constexpr auto kDirectory = L"dev.slopbot.Bloat.Development";
constexpr auto kRegistration = desktop_services::WindowsRegistration::kNone;
const desktop_services::WindowsIdentity kIdentity{
    L"dev.slopbot.Bloat.Development", L"Bloat (development)",
    L"dev.slopbot.bloat.development", L"{8D7D3627-7265-4EB2-A7BE-422553E9885F}",
    L"--bloat-show", L"--bloat-callback"};
#else
constexpr auto kNamespace = L"dev.slopbot.bloat";
constexpr auto kDirectory = L"dev.slopbot.Bloat";
// A launch keeps another existing copy's registration; setup and install.ps1
// register the installed copy explicitly with --register.
constexpr auto kRegistration =
    desktop_services::WindowsRegistration::kKeepOtherCopies;
const desktop_services::WindowsIdentity kIdentity{
    L"dev.slopbot.Bloat", L"Bloat", L"dev.slopbot.bloat",
    L"{C87254B7-C3CB-45A7-99DA-7AF60D68A983}", L"--bloat-show",
    L"--bloat-callback"};
#endif
}  // namespace
StartupHost::StartupHost()
    : directory_(Directory(kDirectory)),
      namespace_(kNamespace),
#ifdef BLOAT_DEVELOPMENT_BUILD
      // No roaming legacy root: never read the installed app's old accounts.
      legacy_(directory_ + L"\\no-legacy-root"),
#endif
      identity_(kIdentity),
      registration_(kRegistration) {
}
StartupHost::StartupHost(
    std::wstring directory, std::wstring activation_namespace,
    std::wstring legacy_root,
    std::optional<desktop_services::WindowsIdentity> identity)
    : directory_(std::move(directory)),
      namespace_(std::move(activation_namespace)),
      legacy_(std::move(legacy_root)),
      identity_(std::move(identity)) {
  if (directory_.empty() || namespace_.empty())
    throw std::runtime_error("Invalid Windows startup identity.");
}
StartupHost::~StartupHost() { Stop(); }
std::wstring StartupHost::LegacyRoot() const {
  return legacy_.empty()
             ? desktop_services::KnownFolder(true) + L"\\dev.slopbot\\Bloat"
             : legacy_;
}
void StartupHost::PrepareInstallation() {
  desktop_services::WindowsStoreBackend owner(directory_);
  auto files = owner.HoldApplicationFiles();
  owner.ClaimPrimaryInstance();
}
void StartupHost::ChangeRegistration(bool remove) {
  if (!identity_ || owner_ ||
      registration_ == desktop_services::WindowsRegistration::kNone)
    throw std::runtime_error("Invalid registration state.");
  desktop_services::WindowsStoreBackend owner(directory_);
  owner.ClaimPrimaryInstance();
  if (remove)
    desktop_services::UnregisterWindowsApplication(*identity_);
  else {
    desktop_services::WindowsShell registration(*identity_, nullptr);
    if (!registration.HasAuthentication() || !registration.HasNotifications()) {
      if (desktop_services::ForeignWindowsShortcut(*identity_))
        throw RegistrationConflict();
      throw std::runtime_error("Windows registration is unavailable.");
    }
  }
}
std::optional<desktop_services::HandoffStatus> StartupHost::Start(
    const desktop_services::Activation& activation) {
  using namespace desktop_services;
  if (owner_)
    throw std::runtime_error("Windows startup was already initialized.");
  owner_ = std::make_unique<WindowsStoreBackend>(directory_);
  application_files_ = owner_->HoldApplicationFiles();
  const auto name = namespace_.empty() ? kNamespace : namespace_;
  try {
    owner_->ClaimPrimaryInstance();
  } catch (const StoreFailure& error) {
    if (error.code() != StoreError::kBusy) throw;
    // Never promote an IPC failure into another store owner in this launch.
    return ForwardWindowsActivation(name, activation);
  }
  store_ = std::make_unique<ProtectedStore>(*owner_);
  if (identity_)
    owner_->MigrateLegacy(LegacyRoot() + L"\\flutter_secure_storage.dat");
  // Notification markers and delivery records live in their own protected
  // store, written off the platform thread, not in the credential vault.
  const auto state_directory = owner_->PrivateDirectory(L"notifications");
  notification_state_ = std::make_unique<NotificationState>([state_directory] {
    auto backend = std::make_unique<WindowsStoreBackend>(state_directory);
    backend->ClaimPrimaryInstance();
    return backend;
  });
  MoveNotificationState();
  std::vector<NotificationGate::SeenMarker> seen;
  if (const auto saved = notification_state_->seen()) {
    const auto fields = DecodeFields(*saved, NotificationGate::kSeenLimit * 2);
    if (fields.size() % 2) throw StoreFailure(StoreError::kCorrupt);
    for (std::size_t i = 0; i < fields.size(); i += 2)
      seen.emplace_back(fields[i], fields[i + 1]);
  }
  notifications_ = std::make_unique<NotificationGate>(std::move(seen));
  router_ = std::make_unique<StartupRouter>(*notifications_, true);
  pipe_ = std::make_unique<WindowsActivationServer>(
      name, [this](const Activation& value) { return Receive(value); });
  if (identity_)
    shell_ = std::make_unique<WindowsShell>(
        *identity_, [this](const Activation& value) { return Receive(value); },
        registration_);
  if (Receive(activation) != ActivationResult::kAccepted)
    return HandoffStatus::kUnavailable;
  return std::nullopt;
}
// Notification state used to live in the credential vault, which every toast
// then rewrote. Copy it to its own store once, then remove it from the vault.
// If the copy cannot be written, the vault keeps it and the next launch tries
// again; the copy is never replaced by older vault values.
void StartupHost::MoveNotificationState() {
  using desktop_services::NotificationState;
  const auto seen = store_->Get(NotificationState::kSeen);
  const auto delivered = store_->Get(NotificationState::kDelivered);
  if (!seen && !delivered) return;
  if (!notification_state_->seen() && !notification_state_->delivered()) {
    notification_state_->Save(seen, delivered);
    if (!notification_state_->Flush()) return;
  }
  store_->Erase(NotificationState::kSeen);
  store_->Erase(NotificationState::kDelivered);
}
desktop_services::ActivationResult StartupHost::Receive(
    const desktop_services::Activation& value) {
  if (!router_) {
    return desktop_services::ActivationResult::kUnavailable;
  }
  const auto result = router_->Receive(value);
  if (result == desktop_services::ActivationResult::kAccepted &&
      value.kind == desktop_services::ActivationKind::kNotification &&
      on_actions)
    on_actions(true);
  return result;
}
void StartupHost::EngineReady(void* window) {
  window_ = window;
  if (router_) router_->EngineReady();
  if (on_actions) on_actions(false);
  Poll();
}
void StartupHost::Poll() {
  if (pipe_) pipe_->Poll();
  if (router_ && window_ && router_->TakeShow()) {
    auto window = static_cast<HWND>(window_);
    ShowWindow(window, IsIconic(window) ? SW_RESTORE : SW_SHOW);
    SetForegroundWindow(
        window);  // Foreground permission remains an OS decision.
  }
  if (on_poll) on_poll();
}
void StartupHost::BeginQuit() {
  if (router_) router_->BeginQuit();
  if (on_quit) on_quit();
}
void StartupHost::CancelQuit() {
  if (router_) router_->CancelQuit();
  // A pre-quit click may have been announced while native dispatch was paused.
  // Wake the preserved queue after reopening it without treating it as a new click.
  if (on_actions) on_actions(false);
  Poll();
}
void StartupHost::Stop() {
  window_ = nullptr;
  if (router_) router_->Dispose();
  if (pipe_) pipe_->Stop();
  if (shell_) shell_->Dispose();
}
void* StartupHost::WaitEvent() const {
  return pipe_ && pipe_->running() ? pipe_->WaitEvent() : nullptr;
}
std::uint32_t StartupHost::WaitMilliseconds() const {
  // Window events and file-completion messages wake the normal message loop.
  return pipe_ && pipe_->running() ? pipe_->WaitMilliseconds() : INFINITE;
}
std::vector<std::string> StartupHost::AccountDirectories() {
  using namespace desktop_services;
  return {Utf8(owner_->PrivateDirectory(L"accounts")),
          Utf8(LegacyRoot() + L"\\accounts")};
}

std::string StartupHost::DataPath(const std::string& id) {
  using namespace desktop_services;
  if (id.size() != 32 ||
      id.find_first_not_of("0123456789abcdef") != std::string::npos)
    throw StoreFailure(StoreError::kInvalid);
  const auto accounts = owner_->PrivateDirectory(L"accounts");
  const auto legacy = LegacyRoot() + L"\\accounts\\" + Wide(id);
  const auto current = accounts + L"\\" + Wide(id);
  auto exists = [](const std::wstring& path) {
    const auto attributes = GetFileAttributesW(path.c_str());
    if (attributes == INVALID_FILE_ATTRIBUTES) {
      auto error = GetLastError();
      if (error == ERROR_FILE_NOT_FOUND || error == ERROR_PATH_NOT_FOUND)
        return false;
      throw StoreFailure(StoreError::kUnavailable);
    }
    if (!(attributes & FILE_ATTRIBUTE_DIRECTORY) ||
        attributes & FILE_ATTRIBUTE_REPARSE_POINT)
      throw StoreFailure(StoreError::kUnavailable);
    return true;
  };
  const auto old_exists = exists(legacy), new_exists = exists(current);
  if (old_exists && new_exists) throw StoreFailure(StoreError::kCorrupt);
  // Preserve an existing SDK crypto database in place. New accounts use the
  // private local root; no automatic copy can fork an existing crypto store.
  if (old_exists) return Utf8(legacy);
  WindowsStoreBackend directory(accounts);
  directory.ClaimPrimaryInstance();
  return Utf8(directory.PrivateDirectory(Wide(id)));
}
}  // namespace bloat

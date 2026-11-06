#ifndef NOMINMAX
#define NOMINMAX
#endif
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <shlobj.h>
#include <stdexcept>
#include <utility>
#include "startup_host.h"

namespace bloat {
namespace {
constexpr auto kNamespace = L"dev.slopbot.bloat.windows-wip";
std::wstring Directory() {
  PWSTR path = nullptr;
  if (FAILED(SHGetKnownFolderPath(FOLDERID_LocalAppData, 0, nullptr, &path))) {
    throw std::runtime_error("Windows startup storage is unavailable.");
  }
  struct Memory { PWSTR value; ~Memory() { CoTaskMemFree(value); } } memory{path};
  // Deliberately isolated from legacy Roaming AppData and any release identity.
  return std::wstring(path) + L"\\dev.slopbot.Bloat.WindowsWip";
}
}  // namespace
StartupHost::StartupHost(std::wstring directory, std::wstring activation_namespace)
    : directory_(std::move(directory)), namespace_(std::move(activation_namespace)) {
  if (directory_.empty() || namespace_.empty()) throw std::runtime_error("Invalid Windows startup identity.");
}
StartupHost::~StartupHost() { Stop(); }
std::optional<desktop_services::HandoffStatus> StartupHost::Start(const desktop_services::Activation& activation) {
  using namespace desktop_services;
  if (owner_) throw std::runtime_error("Windows startup was already initialized.");
  owner_ = std::make_unique<WindowsStoreBackend>(directory_.empty() ? Directory() : directory_);
  const auto name = namespace_.empty() ? kNamespace : namespace_;
  try { owner_->ClaimPrimaryInstance(); }
  catch (const StoreFailure& error) {
    if (error.code() != StoreError::kBusy) throw;
    // Never promote an IPC failure into another store owner in this launch.
    return ForwardWindowsActivation(name, activation);
  }
  notifications_ = std::make_unique<NotificationGate>();
  router_ = std::make_unique<StartupRouter>(*notifications_, true);
  pipe_ = std::make_unique<WindowsActivationServer>(name,
      [this](const Activation& value) { return Receive(value); });
  if (Receive(activation) != ActivationResult::kAccepted) return HandoffStatus::kUnavailable;
  return std::nullopt;
}
desktop_services::ActivationResult StartupHost::Receive(const desktop_services::Activation& value) {
  // Transport supports all three routes, but app notifications/authentication
  // remain disabled. Do not acknowledge actions Dart cannot yet consume.
  if (!router_ || value.kind != desktop_services::ActivationKind::kShow) {
    return desktop_services::ActivationResult::kUnavailable;
  }
  return router_->Receive(value);
}
void StartupHost::EngineReady(void* window) {
  window_ = window;
  if (router_) router_->EngineReady();
  Poll();
}
void StartupHost::Poll() {
  if (pipe_) pipe_->Poll();
  if (router_ && window_ && router_->TakeShow()) {
    auto window = static_cast<HWND>(window_);
    ShowWindow(window, IsIconic(window) ? SW_RESTORE : SW_SHOW);
    SetForegroundWindow(window);  // Foreground permission remains an OS decision.
  }
}
void StartupHost::BeginQuit() { if (router_) router_->BeginQuit(); }
void StartupHost::CancelQuit() { if (router_) router_->CancelQuit(); Poll(); }
void StartupHost::Stop() {
  window_ = nullptr;
  if (router_) router_->Dispose();
  if (pipe_) pipe_->Stop();
}
void* StartupHost::WaitEvent() const { return pipe_ && pipe_->running() ? pipe_->WaitEvent() : nullptr; }
std::uint32_t StartupHost::WaitMilliseconds() const {
  return pipe_ && pipe_->running() ? pipe_->WaitMilliseconds() : INFINITE;
}
}  // namespace bloat

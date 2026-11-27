#include "flutter_window.h"

#include <flutter/standard_method_codec.h>
#include <optional>

#include "flutter/generated_plugin_registrant.h"

FlutterWindow::FlutterWindow(const flutter::DartProject& project,
                             bloat::StartupHost* startup)
    : project_(project), startup_(startup) {}

FlutterWindow::~FlutterWindow() { Destroy(); }

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

  RECT frame = GetClientArea();

  // The size here must match the window dimensions to avoid unnecessary surface
  // creation / destruction in the startup path.
  flutter_controller_ = std::make_unique<flutter::FlutterViewController>(
      frame.right - frame.left, frame.bottom - frame.top, project_);
  // Ensure that basic setup of the controller was successful.
  if (!flutter_controller_->engine() || !flutter_controller_->view()) {
    return false;
  }
  RegisterPlugins(flutter_controller_->engine());
  if (startup_) {
    desktop_ = std::make_unique<desktop_services::WindowsDesktopServices>(
        flutter_controller_->engine()->messenger(), GetHandle(),
        flutter_controller_->view()->GetNativeWindow(), startup_->store(),
        startup_->notification_state(), startup_->notifications(),
        startup_->router(), startup_->shell());
    startup_->on_poll = [this] { desktop_->Poll(); };
    startup_->on_actions = [this](bool new_action) { desktop_->ActionsAvailable(new_action); };
    startup_->on_quit = [this] { desktop_->BeginQuit(); };
    desktop_channel_ =
        std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
            flutter_controller_->engine()->messenger(),
            "dev.slopbot.bloat/desktop",
            &flutter::StandardMethodCodec::GetInstance());
    desktop_channel_->SetMethodCallHandler([this](const auto& call,
                                                  auto result) {
      using V = flutter::EncodableValue;
      using M = flutter::EncodableMap;
      constexpr auto key = "bloat.notification-preferences.v1";
      try {
        if (call.method_name() == "status") {
          std::string preferences =
              startup_->store().Get(key).value_or("10110");
          if (preferences.size() != 5 ||
              preferences.find_first_not_of("01") != std::string::npos)
            throw desktop_services::StoreFailure(
                desktop_services::StoreError::kCorrupt);
          M value;
          int i = 0;
          for (const auto* name :
               {"enabled", "previews", "sound", "badge", "mentionsOnly"})
            value[V(name)] = V(preferences[i++] == '1');
          result->Success(V(M{{V("preferences"), V(value)}}));
        } else if (call.method_name() == "preferences") {
          if (!call.arguments())
            throw desktop_services::StoreFailure(
                desktop_services::StoreError::kInvalid);
          const auto& args = std::get<M>(*call.arguments());
          std::string preferences;
          for (const auto* name :
               {"enabled", "previews", "sound", "badge", "mentionsOnly"})
            preferences += std::get<bool>(args.at(V(name))) ? '1' : '0';
          startup_->store().Put(key, preferences);
          result->Success();
        } else if (call.method_name() == "accountDirectories") {
          flutter::EncodableList directories;
          for (const auto& path : startup_->AccountDirectories()) directories.emplace_back(path);
          result->Success(V(directories));
        } else if (call.method_name() == "dataPath") {
          if (!call.arguments())
            throw desktop_services::StoreFailure(
                desktop_services::StoreError::kInvalid);
          const auto& args = std::get<M>(*call.arguments());
          result->Success(V(startup_->DataPath(
              std::get<std::string>(args.at(V("storeId"))))));
        } else
          result->NotImplemented();
      } catch (...) {
        result->Error(
            "storage",
            "Windows app storage is unavailable. Existing data was preserved.");
      }
    });
    startup_channel_ =
        std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
            flutter_controller_->engine()->messenger(),
            "dev.slopbot.bloat/windowsStartup",
            &flutter::StandardMethodCodec::GetInstance());
    startup_channel_->SetMethodCallHandler(
        [this](const auto& call, auto result) {
          if (call.method_name() == "begin")
            startup_->BeginQuit();
          else if (call.method_name() == "finish") {
            desktop_->CancelQuit();
            startup_->CancelQuit();
          } else if (call.method_name() != "restore") {
            result->NotImplemented();
            return;
          }
          // restore exposes a save-failure dialog while the quit decision is
          // still pending; only finish (cancelled quit) reopens activation
          // ingress.
          result->Success();
        });
  }
  SetChildContent(flutter_controller_->view()->GetNativeWindow());

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
    this->Show();
    if (startup_) startup_->EngineReady(GetHandle());
  });

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::OnDestroy() {
  if (startup_) {
    startup_->on_poll = nullptr;
    startup_->on_actions = nullptr;
    startup_->on_quit = nullptr;
  }
  desktop_.reset();
  if (desktop_channel_) desktop_channel_->SetMethodCallHandler(nullptr);
  desktop_channel_.reset();
  if (startup_) startup_->Stop();
  if (startup_channel_) startup_channel_->SetMethodCallHandler(nullptr);
  startup_channel_.reset();
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  if (desktop_) desktop_->WindowMessage(message);
  if (startup_ && (message == WM_CLOSE || (message == WM_ENDSESSION && wparam)))
    startup_->BeginQuit();
  // Give Flutter, including plugins, an opportunity to handle window messages.
  if (flutter_controller_) {
    std::optional<LRESULT> result =
        flutter_controller_->HandleTopLevelWindowProc(hwnd, message, wparam,
                                                      lparam);
    if (result) {
      return *result;
    }
  }

  switch (message) {
    case WM_FONTCHANGE:
      if (flutter_controller_)
        flutter_controller_->engine()->ReloadSystemFonts();
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}

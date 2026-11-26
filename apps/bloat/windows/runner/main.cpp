#include <windows.h>

#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <roapi.h>

#include "flutter_window.h"
#include "startup_arguments.h"
#include "startup_host.h"
#include "utils.h"

namespace {
int RunLoop(bloat::StartupHost* startup) {
  MSG message{};
  if (!startup) {
    int result;
    while ((result = GetMessageW(&message, nullptr, 0, 0)) > 0) {
      TranslateMessage(&message);
      DispatchMessageW(&message);
    }
    return result < 0 ? EXIT_FAILURE : EXIT_SUCCESS;
  }
  for (;;) {
    startup->Poll();
    HANDLE event = startup->WaitEvent();
    const DWORD ready = MsgWaitForMultipleObjectsEx(
        event ? 1 : 0, event ? &event : nullptr, startup->WaitMilliseconds(),
        QS_ALLINPUT, MWMO_INPUTAVAILABLE);
    if (ready == WAIT_FAILED) return EXIT_FAILURE;
    // Bound GUI work too, so activation deadlines keep progressing under load.
    for (int count = 0;
         count != 64 && PeekMessageW(&message, nullptr, 0, 0, PM_REMOVE);
         ++count) {
      if (message.message == WM_QUIT) return EXIT_SUCCESS;
      TranslateMessage(&message);
      DispatchMessageW(&message);
    }
  }
}
}  // namespace

int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE prev,
                      _In_ wchar_t* command_line, _In_ int show_command) {
  // Attach to console when present (e.g., 'flutter run') or create a
  // new console when running with a debugger.
  if (!::AttachConsole(ATTACH_PARENT_PROCESS) && ::IsDebuggerPresent()) {
    CreateAndAttachConsole();
  }

  // Initialize COM, so that it is available for use in the library and/or
  // plugins.
  if (FAILED(::OleInitialize(nullptr))) return EXIT_FAILURE;
  struct ComScope {
    ~ComScope() { OleUninitialize(); }
  } com;
  if (FAILED(RoInitialize(RO_INIT_SINGLETHREADED))) return EXIT_FAILURE;
  struct RuntimeScope {
    ~RuntimeScope() { RoUninitialize(); }
  } runtime;
  bool command_mode = false;
  try {
    // Declared before the window: the primary lease outlives Flutter teardown.
    bloat::StartupHost startup;
    auto arguments = GetCommandLineArguments();
    if (arguments.size() == 1 &&
        (arguments[0] == "--register" || arguments[0] == "--unregister" ||
         arguments[0] == "--prepare-install")) {
      command_mode = true;
      if (arguments[0] == "--prepare-install")
        startup.PrepareInstallation();
      else
        startup.ChangeRegistration(arguments[0] == "--unregister");
      return EXIT_SUCCESS;
    }
    {
      auto activation = bloat::ParseStartupArguments(arguments);
      if (!activation) return EXIT_FAILURE;
      const auto forwarded = startup.Start(*activation);
      for (auto& argument : arguments)
        SecureZeroMemory(argument.data(), argument.size());
      SecureZeroMemory(activation->uri.data(), activation->uri.size());
      arguments.clear();  // Native activation payloads never become Dart args.
      activation.reset();
      if (forwarded) {
        return *forwarded == desktop_services::HandoffStatus::kAccepted
                   ? EXIT_SUCCESS
                   : EXIT_FAILURE;
      }
    }

    flutter::DartProject project(L"data");

    project.set_dart_entrypoint_arguments(std::move(arguments));

    FlutterWindow window(project, &startup);
    Win32Window::Point origin(10, 10);
    Win32Window::Size size(1280, 720);
    if (!window.Create(L"Bloat", origin, size)) {
      return EXIT_FAILURE;
    }
    window.SetQuitOnClose(true);

    return RunLoop(&startup);
  } catch (const bloat::RegistrationConflict&) {
    // Only the registration command raises this; the installer names the cause.
    return bloat::kRegistrationConflictExit;
  } catch (...) {
    // No OS diagnostics, paths or callback URLs enter console output/dialogs.
    if (!command_mode)
      MessageBoxW(nullptr,
                  L"Bloat could not initialize Windows startup. Existing data "
                  L"was preserved.",
                  L"Bloat", MB_OK | MB_ICONERROR);
    return EXIT_FAILURE;
  }
}

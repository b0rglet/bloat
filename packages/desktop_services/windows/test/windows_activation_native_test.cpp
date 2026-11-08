#define NOMINMAX
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include "../windows_activation.h"
#include "../windows_store.h"
#include "../../../../apps/bloat/windows/runner/startup_host.h"
#include <filesystem>
#include <iostream>
#include <stdexcept>
#include <algorithm>

using namespace desktop_services;
namespace {
void Check(bool value, const char* message) {
  if (!value) { std::cerr << message << '\n'; throw std::runtime_error("Activation fixture failed."); }
}
struct Handle {
  HANDLE value = nullptr;
  Handle() = default;
  explicit Handle(HANDLE handle) : value(handle) {}
  ~Handle() { if (value && value != INVALID_HANDLE_VALUE) CloseHandle(value); }
  Handle(const Handle&) = delete;
  Handle& operator=(const Handle&) = delete;
};
int Status(HandoffStatus status) {
  switch (status) {
    case HandoffStatus::kAccepted: return 0;
    case HandoffStatus::kRejected: return 10;
    case HandoffStatus::kUnavailable: return 11;
    case HandoffStatus::kUncertain: return 12;
  }
  return 99;
}
Activation Show() { return {ActivationKind::kShow, {}, {}, {}, {}}; }
std::wstring Quote(const std::wstring& value) {
  std::wstring result = L"\"";
  std::size_t slashes = 0;
  for (const auto ch : value) {
    if (ch == L'\\') { ++slashes; continue; }
    result.append(ch == L'"' ? slashes * 2 + 1 : slashes, L'\\');
    result += ch;
    slashes = 0;
  }
  result.append(slashes * 2, L'\\');
  return result + L'"';
}
struct Child {
  Handle process, thread;
  Child(const std::wstring& exe, const std::wstring& name, const std::wstring& mode, const std::filesystem::path& root) {
    auto command = Quote(exe) + L" --client " + Quote(name) + L" " + Quote(mode) + L" " + Quote(root.wstring());
    STARTUPINFOW startup{};
    startup.cb = sizeof(startup);
    PROCESS_INFORMATION info{};
    Check(CreateProcessW(exe.c_str(), command.data(), nullptr, nullptr, FALSE, CREATE_NO_WINDOW,
                         nullptr, nullptr, &startup, &info), "could not create fixture child");
    process.value = info.hProcess;
    thread.value = info.hThread;
  }
  ~Child() {
    if (WaitForSingleObject(process.value, 0) == WAIT_TIMEOUT) {
      TerminateProcess(process.value, 99);  // Only this fixture's own child.
      WaitForSingleObject(process.value, 5000);
    }
  }
  DWORD Wait() { return Wait<WindowsActivationServer>(nullptr); }
  template <typename Server>
  DWORD Wait(Server* server) {
    const auto deadline = GetTickCount64() + 5000;
    while (WaitForSingleObject(process.value, 0) == WAIT_TIMEOUT) {
      Check(GetTickCount64() < deadline, "fixture child exceeded deadline");
      if (server) {
        server->Poll();
        WaitForSingleObject(server->WaitEvent(), std::min<DWORD>(server->WaitMilliseconds(), 20));
      } else WaitForSingleObject(process.value, 20);
    }
    if (server) server->Poll();
    DWORD code = 99;
    Check(GetExitCodeProcess(process.value, &code), "fixture child exit unavailable");
    return code;
  }
};

int Client(const std::wstring& name, const std::wstring& mode, const std::wstring& root) {
  if (mode == L"host" || mode == L"host-notification") {
    bloat::StartupHost host(root, name);
    const auto activation = mode == L"host" ? Show() :
        Activation{ActivationKind::kNotification, "account", "target", "synthetic", {}};
    const auto forwarded = host.Start(activation);
    Check(forwarded.has_value(), "secondary app host created another engine owner");
    return Status(*forwarded);
  }
  WindowsStoreBackend owner(root);
  if (mode == L"own") {
    owner.ClaimPrimaryInstance();
    Handle ready(OpenEventW(EVENT_MODIFY_STATE, FALSE, (L"Local\\" + name + L".ready").c_str()));
    Check(ready.value && SetEvent(ready.value), "owner child readiness failed");
    Sleep(15000);  // Parent terminates this synthetic owner to test lease recovery.
    return 99;
  }
  bool busy = false;
  try { owner.ClaimPrimaryInstance(); }
  catch (const StoreFailure& error) { busy = error.code() == StoreError::kBusy; }
  Check(busy, "secondary process acquired the store owner lease");
  bool refused = false;
  try { ProtectedStore(owner).Get("synthetic"); }
  catch (const StoreFailure& error) { refused = error.code() == StoreError::kNotOwner; }
  Check(refused, "secondary process reached protected storage");
  if (mode == L"idle" || mode == L"cancel-read" || mode == L"oversize" || mode == L"acl") {
    const auto pipe_name = WindowsActivationPipeName(name);
    const DWORD access = mode == L"acl" ? GENERIC_READ | GENERIC_WRITE :
        FILE_READ_DATA | FILE_WRITE_DATA | FILE_READ_ATTRIBUTES | READ_CONTROL | SYNCHRONIZE;
    Handle pipe(CreateFileW(pipe_name.c_str(), access, 0, nullptr, OPEN_EXISTING,
                           FILE_FLAG_OVERLAPPED | SECURITY_SQOS_PRESENT | SECURITY_IDENTIFICATION, nullptr));
    if (mode == L"acl") {
      Check(pipe.value == INVALID_HANDLE_VALUE && GetLastError() == ERROR_ACCESS_DENIED,
            "client obtained pipe-instance creation rights");
      return 0;
    }
    Check(pipe.value != INVALID_HANDLE_VALUE, "raw fixture client could not connect");
    if (mode == L"cancel-read") {
      Handle ready(OpenEventW(EVENT_MODIFY_STATE, FALSE, (L"Local\\" + name + L".ready").c_str()));
      Check(ready.value && SetEvent(ready.value), "idle client readiness failed");
      Sleep(15000);  // Parent cancels its pending read, then terminates this child.
      return 99;
    }
    if (mode == L"idle") { Sleep(400); return 0; }
    StoreBytes bytes(kMaxActivationBytes + 1, 0);
    Handle event(CreateEventW(nullptr, TRUE, FALSE, nullptr));
    Check(event.value != nullptr, "fixture event unavailable");
    OVERLAPPED operation{};
    operation.hEvent = event.value;
    DWORD written = 0;
    if (!WriteFile(pipe.value, bytes.data(), static_cast<DWORD>(bytes.size()), &written, &operation) &&
        GetLastError() == ERROR_IO_PENDING) {
      if (WaitForSingleObject(event.value, 1000) != WAIT_OBJECT_0) CancelIoEx(pipe.value, &operation);
      GetOverlappedResult(pipe.value, &operation, &written, TRUE);
    }
    return 0;
  }
  auto value = Show();
  if (mode == L"notification") value = {ActivationKind::kNotification, "account", "target", "child-marker", {}};
  if (mode == L"browser") value = {ActivationKind::kBrowser, {}, {}, {}, "dev.slopbot.bloat:/auth/callback?code=synthetic&state=opaque"};
  return Status(ForwardWindowsActivation(name, value, mode == L"short" ? 80 : 1500));
}
}  // namespace

int wmain(int argc, wchar_t** argv) {
  if (argc == 5 && std::wstring(argv[1]) == L"--client") {
    try { return Client(argv[2], argv[3], argv[4]); }
    catch (...) { std::cerr << "Synthetic activation client failed.\n"; return 99; }
  }
  wchar_t executable[32768], temporary[32768];
  const auto executable_length = GetModuleFileNameW(nullptr, executable, 32768);
  Check(executable_length > 0 && executable_length < 32768, "fixture executable unavailable");
  const auto length = GetTempPathW(32768, temporary);
  Check(length > 0 && length < 32768, "fixture temporary directory unavailable");
  const auto name = L"desktop-services-activation-" + std::to_wstring(GetCurrentProcessId()) + L"-" + std::to_wstring(GetTickCount64());
  const auto root = std::filesystem::path(temporary) / (name + L"-\u00e9-\u68c0\u9a8c");
  const auto crash_root = std::filesystem::path(root.wstring() + L"-crash");
  Check(!std::filesystem::exists(root) && !std::filesystem::exists(crash_root), "fixture directory already exists");
  try {
    {
      WindowsStoreBackend owner(root.wstring());
      owner.ClaimPrimaryInstance();
      NotificationGate gate;
      StartupRouter router(gate, true);
      int dispatched = 0;
      WindowsActivationServer server(name, [&](const Activation& activation) {
        ++dispatched;
        return router.Receive(activation);
      });
      bool collision = false;
      try { WindowsActivationServer other(name, [](const Activation&) { return ActivationResult::kAccepted; }); }
      catch (...) { collision = true; }
      Check(collision, "another server claimed an existing endpoint");
      Check(Child(executable, name, L"acl", root).Wait(&server) == 0, "pipe ACL fixture failed");
      Check(Child(executable, name, L"notification", root).Wait(&server) == 0, "cold notification handoff failed");
      Check(router.TakeNotifications().empty(), "cold action escaped before engine/account readiness");
      router.EngineReady();
      router.BindScope("account");
      Check(router.TakeNotifications().size() == 1, "cold handoff was lost");
      Check(Child(executable, name, L"notification", root).Wait(&server) == 10, "duplicate child action was replayed");
      Check(Child(executable, name, L"show", root).Wait(&server) == 0 && router.TakeShow(), "show handoff failed");
      Check(router.BeginBrowser("dev.slopbot.bloat:/auth/callback"), "browser fixture did not start");
      Check(Child(executable, name, L"browser", root).Wait(&server) == 0 && router.TakeBrowser(), "browser handoff failed");
      Check(Child(executable, name, L"browser", root).Wait(&server) == 10, "unsolicited callback was accepted");
      router.BeginQuit();
      Check(Child(executable, name, L"show", root).Wait(&server) == 11, "quit falsely acknowledged a new action");
      router.CancelQuit();
      Check(Child(executable, name, L"show", root).Wait(&server) == 0 && router.TakeShow(), "cancelled quit did not resume handoff");
      const auto before = dispatched;
      Check(Child(executable, name, L"oversize", root).Wait(&server) == 0, "oversized client failed to settle");
      Check(dispatched == before, "oversized frame reached the router");
      Check(Child(executable, name, L"show", root).Wait(&server) == 0, "server did not recover after bad client");
      Check(ForwardWindowsActivation(name + L"-absent", Show(), 40) == HandoffStatus::kUnavailable,
            "absent endpoint did not fail within its connection deadline");
      {
        const auto cancel_name = name + L"-cancel";
        Handle ready(CreateEventW(nullptr, TRUE, FALSE, (L"Local\\" + cancel_name + L".ready").c_str()));
        Check(ready.value != nullptr && GetLastError() != ERROR_ALREADY_EXISTS, "cancel event collision");
        auto cancelling = std::make_unique<WindowsActivationServer>(cancel_name,
            [](const Activation&) { return ActivationResult::kAccepted; });
        Child idle(executable, cancel_name, L"cancel-read", root);
        Check(WaitForSingleObject(ready.value, 3000) == WAIT_OBJECT_0, "idle client did not connect");
        cancelling->Poll();  // Starts a read which the idle client cannot finish.
        const auto began = GetTickCount64();
        cancelling->Stop();
        Check(!cancelling->running(), "cancelled server still admitted work");
        cancelling.reset();  // Settle local cancellation while the peer is alive.
        Check(GetTickCount64() - began < 1500, "teardown waited for the idle peer");
      }
      {
        int calls = 0;
        WindowsActivationServer stalled(name + L"-stalled", [&](const Activation&) { ++calls; return ActivationResult::kAccepted; });
        // Deliberately do not pump this server while the child waits for a reply.
        Check(Child(executable, name + L"-stalled", L"short", root).Wait() == 12,
              "lost acknowledgement was reported as retry-safe");
        stalled.Poll();
        Check(calls <= 1, "uncertain client automatically resent its request");
      }
      {
        int calls = 0;
        WindowsActivationServer timeout(name + L"-timeout", [&](const Activation&) { ++calls; return ActivationResult::kAccepted; }, 200);
        Check(Child(executable, name + L"-timeout", L"idle", root).Wait(&timeout) == 0, "idle client failed to settle");
        Check(calls == 0, "idle client dispatched an action");
        Check(Child(executable, name + L"-timeout", L"show", root).Wait(&timeout) == 0, "timed-out connection was not released");
        timeout.Stop();
        Check(!timeout.running(), "stopped listener remained available");
      }
      server.Stop();
      Check(!server.running(), "listener did not stop");
    }
    {
      bloat::StartupHost host(root.wstring(), name + L"-host");
      Check(!host.Start(Show()), "app host failed to become primary");
      host.EngineReady(nullptr);  // No visible fixture window and no Flutter engine.
      Check(Child(executable, name + L"-host", L"host", root).Wait(&host) == 0, "app host handoff failed");
      host.BeginQuit();
      Check(Child(executable, name + L"-host", L"host", root).Wait(&host) == 11, "app host accepted work during quit");
      host.CancelQuit();
      Check(Child(executable, name + L"-host", L"host", root).Wait(&host) == 0, "app host failed to resume after cancelled quit");
      Check(Child(executable, name + L"-host", L"host-notification", root).Wait(&host) == 0,
            "app host did not retain a notification activation");
      host.router().BindScope("account");
      host.BeginQuit();
      Check(host.router().TakeNotifications().empty(), "app host dispatched while quitting");
      int wakeups = 0;
      std::vector<NotificationAction> resumed;
      host.on_actions = [&](bool new_action) {
        Check(!new_action, "cancelled quit changed an existing click's intent");
        ++wakeups;
        resumed = host.router().TakeNotifications();
      };
      host.CancelQuit();
      Check(wakeups == 1 && resumed.size() == 1 && resumed[0].marker == "synthetic",
            "cancelled quit did not wake the app's preserved notification queue");
      host.on_actions = nullptr;
    }
    {
      // Real process death, not another backend object in this process.
      const auto event_name = L"Local\\" + name + L".ready";
      Handle ready(CreateEventW(nullptr, TRUE, FALSE, event_name.c_str()));
      Check(ready.value != nullptr && GetLastError() != ERROR_ALREADY_EXISTS, "readiness event collision");
      {
        Child child(executable, name, L"own", crash_root);
        Check(WaitForSingleObject(ready.value, 3000) == WAIT_OBJECT_0, "owner child did not claim its lease");
        WindowsStoreBackend contender(crash_root.wstring());
        bool busy = false;
        try { contender.ClaimPrimaryInstance(); }
        catch (const StoreFailure& error) { busy = error.code() == StoreError::kBusy; }
        Check(busy, "second process entered an owned store");
      }  // Terminate only the fixture child; the OS must release its file lease.
      WindowsStoreBackend recovered(crash_root.wstring());
      recovered.ClaimPrimaryInstance();
    }
    std::filesystem::remove_all(root);
    std::filesystem::remove_all(crash_root);
  } catch (...) {
    std::error_code ignored;
    std::filesystem::remove_all(root, ignored);
    std::filesystem::remove_all(crash_root, ignored);
    std::cerr << "Native activation fixture failed.\n";
    return 1;
  }
  std::cout << "Windows activation: separate-process ownership, handoff, deadlines, rejection and crash recovery passed.\n";
}

#ifndef NOMINMAX
#define NOMINMAX
#endif
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <aclapi.h>
#include <sddl.h>

#include "windows_activation.h"
#include "protected_store.h"

#include <algorithm>
#include <stdexcept>
#include <utility>

namespace desktop_services {
namespace {
struct Handle {
  HANDLE value = INVALID_HANDLE_VALUE;
  Handle() = default;
  explicit Handle(HANDLE handle) : value(handle) {}
  ~Handle() { Reset(); }
  Handle(const Handle&) = delete;
  Handle& operator=(const Handle&) = delete;
  bool valid() const { return value && value != INVALID_HANDLE_VALUE; }
  void Reset(HANDLE next = INVALID_HANDLE_VALUE) { if (valid()) CloseHandle(value); value = next; }
};
struct LocalMemory {
  HLOCAL value = nullptr;
  ~LocalMemory() { if (value) LocalFree(value); }
};
[[noreturn]] void Unavailable() { throw std::runtime_error("Windows activation is unavailable."); }
void ValidateTimeout(std::uint32_t timeout) { if (!timeout || timeout > 30000) Unavailable(); }
DWORD Remaining(ULONGLONG deadline) {
  const auto now = GetTickCount64();
  return now >= deadline ? 0 : static_cast<DWORD>(deadline - now);
}
StoreBytes TokenInfo(HANDLE token, TOKEN_INFORMATION_CLASS kind) {
  DWORD size = 0;
  GetTokenInformation(token, kind, nullptr, 0, &size);
  if (GetLastError() != ERROR_INSUFFICIENT_BUFFER || !size || size > 1024 * 1024) Unavailable();
  StoreBytes result(size);
  if (!GetTokenInformation(token, kind, result.data(), size, &size)) Unavailable();
  return result;
}
StoreBytes CopyIdentity(PSID sid) {
  if (!IsValidSid(sid)) Unavailable();
  StoreBytes result(GetLengthSid(sid));
  if (!CopySid(static_cast<DWORD>(result.size()), result.data(), sid)) Unavailable();
  return result;
}
std::wstring SidText(const StoreBytes& sid) {
  LPWSTR text = nullptr;
  if (!ConvertSidToStringSidW(const_cast<std::uint8_t*>(sid.data()), &text)) Unavailable();
  LocalMemory memory;
  memory.value = text;
  return text;
}
struct Identity {
  StoreBytes user, logon;
  explicit Identity(HANDLE process) {
    Handle token;
    if (!OpenProcessToken(process, TOKEN_QUERY, &token.value)) Unavailable();
    const auto info = TokenInfo(token.value, TokenUser);
    user = CopyIdentity(reinterpret_cast<const TOKEN_USER*>(info.data())->User.Sid);
    const auto group_data = TokenInfo(token.value, TokenGroups);
    const auto* groups = reinterpret_cast<const TOKEN_GROUPS*>(group_data.data());
    for (DWORD i = 0; i < groups->GroupCount; ++i) {
      if ((groups->Groups[i].Attributes & SE_GROUP_LOGON_ID) == SE_GROUP_LOGON_ID) {
        if (!logon.empty()) Unavailable();
        logon = CopyIdentity(groups->Groups[i].Sid);
      }
    }
    if (logon.empty()) Unavailable();  // No service/anonymous-session fallback.
  }
  bool Peer(HANDLE pipe, bool server, ULONG* verified_pid = nullptr) const {
    ULONG pid = 0;
    const BOOL found = server ? GetNamedPipeClientProcessId(pipe, &pid) : GetNamedPipeServerProcessId(pipe, &pid);
    if (!found || !pid) return false;
    Handle process(OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid));
    if (!process.valid()) return false;
    try {
      const Identity peer(process.value);
      if (user != peer.user || logon != peer.logon) return false;
      if (verified_pid) *verified_pid = pid;
      return true;
    } catch (...) { return false; }
  }
  std::wstring Name(const std::wstring& name_space) const {
    if (name_space.empty() || name_space.size() > 64) Unavailable();
    for (const auto ch : name_space) {
      if (!((ch >= L'a' && ch <= L'z') || (ch >= L'0' && ch <= L'9') || ch == L'.' || ch == L'-')) Unavailable();
    }
    auto name = L"\\\\.\\pipe\\" + name_space + L"." + SidText(user) + L"." + SidText(logon);
    if (name.size() > 256) Unavailable();
    return name;
  }
};
// Deliberately omit FILE_APPEND_DATA / FILE_CREATE_PIPE_INSTANCE. No generic
// write grant that would let a client create another server instance.
constexpr DWORD kClientAccess = FILE_READ_DATA | FILE_WRITE_DATA | FILE_READ_ATTRIBUTES | READ_CONTROL | SYNCHRONIZE;
static_assert(kClientAccess == 0x00120083);

// The memory/OVERLAPPED must outlive cancellation completion, including on a
// timeout. This waits for local kernel cancellation, never for a peer flush.
void CancelAndSettle(HANDLE pipe, OVERLAPPED& operation) {
  CancelIoEx(pipe, &operation);
  DWORD ignored = 0;
  GetOverlappedResult(pipe, &operation, &ignored, TRUE);
}
bool Transfer(HANDLE pipe, void* data, DWORD size, bool write, ULONGLONG deadline, DWORD& transferred) {
  Handle event(CreateEventW(nullptr, TRUE, FALSE, nullptr));
  if (!event.valid()) return false;
  OVERLAPPED operation{};
  operation.hEvent = event.value;
  const BOOL ok = write ? WriteFile(pipe, data, size, &transferred, &operation)
                        : ReadFile(pipe, data, size, &transferred, &operation);
  if (ok) return true;
  if (GetLastError() != ERROR_IO_PENDING) return false;
  if (WaitForSingleObject(event.value, Remaining(deadline)) != WAIT_OBJECT_0) {
    CancelAndSettle(pipe, operation);
    return false;
  }
  return GetOverlappedResult(pipe, &operation, &transferred, FALSE) != FALSE;
}
}  // namespace

std::wstring WindowsActivationPipeName(const std::wstring& name_space) {
  return Identity(GetCurrentProcess()).Name(name_space);
}

HandoffStatus ForwardWindowsActivation(const std::wstring& name_space, const Activation& activation,
                                      std::uint32_t timeout_ms) {
  auto frame = EncodeActivation(activation);
  if (!frame) return HandoffStatus::kRejected;
  struct Erase { StoreBytes& bytes; ~Erase() { Wipe(bytes.data(), bytes.size()); } } erase{*frame};
  bool attempted_write = false;
  try {
    ValidateTimeout(timeout_ms);
    const Identity identity(GetCurrentProcess());
    const auto name = identity.Name(name_space);
    const auto deadline = GetTickCount64() + timeout_ms;
    Handle pipe;
    do {
      pipe.Reset(CreateFileW(name.c_str(), kClientAccess, 0, nullptr, OPEN_EXISTING,
          FILE_FLAG_OVERLAPPED | SECURITY_SQOS_PRESENT | SECURITY_IDENTIFICATION, nullptr));
      if (pipe.valid()) break;
      const auto error = GetLastError();
      if (error != ERROR_FILE_NOT_FOUND && error != ERROR_PIPE_BUSY) return HandoffStatus::kUnavailable;
      const auto wait = std::min<DWORD>(Remaining(deadline), 10);
      if (!wait) return HandoffStatus::kUnavailable;
      Sleep(wait);  // Secondary process only; no engine/store was opened.
    } while (Remaining(deadline));
    ULONG primary_pid = 0;
    if (!pipe.valid() || !identity.Peer(pipe.value, false, &primary_pid) || !Remaining(deadline)) return HandoffStatus::kUnavailable;
    // A user-launched secondary can transfer its foreground permission to the
    // verified primary. Windows still decides whether activation is allowed.
    AllowSetForegroundWindow(primary_pid);
    DWORD transferred = 0;
    attempted_write = true;
    if (!Transfer(pipe.value, frame->data(), static_cast<DWORD>(frame->size()), true, deadline, transferred) ||
        transferred != frame->size()) return HandoffStatus::kUncertain;
    // Client reads in byte mode with limited rights; collect exactly one fixed
    // reply, even if the kernel splits it. The server reads messages atomically.
    StoreBytes reply(8);
    std::size_t offset = 0;
    while (offset != reply.size()) {
      if (!Remaining(deadline) || !Transfer(pipe.value, reply.data() + offset,
          static_cast<DWORD>(reply.size() - offset), false, deadline, transferred) || !transferred) {
        return HandoffStatus::kUncertain;
      }
      offset += transferred;
    }
    return DecodeHandoffReply(reply).value_or(HandoffStatus::kUncertain);
  } catch (...) {
    return attempted_write ? HandoffStatus::kUncertain : HandoffStatus::kUnavailable;
  }
}

struct WindowsActivationServer::Impl {
  enum class Phase { kConnect, kRead, kWrite, kClose };
  Identity identity{GetCurrentProcess()};
  Handle event{CreateEventW(nullptr, TRUE, FALSE, nullptr)}, pipe;
  Handler handler;
  const DWORD timeout;
  OVERLAPPED operation{};
  std::array<std::uint8_t, kMaxActivationBytes> request{};
  std::array<std::uint8_t, 8> reply{};
  std::uint8_t closing = 0;
  Phase phase = Phase::kConnect;
  DWORD error = ERROR_SUCCESS, bytes = 0;
  ULONGLONG deadline = 0;
  bool pending = false, cancelling = false, stopping = false;

  Impl(const std::wstring& name_space, Handler receive, DWORD client_timeout)
      : handler(std::move(receive)), timeout(client_timeout) {
    ValidateTimeout(timeout);
    if (!event.valid() || !handler) Unavailable();
    const auto name = identity.Name(name_space);
    // An explicit protected DACL admits this logon session only. The owner
    // SID is fixed too. Never use the default Everyone/anonymous pipe ACL.
    const auto descriptor_text = L"O:" + SidText(identity.user) + L"D:P(A;;0x00120083;;;" + SidText(identity.logon) + L")";
    PSECURITY_DESCRIPTOR descriptor = nullptr;
    if (!ConvertStringSecurityDescriptorToSecurityDescriptorW(descriptor_text.c_str(), SDDL_REVISION_1,
                                                               &descriptor, nullptr)) Unavailable();
    LocalMemory memory;
    memory.value = descriptor;
    SECURITY_ATTRIBUTES attributes{sizeof(SECURITY_ATTRIBUTES), descriptor, FALSE};
    pipe.Reset(CreateNamedPipeW(name.c_str(), PIPE_ACCESS_DUPLEX | FILE_FLAG_OVERLAPPED | FILE_FLAG_FIRST_PIPE_INSTANCE,
        PIPE_TYPE_MESSAGE | PIPE_READMODE_MESSAGE | PIPE_WAIT | PIPE_REJECT_REMOTE_CLIENTS,
        1, 8, static_cast<DWORD>(request.size()), timeout, &attributes));
    if (!pipe.valid()) Unavailable();
    Begin(Phase::kConnect);
  }
  ~Impl() {
    Stop();
    if (pending) CancelAndSettle(pipe.value, operation);
    Wipe(request.data(), request.size());
  }
  void Begin(Phase next) {
    phase = next;
    ResetEvent(event.value);
    operation = {};
    operation.hEvent = event.value;
    bytes = 0;
    BOOL ok = FALSE;
    switch (phase) {
      case Phase::kConnect: ok = ConnectNamedPipe(pipe.value, &operation); break;
      case Phase::kRead: ok = ReadFile(pipe.value, request.data(), static_cast<DWORD>(request.size()), &bytes, &operation); break;
      case Phase::kWrite: ok = WriteFile(pipe.value, reply.data(), static_cast<DWORD>(reply.size()), &bytes, &operation); break;
      case Phase::kClose: ok = ReadFile(pipe.value, &closing, 1, &bytes, &operation); break;
    }
    error = ok ? ERROR_SUCCESS : GetLastError();
    if (phase == Phase::kConnect && error == ERROR_PIPE_CONNECTED) error = ERROR_SUCCESS;
    pending = error == ERROR_IO_PENDING;
    if (!pending) SetEvent(event.value);
  }
  void Reconnect() {
    DisconnectNamedPipe(pipe.value);
    Wipe(request.data(), request.size());
    cancelling = false;
    deadline = 0;
    Begin(Phase::kConnect);
  }
  void Stop() {
    stopping = true;
    if (pending && !cancelling) { cancelling = true; CancelIoEx(pipe.value, &operation); }
    if (!pending) pipe.Reset();
  }
  void Poll() {
    // Bound work per pump so a flood cannot monopolize the Flutter thread.
    for (int transition = 0; transition != 8 && pipe.valid(); ++transition) {
      if (pending) {
        if (!cancelling && deadline && !Remaining(deadline)) {
          cancelling = true;
          CancelIoEx(pipe.value, &operation);
        }
        if (!GetOverlappedResult(pipe.value, &operation, &bytes, FALSE)) {
          error = GetLastError();
          if (error == ERROR_IO_INCOMPLETE) return;
        } else error = ERROR_SUCCESS;
        pending = false;
      }
      if (stopping) { pipe.Reset(); return; }
      if (cancelling || (deadline && !Remaining(deadline))) { Reconnect(); continue; }
      if (phase == Phase::kConnect) {
        if (error != ERROR_SUCCESS) {
          if (error == ERROR_NO_DATA || error == ERROR_PIPE_NOT_CONNECTED || error == ERROR_BROKEN_PIPE) Reconnect();
          else Stop();
          return;
        }
        if (!identity.Peer(pipe.value, true)) { Reconnect(); return; }
        deadline = GetTickCount64() + timeout;
        Begin(Phase::kRead);
      } else if (phase == Phase::kRead) {
        if (error != ERROR_SUCCESS || !bytes || bytes > request.size()) { Reconnect(); continue; }
        StoreBytes frame(request.begin(), request.begin() + bytes);
        auto activation = DecodeActivation(frame);
        Wipe(frame.data(), frame.size());
        auto result = ActivationResult::kRejected;
        if (activation) {
          try { result = handler(*activation); } catch (...) {
            // The callback may already have changed state. Withhold the reply
            // so the secondary reports uncertainty, never a retry-safe refusal.
            Wipe(activation->uri.data(), activation->uri.size());
            Reconnect();
            continue;
          }
          Wipe(activation->uri.data(), activation->uri.size());
        }
        Wipe(request.data(), request.size());
        reply = EncodeHandoffReply(result);
        Begin(Phase::kWrite);
      } else if (phase == Phase::kWrite && error == ERROR_SUCCESS && bytes == reply.size()) {
        // Wait for client close before disconnecting; otherwise an unread
        // buffered acknowledgement could be discarded. Never FlushFileBuffers.
        Begin(Phase::kClose);
      } else { Reconnect(); }
    }
  }
};

WindowsActivationServer::WindowsActivationServer(const std::wstring& name_space, Handler handler,
                                               std::uint32_t timeout_ms)
    : impl_(std::make_unique<Impl>(name_space, std::move(handler), timeout_ms)) {}
WindowsActivationServer::~WindowsActivationServer() = default;
void WindowsActivationServer::Poll() { impl_->Poll(); }
void WindowsActivationServer::Stop() { impl_->Stop(); }
void* WindowsActivationServer::WaitEvent() const { return impl_->event.value; }
std::uint32_t WindowsActivationServer::WaitMilliseconds() const {
  if (!impl_->pending) return 0;
  return impl_->deadline && !impl_->cancelling ? Remaining(impl_->deadline) : INFINITE;
}
bool WindowsActivationServer::running() const { return !impl_->stopping && impl_->pipe.valid(); }
}  // namespace desktop_services

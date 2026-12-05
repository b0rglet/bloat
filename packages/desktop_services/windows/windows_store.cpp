#ifndef NOMINMAX
#define NOMINMAX
#endif
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <wincrypt.h>
#include <aclapi.h>
#include <sddl.h>

#include "windows_store.h"
#include "desktop_codec.h"

#include <atomic>
#include <cstddef>
#include <utility>

namespace desktop_services {
namespace {
struct Handle {
  HANDLE value = INVALID_HANDLE_VALUE;
  Handle() = default;
  explicit Handle(HANDLE handle) : value(handle) {}
  ~Handle() { if (valid()) CloseHandle(value); }
  Handle(const Handle&) = delete;
  Handle& operator=(const Handle&) = delete;
  Handle(Handle&& other) noexcept : value(std::exchange(other.value, INVALID_HANDLE_VALUE)) {}
  Handle& operator=(Handle&& other) noexcept {
    if (valid()) CloseHandle(value);
    value = std::exchange(other.value, INVALID_HANDLE_VALUE);
    return *this;
  }
  bool valid() const { return value && value != INVALID_HANDLE_VALUE; }
};
struct LocalMemory {
  HLOCAL value = nullptr;
  LocalMemory() = default;
  ~LocalMemory() { if (value) LocalFree(value); }
  LocalMemory(const LocalMemory&) = delete;
  LocalMemory& operator=(const LocalMemory&) = delete;
};
[[noreturn]] void Unavailable() { throw StoreFailure(StoreError::kUnavailable); }

std::wstring LegacyPath(std::wstring path) {
  if (path.empty() || path.size() > 32700 ||
      path.find(L'\0') != std::wstring::npos)
    throw StoreFailure(StoreError::kInvalid);
  if (path.compare(0, 8, L"\\\\?\\UNC\\") == 0)
    path = L"\\\\" + path.substr(8);
  else if (path.compare(0, 4, L"\\\\?\\") == 0)
    path.erase(0, 4);
  const bool drive = path.size() > 3 &&
      ((path[0] >= L'A' && path[0] <= L'Z') ||
       (path[0] >= L'a' && path[0] <= L'z')) && path[1] == L':' &&
      (path[2] == L'\\' || path[2] == L'/');
  if (!drive) {
    if (path.compare(0, 2, L"\\\\") != 0)
      throw StoreFailure(StoreError::kInvalid);
    const auto server = path.find(L'\\', 2);
    const auto share = server == std::wstring::npos
        ? std::wstring::npos : path.find(L'\\', server + 1);
    if (server == std::wstring::npos || server <= 2 ||
        share == std::wstring::npos || share <= server + 1 ||
        share + 1 >= path.size() || path.substr(2, server - 2) == L".")
      throw StoreFailure(StoreError::kInvalid);
  }
  // Device namespaces, streams or malformed names must not become an absence
  // receipt. Ordinary absolute drive and UNC paths can be probed without
  // deciding whether an existing file would be eligible for import.
  if (path.back() == L'\\' || path.back() == L'/' ||
      path.find_first_of(L"<>\"|?*:", drive ? 2 : 0) != std::wstring::npos)
    throw StoreFailure(StoreError::kInvalid);
  for (const auto character : path)
    if (character < 32) throw StoreFailure(StoreError::kInvalid);
  // Keep the previous extended-length path support without imposing the
  // vault's drive eligibility on this read-only existence check.
  const DWORD size = GetFullPathNameW(path.c_str(), 0, nullptr, nullptr);
  if (size == 0 || size > 32700) Unavailable();
  std::vector<wchar_t> buffer(size);
  const DWORD written = GetFullPathNameW(path.c_str(), size, buffer.data(), nullptr);
  if (written == 0 || written >= size) Unavailable();
  const std::wstring resolved(buffer.data(), written);
  return drive ? L"\\\\?\\" + resolved : L"\\\\?\\UNC\\" + resolved.substr(2);
}

std::wstring LocalDirectory(std::wstring path) {
  if (path.size() > 32700 || path.find(L'\0') != std::wstring::npos) {
    throw StoreFailure(StoreError::kInvalid);
  }
  if (path.compare(0, 4, L"\\\\?\\") == 0) path.erase(0, 4);
  // Local, absolute drive paths only in this first implementation. Do not put
  // a DPAPI vault/owner lease on a network share or accept a device/ADS path.
  if (path.size() <= 3 || !((path[0] >= L'A' && path[0] <= L'Z') ||
      (path[0] >= L'a' && path[0] <= L'z')) || path[1] != L':' ||
      (path[2] != L'\\' && path[2] != L'/') || path.find(L':', 2) != std::wstring::npos) {
    throw StoreFailure(StoreError::kInvalid);
  }
  const DWORD size = GetFullPathNameW(path.c_str(), 0, nullptr, nullptr);
  if (size == 0 || size > 32700) Unavailable();
  std::vector<wchar_t> buffer(size);
  const DWORD written = GetFullPathNameW(path.c_str(), size, buffer.data(), nullptr);
  if (written == 0 || written >= size) Unavailable();
  std::wstring result(buffer.data(), written);
  while (result.size() > 3 && (result.back() == L'\\' || result.back() == L'/')) result.pop_back();
  if (result.size() <= 3) throw StoreFailure(StoreError::kInvalid);
  if (GetDriveTypeW(result.substr(0, 3).c_str()) != DRIVE_FIXED) Unavailable();
  return L"\\\\?\\" + result;
}

struct Security {
  StoreBytes user;
  StoreBytes system;
  LocalMemory directory_descriptor;
  LocalMemory file_descriptor;

  Security() {
    Handle token;
    if (!OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &token.value)) Unavailable();
    DWORD size = 0;
    GetTokenInformation(token.value, TokenUser, nullptr, 0, &size);
    if (GetLastError() != ERROR_INSUFFICIENT_BUFFER || size == 0) Unavailable();
    StoreBytes info(size);
    if (!GetTokenInformation(token.value, TokenUser, info.data(), size, &size)) Unavailable();
    auto sid = reinterpret_cast<TOKEN_USER*>(info.data())->User.Sid;
    user.resize(GetLengthSid(sid));
    if (!CopySid(static_cast<DWORD>(user.size()), user.data(), sid)) Unavailable();
    system.resize(SECURITY_MAX_SID_SIZE);
    size = static_cast<DWORD>(system.size());
    if (!CreateWellKnownSid(WinLocalSystemSid, nullptr, system.data(), &size)) Unavailable();
    system.resize(size);
    LPWSTR text = nullptr;
    if (!ConvertSidToStringSidW(user.data(), &text)) Unavailable();
    LocalMemory sid_text;
    sid_text.value = text;
    const std::wstring owner(text);
    MakeDescriptor(L"O:" + owner + L"D:P(A;OICI;FA;;;" + owner + L")(A;OICI;FA;;;SY)", directory_descriptor);
    MakeDescriptor(L"O:" + owner + L"D:P(A;;FA;;;" + owner + L")(A;;FA;;;SY)", file_descriptor);
  }
  static void MakeDescriptor(const std::wstring& text, LocalMemory& result) {
    PSECURITY_DESCRIPTOR descriptor = nullptr;
    if (!ConvertStringSecurityDescriptorToSecurityDescriptorW(text.c_str(), SDDL_REVISION_1,
                                                               &descriptor, nullptr)) Unavailable();
    result.value = descriptor;
  }
  SECURITY_ATTRIBUTES Attributes(bool directory) const {
    return {sizeof(SECURITY_ATTRIBUTES), directory ? directory_descriptor.value : file_descriptor.value, FALSE};
  }
  void Check(HANDLE handle, bool directory) const {
    BY_HANDLE_FILE_INFORMATION info{};
    if (GetFileType(handle) != FILE_TYPE_DISK || !GetFileInformationByHandle(handle, &info) ||
        (info.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) ||
        ((info.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0) != directory ||
        (!directory && info.nNumberOfLinks != 1)) Unavailable();
    PSID owner = nullptr;
    PACL dacl = nullptr;
    PSECURITY_DESCRIPTOR descriptor = nullptr;
    if (GetSecurityInfo(handle, SE_FILE_OBJECT, OWNER_SECURITY_INFORMATION | DACL_SECURITY_INFORMATION,
                        &owner, nullptr, &dacl, nullptr, &descriptor) != ERROR_SUCCESS) Unavailable();
    LocalMemory memory;
    memory.value = descriptor;
    SECURITY_DESCRIPTOR_CONTROL control{};
    DWORD revision = 0;
    if (!owner || !IsValidSid(owner) || !EqualSid(owner, const_cast<std::uint8_t*>(user.data())) ||
        !dacl || !IsValidAcl(dacl) || dacl->AceCount != 2 ||
        !GetSecurityDescriptorControl(descriptor, &control, &revision) || !(control & SE_DACL_PROTECTED)) Unavailable();
    bool has_user = false, has_system = false;
    for (DWORD i = 0; i != dacl->AceCount; ++i) {
      void* raw = nullptr;
      if (!GetAce(dacl, i, &raw)) Unavailable();
      const auto* header = static_cast<ACE_HEADER*>(raw);
      const auto flags = directory ? OBJECT_INHERIT_ACE | CONTAINER_INHERIT_ACE : 0;
      constexpr auto sid_offset = offsetof(ACCESS_ALLOWED_ACE, SidStart);
      if (header->AceType != ACCESS_ALLOWED_ACE_TYPE || header->AceFlags != flags ||
          header->AceSize < sid_offset + GetSidLengthRequired(0)) Unavailable();
      const auto* ace = static_cast<ACCESS_ALLOWED_ACE*>(raw);
      auto trustee = const_cast<DWORD*>(&ace->SidStart);
      const auto* sid = reinterpret_cast<const SID*>(trustee);
      if (header->AceSize < sid_offset + GetSidLengthRequired(sid->SubAuthorityCount) ||
          !IsValidSid(trustee) || ace->Mask != FILE_ALL_ACCESS) Unavailable();
      if (EqualSid(trustee, const_cast<std::uint8_t*>(user.data()))) has_user = true;
      else if (EqualSid(trustee, const_cast<std::uint8_t*>(system.data()))) has_system = true;
      else Unavailable();
    }
    if (!has_user || !has_system) Unavailable();
  }
};

struct Owner {
  Handle handle;
  std::atomic_bool transaction{false};
};
struct Transaction final : StoreLease {
  std::shared_ptr<Owner> owner;
  Handle handle;
  Transaction(std::shared_ptr<Owner> state, Handle file)
      : owner(std::move(state)), handle(std::move(file)) {}
  ~Transaction() override {
    handle = Handle();  // Unlock before admitting the next local transaction.
    owner->transaction.store(false);
  }
};
}  // namespace

struct WindowsStoreBackend::Impl {
  std::wstring directory;
  Security security;
  Handle directory_handle;
  const std::shared_ptr<Owner> owner = std::make_shared<Owner>();

  explicit Impl(std::wstring path) : directory(LocalDirectory(std::move(path))) {
    auto attributes = security.Attributes(true);
    if (!CreateDirectoryW(directory.c_str(), &attributes) && GetLastError() != ERROR_ALREADY_EXISTS) Unavailable();
    // Deny directory rename/deletion for the lifetime of this backend.
    directory_handle = Handle(CreateFileW(directory.c_str(), FILE_READ_ATTRIBUTES | READ_CONTROL,
        FILE_SHARE_READ | FILE_SHARE_WRITE, nullptr, OPEN_EXISTING,
        FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT, nullptr));
    if (!directory_handle.valid()) Unavailable();
    security.Check(directory_handle.value, true);
    // Resolve parent aliases as well as the caller's drive mapping. Revalidate
    // the actual location before opening any lease or protected record.
    const DWORD size = GetFinalPathNameByHandleW(directory_handle.value, nullptr, 0, VOLUME_NAME_DOS);
    if (size == 0 || size > 32700) Unavailable();
    std::vector<wchar_t> final_path(size);
    const DWORD written = GetFinalPathNameByHandleW(directory_handle.value, final_path.data(), size, VOLUME_NAME_DOS);
    if (written == 0 || written >= size) Unavailable();
    directory = LocalDirectory(std::wstring(final_path.data(), written));
  }
  std::wstring Path(const wchar_t* leaf) const { return directory + L"\\" + leaf; }
  Handle Open(const wchar_t* leaf, DWORD access, DWORD share, DWORD disposition, bool missing = false) {
    auto attributes = security.Attributes(false);
    Handle result(CreateFileW(Path(leaf).c_str(), access | READ_CONTROL, share, &attributes,
        disposition, FILE_ATTRIBUTE_NORMAL | FILE_FLAG_OPEN_REPARSE_POINT, nullptr));
    if (!result.valid()) {
      const DWORD error = GetLastError();
      if (missing && error == ERROR_FILE_NOT_FOUND) return result;
      if (disposition == OPEN_ALWAYS && error == ERROR_SHARING_VIOLATION) throw StoreFailure(StoreError::kBusy);
      Unavailable();
    }
    security.Check(result.value, false);
    return result;
  }
  void RequireTransaction() const {
    if (!owner->handle.valid() || !owner->transaction.load()) throw StoreFailure(StoreError::kNotOwner);
  }
  void RemovePending() {
    auto pending = Open(L"vault.v1.pending", DELETE | FILE_READ_ATTRIBUTES, 0, OPEN_EXISTING, true);
    if (!pending.valid()) return;
    FILE_DISPOSITION_INFO info{TRUE};
    if (!SetFileInformationByHandle(pending.value, FileDispositionInfo, &info, sizeof(info))) Unavailable();
  }
};

WindowsStoreBackend::WindowsStoreBackend(std::wstring directory) : impl_(std::make_unique<Impl>(std::move(directory))) {}
WindowsStoreBackend::~WindowsStoreBackend() = default;

void WindowsStoreBackend::ClaimPrimaryInstance() {
  if (impl_->owner->handle.valid()) return;
  impl_->owner->handle = impl_->Open(L"instance.lock", GENERIC_READ | GENERIC_WRITE, 0, OPEN_ALWAYS);
}

std::unique_ptr<StoreLease> WindowsStoreBackend::HoldApplicationFiles() {
  struct FileLease final : StoreLease {
    Handle handle;
    explicit FileLease(Handle value) : handle(std::move(value)) {}
  };
  return std::make_unique<FileLease>(impl_->Open(
      L"application.lock", GENERIC_READ, FILE_SHARE_READ, OPEN_ALWAYS));
}

std::unique_ptr<StoreLease> WindowsStoreBackend::Acquire() {
  if (!impl_->owner->handle.valid()) throw StoreFailure(StoreError::kNotOwner);
  if (impl_->owner->transaction.exchange(true)) throw StoreFailure(StoreError::kBusy);
  try {
    auto handle = impl_->Open(L"vault.lock", GENERIC_READ | GENERIC_WRITE, 0, OPEN_ALWAYS);
    return std::make_unique<Transaction>(impl_->owner, std::move(handle));
  } catch (...) {
    impl_->owner->transaction.store(false);
    throw;
  }
}

std::optional<StoreBytes> WindowsStoreBackend::Read() {
  impl_->RequireTransaction();
  auto file = impl_->Open(L"vault.v1", GENERIC_READ, FILE_SHARE_READ, OPEN_EXISTING, true);
  if (!file.valid()) return std::nullopt;
  LARGE_INTEGER size{};
  if (!GetFileSizeEx(file.value, &size)) Unavailable();
  if (size.QuadPart <= 0 || size.QuadPart > static_cast<LONGLONG>(ProtectedStore::kMaxCiphertext)) {
    throw StoreFailure(StoreError::kCorrupt);
  }
  StoreBytes result(static_cast<std::size_t>(size.QuadPart));
  DWORD read = 0;
  if (!ReadFile(file.value, result.data(), static_cast<DWORD>(result.size()), &read, nullptr) ||
      read != result.size()) Unavailable();
  return result;
}

namespace {
StoreBytes Dpapi(const StoreBytes& bytes, bool encrypt) {
  const auto limit = encrypt ? ProtectedStore::kMaxPlaintext : ProtectedStore::kMaxCiphertext;
  if (bytes.empty() || bytes.size() > limit) throw StoreFailure(StoreError::kLimit);
  DATA_BLOB input{static_cast<DWORD>(bytes.size()), const_cast<BYTE*>(bytes.data())};
  DATA_BLOB output{};
  // Current-user scope only. No machine scope, interactive prompts or fallback.
  const BOOL ok = encrypt
      ? CryptProtectData(&input, nullptr, nullptr, nullptr, nullptr, CRYPTPROTECT_UI_FORBIDDEN, &output)
      : CryptUnprotectData(&input, nullptr, nullptr, nullptr, nullptr, CRYPTPROTECT_UI_FORBIDDEN, &output);
  if (!ok) Unavailable();
  struct ProtectedResult {
    DATA_BLOB value;
    ~ProtectedResult() { if (value.pbData) { SecureZeroMemory(value.pbData, value.cbData); LocalFree(value.pbData); } }
  } memory{output};
  const auto output_limit = encrypt ? ProtectedStore::kMaxCiphertext : ProtectedStore::kMaxPlaintext;
  if (!output.pbData || output.cbData == 0 || output.cbData > output_limit) Unavailable();
  return StoreBytes(output.pbData, output.pbData + output.cbData);
}
}  // namespace

StoreBytes WindowsStoreBackend::Protect(const StoreBytes& plaintext) {
  impl_->RequireTransaction();
  return Dpapi(plaintext, true);
}
StoreBytes WindowsStoreBackend::Unprotect(const StoreBytes& ciphertext) {
  impl_->RequireTransaction();
  return Dpapi(ciphertext, false);
}

void WindowsStoreBackend::Publish(const StoreBytes& ciphertext) {
  impl_->RequireTransaction();
  if (ciphertext.empty() || ciphertext.size() > ProtectedStore::kMaxCiphertext) throw StoreFailure(StoreError::kLimit);
  // Only this transaction's protected staging file may be discarded. Never
  // promote it on startup or remove the committed vault on a read failure.
  impl_->RemovePending();
  try {
    {
      auto temporary = impl_->Open(L"vault.v1.pending", GENERIC_WRITE, 0, CREATE_NEW);
      DWORD written = 0;
      if (!WriteFile(temporary.value, ciphertext.data(), static_cast<DWORD>(ciphertext.size()), &written, nullptr) ||
          written != ciphertext.size() || !FlushFileBuffers(temporary.value)) Unavailable();
    }
    if (!MoveFileExW(impl_->Path(L"vault.v1.pending").c_str(), impl_->Path(L"vault.v1").c_str(),
                     MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH)) Unavailable();
  } catch (...) {
    try { impl_->RemovePending(); } catch (const StoreFailure&) { /* Keep only protected staging bytes. */ }
    throw;
  }
}

std::wstring WindowsStoreBackend::PrivateDirectory(const std::wstring& leaf) {
  if (leaf.empty() || leaf.size() > 128 || leaf.find_first_not_of(L"abcdefghijklmnopqrstuvwxyz0123456789-.") != std::wstring::npos || leaf == L"." || leaf == L"..") throw StoreFailure(StoreError::kInvalid);
  if (!impl_->owner->handle.valid()) throw StoreFailure(StoreError::kNotOwner);
  Impl child(impl_->directory + L"\\" + leaf);
  return child.directory;
}

void WindowsStoreBackend::MigrateLegacy(const std::wstring& path) {
  if (!impl_->owner->handle.valid()) throw StoreFailure(StoreError::kNotOwner);
  ProtectedStore store(*this);
  constexpr auto key = "desktop_services.legacy-dpapi.v1";
  const auto receipt = store.Get(key);
  // With a receipt committed, a legacy file found again was written after
  // migration, by an older build. It is never imported, so credentials removed
  // here stay removed, and it is left for that build. As on Linux, it never
  // stops startup; only an interrupted cleanup of the imported file, which
  // matches the receipt, is finished.
  const auto leave = [&](auto failure) {
    if (!receipt) failure();
  };
  const auto source = LegacyPath(path);
  // Roaming AppData may be redirected even on a fresh install. Its absence
  // needs no local/fixed-drive eligibility; importing an existing file does.
  const auto unavailable = [] { Unavailable(); };
  if (GetFileAttributesW(source.c_str()) == INVALID_FILE_ATTRIBUTES) {
    const auto error = GetLastError();
    if (error != ERROR_FILE_NOT_FOUND && error != ERROR_PATH_NOT_FOUND) {
      leave(unavailable);
      return;
    }
    if (!receipt) store.Import({}, key, "absent");
    return;
  }
  Handle file(CreateFileW(LocalDirectory(source).c_str(), GENERIC_READ | DELETE | READ_CONTROL, 0, nullptr, OPEN_EXISTING, FILE_FLAG_OPEN_REPARSE_POINT, nullptr));
  if (!file.valid()) {
    const auto error = GetLastError();
    if (error != ERROR_FILE_NOT_FOUND && error != ERROR_PATH_NOT_FOUND) {
      leave(unavailable);
      return;
    }
    if (!receipt) store.Import({}, key, "absent");
    return;
  }
  BY_HANDLE_FILE_INFORMATION info{};
  if (GetFileType(file.value) != FILE_TYPE_DISK || !GetFileInformationByHandle(file.value, &info) ||
      (info.dwFileAttributes & (FILE_ATTRIBUTE_REPARSE_POINT | FILE_ATTRIBUTE_DIRECTORY)) || info.nNumberOfLinks != 1) {
    leave(unavailable);
    return;
  }
  PSID owner = nullptr; PSECURITY_DESCRIPTOR descriptor = nullptr;
  if (GetSecurityInfo(file.value, SE_FILE_OBJECT, OWNER_SECURITY_INFORMATION, &owner, nullptr, nullptr, nullptr, &descriptor) != ERROR_SUCCESS) {
    leave(unavailable);
    return;
  }
  LocalMemory memory; memory.value = descriptor;
  if (!owner || !EqualSid(owner, impl_->security.user.data())) {
    leave(unavailable);
    return;
  }
  LARGE_INTEGER size{};
  if (!GetFileSizeEx(file.value, &size) || size.QuadPart <= 0 || size.QuadPart > static_cast<LONGLONG>(ProtectedStore::kMaxCiphertext)) {
    leave([] { throw StoreFailure(StoreError::kCorrupt); });
    return;
  }
  StoreBytes bytes(static_cast<std::size_t>(size.QuadPart)); DWORD read = 0;
  if (!ReadFile(file.value, bytes.data(), static_cast<DWORD>(bytes.size()), &read, nullptr) || read != bytes.size()) {
    leave(unavailable);
    return;
  }
  BYTE digest[32]; DWORD digest_size = sizeof(digest);
  if (!CryptHashCertificate2(L"SHA256", 0, nullptr, bytes.data(), static_cast<DWORD>(bytes.size()), digest, &digest_size)) {
    leave(unavailable);
    return;
  }
  std::string hash;
  for (auto byte : digest) { hash += "0123456789abcdef"[byte >> 4]; hash += "0123456789abcdef"[byte & 15]; }
  if (receipt && *receipt != hash) return;
  if (!receipt) {
    auto plain = Dpapi(bytes, false);
    struct PlainGuard { StoreBytes& bytes; ~PlainGuard() { Wipe(bytes.data(), bytes.size()); } } guard{plain};
    auto records = DecodeLegacyRecords(plain);
    struct RecordGuard { std::map<std::string, std::string>& records; ~RecordGuard() { for (auto& e : records) Wipe(e.second.data(), e.second.size()); } } records_guard{records};
    store.Import(records, key, hash);
    if (store.Get(key) != hash) Unavailable();
  }
  // The exclusive original handle prevents replacing the legacy file between
  // hashing and removal. A crash retries cleanup using the committed receipt.
  FILE_DISPOSITION_INFO remove{TRUE};
  if (!SetFileInformationByHandle(file.value, FileDispositionInfo, &remove, sizeof(remove))) Unavailable();
}
}  // namespace desktop_services

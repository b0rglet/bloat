#define NOMINMAX
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <sddl.h>
#include <aclapi.h>

#include "../windows_store.h"

#include <filesystem>
#include <fstream>
#include <functional>
#include <iostream>
#include <iterator>
#include <stdexcept>

using namespace desktop_services;
namespace {
void Check(bool value, const char* message) {
  if (!value) { std::cerr << message << '\n'; throw std::runtime_error("Fixture assertion failed."); }
}
struct FileHandle {
  HANDLE value = INVALID_HANDLE_VALUE;
  ~FileHandle() { Reset(); }
  void Reset(HANDLE handle = INVALID_HANDLE_VALUE) {
    if (value != INVALID_HANDLE_VALUE) CloseHandle(value);
    value = handle;
  }
};
struct Descriptor {
  PSECURITY_DESCRIPTOR value = nullptr;
  ~Descriptor() { if (value) LocalFree(value); }
};
void Fails(const std::function<void()>& action, StoreError expected) {
  try { action(); }
  catch (const StoreFailure& error) { Check(error.code() == expected, "unexpected native storage error"); return; }
  Check(false, "native operation unexpectedly succeeded");
}
StoreBytes Bytes(const std::filesystem::path& path) {
  std::ifstream input(path, std::ios::binary);
  Check(input.good(), "fixture read failed");
  return StoreBytes(std::istreambuf_iterator<char>(input), {});
}
void Write(const std::filesystem::path& path, const StoreBytes& bytes) {
  std::ofstream output(path, std::ios::binary | std::ios::trunc);
  output.write(reinterpret_cast<const char*>(bytes.data()), static_cast<std::streamsize>(bytes.size()));
  output.close();
  Check(!output.fail(), "fixture write failed");
}
}  // namespace

int main() {
  // Disposable synthetic credentials only. No application path, vault or OS
  // credential item is inspected, and nothing is printed from protected data.
  wchar_t temporary[32768];
  const auto count = GetTempPathW(32768, temporary);
  Check(count > 0 && count < 32768, "temporary directory unavailable");
  const auto root = std::filesystem::path(temporary) /
      (L"desktop-services-test-" + std::to_wstring(GetCurrentProcessId()) + L"-" +
       std::to_wstring(GetTickCount64()) + L"-\u00e9-\u68c0\u9a8c");
  Check(!std::filesystem::exists(root), "fixture already exists");
  try {
    {
      WindowsStoreBackend backend(root.wstring());
      ProtectedStore store(backend);
      Fails([&] { store.Get("account"); }, StoreError::kNotOwner);
      backend.ClaimPrimaryInstance();
      Check(!store.Get("account"), "fresh vault is not empty");
      store.Put("account", "synthetic-native-session");
      store.Put("archive", "synthetic-native-key");
      Check(store.Get("account") == "synthetic-native-session", "DPAPI round trip failed");
      WindowsStoreBackend secondary(root.wstring());
      auto files = backend.HoldApplicationFiles();
      auto other_files = secondary.HoldApplicationFiles();
      FileHandle installer;
      const auto application_lock = root / L"application.lock";
      installer.Reset(CreateFileW(application_lock.c_str(), GENERIC_READ, 0,
                                  nullptr, OPEN_EXISTING, 0, nullptr));
      Check(installer.value == INVALID_HANDLE_VALUE &&
                GetLastError() == ERROR_SHARING_VIOLATION,
            "installer acquired running application files");
      files.reset();
      other_files.reset();
      installer.Reset(CreateFileW(application_lock.c_str(), GENERIC_READ, 0,
                                  nullptr, OPEN_EXISTING, 0, nullptr));
      Check(installer.value != INVALID_HANDLE_VALUE,
            "installer lease unavailable after app exit");
      Fails([&] { backend.HoldApplicationFiles(); }, StoreError::kBusy);
      installer.Reset();
      files = backend.HoldApplicationFiles();
      Fails([&] { secondary.ClaimPrimaryInstance(); }, StoreError::kBusy);
      Fails([&] { ProtectedStore(secondary).Get("account"); }, StoreError::kNotOwner);
      auto transaction = backend.Acquire();
      Fails([&] { store.Erase("account"); }, StoreError::kBusy);
      transaction.reset();

      const auto file = root / L"vault.v1";
      const auto committed = Bytes(file);
      const std::string raw(committed.begin(), committed.end());
      Check(raw.find("synthetic-native") == std::string::npos, "plaintext on disk");
      // Holding a read handle permits load but prevents replacement. The
      // failed transaction must leave the committed map intact and settle once.
      FileHandle reader;
      reader.Reset(CreateFileW(file.c_str(), GENERIC_READ, FILE_SHARE_READ, nullptr,
                              OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, nullptr));
      Check(reader.value != INVALID_HANDLE_VALUE, "fixture lock failed");
      Fails([&] { store.Put("account", "synthetic-replacement"); }, StoreError::kUnavailable);
      reader.Reset();
      Check(Bytes(file) == committed && !std::filesystem::exists(root / L"vault.v1.pending"), "failed replacement changed storage");
      reader.Reset(CreateFileW(file.c_str(), GENERIC_READ, 0, nullptr, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, nullptr));
      Check(reader.value != INVALID_HANDLE_VALUE, "fixture exclusive lock failed");
      Fails([&] { store.Get("account"); }, StoreError::kUnavailable);
      reader.Reset();
      Check(Bytes(file) == committed, "unreadable vault was changed");

      Write(file, {1, 2, 3, 4});
      Fails([&] { store.Get("account"); }, StoreError::kUnavailable);
      Fails([&] { store.Put("account", "synthetic-new"); }, StoreError::kUnavailable);
      Check(Bytes(file) == StoreBytes({1, 2, 3, 4}), "failed decryption removed data");
      Write(file, committed);
      store.Erase("account");
      Check(!store.Get("account") && store.Get("archive"), "native erase damaged unrelated key");
      const auto legacy = root / L"legacy.dat";
      Write(legacy, {1, 2, 3, 4});
      Fails([&] { backend.MigrateLegacy(legacy.wstring()); }, StoreError::kUnavailable);
      Check(Bytes(legacy) == StoreBytes({1, 2, 3, 4}) && store.Get("archive"), "corrupt legacy migration changed data");
      StoreBytes legacy_bytes;
      {
        const auto lease = backend.Acquire();
        const std::string json = "{\"legacy.account\":\"synthetic-legacy-token\"}";
        legacy_bytes = backend.Protect(StoreBytes(json.begin(), json.end()));
      }
      Write(legacy, legacy_bytes);
      backend.MigrateLegacy(legacy.wstring());
      Check(store.Get("legacy.account") == "synthetic-legacy-token" && !std::filesystem::exists(legacy), "DPAPI migration failed");
      store.Erase("legacy.account");
      // Simulate interruption after commit, before deleting the original file.
      Write(legacy, legacy_bytes);
      backend.MigrateLegacy(legacy.wstring());
      Check(!store.Get("legacy.account") && !std::filesystem::exists(legacy), "migration cleanup resurrected credentials");
      Write(legacy, {1, 2, 3, 4});
      Fails([&] { backend.MigrateLegacy(legacy.wstring()); }, StoreError::kCorrupt);
      Check(Bytes(legacy) == StoreBytes({1, 2, 3, 4}), "changed legacy file was removed");
      std::filesystem::remove(legacy);
      store.Clear();
      Check(std::filesystem::exists(file) && !store.Get("archive"), "native clear did not commit empty vault");
    }
    // Closing the owner releases its lifetime lease and a new backend can
    // reopen the complete empty vault. No automatic recovery promotes staging.
    {
      WindowsStoreBackend reopened(root.wstring());
      reopened.ClaimPrimaryInstance();
      ProtectedStore store(reopened);
      Check(!store.Get("account") && !store.Get("archive"), "credentials resurrected on reopen");
      store.Put("key", "synthetic");
      Descriptor descriptor;
      Check(ConvertStringSecurityDescriptorToSecurityDescriptorW(L"D:P(A;;FA;;;WD)", SDDL_REVISION_1,
                                                                 &descriptor.value, nullptr), "fixture descriptor failed");
      PACL acl = nullptr;
      BOOL present = FALSE, defaulted = FALSE;
      Check(GetSecurityDescriptorDacl(descriptor.value, &present, &acl, &defaulted), "fixture DACL failed");
      const auto file = (root / L"vault.v1").wstring();
      Check(SetNamedSecurityInfoW(const_cast<wchar_t*>(file.c_str()), SE_FILE_OBJECT,
                                  DACL_SECURITY_INFORMATION | PROTECTED_DACL_SECURITY_INFORMATION,
                                  nullptr, nullptr, acl, nullptr) == ERROR_SUCCESS, "fixture ACL update failed");
      Fails([&] { store.Get("key"); }, StoreError::kUnavailable);
    }
    std::filesystem::remove_all(root);
  } catch (...) {
    std::error_code ignored;
    std::filesystem::remove_all(root, ignored);
    std::cerr << "Native protected storage fixture failed.\n";
    return 1;
  }
  std::cout << "Win32 DPAPI, private ACLs, exclusive ownership and replacement tests passed.\n";
}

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
void LegacyAbsence(const std::filesystem::path& root) {
  const auto directory = root / L"absence-vault";
  WindowsStoreBackend backend(directory.wstring());
  backend.ClaimPrimaryInstance();
  ProtectedStore store(backend);
  constexpr auto receipt = "desktop_services.legacy-dpapi.v1";
  store.Put("untouched", "synthetic-existing-record");
  const auto vault = directory / L"vault.v1";
  const auto committed = Bytes(vault);
  const auto missing = root / L"missing-legacy.dat";
  const auto unchanged = [&] {
    Check(!store.Get(receipt) && Bytes(vault) == committed,
          "failed legacy lookup recorded absence or changed the vault");
  };
  const std::vector<std::wstring> invalid{
      L"", L"relative.dat", L"C:relative.dat", L"\\\\.\\NUL",
      L"\\\\server", L"\\\\server\\share", L"\\\\?\\GLOBALROOT\\Device\\legacy.dat",
      missing.wstring() + L":stream", (root / L"*.dat").wstring(),
      missing.wstring() + std::wstring(1, L'\0') + L"suffix"};
  for (const auto& path : invalid) {
    Fails([&] { backend.MigrateLegacy(path); }, StoreError::kInvalid);
    unchanged();
  }
  // Read/lookup failures are not proof of absence, and preserve both stores.
  const auto legacy = root / L"unreadable-legacy.dat";
  const StoreBytes original{1, 2, 3, 4};
  Write(legacy, original);
  {
    FileHandle locked;
    locked.Reset(CreateFileW(legacy.c_str(), GENERIC_READ, 0, nullptr,
                             OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, nullptr));
    Check(locked.value != INVALID_HANDLE_VALUE, "legacy fixture lock failed");
    Fails([&] { backend.MigrateLegacy(legacy.wstring()); }, StoreError::kUnavailable);
    unchanged();
  }
  Check(Bytes(legacy) == original, "locked legacy file was changed");
  {
    Descriptor before, denied;
    PACL old_acl = nullptr;
    Check(GetNamedSecurityInfoW(const_cast<wchar_t*>(legacy.c_str()),
          SE_FILE_OBJECT, DACL_SECURITY_INFORMATION, nullptr, nullptr, &old_acl,
          nullptr, &before.value) == ERROR_SUCCESS, "legacy fixture DACL read failed");
    SECURITY_DESCRIPTOR_CONTROL control{};
    DWORD revision = 0;
    Check(GetSecurityDescriptorControl(before.value, &control, &revision),
          "legacy fixture DACL control failed");
    struct RestoreAcl {
      const std::filesystem::path& path;
      PACL acl;
      SECURITY_INFORMATION protection;
      ~RestoreAcl() {
        SetNamedSecurityInfoW(const_cast<wchar_t*>(path.c_str()), SE_FILE_OBJECT,
            DACL_SECURITY_INFORMATION | protection, nullptr, nullptr, acl, nullptr);
      }
    } restore{legacy, old_acl, control & SE_DACL_PROTECTED
                  ? PROTECTED_DACL_SECURITY_INFORMATION : UNPROTECTED_DACL_SECURITY_INFORMATION};
    Check(ConvertStringSecurityDescriptorToSecurityDescriptorW(
              L"D:P(D;;FR;;;WD)(A;;FA;;;WD)", SDDL_REVISION_1,
              &denied.value, nullptr), "legacy fixture deny descriptor failed");
    PACL denied_acl = nullptr;
    BOOL present = FALSE, defaulted = FALSE;
    Check(GetSecurityDescriptorDacl(denied.value, &present, &denied_acl, &defaulted),
          "legacy fixture deny DACL failed");
    Check(SetNamedSecurityInfoW(const_cast<wchar_t*>(legacy.c_str()), SE_FILE_OBJECT,
              DACL_SECURITY_INFORMATION | PROTECTED_DACL_SECURITY_INFORMATION,
              nullptr, nullptr, denied_acl, nullptr) == ERROR_SUCCESS,
          "legacy fixture access denial failed");
    Fails([&] { backend.MigrateLegacy(legacy.wstring()); }, StoreError::kUnavailable);
    unchanged();
  }
  Check(Bytes(legacy) == original, "denied legacy file was changed");
  std::filesystem::remove(legacy);

  backend.MigrateLegacy(missing.wstring());
  Check(store.Get(receipt) == "absent" &&
            store.Get("untouched") == "synthetic-existing-record",
        "missing legacy file did not record absence safely");
  store.Erase(receipt);
  backend.MigrateLegacy((root / L"missing-directory" / L"legacy.dat").wstring());
  Check(store.Get(receipt) == "absent", "missing legacy directory was not absent");
  store.Erase(receipt);
  backend.MigrateLegacy(L"\\\\?\\" + missing.wstring());
  Check(store.Get(receipt) == "absent", "extended drive path lost absence handling");

  // No drive mappings or network shares are created. An unused drive whose
  // Win32 lookup reports absence directly exercises the pre-eligibility path.
  const DWORD drives = GetLogicalDrives();
  Check(drives != 0, "legacy fixture drive enumeration failed");
  bool checked_nonfixed_absence = false;
  for (int i = 25; i >= 0; --i) {
    if (drives & (1UL << i)) continue;
    const std::wstring drive{static_cast<wchar_t>(L'A' + i), L':', L'\\'};
    const auto candidate = drive + L"bloat-legacy-fixture\\missing.dat";
    if (GetFileAttributesW(candidate.c_str()) != INVALID_FILE_ATTRIBUTES) continue;
    const auto error = GetLastError();
    if (error != ERROR_FILE_NOT_FOUND && error != ERROR_PATH_NOT_FOUND) continue;
    Check(GetDriveTypeW(drive.c_str()) != DRIVE_FIXED,
          "unused drive unexpectedly supports the local-store policy");
    store.Erase(receipt);
    backend.MigrateLegacy(candidate);
    Check(store.Get(receipt) == "absent", "missing non-fixed legacy path blocked startup");
    checked_nonfixed_absence = true;
    break;
  }
  if (!checked_nonfixed_absence)
    std::cout << "No unused drive reported a missing path; non-fixed absence case skipped.\n";

  // An absent receipt must still prevent later credential resurrection.
  StoreBytes encrypted;
  {
    const auto lease = backend.Acquire();
    const std::string json = "{\"legacy.account\":\"synthetic-reappeared-token\"}";
    encrypted = backend.Protect(StoreBytes(json.begin(), json.end()));
  }
  Write(missing, encrypted);
  // Left in place without stopping startup, as on Linux.
  backend.MigrateLegacy(missing.wstring());
  Check(Bytes(missing) == encrypted && store.Get(receipt) == "absent" &&
            !store.Get("legacy.account"), "absent receipt permitted credential resurrection");
  // The optional lookup does not relax the actual vault's storage policy.
  Fails([&] { WindowsStoreBackend rejected(L"\\\\server\\share\\vault"); },
        StoreError::kInvalid);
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
      LegacyAbsence(root);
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
      // A legacy file written again after migration neither stops startup
      // nor is removed or imported.
      backend.MigrateLegacy(legacy.wstring());
      Check(Bytes(legacy) == StoreBytes({1, 2, 3, 4}) && !store.Get("legacy.account"),
            "changed legacy file was removed or imported");
      std::filesystem::remove(legacy);
      store.Erase("archive");
      Check(std::filesystem::exists(file) && !store.Get("account") && !store.Get("archive"),
            "native erase did not retain the vault without its credentials");
    }
    // Closing the owner releases its lifetime lease and a new backend can
    // reopen the vault with migration receipts retained and credentials removed.
    // No automatic recovery promotes staging.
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

#define WIN32_LEAN_AND_MEAN
#include <windows.h>

#include "windows_files.h"
#include "windows_file_selection.h"
#include "windows_data_transfer.h"
#include "windows_shell.h"
#include <aclapi.h>
#include <array>
#include <atomic>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <iterator>
#include <ole2.h>
#include <sddl.h>
#include <shlobj.h>
#include <thread>
#include <wincodec.h>
using namespace desktop_services;

namespace desktop_services {
struct WindowsFilesTestAccess {
  static bool Drop(WindowsFiles& files, IDataObject* object) {
    return files.AcceptDrop(object);
  }
  static bool Hold(WindowsFiles& files, std::function<FileResult()> operation,
                   WindowsFiles::Completion completion) {
    return files.StartInteractive(std::move(operation), std::move(completion));
  }
  static FileResult Save(
      const std::filesystem::path& path, const StoreBytes& bytes,
      const std::atomic_bool& alive,
      std::function<bool(void*, const StoreBytes&)> write = {},
      std::function<bool(void*)> flush = {},
      std::function<bool(void*, const std::wstring&)> replace = {},
      std::optional<bool> mark = std::nullopt,
      std::function<std::optional<std::uint32_t>(void*)> volume = {}) {
    return WindowsFiles::SaveToPath(
        path.wstring(), bytes, alive,
        {std::move(write), std::move(flush), std::move(replace), mark,
         std::move(volume)});
  }
};
}  // namespace desktop_services

namespace {
void Require(bool value, const char* message) {
  if (!value) {
    std::cerr << message << '\n';
    throw 1;
  }
}
struct FixtureHandle {
  HANDLE value = INVALID_HANDLE_VALUE;
  ~FixtureHandle() { if (value != INVALID_HANDLE_VALUE) CloseHandle(value); }
};
struct FixtureDescriptor {
  PSECURITY_DESCRIPTOR value = nullptr;
  ~FixtureDescriptor() { if (value) LocalFree(value); }
};
StoreBytes SavedBytes(const std::filesystem::path& path) {
  std::ifstream file(path, std::ios::binary);
  Require(file.good(), "export fixture read failed");
  return StoreBytes(std::istreambuf_iterator<char>(file), {});
}
void SavedBytes(const std::filesystem::path& path, const StoreBytes& bytes) {
  std::ofstream file(path, std::ios::binary | std::ios::trunc);
  file.write(reinterpret_cast<const char*>(bytes.data()), bytes.size());
  file.close();
  Require(!file.fail(), "export fixture write failed");
}
std::wstring DaclText(PSECURITY_DESCRIPTOR descriptor) {
  LPWSTR text = nullptr;
  Require(ConvertSecurityDescriptorToStringSecurityDescriptorW(
              descriptor, SDDL_REVISION_1, DACL_SECURITY_INFORMATION,
              &text, nullptr), "export fixture DACL format failed");
  const std::wstring result(text);
  LocalFree(text);
  return result;
}
std::wstring FileDacl(const std::filesystem::path& path) {
  FixtureDescriptor descriptor;
  Require(GetNamedSecurityInfoW(const_cast<wchar_t*>(path.c_str()),
                                SE_FILE_OBJECT, DACL_SECURITY_INFORMATION,
                                nullptr, nullptr, nullptr, nullptr,
                                &descriptor.value) == ERROR_SUCCESS,
          "export fixture DACL read failed");
  return DaclText(descriptor.value);
}
std::wstring FileDacl(HANDLE handle) {
  FixtureDescriptor descriptor;
  Require(GetSecurityInfo(handle, SE_FILE_OBJECT, DACL_SECURITY_INFORMATION,
                          nullptr, nullptr, nullptr, nullptr,
                          &descriptor.value) == ERROR_SUCCESS,
          "export fixture staging DACL read failed");
  return DaclText(descriptor.value);
}
void SetFileDacl(const std::filesystem::path& path, const std::wstring& text) {
  FixtureDescriptor descriptor;
  Require(ConvertStringSecurityDescriptorToSecurityDescriptorW(
              text.c_str(), SDDL_REVISION_1, &descriptor.value, nullptr),
          "export fixture DACL parse failed");
  PACL acl = nullptr;
  BOOL present = FALSE, defaulted = FALSE;
  Require(GetSecurityDescriptorDacl(descriptor.value, &present, &acl, &defaulted),
          "export fixture DACL decode failed");
  Require(SetNamedSecurityInfoW(const_cast<wchar_t*>(path.c_str()),
              SE_FILE_OBJECT, DACL_SECURITY_INFORMATION |
                  PROTECTED_DACL_SECURITY_INFORMATION,
              nullptr, nullptr, acl, nullptr) == ERROR_SUCCESS,
          "export fixture DACL update failed");
}
void Exports() {
  wchar_t temporary[32768];
  const auto count = GetTempPathW(32768, temporary);
  Require(count > 0 && count < 32768, "export fixture directory unavailable");
  const auto root = std::filesystem::path(temporary) /
      (L"bloat-export-test-" + std::to_wstring(GetCurrentProcessId()) + L"-" +
       std::to_wstring(GetTickCount64()));
  Require(std::filesystem::create_directory(root), "export fixture already exists");
  struct DirectoryCleanup {
    std::filesystem::path path;
    ~DirectoryCleanup() {
      std::error_code ignored;
      std::filesystem::remove_all(path, ignored);
    }
  } cleanup{root};
  const auto target = root / L"saved-\u00e9-\u68c0\u9a8c.txt";
  const auto fresh = root / L"new.txt";
  const StoreBytes original{1, 2, 3, 4, 5}, replacement{9, 8, 7};
  std::atomic_bool alive{true};
  auto no_staging = [&] {
    for (const auto& item : std::filesystem::directory_iterator(root))
      Require(item.path().filename().wstring().find(L".bloat-export-") != 0,
              "export left a staging file after completion");
  };
  auto success = [&](const FileResult& result) {
    Require(result.error.empty() && !result.cancelled, "export unexpectedly failed");
    no_staging();
  };
  success(WindowsFilesTestAccess::Save(target, original, alive));
  Require(SavedBytes(target) == original, "new export bytes differ");
  const SYSTEMTIME creation_date{2000, 1, 0, 1, 0, 0, 0, 0};
  FILETIME creation_time{};
  Require(SystemTimeToFileTime(&creation_date, &creation_time),
          "export fixture creation date conversion failed");
  {
    FixtureHandle file{CreateFileW(target.c_str(), FILE_WRITE_ATTRIBUTES,
        FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, nullptr,
        OPEN_EXISTING, 0, nullptr)};
    Require(file.value != INVALID_HANDLE_VALUE &&
                SetFileTime(file.value, &creation_time, nullptr, nullptr),
            "export fixture creation time setup failed");
  }
  const auto original_acl = FileDacl(target);
  success(WindowsFilesTestAccess::Save(target, replacement, alive));
  Require(SavedBytes(target) == replacement && FileDacl(target) == original_acl,
          "overwrite changed permissions or saved the wrong bytes");
  WIN32_FILE_ATTRIBUTE_DATA overwritten{};
  Require(GetFileAttributesExW(target.c_str(), GetFileExInfoStandard, &overwritten) &&
              CompareFileTime(&creation_time, &overwritten.ftCreationTime) == 0,
          "overwrite changed the creation time");
  SavedBytes(target, original);

  auto failed = [&](const FileResult& result) {
    Require(!result.error.empty() && !result.cancelled, "export failure was not reported");
    Require(SavedBytes(target) == original && FileDacl(target) == original_acl,
            "failed export damaged the original file");
    no_staging();
  };
  const auto partial_write = [](void* handle, const StoreBytes& bytes) {
    DWORD written = 0;
    Require(WriteFile(handle, bytes.data(), 1, &written, nullptr) && written == 1,
            "partial-write fixture failed");
    return false;
  };
  failed(WindowsFilesTestAccess::Save(target, replacement, alive, partial_write));
  failed(WindowsFilesTestAccess::Save(target, replacement, alive, {},
                                      [](void*) { return false; }));
  const auto unsaved = WindowsFilesTestAccess::Save(fresh, replacement, alive,
                                                   partial_write);
  Require(!unsaved.error.empty() && !std::filesystem::exists(fresh),
          "failed new export exposed a partial destination");
  no_staging();
  const auto cancelled = WindowsFilesTestAccess::Save(
      target, replacement, alive, {}, [&](void* handle) {
        Require(FlushFileBuffers(handle), "cancellation fixture flush failed");
        alive = false;
        return true;
      });
  Require(cancelled.cancelled && cancelled.error.empty() &&
              SavedBytes(target) == original && FileDacl(target) == original_acl,
          "cancelled export changed the existing destination");
  no_staging();
  Require(WindowsFilesTestAccess::Save(fresh, replacement, alive).cancelled &&
              !std::filesystem::exists(fresh), "pre-cancelled export created a file");
  alive = true;
  {
    // Allow inspection and staging, but prevent the final destination rename.
    FixtureHandle locked{CreateFileW(target.c_str(), GENERIC_READ,
        FILE_SHARE_READ | FILE_SHARE_WRITE, nullptr, OPEN_EXISTING, 0, nullptr)};
    Require(locked.value != INVALID_HANDLE_VALUE, "export fixture lock failed");
    failed(WindowsFilesTestAccess::Save(target, replacement, alive));
  }
  // A file created after the dialog is not silently overwritten by a new save.
  const auto collision = WindowsFilesTestAccess::Save(
      fresh, replacement, alive, {}, [&](void* handle) {
        SavedBytes(fresh, original);
        return FlushFileBuffers(handle) != FALSE;
      });
  Require(!collision.error.empty() && SavedBytes(fresh) == original,
          "export overwrote a newly appeared destination");
  no_staging();
  Require(SetFileAttributesW(target.c_str(), FILE_ATTRIBUTE_READONLY),
          "read-only fixture setup failed");
  failed(WindowsFilesTestAccess::Save(target, replacement, alive));
  Require(GetFileAttributesW(target.c_str()) & FILE_ATTRIBUTE_READONLY,
          "export cleared the read-only attribute");
  Require(SetFileAttributesW(target.c_str(), FILE_ATTRIBUTE_NORMAL),
          "read-only fixture reset failed");
  constexpr DWORD retained = FILE_ATTRIBUTE_NOT_CONTENT_INDEXED | FILE_ATTRIBUTE_TEMPORARY;
  Require(SetFileAttributesW(target.c_str(), retained), "export fixture attributes failed");
  success(WindowsFilesTestAccess::Save(target, replacement, alive));
  Require((GetFileAttributesW(target.c_str()) & retained) == retained,
          "export lost supported file attributes");
  Require(SetFileAttributesW(target.c_str(), FILE_ATTRIBUTE_NORMAL),
          "export fixture attributes reset failed");
  SavedBytes(target, original);
  {
    // A filesystem that cannot replace an open file by handle reports the
    // rename as unsupported. The save then replaces the destination by name
    // and keeps the same guarantees for the file that results.
    int attempts = 0;
    const auto unsupported = [&](void*, const std::wstring&) {
      ++attempts;
      SetLastError(ERROR_INVALID_PARAMETER);
      return false;
    };
    success(WindowsFilesTestAccess::Save(target, replacement, alive, {}, {},
                                         unsupported));
    WIN32_FILE_ATTRIBUTE_DATA replaced{};
    Require(attempts == 1 && SavedBytes(target) == replacement &&
                FileDacl(target) == original_acl &&
                GetFileAttributesExW(target.c_str(), GetFileExInfoStandard,
                                     &replaced) &&
                CompareFileTime(&creation_time, &replaced.ftCreationTime) == 0,
            "fallback replacement lost bytes, permissions or creation time");
    SavedBytes(target, original);
    // Any other refusal is final: it must not be retried by name.
    failed(WindowsFilesTestAccess::Save(
        target, replacement, alive, {}, {}, [&](void*, const std::wstring&) {
          SetLastError(ERROR_ACCESS_DENIED);
          return false;
        }));
    {
      // Another program holding the destination open blocks the fallback too.
      FixtureHandle open{CreateFileW(target.c_str(), GENERIC_READ,
          FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, nullptr,
          OPEN_EXISTING, 0, nullptr)};
      Require(open.value != INVALID_HANDLE_VALUE, "export fixture open failed");
      failed(WindowsFilesTestAccess::Save(target, replacement, alive, {}, {},
                                          unsupported));
    }
    Require(attempts == 2, "fallback fixture did not reach the rename");
  }
  // Streams and protected DACLs require a filesystem with those capabilities.
  wchar_t volume[32768];
  DWORD flags = 0;
  Require(GetVolumePathNameW(root.c_str(), volume, 32768) &&
              GetVolumeInformationW(volume, nullptr, 0, nullptr, nullptr,
                                    &flags, nullptr, 0),
          "export fixture volume inspection failed");
  if (flags & FILE_NAMED_STREAMS) {
    // Saved files carry the Internet-zone download mark, including a file
    // saved over an existing download, unless policy turns the mark off.
    const std::string zone_text = "[ZoneTransfer]\r\nZoneId=3\r\n";
    const StoreBytes zone(zone_text.begin(), zone_text.end());
    auto mark_of = [](const std::filesystem::path& file) {
      return std::filesystem::path(file.wstring() + L":Zone.Identifier");
    };
    auto unmarked = [&](const std::filesystem::path& file) {
      return GetFileAttributesW(mark_of(file).c_str()) ==
                 INVALID_FILE_ATTRIBUTES &&
             GetLastError() == ERROR_FILE_NOT_FOUND;
    };
    const auto marked = root / L"marked.bin";
    success(WindowsFilesTestAccess::Save(marked, original, alive, {}, {}, {},
                                         true));
    Require(SavedBytes(marked) == original && SavedBytes(mark_of(marked)) == zone,
            "a new export is not marked as downloaded");
    success(WindowsFilesTestAccess::Save(marked, replacement, alive, {}, {}, {},
                                         true));
    Require(SavedBytes(marked) == replacement &&
                SavedBytes(mark_of(marked)) == zone,
            "saving over a marked download failed or lost its mark");
    success(WindowsFilesTestAccess::Save(marked, original, alive, {}, {}, {},
                                         false));
    Require(SavedBytes(marked) == original && unmarked(marked),
            "an export was marked although policy turns the mark off");
    // The by-name fallback carries the mark as well.
    success(WindowsFilesTestAccess::Save(
        marked, replacement, alive, {}, {}, [](void*, const std::wstring&) {
          SetLastError(ERROR_NOT_SUPPORTED);
          return false;
        }, true));
    Require(SavedBytes(marked) == replacement &&
                SavedBytes(mark_of(marked)) == zone,
            "fallback replacement is not marked as downloaded");
    // Without an override the mark follows the system policy.
    success(WindowsFilesTestAccess::Save(marked, original, alive));
    Require(unmarked(marked) != WindowsDownloadMarksAllowed(),
            "the default export mark does not follow the system policy");
    Require(DeleteFileW(marked.c_str()), "export mark fixture cleanup failed");

    // A staging path that fits MAX_PATH but leaves no room for the stream's
    // name after it (Windows' default LongPathsEnabled=0). The staging name is
    // about 35 characters, so a 215-character folder puts it near 251.
    auto deep = root;
    while (deep.wstring().size() < 190)
      deep /= std::wstring(
          std::min<std::size_t>(40, 214 - deep.wstring().size()), L'd');
    if (deep.wstring().size() < 214)
      deep /= std::wstring(214 - deep.wstring().size(), L'e');
    Require(deep.wstring().size() >= 214 && deep.wstring().size() <= 216,
            "deep export fixture has an unexpected length");
    std::filesystem::create_directories(deep);
    const auto deep_file = deep / L"marked.bin";
    success(WindowsFilesTestAccess::Save(deep_file, original, alive, {}, {}, {},
                                         true));
    Require(SavedBytes(deep_file) == original &&
                SavedBytes(mark_of(deep_file)) == zone,
            "an export into a deep folder is not marked as downloaded");
    std::filesystem::remove_all(root / deep.lexically_relative(root).begin()->wstring());

    // A stream other than the download mark (a sync tool's or another
    // program's data) is kept on the replacement instead of refusing it.
    const auto stream = std::filesystem::path(target.wstring() + L":fixture");
    SavedBytes(mark_of(target), zone);
    SavedBytes(stream, {4, 2});
    success(WindowsFilesTestAccess::Save(target, original, alive, {}, {}, {},
                                         true));
    Require(SavedBytes(target) == original &&
                SavedBytes(stream) == StoreBytes({4, 2}) &&
                SavedBytes(mark_of(target)) == zone,
            "saving over a file with another stream lost it or its data");
    {
      // A stream that cannot be read fails the save and changes nothing.
      FixtureHandle locked{CreateFileW(stream.c_str(), GENERIC_READ, 0,
                                       nullptr, OPEN_EXISTING, 0, nullptr)};
      Require(locked.value != INVALID_HANDLE_VALUE,
              "stream lock fixture failed");
      const auto result = WindowsFilesTestAccess::Save(target, replacement,
                                                       alive, {}, {}, {}, true);
      failed(result);
      Require(result.error.find("could not be kept") != std::string::npos,
              "an unreadable stream gave an unclear failure");
    }
    Require(SavedBytes(target) == original &&
                SavedBytes(stream) == StoreBytes({4, 2}),
            "a failed stream copy changed the destination");
    // Without the extra stream the next save behaves as before.
    Require(DeleteFileW(stream.c_str()), "stream fixture cleanup failed");
    // A volume that reports neither named streams nor ACLs (FAT, exFAT, some
    // shares) is not inspected for either and gets no mark.
    std::vector<void*> probed;
    success(WindowsFilesTestAccess::Save(
        target, replacement, alive, {}, {}, {}, true,
        [&](void* handle) -> std::optional<std::uint32_t> {
          probed.push_back(handle);
          return 0u;
        }));
    Require(SavedBytes(target) == replacement && unmarked(target) &&
                probed.size() == 2,
            "a volume without streams or ACLs was inspected or marked");
    // A volume that cannot report its capabilities is treated as one with
    // named streams, as the destination's inspection treats it: the saved
    // file is marked, or the save fails, but it is never published unmarked.
    const auto unknown = root / L"unknown-volume.bin";
    std::size_t asked = 0;
    success(WindowsFilesTestAccess::Save(
        unknown, original, alive, {}, {}, {}, true,
        [&](void*) -> std::optional<std::uint32_t> {
          ++asked;
          return std::nullopt;
        }));
    Require(asked == 1 && SavedBytes(unknown) == original &&
                !unmarked(unknown) && SavedBytes(mark_of(unknown)) == zone,
            "a volume that cannot report named streams got an unmarked file");
    Require(DeleteFileW(unknown.c_str()), "unknown volume fixture cleanup failed");
    {
      // There, a mark that cannot be written fails the save. The probe holds
      // the staging file's mark stream open without sharing writes.
      FixtureHandle held;
      const auto result = WindowsFilesTestAccess::Save(
          unknown, original, alive, {}, {}, {}, true,
          [&](void* handle) -> std::optional<std::uint32_t> {
            std::wstring staging(32768, L'\0');
            const auto size = GetFinalPathNameByHandleW(
                static_cast<HANDLE>(handle), staging.data(),
                static_cast<DWORD>(staging.size()), VOLUME_NAME_DOS);
            Require(size > 0 && size < staging.size(),
                    "staging path fixture failed");
            staging.resize(size);
            held.value = CreateFileW((staging + L":Zone.Identifier").c_str(),
                                     GENERIC_WRITE, FILE_SHARE_DELETE, nullptr,
                                     CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL,
                                     nullptr);
            Require(held.value != INVALID_HANDLE_VALUE,
                    "mark stream lock fixture failed");
            return std::nullopt;
          });
      Require(!result.error.empty() && !result.cancelled &&
                  result.error.find("could not be marked") != std::string::npos,
              "an unwritable mark on an unknown volume did not fail the save");
      Require(!std::filesystem::exists(unknown),
              "a save that could not be marked published the file");
    }
    // Closing the held stream completes the staging file's deletion.
    no_staging();
  }
  if (flags & FILE_PERSISTENT_ACLS) {
    FixtureHandle token;
    Require(OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &token.value),
            "export fixture token unavailable");
    DWORD size = 0;
    GetTokenInformation(token.value, TokenUser, nullptr, 0, &size);
    std::vector<unsigned char> user(size);
    Require(GetTokenInformation(token.value, TokenUser, user.data(), size, &size),
            "export fixture user unavailable");
    LPWSTR sid = nullptr;
    Require(ConvertSidToStringSidW(reinterpret_cast<TOKEN_USER*>(user.data())->User.Sid,
                                  &sid), "export fixture SID unavailable");
    const auto private_acl = L"D:P(A;;FA;;;" + std::wstring(sid) + L")";
    LocalFree(sid);
    SetFileDacl(target, private_acl);
    const auto protected_acl = FileDacl(target);
    success(WindowsFilesTestAccess::Save(
        target, replacement, alive, [&](void* handle, const StoreBytes& bytes) {
          Require(FileDacl(handle) == protected_acl,
                  "staging permissions were broadened before the write");
          DWORD written = 0;
          return WriteFile(handle, bytes.data(), static_cast<DWORD>(bytes.size()),
                            &written, nullptr) && written == bytes.size();
        }));
    Require(FileDacl(target) == protected_acl && SavedBytes(target) == replacement,
            "overwrite broadened the protected DACL");
    const auto result = WindowsFilesTestAccess::Save(target, original, alive,
                                                     partial_write);
    Require(!result.error.empty() && FileDacl(target) == protected_acl &&
                SavedBytes(target) == replacement,
            "failed private export changed its destination");
    no_staging();
    Require(SetNamedSecurityInfoW(const_cast<wchar_t*>(target.c_str()),
                SE_FILE_OBJECT, DACL_SECURITY_INFORMATION |
                    PROTECTED_DACL_SECURITY_INFORMATION,
                nullptr, nullptr, nullptr, nullptr) == ERROR_SUCCESS,
            "export fixture null DACL setup failed");
    const auto null_acl = FileDacl(target);
    success(WindowsFilesTestAccess::Save(target, original, alive));
    Require(FileDacl(target) == null_acl && SavedBytes(target) == original,
            "export changed an explicit null DACL");
    SetFileDacl(target, L"D:P(A;;FA;;;WD)");
  }
}
struct TransferResult {
  DWORD owner = GetCurrentThreadId();
  int starts = 0, ends = 0;
  HRESULT result = E_UNEXPECTED;
  DWORD effect = 0;
  bool wrong_thread = false, destroyed = false;
};
class Producer final : public IDataObject, public IDataObjectAsyncCapability {
 public:
  explicit Producer(TransferResult& result) : result_(result) {}
  std::function<HRESULT(FORMATETC*, STGMEDIUM*)> get_data;
  ~Producer() { result_.destroyed = true; }
  HRESULT STDMETHODCALLTYPE QueryInterface(REFIID id, void** value) override {
    if (!value) return E_POINTER;
    *value = nullptr;
    if (id == IID_IUnknown || id == IID_IDataObject)
      *value = static_cast<IDataObject*>(this);
    else if (id == __uuidof(IDataObjectAsyncCapability))
      *value = static_cast<IDataObjectAsyncCapability*>(this);
    else
      return E_NOINTERFACE;
    AddRef();
    return S_OK;
  }
  ULONG STDMETHODCALLTYPE AddRef() override { return ++refs_; }
  ULONG STDMETHODCALLTYPE Release() override {
    const auto count = --refs_;
    if (!count) delete this;
    return count;
  }
  HRESULT STDMETHODCALLTYPE GetData(FORMATETC* format,
                                    STGMEDIUM* medium) override {
    return get_data ? get_data(format, medium) : E_NOTIMPL;
  }
  HRESULT STDMETHODCALLTYPE GetDataHere(FORMATETC*, STGMEDIUM*) override {
    return E_NOTIMPL;
  }
  HRESULT STDMETHODCALLTYPE QueryGetData(FORMATETC*) override {
    return S_FALSE;
  }
  HRESULT STDMETHODCALLTYPE GetCanonicalFormatEtc(FORMATETC*,
                                                  FORMATETC*) override {
    return E_NOTIMPL;
  }
  HRESULT STDMETHODCALLTYPE SetData(FORMATETC*, STGMEDIUM*, BOOL) override {
    return E_NOTIMPL;
  }
  HRESULT STDMETHODCALLTYPE EnumFormatEtc(DWORD, IEnumFORMATETC**) override {
    return E_NOTIMPL;
  }
  // A synchronous producer, as the clipboard and most drag sources are.
  bool asynchronous = true;
  HRESULT STDMETHODCALLTYPE DAdvise(FORMATETC*, DWORD, IAdviseSink*,
                                    DWORD*) override {
    return OLE_E_ADVISENOTSUPPORTED;
  }
  HRESULT STDMETHODCALLTYPE DUnadvise(DWORD) override {
    return OLE_E_ADVISENOTSUPPORTED;
  }
  HRESULT STDMETHODCALLTYPE EnumDAdvise(IEnumSTATDATA**) override {
    return OLE_E_ADVISENOTSUPPORTED;
  }
  HRESULT STDMETHODCALLTYPE SetAsyncMode(BOOL) override { return S_OK; }
  HRESULT STDMETHODCALLTYPE GetAsyncMode(BOOL* value) override {
    *value = asynchronous ? TRUE : FALSE;
    return S_OK;
  }
  HRESULT STDMETHODCALLTYPE StartOperation(IBindCtx*) override {
    ++result_.starts;
    result_.wrong_thread |= GetCurrentThreadId() != result_.owner;
    return S_OK;
  }
  HRESULT STDMETHODCALLTYPE InOperation(BOOL* value) override {
    *value = result_.starts != result_.ends;
    return S_OK;
  }
  HRESULT STDMETHODCALLTYPE EndOperation(HRESULT result, IBindCtx*,
                                         DWORD effect) override {
    ++result_.ends;
    result_.wrong_thread |= GetCurrentThreadId() != result_.owner;
    result_.result = result;
    result_.effect = effect;
    return S_OK;
  }

 private:
  std::atomic<ULONG> refs_{1};
  TransferResult& result_;
};
class Stream final : public IStream {
 public:
  enum class Fault { kNone, kReadSize, kSeek, kOkEof };
  Stream(winrt::com_ptr<IStream> stream, Fault fault, int& reads)
      : stream_(std::move(stream)), fault_(fault), reads_(reads) {}
  HRESULT STDMETHODCALLTYPE QueryInterface(REFIID id, void** value) override {
    if (!value) return E_POINTER;
    *value = nullptr;
    if (id != IID_IUnknown && id != IID_IStream && id != IID_ISequentialStream)
      return E_NOINTERFACE;
    *value = static_cast<IStream*>(this);
    AddRef();
    return S_OK;
  }
  ULONG STDMETHODCALLTYPE AddRef() override { return ++refs_; }
  ULONG STDMETHODCALLTYPE Release() override {
    const auto count = --refs_;
    if (!count) delete this;
    return count;
  }
  HRESULT STDMETHODCALLTYPE Read(void* bytes, ULONG size,
                                 ULONG* read) override {
    ++reads_;
    // S_FALSE already ended this transfer; a caller must consume those final
    // bytes without making another call to the provider.
    if (ended_) return STG_E_READFAULT;
    auto result = stream_->Read(bytes, size, read);
    if (fault_ == Fault::kReadSize) {
      *read = size + 1;
      return S_OK;
    }
    // Exercise both documented EOF conventions independently of the backing
    // memory stream's choice. S_OK at EOF requires one final zero-byte read.
    if (SUCCEEDED(result) && *read < size)
      result = fault_ == Fault::kOkEof ? S_OK : S_FALSE;
    ended_ = result == S_FALSE;
    return result;
  }
  HRESULT STDMETHODCALLTYPE Seek(LARGE_INTEGER offset, DWORD origin,
                                 ULARGE_INTEGER* position) override {
    return fault_ == Fault::kSeek ? STG_E_INVALIDFUNCTION
                                  : stream_->Seek(offset, origin, position);
  }
  HRESULT STDMETHODCALLTYPE Write(const void*, ULONG, ULONG*) override {
    return E_NOTIMPL;
  }
  HRESULT STDMETHODCALLTYPE SetSize(ULARGE_INTEGER) override {
    return E_NOTIMPL;
  }
  HRESULT STDMETHODCALLTYPE CopyTo(IStream*, ULARGE_INTEGER, ULARGE_INTEGER*,
                                   ULARGE_INTEGER*) override {
    return E_NOTIMPL;
  }
  HRESULT STDMETHODCALLTYPE Commit(DWORD) override { return E_NOTIMPL; }
  HRESULT STDMETHODCALLTYPE Revert() override { return E_NOTIMPL; }
  HRESULT STDMETHODCALLTYPE LockRegion(ULARGE_INTEGER, ULARGE_INTEGER,
                                       DWORD) override {
    return E_NOTIMPL;
  }
  HRESULT STDMETHODCALLTYPE UnlockRegion(ULARGE_INTEGER, ULARGE_INTEGER,
                                         DWORD) override {
    return E_NOTIMPL;
  }
  HRESULT STDMETHODCALLTYPE Stat(STATSTG*, DWORD) override { return E_NOTIMPL; }
  HRESULT STDMETHODCALLTYPE Clone(IStream**) override { return E_NOTIMPL; }

 private:
  std::atomic<ULONG> refs_{1};
  winrt::com_ptr<IStream> stream_;
  Fault fault_;
  int& reads_;
  bool ended_ = false;
};
void Selections() {
  enum class Mode {
    kStream,
    kStreamOkEof,
    kGlobal,
    kGlobalShort,
    kReadSize,
    kSeek,
    kNullStream,
    kWrongMedium,
    kAbsent
  };
  const auto descriptor = RegisterClipboardFormatW(CFSTR_FILEDESCRIPTORW);
  const auto contents = RegisterClipboardFormatW(CFSTR_FILECONTENTS);
  // More than one chunk also verifies the final partial S_FALSE read.
  const StoreBytes payload(65536 + 7, 0x5a);
  const std::atomic_bool alive{true};
  for (const auto mode :
       {Mode::kStream, Mode::kStreamOkEof, Mode::kGlobal, Mode::kGlobalShort,
        Mode::kReadSize, Mode::kSeek, Mode::kNullStream, Mode::kWrongMedium,
        Mode::kAbsent}) {
    TransferResult state;
    int reads = 0;
    winrt::com_ptr<Producer> producer;
    producer.attach(new Producer(state));
    producer->get_data = [&](FORMATETC* request, STGMEDIUM* medium) {
      *medium = {};
      if (mode == Mode::kAbsent) return S_FALSE;
      if (request->cfFormat == descriptor) {
        medium->tymed = TYMED_HGLOBAL;
        medium->hGlobal = GlobalAlloc(GMEM_MOVEABLE | GMEM_ZEROINIT,
                                      sizeof(FILEGROUPDESCRIPTORW));
        if (!medium->hGlobal) return E_OUTOFMEMORY;
        auto* group =
            static_cast<FILEGROUPDESCRIPTORW*>(GlobalLock(medium->hGlobal));
        if (!group) return E_OUTOFMEMORY;
        group->cItems = 1;
        group->fgd[0].dwFlags = FD_FILESIZE;
        group->fgd[0].nFileSizeLow = static_cast<DWORD>(payload.size());
        wcscpy_s(group->fgd[0].cFileName, L"virtual.txt");
        GlobalUnlock(medium->hGlobal);
        if (mode == Mode::kWrongMedium) {
          GlobalFree(medium->hGlobal);
          medium->tymed = TYMED_ISTREAM;
          medium->pstm = nullptr;
          return CreateStreamOnHGlobal(nullptr, TRUE, &medium->pstm);
        }
        return S_OK;
      }
      if (request->cfFormat != contents || request->lindex != 0)
        return DV_E_FORMATETC;
      if (mode == Mode::kGlobal || mode == Mode::kGlobalShort) {
        medium->tymed = TYMED_HGLOBAL;
        const auto capacity = mode == Mode::kGlobal ? payload.size() + 16 : 16;
        medium->hGlobal = GlobalAlloc(GMEM_MOVEABLE, capacity);
        if (!medium->hGlobal) return E_OUTOFMEMORY;
        void* bytes = GlobalLock(medium->hGlobal);
        if (!bytes) return E_OUTOFMEMORY;
        memset(bytes, 0xee, capacity);
        if (mode == Mode::kGlobal)
          memcpy(bytes, payload.data(), payload.size());
        GlobalUnlock(medium->hGlobal);
        return S_OK;
      }
      medium->tymed = TYMED_ISTREAM;
      if (mode == Mode::kNullStream) return S_OK;
      winrt::com_ptr<IStream> stream;
      winrt::check_hresult(CreateStreamOnHGlobal(nullptr, TRUE, stream.put()));
      ULONG written = 0;
      winrt::check_hresult(stream->Write(
          payload.data(), static_cast<ULONG>(payload.size()), &written));
      if (written != payload.size()) return STG_E_WRITEFAULT;
      // Leave the stream at the end, as IDataObject::GetData permits.
      const auto fault = mode == Mode::kReadSize      ? Stream::Fault::kReadSize
                         : mode == Mode::kSeek        ? Stream::Fault::kSeek
                         : mode == Mode::kStreamOkEof ? Stream::Fault::kOkEof
                                                      : Stream::Fault::kNone;
      medium->pstm = new Stream(std::move(stream), fault, reads);
      return S_OK;
    };
    bool failed = false;
    std::vector<NativeFile> files;
    try {
      files = ReadWindowsFileSelection(producer.get(), alive);
    } catch (...) {
      failed = true;
    }
    const auto valid = mode == Mode::kStream || mode == Mode::kStreamOkEof ||
                       mode == Mode::kGlobal;
    if (valid) {
      // A virtual file is a file, not clipboard image data.
      if (failed || files.size() != 1 || files[0].name != "virtual.txt" ||
          files[0].bytes != payload || files[0].clipboard_image ||
          (mode == Mode::kStream && reads != 2) ||
          (mode == Mode::kStreamOkEof && reads != 3))
        throw 1;
    } else if (mode == Mode::kAbsent) {
      if (failed || !files.empty()) throw 1;
    } else if (!failed || (mode == Mode::kSeek && reads != 0)) {
      throw 1;
    }
    producer = nullptr;
    if (!state.destroyed) throw 1;
  }
}
// Clipboard and drop images: untrusted bitmap headers, the PNG pass-through,
// file lists and the bitmap Bloat itself places on the clipboard. Synthetic
// producers supply every format; the real clipboard is neither read nor set.
HGLOBAL Global(const StoreBytes& bytes, std::size_t padding = 0) {
  const auto global = GlobalAlloc(GMEM_MOVEABLE | GMEM_ZEROINIT,
                                  bytes.size() + padding);
  Require(global != nullptr, "clipboard fixture allocation failed");
  auto* data = GlobalLock(global);
  Require(data != nullptr, "clipboard fixture lock failed");
  memcpy(data, bytes.data(), bytes.size());
  GlobalUnlock(global);
  return global;
}
struct Pixels {
  UINT width = 0, height = 0;
  StoreBytes bgra;  // Top row first.
};
Pixels Decode(const StoreBytes& png) {
  winrt::com_ptr<IWICImagingFactory> factory;
  winrt::check_hresult(CoCreateInstance(CLSID_WICImagingFactory, nullptr,
                                        CLSCTX_INPROC_SERVER,
                                        IID_PPV_ARGS(factory.put())));
  winrt::com_ptr<IWICStream> input;
  winrt::check_hresult(factory->CreateStream(input.put()));
  winrt::check_hresult(input->InitializeFromMemory(
      const_cast<BYTE*>(png.data()), static_cast<DWORD>(png.size())));
  winrt::com_ptr<IWICBitmapDecoder> decoder;
  winrt::check_hresult(factory->CreateDecoderFromStream(
      input.get(), nullptr, WICDecodeMetadataCacheOnDemand, decoder.put()));
  GUID container{};
  winrt::check_hresult(decoder->GetContainerFormat(&container));
  Require(container == GUID_ContainerFormatPng, "clipboard image is not a PNG");
  winrt::com_ptr<IWICBitmapFrameDecode> frame;
  winrt::check_hresult(decoder->GetFrame(0, frame.put()));
  winrt::com_ptr<IWICFormatConverter> converter;
  winrt::check_hresult(factory->CreateFormatConverter(converter.put()));
  winrt::check_hresult(converter->Initialize(
      frame.get(), GUID_WICPixelFormat32bppBGRA, WICBitmapDitherTypeNone,
      nullptr, 0, WICBitmapPaletteTypeCustom));
  Pixels result;
  winrt::check_hresult(converter->GetSize(&result.width, &result.height));
  result.bgra.resize(static_cast<std::size_t>(result.width) * result.height * 4);
  winrt::check_hresult(converter->CopyPixels(
      nullptr, result.width * 4, static_cast<UINT>(result.bgra.size()),
      result.bgra.data()));
  return result;
}
constexpr CLIPFORMAT kDib = CF_DIB, kDibV5 = CF_DIBV5, kFileList = CF_HDROP;
// The formats a synthetic producer offers, each with its payload.
using Offered = std::vector<std::pair<CLIPFORMAT, StoreBytes>>;
std::vector<NativeFile> Selected(const Offered& offered, bool& failed,
                                 std::size_t padding = 0) {
  TransferResult state;
  winrt::com_ptr<Producer> producer;
  producer.attach(new Producer(state));
  producer->asynchronous = false;
  producer->get_data = [&](FORMATETC* request, STGMEDIUM* medium) {
    *medium = {};
    for (const auto& [format, bytes] : offered) {
      if (request->cfFormat != format) continue;
      medium->tymed = TYMED_HGLOBAL;
      medium->hGlobal = Global(bytes, padding);
      return S_OK;
    }
    return DV_E_FORMATETC;
  };
  const std::atomic_bool alive{true};
  std::vector<NativeFile> files;
  failed = false;
  try {
    files = ReadWindowsFileSelection(producer.get(), alive);
  } catch (...) {
    failed = true;
  }
  return files;
}
template <typename Header>
StoreBytes Bitmap(const Header& header, const StoreBytes& after) {
  StoreBytes bytes(sizeof(header) + after.size());
  memcpy(bytes.data(), &header, sizeof(header));
  if (!after.empty()) memcpy(bytes.data() + sizeof(header), after.data(), after.size());
  return bytes;
}
// The CF_HDROP payload Explorer supplies for a selection of files.
StoreBytes FileList(const std::vector<std::filesystem::path>& paths) {
  DROPFILES drop{};
  drop.pFiles = sizeof(drop);
  drop.fWide = TRUE;
  StoreBytes bytes(sizeof(drop));
  memcpy(bytes.data(), &drop, sizeof(drop));
  for (const auto& path : paths) {
    const auto text = path.wstring();
    const auto* begin = reinterpret_cast<const BYTE*>(text.c_str());
    bytes.insert(bytes.end(), begin,
                 begin + (text.size() + 1) * sizeof(wchar_t));
  }
  bytes.insert(bytes.end(), sizeof(wchar_t), 0);
  return bytes;
}
void ClipboardImages() {
  const auto png_format =
      static_cast<CLIPFORMAT>(RegisterClipboardFormatW(L"PNG"));
  bool failed = false;
  auto image = [&](const Offered& offered, std::size_t padding = 0) {
    const auto files = Selected(offered, failed, padding);
    Require(!failed && files.size() == 1 && files[0].mime == "image/png" &&
                !files[0].bytes.empty(),
            "a valid clipboard bitmap was not converted");
    // A paste reports it as clipboard image data, which the app may replace
    // with the clipboard's text.
    Require(files[0].clipboard_image,
            "a clipboard bitmap was not reported as clipboard image data");
    return Decode(files[0].bytes);
  };
  auto rejected = [&](const Offered& offered) {
    const auto files = Selected(offered, failed);
    Require(failed && files.empty(), "an invalid clipboard image was accepted");
  };
  // Blue, green, red and alpha of the pixel at column x of displayed row y.
  auto colour = [](UINT x, UINT y) {
    return std::array<BYTE, 4>{static_cast<BYTE>(10 + 20 * x),
                               static_cast<BYTE>(40 + 50 * y),
                               static_cast<BYTE>(200 - 30 * x), 255};
  };
  auto shows = [&](const Pixels& pixels, UINT width, UINT height, bool alpha) {
    if (pixels.width != width || pixels.height != height) return false;
    for (UINT y = 0; y < height; ++y)
      for (UINT x = 0; x < width; ++x)
        for (int c = 0; c < (alpha ? 4 : 3); ++c)
          if (pixels.bgra[(y * width + x) * 4 + c] != colour(x, y)[c])
            return false;
    return true;
  };
  constexpr UINT kWidth = 3, kHeight = 2;
  BITMAPINFOHEADER plain{};
  plain.biSize = sizeof(plain);
  plain.biWidth = kWidth;
  plain.biHeight = kHeight;  // Bottom-up: the last displayed row comes first.
  plain.biPlanes = 1;
  plain.biBitCount = 32;
  plain.biCompression = BI_RGB;
  StoreBytes bottom_up, top_down;
  for (UINT row = 0; row < kHeight; ++row)
    for (UINT x = 0; x < kWidth; ++x) {
      const auto low = colour(x, kHeight - 1 - row), high = colour(x, row);
      bottom_up.insert(bottom_up.end(), low.begin(), low.end());
      top_down.insert(top_down.end(), high.begin(), high.end());
    }
  Require(shows(image({{kDib,Bitmap(plain, bottom_up)}}), kWidth, kHeight,
                false),
          "a 32-bit bitmap was decoded at the wrong offset or row order");
  // GlobalSize may report more than the bitmap; the surplus is not pixels.
  Require(shows(image({{kDib,Bitmap(plain, bottom_up)}}, 64), kWidth,
                kHeight, false),
          "allocation padding changed a decoded bitmap");

  auto packed = plain;
  packed.biBitCount = 24;
  StoreBytes rows24;  // Each 9-byte row is padded to 12.
  for (UINT row = 0; row < kHeight; ++row) {
    for (UINT x = 0; x < kWidth; ++x) {
      const auto value = colour(x, kHeight - 1 - row);
      rows24.insert(rows24.end(), value.begin(), value.begin() + 3);
    }
    rows24.insert(rows24.end(), 3, 0);
  }
  Require(shows(image({{kDib,Bitmap(packed, rows24)}}), kWidth, kHeight,
                false),
          "a 24-bit bitmap was decoded at the wrong offset");

  auto indexed = plain;
  indexed.biBitCount = 8;
  indexed.biClrUsed = kWidth * kHeight;
  StoreBytes palette_and_rows;
  for (UINT y = 0; y < kHeight; ++y)
    for (UINT x = 0; x < kWidth; ++x) {
      const auto value = colour(x, y);
      palette_and_rows.insert(palette_and_rows.end(), value.begin(),
                              value.begin() + 3);
      palette_and_rows.push_back(0);
    }
  for (UINT row = 0; row < kHeight; ++row) {
    for (UINT x = 0; x < kWidth; ++x)
      palette_and_rows.push_back(
          static_cast<BYTE>((kHeight - 1 - row) * kWidth + x));
    palette_and_rows.push_back(0);  // Rows are padded to four bytes.
  }
  Require(shows(image({{kDib,Bitmap(indexed, palette_and_rows)}}), kWidth,
                kHeight, false),
          "a palette bitmap was decoded at the wrong offset");

  const DWORD masks[3]{0x00ff0000, 0x0000ff00, 0x000000ff};
  StoreBytes mask_bytes(sizeof(masks));
  memcpy(mask_bytes.data(), masks, sizeof(masks));
  auto fields = plain;
  fields.biCompression = BI_BITFIELDS;
  fields.biHeight = -static_cast<LONG>(kHeight);
  auto after_masks = mask_bytes;
  after_masks.insert(after_masks.end(), top_down.begin(), top_down.end());
  Require(shows(image({{kDib,Bitmap(fields, after_masks)}}), kWidth, kHeight,
                false),
          "a bit-field bitmap ignored the masks after its 40-byte header");

  BITMAPV5HEADER modern{};
  modern.bV5Size = sizeof(modern);
  modern.bV5Width = kWidth;
  modern.bV5Height = -static_cast<LONG>(kHeight);
  modern.bV5Planes = 1;
  modern.bV5BitCount = 32;
  modern.bV5Compression = BI_BITFIELDS;
  modern.bV5RedMask = masks[0];
  modern.bV5GreenMask = masks[1];
  modern.bV5BlueMask = masks[2];
  modern.bV5AlphaMask = 0xff000000;
  modern.bV5CSType = LCS_sRGB;
  // As an application writes it: pixels directly after the 124-byte header.
  Require(shows(image({{kDibV5,Bitmap(modern, top_down)}}), kWidth, kHeight,
                false) &&
              shows(image({{kDibV5,Bitmap(modern, top_down)}}, 64), kWidth,
                    kHeight, false),
          "a version 5 bitmap was decoded at the wrong offset");
  // As Windows synthesizes it from another bitmap format: the header's three
  // colour masks are repeated between the header and the pixels.
  Require(shows(image({{kDibV5,Bitmap(modern, after_masks)}}), kWidth,
                kHeight, false),
          "a synthesized version 5 bitmap was shifted by its repeated masks");
  // Pixels that happen to equal the masks are pixels when nothing follows.
  modern.bV5Height = -1;
  const auto coincidence = image({{kDibV5,Bitmap(modern, mask_bytes)}});
  Require(coincidence.width == kWidth && coincidence.height == 1 &&
              coincidence.bgra[2] == 0xff && coincidence.bgra[4 + 1] == 0xff &&
              coincidence.bgra[8] == 0xff,
          "pixels equal to the colour masks were dropped");
  modern.bV5Height = -static_cast<LONG>(kHeight);

  // The reader asks for the richer format first and falls back to the other.
  Require(shows(image({{kDibV5,Bitmap(modern, top_down)},
                       {kDib,Bitmap(plain, StoreBytes(bottom_up.size(), 7))}}),
                kWidth, kHeight, false),
          "CF_DIBV5 was not preferred over CF_DIB");

  for (int fault = 0; fault < 9; ++fault) {
    auto bad = plain;
    auto data = bottom_up;
    switch (fault) {
      case 0: bad.biSize = 12; break;
      case 1: bad.biSize = 4096; break;
      case 2: bad.biPlanes = 0; break;
      case 3: bad.biWidth = 0; break;
      case 4: bad.biHeight = 0; break;
      case 5: bad.biWidth = 40000; break;
      case 6: bad.biCompression = BI_RLE8; break;
      case 7: bad.biClrUsed = 257; break;
      default: data.resize(4); break;  // Fewer pixels than the header claims.
    }
    rejected({{kDib,Bitmap(bad, data)}});
  }
  rejected({{kDib,StoreBytes(8, 0)}});

  // The bitmap Bloat puts on the clipboard reads back with its alpha intact.
  StoreBytes rgba;
  for (UINT y = 0; y < kHeight; ++y)
    for (UINT x = 0; x < kWidth; ++x) {
      const auto value = colour(x, y);
      rgba.insert(rgba.end(), {value[2], value[1], value[0],
                               static_cast<BYTE>(x == 1 ? 128 : 255)});
    }
  const auto copied = WindowsClipboardBitmap(kWidth, kHeight, rgba);
  Require(copied.size() == sizeof(BITMAPV5HEADER) + rgba.size(),
          "the copied bitmap has an unexpected layout");
  const auto pasted = image({{kDibV5,copied}});
  Require(shows(pasted, kWidth, kHeight, false) && pasted.bgra[3] == 255 &&
              pasted.bgra[4 + 3] == 128,
          "a copied image did not read back with its colours and alpha");
  struct Size {
    std::int64_t width, height;
    std::size_t bytes;
  };
  const Size invalid[]{{0, 1, 0}, {1, 0, 0}, {-1, 1, 4},
                       {8193, 1, 8193 * 4}, {1, 1, 3}, {2, 2, 4}};
  for (const auto& size : invalid) {
    bool refused = false;
    try {
      WindowsClipboardBitmap(size.width, size.height, StoreBytes(size.bytes, 0));
    } catch (const StoreFailure&) {
      refused = true;
    }
    Require(refused, "an invalid copied image size was accepted");
  }

  // Clipboard PNG data is passed through unchanged after it is validated, and
  // it is preferred over a bitmap rendering of the same image.
  const auto original =
      Selected({{kDib,Bitmap(plain, bottom_up)}}, failed)[0].bytes;
  const auto passed = Selected(
      {{png_format, original},
       {kDib,Bitmap(plain, StoreBytes(bottom_up.size(), 7))}}, failed);
  Require(!failed && passed.size() == 1 && passed[0].bytes == original &&
              passed[0].name == "Clipboard image.png" &&
              passed[0].mime == "image/png" && passed[0].clipboard_image,
          "clipboard PNG data was changed, not preferred or not reported as "
          "clipboard image data");
  rejected({{png_format, StoreBytes(64, 0x41)}});

  // File lists: names, types and bounded reads of each listed file.
  wchar_t temporary[32768];
  const auto count = GetTempPathW(32768, temporary);
  Require(count > 0 && count < 32768, "drop fixture directory unavailable");
  const auto root = std::filesystem::path(temporary) /
      (L"bloat-drop-test-" + std::to_wstring(GetCurrentProcessId()) + L"-" +
       std::to_wstring(GetTickCount64()));
  Require(std::filesystem::create_directory(root), "drop fixture already exists");
  struct DirectoryCleanup {
    std::filesystem::path path;
    ~DirectoryCleanup() {
      std::error_code ignored;
      std::filesystem::remove_all(path, ignored);
    }
  } cleanup{root};
  const auto& list = FileList;
  const auto note = root / L"note-é.txt", picture = root / L"photo.JPG";
  SavedBytes(note, {'h', 'e', 'l', 'l', 'o'});
  SavedBytes(picture, {1, 2, 3});
  const auto listed = Selected({{kFileList,list({note, picture})}}, failed);
  Require(!failed && listed.size() == 2 &&
              listed[0].name == Utf8(note.filename().wstring()) &&
              listed[0].mime == "text/plain" && listed[0].size == 5 &&
              listed[0].source &&
              listed[0].source->Read(1, 3) == StoreBytes({'e', 'l', 'l'}) &&
              listed[1].name == "photo.JPG" && listed[1].mime == "image/jpeg" &&
              listed[1].source && listed[1].source->Size() == 3,
          "a dropped file list was not read as its files");
  // Copied files, an image file among them, are files: the app attaches them
  // rather than preferring the clipboard's text (their names).
  Require(!listed[0].clipboard_image && !listed[1].clipboard_image,
          "a copied file was reported as clipboard image data");
  const std::pair<std::uint64_t, std::uint32_t> outside[]{
      {5, 1}, {0, 6}, {0, 0}, {4, 2}};
  for (const auto& range : outside) {
    bool refused = false;
    try {
      listed[0].source->Read(range.first, range.second);
    } catch (...) {
      refused = true;
    }
    Require(refused, "a file read outside its source was accepted");
  }
  const auto empty = root / L"empty.txt";
  SavedBytes(empty, {});
  rejected({{kFileList,list({empty})}});
  rejected({{kFileList,list({root})}});
  rejected({{kFileList,list({root / L"missing.txt"})}});
  rejected({{kFileList,list({note, note, note, note, note})}});
  // A file list wins over an image rendering of the same selection, and the
  // result is the file, not clipboard image data.
  const auto preferred = Selected({{kFileList,list({picture})},
                                   {kDib,Bitmap(plain, bottom_up)}}, failed);
  Require(!failed && preferred.size() == 1 &&
              preferred[0].name == "photo.JPG" && !preferred[0].clipboard_image,
          "a file list was not preferred over an image");
}
// A synchronous producer's bitmap or file list goes through the drop handler,
// the background worker and the completion on the owner thread. A paste reads
// the clipboard's data object through the same path.
void SynchronousDrops(HWND window) {
  auto dropped = [&](const Offered& offered) {
    TransferResult state;
    winrt::com_ptr<Producer> producer;
    producer.attach(new Producer(state));
    producer->asynchronous = false;
    producer->get_data = [&](FORMATETC* request, STGMEDIUM* medium) {
      *medium = {};
      for (const auto& [format, bytes] : offered) {
        if (request->cfFormat != format) continue;
        medium->tymed = TYMED_HGLOBAL;
        medium->hGlobal = Global(bytes);
        return S_OK;
      }
      return DV_E_FORMATETC;
    };
    std::optional<FileResult> delivered;
    WindowsFiles files(window, window, [&](FileResult result, DropContext) {
      delivered = std::move(result);
    });
    files.SetDropContext(DropContext{"synchronous", 1});
    // A list that is refused outright reports its error before Drop returns.
    WindowsFilesTestAccess::Drop(files, producer.get());
    const auto deadline = GetTickCount64() + 5000;
    while (!delivered && GetTickCount64() < deadline) {
      MSG message{};
      while (PeekMessageW(&message, nullptr, 0, 0, PM_REMOVE)) {
        TranslateMessage(&message);
        DispatchMessageW(&message);
      }
      files.Poll();
      MsgWaitForMultipleObjectsEx(0, nullptr, 5, QS_ALLINPUT,
                                  MWMO_INPUTAVAILABLE);
    }
    Require(delivered.has_value(), "a synchronous drop was not delivered");
    return *delivered;
  };
  BITMAPINFOHEADER header{};
  header.biSize = sizeof(header);
  header.biWidth = 1;
  header.biHeight = 1;
  header.biPlanes = 1;
  header.biBitCount = 32;
  const auto image = dropped({{kDib,Bitmap(header, StoreBytes{1, 2, 3, 0})}});
  Require(image.error.empty() && image.files.size() == 1 &&
              image.files[0].name == "clipboard.png" &&
              image.files[0].clipboard_image,
          "a dropped bitmap was not delivered as a PNG of clipboard image data");
  const auto pixels = Decode(image.files[0].bytes);
  Require(pixels.width == 1 && pixels.height == 1 && pixels.bgra[0] == 1 &&
              pixels.bgra[1] == 2 && pixels.bgra[2] == 3,
          "a dropped bitmap changed its pixel");
  const auto png = dropped(
      {{static_cast<CLIPFORMAT>(RegisterClipboardFormatW(L"PNG")),
        image.files[0].bytes}});
  Require(png.error.empty() && png.files.size() == 1 &&
              png.files[0].name == "Clipboard image.png" &&
              png.files[0].bytes == image.files[0].bytes &&
              png.files[0].clipboard_image,
          "dropped PNG data was not delivered as clipboard image data");
  header.biPlanes = 0;
  Require(!dropped({{kDib,Bitmap(header, StoreBytes{1, 2, 3, 0})}})
               .error.empty(),
          "an invalid dropped bitmap was not reported");

  wchar_t temporary[32768];
  const auto count = GetTempPathW(32768, temporary);
  Require(count > 0 && count < 32768, "drop fixture directory unavailable");
  const auto file = std::filesystem::path(temporary) /
      (L"bloat-drop-" + std::to_wstring(GetCurrentProcessId()) + L"-" +
       std::to_wstring(GetTickCount64()) + L".pdf");
  struct FileCleanup {
    std::filesystem::path path;
    ~FileCleanup() { DeleteFileW(path.c_str()); }
  } cleanup{file};
  SavedBytes(file, {'%', 'P', 'D', 'F'});
  const auto listed = dropped({{kFileList,FileList({file})}});
  // Poll gives each listed file an opaque source id in place of its bytes.
  Require(listed.error.empty() && listed.files.size() == 1 &&
              listed.files[0].name == Utf8(file.filename().wstring()) &&
              listed.files[0].mime == "application/pdf" &&
              listed.files[0].size == 4 && !listed.files[0].id.empty() &&
              !listed.files[0].clipboard_image,
          "a dropped file list was not delivered as its file");
  Require(!dropped({{kFileList, FileList({file, file, file, file, file})}})
               .error.empty(),
          "a dropped list of five files was accepted");

  // A listed file is then read in bounded pieces through its source id, and
  // an export that was never opened cannot be written or committed.
  TransferResult state;
  winrt::com_ptr<Producer> producer;
  producer.attach(new Producer(state));
  producer->asynchronous = false;
  const auto payload = FileList({file});
  producer->get_data = [&](FORMATETC* request, STGMEDIUM* medium) {
    *medium = {};
    if (request->cfFormat != kFileList) return DV_E_FORMATETC;
    medium->tymed = TYMED_HGLOBAL;
    medium->hGlobal = Global(payload);
    return S_OK;
  };
  std::optional<FileResult> reply;
  WindowsFiles files(window, window, [&](FileResult result, DropContext) {
    reply = std::move(result);
  });
  auto wait = [&] {
    const auto deadline = GetTickCount64() + 5000;
    while (!reply && GetTickCount64() < deadline) {
      MSG message{};
      while (PeekMessageW(&message, nullptr, 0, 0, PM_REMOVE)) {
        TranslateMessage(&message);
        DispatchMessageW(&message);
      }
      files.Poll();
      MsgWaitForMultipleObjectsEx(0, nullptr, 5, QS_ALLINPUT,
                                  MWMO_INPUTAVAILABLE);
    }
    Require(reply.has_value(), "a file operation did not complete");
    auto result = std::move(*reply);
    reply.reset();
    return result;
  };
  const auto done = [&](FileResult result) { reply = std::move(result); };
  files.SetDropContext(DropContext{"source", 1});
  Require(WindowsFilesTestAccess::Drop(files, producer.get()),
          "a file list drop was not accepted");
  const auto id = wait().files.at(0).id;
  {
    // A file dialog left open holds the interactive lane; reads and export
    // writes in flight keep going meanwhile (F072).
    const HANDLE release = CreateEventW(nullptr, TRUE, FALSE, nullptr);
    Require(release != nullptr, "dialog fixture event failed");
    std::optional<FileResult> dialog;
    Require(WindowsFilesTestAccess::Hold(
                files,
                [release] {
                  WaitForSingleObject(release, 30000);
                  return FileResult{{}, true, {}};
                },
                [&](FileResult result) { dialog = std::move(result); }),
            "the dialog stand-in did not start");
    Require(files.ReadSource(id, 1, 2, false, done),
            "a source read did not start");
    const auto piece = wait();
    Require(piece.error.empty() && piece.files.size() == 1 &&
                piece.files[0].bytes == StoreBytes({'P', 'D'}) && !dialog,
            "a source read waited for an open dialog");
    Require(files.UpdateSave("files.cancelSave", "unknown", {}, done),
            "an export cancellation did not start");
    Require(wait().error.empty() && !dialog,
            "an export update waited for an open dialog");
    SetEvent(release);
    const auto deadline = GetTickCount64() + 5000;
    while (!dialog && GetTickCount64() < deadline) {
      MSG message{};
      while (PeekMessageW(&message, nullptr, 0, 0, PM_REMOVE)) {
        TranslateMessage(&message);
        DispatchMessageW(&message);
      }
      files.Poll();
      MsgWaitForMultipleObjectsEx(0, nullptr, 5, QS_ALLINPUT,
                                  MWMO_INPUTAVAILABLE);
    }
    CloseHandle(release);
    Require(dialog && dialog->cancelled, "the dialog stand-in did not finish");
  }
  Require(files.ReadSource(id, 1, 2, false, done), "a source read did not start");
  const auto piece = wait();
  Require(piece.error.empty() && piece.files.size() == 1 &&
              piece.files[0].bytes == StoreBytes({'P', 'D'}),
          "a source read returned the wrong bytes");
  Require(files.ReadSource(id, 3, 2, false, done), "a source read did not start");
  Require(!wait().error.empty(), "a read past the end of a source was accepted");
  Require(files.ReadSource(id, 0, 0, true, done), "a source close did not start");
  Require(wait().error.empty(), "closing a source failed");
  Require(files.ReadSource(id, 0, 1, false, done), "a source read did not start");
  Require(wait().error == "The file source is closed.",
          "a closed source could still be read");
  for (const auto* operation : {"files.writeSave", "files.commitSave"}) {
    Require(files.UpdateSave(operation, "unknown", StoreBytes{1}, done),
            "an export update did not start");
    Require(wait().error == "The file export is closed.",
            "an unknown export accepted an update");
  }
  Require(files.UpdateSave("files.cancelSave", "unknown", {}, done),
          "an export cancellation did not start");
  Require(wait().error.empty(), "cancelling an unknown export failed");
}
void Transfers() {
  {
    TransferResult result;
    winrt::com_ptr<Producer> producer;
    producer.attach(new Producer(result));
    auto transfer = WindowsDataTransfer::Begin(producer.get());
    producer = nullptr;
    // Rejected dispatch or thread creation failure, before any worker exists.
    transfer.reset();
    if (result.starts != 1 || result.ends != 1 || !result.destroyed ||
        result.result != E_ABORT || result.effect != DROPEFFECT_NONE ||
        result.wrong_thread)
      throw 1;
  }
  for (const int mode : {0, 1, 2}) {
    TransferResult result;
    winrt::com_ptr<Producer> producer;
    producer.attach(new Producer(result));
    auto transfer = WindowsDataTransfer::Begin(producer.get());
    producer = nullptr;
    std::atomic_bool done{false}, worked{false};
    // Drop the caller's reference immediately: no Flutter/WindowsFiles owner
    // is needed to deliver EndOperation after background work completes.
    std::thread worker([transfer = std::move(transfer), mode, &done,
                        &worked]() mutable {
      const bool initialized = mode != 0 && SUCCEEDED(OleInitialize(nullptr));
      try {
        auto object = transfer->Unmarshal();
        if (mode == 2) transfer->Complete();
        worked = mode != 0 && object != nullptr;
      } catch (...) {
        worked = mode == 0;
      }
      transfer.reset();
      if (initialized) OleUninitialize();
      done = true;
    });
    const auto deadline = GetTickCount64() + 10000;
    while ((!done || result.ends == 0 || !result.destroyed) &&
           GetTickCount64() < deadline) {
      MSG message{};
      while (PeekMessageW(&message, nullptr, 0, 0, PM_REMOVE)) {
        TranslateMessage(&message);
        DispatchMessageW(&message);
      }
      MsgWaitForMultipleObjectsEx(0, nullptr, 5, QS_ALLINPUT,
                                  MWMO_INPUTAVAILABLE);
    }
    if (!done)
      std::terminate();  // Do not join a stuck COM worker indefinitely.
    worker.join();
    if (!worked || result.starts != 1 || result.ends != 1 ||
        result.wrong_thread || !result.destroyed ||
        result.result != (mode == 2 ? S_OK : E_ABORT) ||
        result.effect != static_cast<DWORD>(mode == 2 ? DROPEFFECT_COPY : DROPEFFECT_NONE))
      throw 1;
  }
}
void Drops(HWND window) {
  // Exercises the real Windows worker and completion path. On non-Windows
  // hosts these cases are cross-compiled only, not executed.
  enum class Change {
    kNone, kOwner, kEpoch, kDisabled, kSuspended, kDisposed, kDisposeInCallback
  };
  const auto descriptor = RegisterClipboardFormatW(CFSTR_FILEDESCRIPTORW);
  const auto contents = RegisterClipboardFormatW(CFSTR_FILECONTENTS);
  const StoreBytes payload{'d', 'r', 'o', 'p'};
  for (const bool failure : {false, true}) {
    for (const auto change :
         {Change::kNone, Change::kOwner, Change::kEpoch, Change::kDisabled,
          Change::kSuspended, Change::kDisposed, Change::kDisposeInCallback}) {
      TransferResult state;
      winrt::com_ptr<Producer> producer;
      producer.attach(new Producer(state));
      producer->get_data = [&](FORMATETC* request, STGMEDIUM* medium) {
        *medium = {};
        if (request->cfFormat == descriptor) {
          medium->tymed = TYMED_HGLOBAL;
          medium->hGlobal = GlobalAlloc(GMEM_MOVEABLE | GMEM_ZEROINIT,
                                        sizeof(FILEGROUPDESCRIPTORW));
          if (!medium->hGlobal) return E_OUTOFMEMORY;
          auto* group =
              static_cast<FILEGROUPDESCRIPTORW*>(GlobalLock(medium->hGlobal));
          if (!group) return E_OUTOFMEMORY;
          group->cItems = 1;
          wcscpy_s(group->fgd[0].cFileName, L"drop.txt");
          GlobalUnlock(medium->hGlobal);
          return S_OK;
        }
        if (request->cfFormat != contents) return S_FALSE;
        if (failure) return STG_E_READFAULT;
        medium->tymed = TYMED_ISTREAM;
        auto result = CreateStreamOnHGlobal(nullptr, TRUE, &medium->pstm);
        if (FAILED(result)) return result;
        ULONG written = 0;
        result = medium->pstm->Write(
            payload.data(), static_cast<ULONG>(payload.size()), &written);
        return SUCCEEDED(result) && written != payload.size() ? STG_E_WRITEFAULT
                                                             : result;
      };
      int deliveries = 0;
      bool valid = true;
      WindowsFiles* owner = nullptr;
      WindowsFiles files(window, window,
                         [&](FileResult result, DropContext context) {
                           ++deliveries;
                           valid &= context.context == "original" &&
                                    context.epoch == 1 && !result.cancelled;
                           valid &= failure
                                        ? !result.error.empty()
                                        : result.error.empty() &&
                                              result.files.size() == 1 &&
                                              result.files[0].bytes == payload;
                           if (change == Change::kDisposeInCallback)
                             owner->Dispose();
                         });
      owner = &files;
      files.SetDropContext(DropContext{"original", 1});
      if (!WindowsFilesTestAccess::Drop(files, producer.get())) throw 1;
      // Do not pump the owner apartment until the destination changes. The
      // synthetic provider's background read and its completion are still held.
      switch (change) {
        case Change::kOwner:
          files.SetDropContext(DropContext{"other", 1});
          break;
        case Change::kEpoch:
          files.SetDropContext(DropContext{"original", 2});
          break;
        case Change::kDisabled:
          files.SetDropContext(std::nullopt);
          break;
        case Change::kSuspended:
          files.SetSuspended(true);
          break;
        case Change::kDisposed:
          files.Dispose();
          break;
        default:
          break;
      }
      const auto deadline = GetTickCount64() + 5000;
      while (state.ends == 0 && GetTickCount64() < deadline) {
        MSG message{};
        while (PeekMessageW(&message, nullptr, 0, 0, PM_REMOVE)) {
          TranslateMessage(&message);
          DispatchMessageW(&message);
        }
        files.Poll();
        MsgWaitForMultipleObjectsEx(0, nullptr, 5, QS_ALLINPUT,
                                    MWMO_INPUTAVAILABLE);
      }
      if (state.ends == 0) std::terminate();
      files.Poll();
      const auto expected =
          change == Change::kNone || change == Change::kDisposeInCallback ? 1 : 0;
      if (!valid || deliveries != expected || state.starts != 1 ||
          state.ends != 1 || state.wrong_thread)
        throw 1;
      producer = nullptr;
      if (!state.destroyed) throw 1;
    }
  }
  // A synchronous provider can also change the destination before returning
  // malformed data. The error path must use the same completion guard.
  for (const bool rebind : {false, true}) {
    TransferResult state;
    winrt::com_ptr<Producer> producer;
    producer.attach(new Producer(state));
    int errors = 0;
    WindowsFiles files(window, window, [&](FileResult result, DropContext) {
      if (result.error.empty()) throw 1;
      ++errors;
    });
    files.SetDropContext(DropContext{"original", 1});
    producer->get_data = [&](FORMATETC*, STGMEDIUM* medium) {
      if (rebind) files.SetDropContext(DropContext{"other", 2});
      *medium = {};  // S_OK without a storage medium is a provider failure.
      return S_OK;
    };
    if (WindowsFilesTestAccess::Drop(files, producer.get()) ||
        errors != (rebind ? 0 : 1))
      throw 1;
  }
}
// Names chosen by a sender are offered in the Save dialog in a form Windows
// accepts; anything else makes saving with the suggestion fail.
void SaveNames() {
  const std::pair<const wchar_t*, const wchar_t*> cases[] = {
      {L"notes 10:30.txt", L"notes 10_30.txt"},
      {L"a|b?.txt", L"a_b_.txt"},
      {L"<\"x\">*.pdf", L"__x___.pdf"},
      {L"tab\tname", L"tab_name"},
      {L"con.txt", L"_con.txt"},
      {L"Nul", L"_Nul"},
      {L"com1 .log", L"_com1 .log"},
      {L"COM0", L"_COM0"},
      {L"lpt0.tar.gz", L"_lpt0.tar.gz"},
      {L"COM\u00b9", L"_COM\u00b9"},
      {L"com\u00b2.txt", L"_com\u00b2.txt"},
      {L"Com\u00b3 .log", L"_Com\u00b3 .log"},
      {L"LPT\u00b9.pdf", L"_LPT\u00b9.pdf"},
      {L"lpt\u00b2", L"_lpt\u00b2"},
      {L"lPt\u00b3.doc", L"_lPt\u00b3.doc"},
      {L"com10.txt", L"com10.txt"},
      {L"lpt\u2074.txt", L"lpt\u2074.txt"},
      {L"com\u00b9\u00b2", L"com\u00b9\u00b2"},
      {L"console.txt", L"console.txt"},
      {L"report. . ", L"report"},
      {L"...", L"_"},
      {L"plain name.png", L"plain name.png"},
  };
  for (const auto& [name, expected] : cases)
    Require(WindowsSaveName(name) == expected,
            "a sender's file name is not offered in a form Windows accepts");
}
// SaveZoneInformation = 1 under the user or machine Attachments policy turns
// the download mark off. This process's HKCU and HKLM are redirected to
// throwaway volatile keys; the real policy is neither read nor changed.
void DownloadPolicy() {
  const std::wstring base =
      L"Software\\BloatNativeTest-" + std::to_wstring(GetCurrentProcessId());
  const auto policy =
      L"Software\\Microsoft\\Windows\\CurrentVersion\\Policies\\Attachments";
  HKEY user = nullptr, machine = nullptr;
  Require(RegCreateKeyExW(HKEY_CURRENT_USER, (base + L"\\user").c_str(), 0,
                          nullptr, REG_OPTION_VOLATILE, KEY_ALL_ACCESS, nullptr,
                          &user, nullptr) == ERROR_SUCCESS &&
              RegCreateKeyExW(HKEY_CURRENT_USER, (base + L"\\machine").c_str(),
                              0, nullptr, REG_OPTION_VOLATILE, KEY_ALL_ACCESS,
                              nullptr, &machine, nullptr) == ERROR_SUCCESS,
          "policy fixture keys unavailable");
  struct Restore {
    HKEY user, machine;
    std::wstring base;
    ~Restore() {
      RegOverridePredefKey(HKEY_CURRENT_USER, nullptr);
      RegOverridePredefKey(HKEY_LOCAL_MACHINE, nullptr);
      RegCloseKey(user);
      RegCloseKey(machine);
      RegDeleteTreeW(HKEY_CURRENT_USER, base.c_str());
    }
  } restore{user, machine, base};
  Require(RegOverridePredefKey(HKEY_LOCAL_MACHINE, machine) == ERROR_SUCCESS &&
              RegOverridePredefKey(HKEY_CURRENT_USER, user) == ERROR_SUCCESS,
          "policy fixture redirection failed");
  auto set = [&](HKEY root, DWORD value) {
    HKEY key = nullptr;
    Require(RegCreateKeyExW(root, policy, 0, nullptr, REG_OPTION_VOLATILE,
                            KEY_SET_VALUE, nullptr, &key, nullptr) ==
                    ERROR_SUCCESS &&
                RegSetValueExW(key, L"SaveZoneInformation", 0, REG_DWORD,
                               reinterpret_cast<const BYTE*>(&value),
                               sizeof(value)) == ERROR_SUCCESS,
            "policy fixture value unavailable");
    RegCloseKey(key);
  };
  Require(WindowsDownloadMarksAllowed(), "marks are off without any policy");
  set(HKEY_CURRENT_USER, 1);
  Require(!WindowsDownloadMarksAllowed(), "user policy 1 did not turn marks off");
  set(HKEY_CURRENT_USER, 2);
  Require(WindowsDownloadMarksAllowed(), "user policy 2 turned marks off");
  set(HKEY_LOCAL_MACHINE, 1);
  Require(!WindowsDownloadMarksAllowed(), "machine policy 1 did not turn marks off");
}
}  // namespace
int main() {
  if (FAILED(OleInitialize(nullptr))) return 1;
  struct Com {
    ~Com() { OleUninitialize(); }
  } com;
  HWND window = CreateWindowExW(0, L"STATIC", L"Desktop services fixture",
                                WS_OVERLAPPEDWINDOW, 0, 0, 100, 100, nullptr,
                                nullptr, GetModuleHandleW(nullptr), nullptr);
  if (!window) return 1;
  try {
    Exports();
    SaveNames();
    DownloadPolicy();
    Transfers();
    Selections();
    ClipboardImages();
    Drops(window);
    SynchronousDrops(window);
    if (Utf8(Wide("\xf0\x9f\x9a\x80")) != "\xf0\x9f\x9a\x80") throw 1;
    bool failed = false;
    try {
      Wide("\xc0\x80");
    } catch (const StoreFailure&) {
      failed = true;
    }
    if (!failed) throw 1;
    for (const auto* url :
         {"file:///private", "http://example.invalid",
          "https://user@example.invalid", "https://example.invalid\r\n"}) {
      failed = false;
      try {
        OpenBrowser(url);
      } catch (const StoreFailure&) {
        failed = true;
      }
      if (!failed) throw 1;
    }
    // Exercise repeated OLE registration/detach without displaying a dialog or
    // changing the clipboard, registry, notification center or user files.
    for (int i = 0; i < 3; ++i) {
      WindowsFiles files(window, window, [](FileResult, DropContext) {});
      files.SetDropContext(DropContext{"fixture", i});
      files.Poll();
      files.SetDropContext(std::nullopt);
      files.Dispose();
      files.Dispose();
    }
    DestroyWindow(window);
  } catch (...) {
    DestroyWindow(window);
    std::cerr << "Native shell/files fixture failed.\n";
    return 1;
  }
  std::cout << "Windows UTF, URL rejection, export replacement and download "
               "marks, virtual-file, bitmap and file-list decoding, OLE "
               "attachment, drop context fencing and asynchronous cleanup passed.\n";
}

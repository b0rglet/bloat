#define WIN32_LEAN_AND_MEAN
#include <windows.h>

#include "windows_files.h"
#include "windows_file_selection.h"
#include "windows_data_transfer.h"
#include "windows_shell.h"
#include <aclapi.h>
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
using namespace desktop_services;

namespace desktop_services {
struct WindowsFilesTestAccess {
  static bool Drop(WindowsFiles& files, IDataObject* object) {
    return files.AcceptDrop(object);
  }
  static FileResult Save(
      const std::filesystem::path& path, const StoreBytes& bytes,
      const std::atomic_bool& alive,
      std::function<bool(void*, const StoreBytes&)> write = {},
      std::function<bool(void*)> flush = {}) {
    return WindowsFiles::SaveToPath(path.wstring(), bytes, alive,
                                    {std::move(write), std::move(flush)});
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
  // Streams and protected DACLs require a filesystem with those capabilities.
  wchar_t volume[32768];
  DWORD flags = 0;
  Require(GetVolumePathNameW(root.c_str(), volume, 32768) &&
              GetVolumeInformationW(volume, nullptr, 0, nullptr, nullptr,
                                    &flags, nullptr, 0),
          "export fixture volume inspection failed");
  if (flags & FILE_NAMED_STREAMS) {
    const auto stream = std::filesystem::path(target.wstring() + L":fixture");
    SavedBytes(stream, {4, 2});
    const auto result = WindowsFilesTestAccess::Save(target, replacement, alive);
    failed(result);
    Require(result.error.find("additional file streams") != std::string::npos &&
                SavedBytes(stream) == StoreBytes({4, 2}),
            "export lost an alternate stream or gave an unclear refusal");
    Require(DeleteFileW(stream.c_str()), "export stream fixture cleanup failed");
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
    *value = TRUE;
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
      if (failed || files.size() != 1 || files[0].name != "virtual.txt" ||
          files[0].bytes != payload || (mode == Mode::kStream && reads != 2) ||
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
    Transfers();
    Selections();
    Drops(window);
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
  std::cout << "Windows UTF, URL rejection, virtual-file decoding, OLE "
               "attachment, drop context fencing and asynchronous cleanup passed.\n";
}

#define WIN32_LEAN_AND_MEAN
#include <windows.h>

#include "windows_files.h"
#include "windows_file_selection.h"
#include "windows_data_transfer.h"
#include "windows_shell.h"
#include <atomic>
#include <cstring>
#include <iostream>
#include <ole2.h>
#include <shlobj.h>
#include <thread>
using namespace desktop_services;

namespace desktop_services {
struct WindowsFilesTestAccess {
  static bool Drop(WindowsFiles& files, IDataObject* object) {
    return files.AcceptDrop(object);
  }
};
}  // namespace desktop_services

namespace {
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
        result.effect != (mode == 2 ? DROPEFFECT_COPY : DROPEFFECT_NONE))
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

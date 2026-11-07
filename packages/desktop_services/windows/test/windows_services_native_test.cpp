#define WIN32_LEAN_AND_MEAN
#include <windows.h>

#include "windows_files.h"
#include "windows_data_transfer.h"
#include "windows_shell.h"
#include <atomic>
#include <iostream>
#include <ole2.h>
#include <thread>
using namespace desktop_services;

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
  HRESULT STDMETHODCALLTYPE GetData(FORMATETC*, STGMEDIUM*) override {
    return E_NOTIMPL;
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
  std::cout << "Windows UTF, URL rejection, OLE attachment and asynchronous "
               "cleanup passed.\n";
}

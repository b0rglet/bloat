#ifndef DESKTOP_SERVICES_WINDOWS_DATA_TRANSFER_H_
#define DESKTOP_SERVICES_WINDOWS_DATA_TRANSFER_H_

#include <windows.h>
#include <shldisp.h>
#include <winrt/base.h>
#include <atomic>
#include <memory>

namespace desktop_services {
// An OLE async extraction owns its producer until background work has ended.
// The last shared reference schedules cleanup in the originating apartment,
// even if the worker never initializes COM or the Flutter engine is disposed.
class WindowsDataTransfer {
 public:
  static std::shared_ptr<WindowsDataTransfer> Begin(IDataObject* object);
  ~WindowsDataTransfer();
  // Called once in the worker's initialized COM apartment.
  winrt::com_ptr<IDataObject> Unmarshal();
  void Complete() { result_ = S_OK; }

 private:
  WindowsDataTransfer() = default;
  static LRESULT CALLBACK WindowProc(HWND, UINT, WPARAM, LPARAM);
  static void Release(WindowsDataTransfer* transfer);
  HWND window_ = nullptr;
  DWORD owner_ = GetCurrentThreadId();
  winrt::com_ptr<IDataObjectAsyncCapability> producer_;
  winrt::com_ptr<IStream> stream_;
  HRESULT result_ = E_ABORT;
  bool started_ = false, unmarshalled_ = false;
  std::atomic_bool released_{false};
};
}  // namespace desktop_services
#endif

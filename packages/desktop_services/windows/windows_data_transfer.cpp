#define WIN32_LEAN_AND_MEAN
#include <windows.h>

#include "windows_data_transfer.h"

namespace desktop_services {
namespace {
constexpr UINT kComplete = WM_APP + 58;
}
std::shared_ptr<WindowsDataTransfer> WindowsDataTransfer::Begin(
    IDataObject* object) {
  auto transfer =
      std::unique_ptr<WindowsDataTransfer>(new WindowsDataTransfer());
  winrt::check_hresult(
      object->QueryInterface(IID_PPV_ARGS(transfer->producer_.put())));
  WNDCLASSW cls{};
  cls.lpfnWndProc = WindowProc;
  cls.hInstance = GetModuleHandleW(nullptr);
  cls.lpszClassName = L"DesktopServices.DataTransfer";
  if (!RegisterClassW(&cls) && GetLastError() != ERROR_CLASS_ALREADY_EXISTS)
    winrt::throw_last_error();
  transfer->window_ =
      CreateWindowExW(0, cls.lpszClassName, L"", 0, 0, 0, 0, 0, HWND_MESSAGE,
                      nullptr, cls.hInstance, transfer.get());
  if (!transfer->window_) winrt::throw_last_error();
  winrt::check_hresult(CoMarshalInterThreadInterfaceInStream(
      IID_IDataObject, object, transfer->stream_.put()));
  winrt::check_hresult(transfer->producer_->StartOperation(nullptr));
  transfer->started_ = true;
  return {transfer.release(), Release};
}
winrt::com_ptr<IDataObject> WindowsDataTransfer::Unmarshal() {
  winrt::com_ptr<IDataObject> object;
  // Keep the packet for owner-apartment cleanup if unmarshalling fails. A
  // successful CoUnmarshalInterface releases the packet's reference itself.
  winrt::check_hresult(
      CoUnmarshalInterface(stream_.get(), IID_IDataObject, object.put_void()));
  unmarshalled_ = true;
  return object;
}
void WindowsDataTransfer::Release(WindowsDataTransfer* transfer) {
  if (GetCurrentThreadId() == transfer->owner_) {
    delete transfer;
    return;
  }
  transfer->released_.store(true, std::memory_order_release);
  // This window belongs to the platform apartment, not to Flutter. A sent
  // notification wakes its normal message loop without blocking this worker.
  SendNotifyMessageW(transfer->window_, kComplete, 0, 0);
}
LRESULT CALLBACK WindowsDataTransfer::WindowProc(HWND window, UINT message,
                                                 WPARAM wparam, LPARAM lparam) {
  auto* transfer = reinterpret_cast<WindowsDataTransfer*>(
      GetWindowLongPtrW(window, GWLP_USERDATA));
  if (message == WM_NCCREATE) {
    transfer = static_cast<WindowsDataTransfer*>(
        reinterpret_cast<CREATESTRUCTW*>(lparam)->lpCreateParams);
    SetWindowLongPtrW(window, GWLP_USERDATA,
                      reinterpret_cast<LONG_PTR>(transfer));
  }
  if (message == kComplete && transfer &&
      transfer->released_.load(std::memory_order_acquire)) {
    delete transfer;
    return 0;
  }
  return DefWindowProcW(window, message, wparam, lparam);
}
WindowsDataTransfer::~WindowsDataTransfer() {
  if (window_) DestroyWindow(window_);
  if (started_)
    producer_->EndOperation(
        result_, nullptr, result_ == S_OK ? DROPEFFECT_COPY : DROPEFFECT_NONE);
  if (stream_ && !unmarshalled_) {
    stream_->Seek({}, STREAM_SEEK_SET, nullptr);
    CoReleaseMarshalData(stream_.get());
  }
}
}  // namespace desktop_services

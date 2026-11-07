#define WIN32_LEAN_AND_MEAN
#include <windows.h>

#include "windows_files.h"
#include "windows_shell.h"
#include <iostream>
#include <ole2.h>
using namespace desktop_services;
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
  std::cout
      << "Windows UTF, URL rejection and OLE attachment/disposal passed.\n";
}

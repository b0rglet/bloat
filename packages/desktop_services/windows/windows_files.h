#ifndef DESKTOP_SERVICES_WINDOWS_WINDOWS_FILES_H_
#define DESKTOP_SERVICES_WINDOWS_WINDOWS_FILES_H_
#include "protected_store.h"
#include <atomic>
#include <functional>
namespace desktop_services {
struct NativeFile {
  std::string name, mime;
  StoreBytes bytes;
};
struct FileResult {
  std::vector<NativeFile> files;
  bool cancelled = false;
  std::string error;
};
struct DropContext {
  std::string context;
  std::int64_t epoch;
};
// COM dialogs, clipboard and drops. Completion runs only when Poll is called
// on the platform thread; workers never call Flutter and outlive disposal
// safely.
class WindowsFiles {
 public:
  using Completion = std::function<void(FileResult)>;
  using Drop = std::function<void(FileResult, DropContext)>;
  WindowsFiles(void* parent, void* view, Drop drop);
  ~WindowsFiles();
  bool Pick(Completion completion);
  bool Paste(Completion completion);
  bool Save(std::string name, StoreBytes bytes, Completion completion);
  void SetDropContext(std::optional<DropContext> context);
  void SetSuspended(bool suspended);
  void Poll();
  void Dispose();

 private:
  friend struct WindowsFilesTestAccess;
  struct SaveOperations {
    std::function<bool(void*, const StoreBytes&)> write;
    std::function<bool(void*)> flush;
  };
  static FileResult SaveToPath(const std::wstring& path, const StoreBytes& bytes,
                               const std::atomic_bool& alive,
                               const SaveOperations& operations);
  bool AcceptDrop(void* object);
  struct Impl;
  std::unique_ptr<Impl> impl_;
};
}  // namespace desktop_services
#endif

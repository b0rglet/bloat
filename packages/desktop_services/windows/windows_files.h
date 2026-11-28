#ifndef DESKTOP_SERVICES_WINDOWS_WINDOWS_FILES_H_
#define DESKTOP_SERVICES_WINDOWS_WINDOWS_FILES_H_
#include "protected_store.h"
#include <atomic>
#include <functional>
namespace desktop_services {
struct NativeFileSource {
  virtual ~NativeFileSource() = default;
  virtual std::uint64_t Size() const = 0;
  virtual StoreBytes Read(std::uint64_t offset, std::uint32_t length) = 0;
};
struct NativeFile {
  std::string name, mime;
  StoreBytes bytes;
  std::shared_ptr<NativeFileSource> source{};
  std::string id{};
  std::uint64_t size = 0;
  // Made from image data the producer supplied (PNG or a bitmap), not from a
  // file. A paste reports it as "clipboardImage".
  bool clipboard_image = false;
};
struct FileResult {
  std::vector<NativeFile> files;
  bool cancelled = false;
  std::string error;
  std::string transfer{};
  enum class Status { kSucceeded, kCancelled, kFailed };
  Status status() const {
    if (!error.empty()) return Status::kFailed;
    return cancelled ? Status::kCancelled : Status::kSucceeded;
  }
};
struct DropContext {
  std::string context;
  std::int64_t epoch;
};
// The name offered in a Save dialog for a file someone else named: characters
// Windows forbids in file names become '_', trailing dots and spaces are
// dropped and a reserved device name (CON, NUL, COM1, ...) gets a '_' prefix,
// so that saving with the suggestion does not fail.
std::wstring WindowsSaveName(std::wstring name);
// False when policy turns off the Internet-zone mark on saved attachments
// (SaveZoneInformation = 1, machine or user).
bool WindowsDownloadMarksAllowed();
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
  bool BeginSave(std::string name, Completion completion);
  bool UpdateSave(std::string operation, std::string id, StoreBytes bytes,
                  Completion completion);
  bool ReadSource(std::string id, std::uint64_t offset, std::uint32_t length,
                  bool close, Completion completion);
  void SetDropContext(std::optional<DropContext> context);
  void SetSuspended(bool suspended);
  void Poll();
  void Dispose();

 private:
  friend struct WindowsFilesTestAccess;
  // Runs an operation in the lane that dialogs, drops and pastes use, so a
  // fixture can hold that lane the way an open dialog does.
  bool StartInteractive(std::function<FileResult()> operation,
                        Completion completion);
  struct SaveOperations {
    std::function<bool(void*, const StoreBytes&)> write;
    std::function<bool(void*)> flush;
    // Stands in for the by-handle rename that replaces an existing file.
    std::function<bool(void*, const std::wstring&)> replace{};
    // Overrides the system policy on marking saved files as downloaded.
    std::optional<bool> mark{};
    // Stands in for the volume's reported capabilities (FILE_NAMED_STREAMS,
    // FILE_PERSISTENT_ACLS) of the file behind a handle.
    std::function<std::optional<std::uint32_t>(void*)> volume{};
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

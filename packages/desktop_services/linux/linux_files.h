#ifndef DESKTOP_SERVICES_LINUX_LINUX_FILES_H_
#define DESKTOP_SERVICES_LINUX_LINUX_FILES_H_

#include <gtk/gtk.h>

#include <cstdint>
#include <functional>
#include <memory>
#include <optional>
#include <string>
#include <utility>
#include <vector>

namespace desktop_services {

// A selected file. Small clipboard images carry their bytes; every other file
// is an open, registered source that Dart reads in chunks by `id`.
struct LinuxFile {
  std::string name, mime;
  std::vector<std::uint8_t> bytes;
  std::string id;
  std::uint64_t size = 0;
  // Made from clipboard image data, not a file the user copied.
  bool clipboard_image = false;
};

struct LinuxFileResult {
  enum class Status { kSucceeded, kCancelled, kFailed };
  Status status = Status::kSucceeded;
  std::string error;
  std::vector<LinuxFile> files;
  std::optional<std::string> clipboard_text;
  std::string transfer;  // An open export's identifier.
  static LinuxFileResult Failed(std::string message) {
    LinuxFileResult result;
    result.status = Status::kFailed;
    result.error = std::move(message);
    return result;
  }
  static LinuxFileResult Cancelled() {
    LinuxFileResult result;
    result.status = Status::kCancelled;
    return result;
  }
};

struct LinuxDropContext {
  std::string context;
  std::int64_t epoch = 0;
  bool operator==(const LinuxDropContext&) const = default;
};

enum class LinuxSaveOperation { kWrite, kCommit, kCancel };

// GTK file dialogs, clipboard files/images, drops and atomic exports. Dialogs,
// pastes and drops run one at a time, in request order; source reads and
// export updates run one at a time in their own order, so a dialog left open
// does not stall a transfer. File I/O runs on GLib worker threads. Every method
// and completion runs on the creating GLib main context. Completions run
// exactly once, including with kCancelled on disposal.
class LinuxFiles {
 public:
  static constexpr std::uint64_t kMaxBytes = 16 * 1024 * 1024;
  static constexpr std::size_t kMaxCount = 4;
  static constexpr std::size_t kMaxChunk = 256 * 1024;
  static constexpr std::size_t kMaxClipboardBytes = 256 * 1024 * 1024;
  static constexpr std::size_t kMaxOpenSources = 64;

  using Completion = std::function<void(LinuxFileResult)>;
  using Drop = std::function<void(LinuxFileResult, LinuxDropContext)>;
  // Paths the user chose, or nullopt if they cancelled. Production uses the
  // desktop's native file chooser; tests supply their own selections.
  using ChooserReply = std::function<void(std::optional<std::vector<std::string>>)>;
  using Chooser = std::function<void(GtkWindow* parent, bool save,
                                     const std::string& suggested, ChooserReply reply)>;

  // `parent` owns dialogs and `drop_target` accepts file drops; either may be
  // null. Neither is retained beyond its lifetime.
  LinuxFiles(GtkWindow* parent, GtkWidget* drop_target, Drop drop,
             Chooser chooser = NativeChooser());
  ~LinuxFiles();
  LinuxFiles(const LinuxFiles&) = delete;
  LinuxFiles& operator=(const LinuxFiles&) = delete;

  // False when disposed. The completion then never runs.
  bool Pick(Completion completion);
  bool Paste(Completion completion);
  bool Save(std::string name, std::vector<std::uint8_t> bytes, Completion completion);
  bool BeginSave(std::string name, Completion completion);
  bool UpdateSave(LinuxSaveOperation operation, std::string id,
                  std::vector<std::uint8_t> bytes, Completion completion);
  bool ReadSource(std::string id, std::uint64_t offset, std::uint32_t length,
                  bool close, Completion completion);
  // Null refuses drops. A drop is delivered only if the context that accepted
  // it is still current when its files have been opened.
  void SetDropContext(std::optional<LinuxDropContext> context);
  // The URIs of an accepted drop, as if received now from the drop target.
  void DropUris(std::vector<std::string> uris);
  // Terminal: closes sources and removes unfinished exports.
  void Dispose();

  static Chooser NativeChooser();

 private:
  struct State;
  std::shared_ptr<State> state_;
};

// Called once quit has committed. This can block on the destination filesystem.
void DiscardUnpublishedExports();
bool HasUnpublishedExports();

// Test hook: while set, publishing a new file behaves as on a filesystem with
// neither no-replace renames nor hard links. Never set outside tests.
void SimulateLinklessFilesystemForTesting(bool enabled);

// Display name and MIME type for a local path, as attached files report them.
std::string FileDisplayName(const std::string& path);
std::string FileMimeType(const std::string& name);

}  // namespace desktop_services
#endif

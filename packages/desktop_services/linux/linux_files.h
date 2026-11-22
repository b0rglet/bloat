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
};

struct LinuxFileResult {
  enum class Status { kSucceeded, kCancelled, kFailed };
  Status status = Status::kSucceeded;
  std::string error;
  std::vector<LinuxFile> files;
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

// GTK file dialogs, clipboard files/images, drops and atomic exports. One
// operation runs at a time, in request order; file I/O runs on GLib worker
// threads. Every method and completion runs on the creating GLib main context.
// Completions run exactly once, including with kCancelled on disposal.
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

  // False when disposed. The completion then never runs. A non-null `parent`
  // owns this request's dialog instead of the default parent, if it still
  // exists when the dialog opens.
  bool Pick(Completion completion, GtkWindow* parent = nullptr);
  bool Paste(Completion completion);
  bool Save(std::string name, std::vector<std::uint8_t> bytes, Completion completion,
            GtkWindow* parent = nullptr);
  bool BeginSave(std::string name, Completion completion, GtkWindow* parent = nullptr);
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

// Removes every named staging file of an unfinished export. Safe from any
// thread; for application shutdown, after which the process exits without
// running destructors. Unnamed (O_TMPFILE) exports need no cleanup. With
// `wait` false it gives up instead of blocking on another thread, and
// returns false then.
bool DiscardUnpublishedExports(bool wait = true);

// Display name and MIME type for a local path, as attached files report them.
std::string FileDisplayName(const std::string& path);
std::string FileMimeType(const std::string& name);

}  // namespace desktop_services
#endif

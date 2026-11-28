#include "linux_files.h"

#include <fcntl.h>
#include <sys/stat.h>
#ifdef __linux__
#include <sys/xattr.h>
#endif
#include <unistd.h>

#include <algorithm>
#include <atomic>
#include <cerrno>
#include <map>
#include <mutex>
#include <set>
#include <stdexcept>
#include <utility>

#include "file_operation_queue.h"

namespace desktop_services {
namespace {

struct FileFailure {
  std::string message;
};

class Source {
 public:
  virtual ~Source() = default;
  virtual std::uint64_t Size() const = 0;
  virtual std::vector<std::uint8_t> Read(std::uint64_t offset, std::uint32_t length) = 0;
};

// The descriptor opened at selection time, so later reads see that file even
// if its path is renamed or replaced.
class DescriptorSource final : public Source {
 public:
  DescriptorSource(int fd, std::uint64_t size) : fd_(fd), size_(size) {}
  ~DescriptorSource() override { close(fd_); }
  std::uint64_t Size() const override { return size_; }
  std::vector<std::uint8_t> Read(std::uint64_t offset, std::uint32_t length) override {
    if (length == 0 || length > LinuxFiles::kMaxChunk || offset >= size_ || length > size_ - offset)
      throw FileFailure{"Invalid file read range."};
    std::vector<std::uint8_t> bytes(length);
    std::size_t done = 0;
    while (done < length) {
      const auto read = pread(fd_, bytes.data() + done, length - done,
                              static_cast<off_t>(offset + done));
      if (read < 0 && errno == EINTR) continue;
      if (read <= 0) throw FileFailure{"Could not read the selected file."};
      done += static_cast<std::size_t>(read);
    }
    return bytes;
  }

 private:
  int fd_;
  std::uint64_t size_;
};

class MemorySource final : public Source {
 public:
  explicit MemorySource(std::vector<std::uint8_t> bytes) : bytes_(std::move(bytes)) {}
  std::uint64_t Size() const override { return bytes_.size(); }
  std::vector<std::uint8_t> Read(std::uint64_t offset, std::uint32_t length) override {
    if (length == 0 || length > LinuxFiles::kMaxChunk || offset >= bytes_.size() ||
        length > bytes_.size() - offset)
      throw FileFailure{"Invalid clipboard read range."};
    const auto start = bytes_.begin() + static_cast<std::ptrdiff_t>(offset);
    return {start, start + length};
  }

 private:
  std::vector<std::uint8_t> bytes_;
};

// Named staging files that exist now, so application shutdown can remove
// them; the process then exits without running destructors.
std::mutex& StagingMutex() {
  static std::mutex mutex;
  return mutex;
}

std::set<std::string>& StagingNames() {
  static std::set<std::string> names;
  return names;
}

// Plaintext is staged in the destination's folder and published only by a
// successful commit. On Linux it is an unnamed O_TMPFILE file, so a quit or
// crash before the commit leaves nothing behind. Otherwise it is a named
// hidden file, which destruction and application shutdown remove.
struct Export {
  std::string path, directory, staging;
  int fd = -1;
  bool anonymous = false;
  std::optional<struct stat> original;
  bool published = false;
  void Name(std::string name) {
    staging = std::move(name);
    std::lock_guard lock(StagingMutex());
    StagingNames().insert(staging);
  }
  ~Export() {
    if (fd >= 0) close(fd);
    if (staging.empty()) return;
    if (!published) unlink(staging.c_str());
    std::lock_guard lock(StagingMutex());
    StagingNames().erase(staging);
  }
};

struct Registry {
  std::mutex mutex;
  std::map<std::string, std::shared_ptr<Source>> readers;
  std::map<std::string, std::shared_ptr<Export>> writers;
};

// A worker result before registration. Sources align with result.files; a
// null source means the file carries its bytes.
struct Outcome {
  LinuxFileResult result;
  std::vector<std::shared_ptr<Source>> sources;
  std::shared_ptr<Export> writer;
  static Outcome Of(LinuxFileResult result) { return Outcome{std::move(result), {}, nullptr}; }
};

std::shared_ptr<Source> OpenSource(const std::string& path) {
  int fd;
  // Non-blocking, so a FIFO cannot stall the worker before it is refused.
  do fd = open(path.c_str(), O_RDONLY | O_CLOEXEC | O_NOCTTY | O_NONBLOCK);
  while (fd < 0 && errno == EINTR);
  if (fd < 0) throw FileFailure{"The selected file could not be opened."};
  struct stat info {};
  if (fstat(fd, &info) != 0) {
    close(fd);
    throw FileFailure{"The selected file could not be opened."};
  }
  if (S_ISDIR(info.st_mode)) {
    close(fd);
    throw FileFailure{"Folders cannot be attached."};
  }
  if (!S_ISREG(info.st_mode) || info.st_size <= 0) {
    close(fd);
    throw FileFailure{"Choose a nonempty regular file."};
  }
  return std::make_shared<DescriptorSource>(fd, static_cast<std::uint64_t>(info.st_size));
}

Outcome OpenFiles(const std::vector<std::string>& paths) {
  if (paths.size() > LinuxFiles::kMaxCount) throw FileFailure{"Choose at most four files."};
  Outcome outcome;
  for (const auto& path : paths) {
    LinuxFile file;
    file.name = FileDisplayName(path);
    file.mime = FileMimeType(file.name);
    outcome.sources.push_back(OpenSource(path));
    outcome.result.files.push_back(std::move(file));
  }
  return outcome;
}

// Small clipboard images cross the channel directly; larger ones are read in
// chunks like files.
Outcome ClipboardImage(std::vector<std::uint8_t> png) {
  if (png.empty()) throw FileFailure{"Clipboard image could not be read."};
  if (png.size() > LinuxFiles::kMaxClipboardBytes)
    throw FileFailure{"Clipboard image exceeds its safe memory limit. Save it as a file, then attach that file."};
  Outcome outcome;
  LinuxFile file;
  file.name = "clipboard.png";
  file.mime = "image/png";
  file.clipboard_image = true;
  if (png.size() <= LinuxFiles::kMaxBytes) {
    file.bytes = std::move(png);
    outcome.sources.push_back(nullptr);
  } else {
    outcome.sources.push_back(std::make_shared<MemorySource>(std::move(png)));
  }
  outcome.result.files.push_back(std::move(file));
  return outcome;
}

// Local paths from a URI list, ignoring comments and blank lines.
std::vector<std::string> LocalPaths(const std::vector<std::string>& uris) {
  std::vector<std::string> paths;
  for (const auto& uri : uris) {
    if (uri.empty() || uri[0] == '#') continue;
    if (paths.size() == LinuxFiles::kMaxCount) throw FileFailure{"Choose at most four files."};
    g_autofree char* host = nullptr;
    g_autofree char* path = g_filename_from_uri(uri.c_str(), &host, nullptr);
    // Some sources name this computer explicitly, as "localhost" or its host
    // name. Any other host is another computer.
    if (path == nullptr || (host != nullptr && g_ascii_strcasecmp(host, "localhost") != 0 &&
                            g_ascii_strcasecmp(host, g_get_host_name()) != 0))
      throw FileFailure{"Only files on this computer can be attached."};
    paths.emplace_back(path);
  }
  return paths;
}

// A copied web link is offered as a URI list too; pasting it is text.
std::optional<std::string> LinkText(const std::vector<std::string>& uris) {
  std::string text;
  for (const auto& uri : uris) {
    if (uri.empty() || uri[0] == '#') continue;
    g_autofree char* scheme = g_uri_parse_scheme(uri.c_str());
    if (!scheme || (g_ascii_strcasecmp(scheme, "http") && g_ascii_strcasecmp(scheme, "https") &&
                    g_ascii_strcasecmp(scheme, "mailto") && g_ascii_strcasecmp(scheme, "matrix")))
      return std::nullopt;
    if (!text.empty()) text += '\n';
    text += uri;
  }
  return text.empty() ? std::nullopt : std::optional(std::move(text));
}

std::string RandomIdentifier() {
  g_autofree char* value = g_uuid_string_random();
  return value;
}

void WriteAll(int fd, const std::uint8_t* data, std::size_t size) {
  while (size > 0) {
    const auto written = write(fd, data, size);
    if (written < 0 && errno == EINTR) continue;
    if (written <= 0) throw FileFailure{"Could not write the file export."};
    data += written;
    size -= static_cast<std::size_t>(written);
  }
}

bool SameDestination(const struct stat& a, const struct stat& b) {
  if (a.st_dev != b.st_dev || a.st_ino != b.st_ino || a.st_nlink != b.st_nlink ||
      a.st_uid != b.st_uid || a.st_gid != b.st_gid || a.st_mode != b.st_mode)
    return false;
#ifdef __APPLE__
  return a.st_ctimespec.tv_sec == b.st_ctimespec.tv_sec && a.st_ctimespec.tv_nsec == b.st_ctimespec.tv_nsec;
#else
  return a.st_ctim.tv_sec == b.st_ctim.tv_sec && a.st_ctim.tv_nsec == b.st_ctim.tv_nsec;
#endif
}

#ifdef __linux__
// Copy the kernel's POSIX access ACL unchanged. Removing an inherited ACL is
// equally important when the original file had only its basic mode bits.
void CopyAccessAcl(const std::string& path, const struct stat& original, int destination) {
  constexpr char attribute[] = "system.posix_acl_access";
  const FileFailure failure{"The destination's access controls could not be preserved. Choose another filename."};
  const int source = open(path.c_str(), O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW | O_NOCTTY);
  if (source < 0) throw failure;
  struct stat current {};
  bool copied = false;
  if (fstat(source, &current) == 0 && SameDestination(current, original)) {
    // Linux limits a single extended attribute to 64 KiB.
    std::uint8_t acl[65536];
    const auto size = fgetxattr(source, attribute, acl, sizeof(acl));
    if (size >= 0) {
      copied = fsetxattr(destination, attribute, acl, static_cast<std::size_t>(size), 0) == 0;
    } else if (errno == ENODATA || errno == ENOTSUP) {
      copied = fremovexattr(destination, attribute) == 0 || errno == ENODATA || errno == ENOTSUP;
    }
  }
  close(source);
  if (!copied) throw failure;
}
#endif

// Set by SimulateLinklessFilesystemForTesting.
std::atomic<bool> simulate_linkless{false};

#ifdef __linux__
int RenameNoReplace(const char* from, const char* to) {
  if (simulate_linkless) {
    errno = EINVAL;  // As 9p and FUSE without rename flags report.
    return -1;
  }
  return renameat2(AT_FDCWD, from, AT_FDCWD, to, RENAME_NOREPLACE);
}
#endif

int HardLink(const char* from, const char* to) {
  if (simulate_linkless) {
    errno = EPERM;  // As FAT and other filesystems without hard links report.
    return -1;
  }
  return link(from, to);
}

// Errors from link() that mean the filesystem cannot make hard links at all.
bool LinksUnsupported(int error) {
#if EOPNOTSUPP != ENOTSUP
  if (error == EOPNOTSUPP) return true;
#endif
  return error == EPERM || error == ENOTSUP || error == ENOSYS || error == EMLINK;
}

bool SameFile(const struct stat& a, const struct stat& b) {
  return a.st_dev == b.st_dev && a.st_ino == b.st_ino;
}

// Publishes a named staging file at a new destination on a filesystem with
// neither no-replace renames nor hard links (some FUSE and 9p mounts). The
// destination is reserved by creating an empty placeholder with O_EXCL, which
// fails if anything exists there, and the staging file is then renamed over
// that placeholder. Residual race: rename() cannot be told to replace only the
// placeholder. It is checked to still be ours just before the rename, so a file
// that another process puts there instead (after deleting our new, empty
// placeholder) in the few system calls between that check and the rename would
// be replaced. Until the rename, other programs can see an empty file there; a
// failure removes the placeholder, but a crash in between can leave it behind.
void PublishOverPlaceholder(Export& writer) {
  const FileFailure failure{"The completed file could not be saved at the selected destination."};
  int placeholder;
  do placeholder = open(writer.path.c_str(), O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW | O_NOCTTY,
                        0600);
  while (placeholder < 0 && errno == EINTR);
  if (placeholder < 0) throw failure;  // Including EEXIST: never overwrite.
  struct stat reserved {};
  const bool described = fstat(placeholder, &reserved) == 0;
  close(placeholder);
  auto ours = [&] {
    struct stat current {};
    return described && lstat(writer.path.c_str(), &current) == 0 && SameFile(current, reserved);
  };
  if (ours() && rename(writer.staging.c_str(), writer.path.c_str()) == 0) {
    writer.published = true;
    return;
  }
  if (ours()) unlink(writer.path.c_str());
  throw failure;
}

std::string StagingPath(const std::string& directory) {
  return directory + (directory == "/" ? "" : "/") + ".bloat-export-" + RandomIdentifier() + ".tmp";
}

std::shared_ptr<Export> OpenExport(const std::string& path) {
  const auto slash = path.rfind('/');
  if (path.empty() || path[0] != '/' || slash + 1 == path.size())
    throw FileFailure{"Choose a regular file as the destination."};
  auto writer = std::make_shared<Export>();
  writer->path = path;
  writer->directory = slash == 0 ? "/" : path.substr(0, slash);
  struct stat previous {};
  const bool replacing = lstat(path.c_str(), &previous) == 0;
  if (!replacing && errno != ENOENT)
    throw FileFailure{"The selected destination could not be inspected."};
  if (replacing) {
    if (S_ISLNK(previous.st_mode))
      throw FileFailure{"This destination is a link. Choose another filename."};
    if (!S_ISREG(previous.st_mode)) throw FileFailure{"Choose a regular file as the destination."};
    writer->original = previous;
    // Renaming over a file with other links would silently separate them.
    if (previous.st_nlink > 1)
      throw FileFailure{"This destination has other hard links. Choose another filename."};
  }
  const mode_t mode = replacing ? 0600 : 0666;
#ifdef __linux__
  // Publishing an unnamed file links it through /proc/self/fd. Filesystems
  // without O_TMPFILE (such as FAT, exFAT and NFS) use a named staging file.
  if (access("/proc/self/fd", X_OK) == 0) {
    writer->fd = open(writer->directory.c_str(), O_TMPFILE | O_WRONLY | O_CLOEXEC, mode);
    writer->anonymous = writer->fd >= 0;
  }
#endif
  // O_EXCL never truncates a colliding file. A replaced file's owner, group and
  // permissions are applied before any plaintext is written.
  for (int attempt = 0; attempt < 32 && writer->fd < 0; ++attempt) {
    auto name = StagingPath(writer->directory);
    writer->fd = open(name.c_str(), O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW | O_NOCTTY,
                      mode);
    if (writer->fd >= 0) writer->Name(std::move(name));
    else if (errno != EEXIST) break;
  }
  if (writer->fd < 0) throw FileFailure{"A temporary file could not be created in the selected folder."};
  if (replacing) {
    const bool owner = previous.st_uid == geteuid() ||
                       fchown(writer->fd, previous.st_uid, static_cast<gid_t>(-1)) == 0;
    if (!owner || fchown(writer->fd, static_cast<uid_t>(-1), previous.st_gid) != 0 ||
        fchmod(writer->fd, previous.st_mode & 0777) != 0)
      throw FileFailure{"The destination's permissions could not be preserved. Choose another filename."};
#ifdef __linux__
    CopyAccessAcl(path, previous, writer->fd);
#endif
  }
  return writer;
}

void CommitExport(Export& writer) {
  if (fsync(writer.fd) != 0) throw FileFailure{"The selected destination could not be fully saved."};
#ifdef __linux__
  if (writer.anonymous) {
    const auto unnamed = "/proc/self/fd/" + std::to_string(writer.fd);
    if (writer.original) {
      // Name the completed file beside the destination, then replace it below.
      for (int attempt = 0; attempt < 32 && writer.staging.empty(); ++attempt) {
        auto name = StagingPath(writer.directory);
        if (linkat(AT_FDCWD, unnamed.c_str(), AT_FDCWD, name.c_str(), AT_SYMLINK_FOLLOW) == 0)
          writer.Name(std::move(name));
        else if (errno != EEXIST) break;
      }
      if (writer.staging.empty())
        throw FileFailure{"The completed file could not replace the selected destination."};
    } else {
      // Linking fails if an entry was created since the save dialog; it is
      // never overwritten.
      if (linkat(AT_FDCWD, unnamed.c_str(), AT_FDCWD, writer.path.c_str(), AT_SYMLINK_FOLLOW) != 0)
        throw FileFailure{"The completed file could not be saved at the selected destination."};
      writer.published = true;
    }
  }
#endif
  const auto closed = close(writer.fd);
  writer.fd = -1;
  // A published file's data was already flushed by fsync.
  if (closed != 0 && !writer.published)
    throw FileFailure{"The selected destination could not be fully saved."};
  if (writer.published) {
    // The unnamed file was linked into place above.
  } else if (writer.original) {
    struct stat current {};
    if (lstat(writer.path.c_str(), &current) != 0 || !SameDestination(*writer.original, current))
      throw FileFailure{"The destination changed during export. Choose it again."};
    if (rename(writer.staging.c_str(), writer.path.c_str()) != 0)
      throw FileFailure{"The completed file could not replace the selected destination."};
    writer.published = true;
  } else {
    // An entry created since the save dialog must never be overwritten.
#ifdef __linux__
    if (RenameNoReplace(writer.staging.c_str(), writer.path.c_str()) == 0)
      writer.published = true;
    else if (errno != ENOSYS && errno != EINVAL && errno != ENOTSUP)
      throw FileFailure{"The completed file could not be saved at the selected destination."};
#endif
    if (!writer.published && HardLink(writer.staging.c_str(), writer.path.c_str()) != 0) {
      if (!LinksUnsupported(errno))
        throw FileFailure{"The completed file could not be saved at the selected destination."};
      PublishOverPlaceholder(writer);
    }
    // Unless renamed into place, destruction removes the staging name and
    // leaves the published link.
  }
  // Persist the new directory entry; the data is already durable.
  const int directory = open(writer.directory.c_str(), O_RDONLY | O_DIRECTORY | O_CLOEXEC);
  if (directory >= 0) {
    fsync(directory);
    close(directory);
  }
}

Outcome SaveToPath(const std::string& path, const std::vector<std::uint8_t>& bytes) {
  auto writer = OpenExport(path);
  WriteAll(writer->fd, bytes.data(), bytes.size());
  CommitExport(*writer);
  return {};
}

std::string SuggestedName(const std::string& name) {
  auto base = name.substr(name.find_last_of("/\\") == std::string::npos
                              ? 0 : name.find_last_of("/\\") + 1);
  base.erase(std::remove_if(base.begin(), base.end(),
                            [](unsigned char c) { return c < 0x20 || c == 0x7f; }),
             base.end());
  if (base.empty() || base == "." || base == ".." || base.size() > 255)
    throw FileFailure{"Invalid file name."};
  return base;
}

// Runs `work` on a GLib worker thread and `done` on the calling main context.
struct Job {
  std::function<Outcome()> work;
  Outcome outcome;
  std::function<void(Outcome)> done;
};

void RunInThread(std::function<Outcome()> work, std::function<void(Outcome)> done) {
  auto* job = new Job{std::move(work), {}, std::move(done)};
  GTask* task = g_task_new(nullptr, nullptr, [](GObject*, GAsyncResult* result, gpointer) {
    auto* job = static_cast<Job*>(g_task_get_task_data(G_TASK(result)));
    auto done = std::move(job->done);
    done(std::move(job->outcome));
  }, nullptr);
  g_task_set_task_data(task, job, [](gpointer data) { delete static_cast<Job*>(data); });
  g_task_run_in_thread(task, [](GTask* task, gpointer, gpointer data, GCancellable*) {
    auto* job = static_cast<Job*>(data);
    try {
      job->outcome = job->work();
    } catch (const FileFailure& failure) {
      job->outcome = Outcome::Of(LinuxFileResult::Failed(failure.message));
    } catch (...) {
      job->outcome = Outcome::Of(LinuxFileResult::Failed("The file operation failed."));
    }
    g_task_return_boolean(task, TRUE);
  });
  g_object_unref(task);
}

bool HasTarget(GdkAtom* targets, gint count, const char* name) {
  const auto atom = gdk_atom_intern(name, FALSE);
  for (gint i = 0; i < count; ++i)
    if (targets[i] == atom) return true;
  return false;
}

}  // namespace

void SimulateLinklessFilesystemForTesting(bool enabled) { simulate_linkless = enabled; }

bool HasUnpublishedExports() {
  std::unique_lock lock(StagingMutex(), std::try_to_lock);
  return !lock.owns_lock() || !StagingNames().empty();
}

void DiscardUnpublishedExports() {
  std::lock_guard lock(StagingMutex());
  for (const auto& name : StagingNames()) unlink(name.c_str());
  StagingNames().clear();
}

std::string FileDisplayName(const std::string& path) {
  g_autofree char* display = g_filename_display_basename(path.c_str());
  std::string name = display == nullptr ? "file" : display;
  for (auto& c : name)
    if (static_cast<unsigned char>(c) < 0x20 || c == 0x7f) c = '_';
  return name.empty() ? "file" : name;
}

std::string FileMimeType(const std::string& name) {
  auto lower = name;
  std::transform(lower.begin(), lower.end(), lower.begin(), [](unsigned char c) {
    return static_cast<char>(c >= 'A' && c <= 'Z' ? c + 32 : c);
  });
  const auto dot = lower.find_last_of('.');
  const auto ext = dot == std::string::npos ? std::string() : lower.substr(dot);
  // Stable types for common media, matching Windows; the shared MIME database
  // varies with installed packages.
  static const std::pair<const char*, const char*> kKnown[] = {
      {".png", "image/png"}, {".jpg", "image/jpeg"}, {".jpeg", "image/jpeg"},
      {".gif", "image/gif"}, {".webp", "image/webp"}, {".txt", "text/plain"},
      {".pdf", "application/pdf"}, {".mp4", "video/mp4"}, {".mp3", "audio/mpeg"},
      {".m4a", "audio/mp4"}, {".m4b", "audio/mp4"}, {".wav", "audio/wav"},
      {".wave", "audio/wav"}, {".flac", "audio/flac"}, {".ogg", "audio/ogg"},
      {".oga", "audio/ogg"}, {".opus", "audio/ogg"}, {".aac", "audio/aac"},
      {".aif", "audio/aiff"}, {".aiff", "audio/aiff"}, {".aifc", "audio/aiff"},
      {".amr", "audio/amr"}, {".weba", "audio/webm"}, {".wma", "audio/x-ms-wma"},
      {".mov", "video/quicktime"}, {".qt", "video/quicktime"}, {".m4v", "video/mp4"},
      {".webm", "video/webm"}, {".mkv", "video/x-matroska"}, {".avi", "video/x-msvideo"},
      {".wmv", "video/x-ms-wmv"}, {".mpg", "video/mpeg"}, {".mpeg", "video/mpeg"},
      {".mpe", "video/mpeg"}, {".ogv", "video/ogg"}, {".3gp", "video/3gpp"},
      {".3g2", "video/3gpp2"}, {".avif", "image/avif"}, {".heic", "image/heic"},
      {".heif", "image/heif"}, {".bmp", "image/bmp"}, {".tif", "image/tiff"},
      {".tiff", "image/tiff"}, {".svg", "image/svg+xml"}, {".svgz", "image/svg+xml"},
  };
  for (const auto& [extension, type] : kKnown)
    if (ext == extension) return type;
  if (!ext.empty()) {
    g_autofree char* guessed = g_content_type_guess(name.c_str(), nullptr, 0, nullptr);
    g_autofree char* mime = guessed == nullptr ? nullptr : g_content_type_get_mime_type(guessed);
    if (mime != nullptr) {
      const std::string value = mime;
      if (value.find('/') != std::string::npos &&
          value.find_first_not_of("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789!#$&^_.+-/") ==
              std::string::npos)
        return value;
    }
  }
  return "application/octet-stream";
}

struct LinuxFiles::State : std::enable_shared_from_this<LinuxFiles::State> {
  using Operation = std::function<void(const std::shared_ptr<State>&, std::uint64_t)>;
  GWeakRef parent, target;
  gulong handlers[3] = {0, 0, 0};
  Drop drop;
  Chooser chooser;
  std::optional<LinuxDropContext> context;
  // The context that accepted the drop whose data is being received.
  std::optional<LinuxDropContext> accepted;
  std::shared_ptr<Registry> registry = std::make_shared<Registry>();
  // Each lane runs one operation at a time, in request order. Dialogs, pastes
  // and drops use the interactive lane; source reads and export updates use the
  // transfer lane, so a dialog left open does not stall a transfer.
  struct Lane {
    FileOperationQueue<Operation, Completion> queue;
    bool active = false, finishing = false;
    std::uint64_t ticket = 0;
    Completion completion;
  };
  Lane interactive, transfers;
  bool disposed = false;
  // Tickets are unique across lanes, so a late reply finds only its own lane.
  std::uint64_t tickets = 0;

  bool Start(Operation operation, Completion done, bool transfer = false) {
    if (disposed) return false;
    auto& lane = transfer ? transfers : interactive;
    // Callers that start work from a completion keep their place in line.
    if (lane.active || lane.finishing) return lane.queue.Push(std::move(operation), std::move(done), false);
    Launch(lane, std::move(operation), std::move(done));
    return true;
  }

  void Launch(Lane& lane, Operation operation, Completion done) {
    lane.active = true;
    lane.completion = std::move(done);
    lane.ticket = ++tickets;
    operation(shared_from_this(), lane.ticket);
  }

  void Finish(std::uint64_t current, Outcome outcome) {
    if (disposed) return;  // Outcome is released.
    Lane* lane = nullptr;
    for (auto* candidate : {&interactive, &transfers})
      if (candidate->active && candidate->ticket == current) lane = candidate;
    if (lane == nullptr) return;
    auto done = std::move(lane->completion);
    lane->completion = nullptr;
    lane->active = false;
    auto result = Register(std::move(outcome));
    auto self = shared_from_this();
    lane->finishing = true;
    if (done) done(std::move(result));
    lane->finishing = false;
    if (disposed || lane->active) return;
    if (auto next = lane->queue.Next()) Launch(*lane, std::move(next->operation), std::move(next->completion));
  }

  // Grants Dart chunked access to opened sources and started exports.
  LinuxFileResult Register(Outcome outcome) {
    auto& result = outcome.result;
    if (result.status != LinuxFileResult::Status::kSucceeded) return std::move(result);
    std::lock_guard<std::mutex> lock(registry->mutex);
    const auto opened = std::count_if(outcome.sources.begin(), outcome.sources.end(),
                                      [](const auto& source) { return source != nullptr; });
    if (registry->readers.size() + static_cast<std::size_t>(opened) > kMaxOpenSources)
      return LinuxFileResult::Failed(
          "Too many selected files are still open. Send or remove attachments, then try again.");
    for (std::size_t i = 0; i < outcome.sources.size() && i < result.files.size(); ++i) {
      auto& source = outcome.sources[i];
      if (!source) continue;
      auto& file = result.files[i];
      file.id = RandomIdentifier();
      file.size = source->Size();
      registry->readers.emplace(file.id, std::move(source));
    }
    if (outcome.writer) {
      result.transfer = RandomIdentifier();
      registry->writers.emplace(result.transfer, std::move(outcome.writer));
    }
    return std::move(result);
  }

  void Release(const LinuxFileResult& result) {
    std::lock_guard<std::mutex> lock(registry->mutex);
    for (const auto& file : result.files)
      if (!file.id.empty()) registry->readers.erase(file.id);
    if (!result.transfer.empty()) registry->writers.erase(result.transfer);
  }

  void Work(std::uint64_t current, std::function<Outcome()> work) {
    RunInThread(std::move(work), [weak = weak_from_this(), current](Outcome outcome) {
      if (auto self = weak.lock()) self->Finish(current, std::move(outcome));
    });
  }

  using Chosen = std::function<void(const std::shared_ptr<State>&, std::uint64_t,
                                    std::vector<std::string>)>;
  void Choose(std::uint64_t current, bool save, const std::string& suggested, Chosen then) {
    g_autoptr(GObject) window = G_OBJECT(g_weak_ref_get(&parent));
    chooser(window == nullptr ? nullptr : GTK_WINDOW(window), save, suggested,
        [weak = weak_from_this(), current, then = std::move(then)](
            std::optional<std::vector<std::string>> paths) {
          auto self = weak.lock();
          if (!self) return;
          if (!paths || paths->empty()) self->Finish(current, Outcome::Of(LinuxFileResult::Cancelled()));
          else then(self, current, std::move(*paths));
        });
  }

  // Clipboard requests reply exactly once on this main context.
  struct Request {
    std::weak_ptr<State> state;
    std::uint64_t ticket;
    GdkAtom text_target = GDK_NONE;
  };
  static std::shared_ptr<State> Lock(Request* request) { return request->state.lock(); }

  void Paste(std::uint64_t current) {
    if (gdk_display_get_default() == nullptr) {
      Finish(current, Outcome::Of(LinuxFileResult::Failed("A desktop clipboard is required.")));
      return;
    }
    gtk_clipboard_request_targets(gtk_clipboard_get(GDK_SELECTION_CLIPBOARD),
        [](GtkClipboard* clipboard, GdkAtom* targets, gint count, gpointer data) {
          std::unique_ptr<Request> request(static_cast<Request*>(data));
          auto self = Lock(request.get());
          if (!self) return;
          const auto current = request->ticket;
          if (HasTarget(targets, count, "text/uri-list")) {
            for (const char* name : {"UTF8_STRING", "text/plain;charset=utf-8", "text/plain",
                                     "COMPOUND_TEXT", "STRING", "TEXT"}) {
              if (HasTarget(targets, count, name)) {
                request->text_target = gdk_atom_intern_static_string(name);
                break;
              }
            }
            gtk_clipboard_request_uris(clipboard, [](GtkClipboard*, gchar** uris, gpointer data) {
              std::unique_ptr<Request> request(static_cast<Request*>(data));
              if (auto self = Lock(request.get())) {
                std::vector<std::string> values;
                for (auto** uri = uris; uri != nullptr && *uri != nullptr; ++uri) values.emplace_back(*uri);
                self->OpenUris(request->ticket, std::move(values), true, request->text_target);
              }
            }, request.release());
          } else if (HasTarget(targets, count, "x-special/gnome-copied-files")) {
            gtk_clipboard_request_contents(clipboard,
                gdk_atom_intern_static_string("x-special/gnome-copied-files"),
                [](GtkClipboard*, GtkSelectionData* selection, gpointer data) {
                  std::unique_ptr<Request> request(static_cast<Request*>(data));
                  auto self = Lock(request.get());
                  if (!self) return;
                  const auto length = gtk_selection_data_get_length(selection);
                  std::vector<std::string> lines;
                  if (length > 0) {
                    const std::string text(reinterpret_cast<const char*>(
                        gtk_selection_data_get_data(selection)), static_cast<std::size_t>(length));
                    g_auto(GStrv) parts = g_strsplit(text.c_str(), "\n", -1);
                    // The first line names the operation ("copy" or "cut").
                    for (auto** part = parts; *part != nullptr; ++part)
                      if (part != parts) lines.emplace_back(g_strstrip(*part));
                  }
                  self->OpenUris(request->ticket, std::move(lines));
                }, request.release());
          } else if (HasTarget(targets, count, "image/png")) {
            gtk_clipboard_request_contents(clipboard, gdk_atom_intern_static_string("image/png"),
                [](GtkClipboard*, GtkSelectionData* selection, gpointer data) {
                  std::unique_ptr<Request> request(static_cast<Request*>(data));
                  auto self = Lock(request.get());
                  if (!self) return;
                  const auto length = gtk_selection_data_get_length(selection);
                  const auto* bytes = gtk_selection_data_get_data(selection);
                  std::vector<std::uint8_t> png;
                  if (length > 0 && static_cast<std::size_t>(length) <= kMaxClipboardBytes)
                    png.assign(bytes, bytes + length);
                  else if (length > 0) {
                    self->Finish(request->ticket, Outcome::Of(LinuxFileResult::Failed(
                        "Clipboard image exceeds its safe memory limit. Save it as a file, then attach that file.")));
                    return;
                  }
                  self->Work(request->ticket, [png = std::move(png)]() mutable {
                    return ClipboardImage(std::move(png));
                  });
                }, request.release());
          } else if (count > 0 && gtk_targets_include_image(targets, count, FALSE)) {
            gtk_clipboard_request_image(clipboard, [](GtkClipboard*, GdkPixbuf* image, gpointer data) {
              std::unique_ptr<Request> request(static_cast<Request*>(data));
              auto self = Lock(request.get());
              if (!self) return;
              if (image == nullptr) {
                self->Finish(request->ticket,
                             Outcome::Of(LinuxFileResult::Failed("Clipboard image could not be read.")));
                return;
              }
              const auto width = gdk_pixbuf_get_width(image), height = gdk_pixbuf_get_height(image);
              if (width > 16384 || height > 16384 ||
                  static_cast<std::int64_t>(width) * height > 64 * 1024 * 1024) {
                self->Finish(request->ticket, Outcome::Of(LinuxFileResult::Failed(
                    "Clipboard image dimensions are too large.")));
                return;
              }
              GdkPixbuf* owned = GDK_PIXBUF(g_object_ref(image));
              self->Work(request->ticket, [owned] {
                g_autoptr(GdkPixbuf) pixels = owned;
                gchar* buffer = nullptr;
                gsize size = 0;
                if (!gdk_pixbuf_save_to_buffer(pixels, &buffer, &size, "png", nullptr, nullptr))
                  throw FileFailure{"Clipboard image could not be read."};
                std::vector<std::uint8_t> png(reinterpret_cast<std::uint8_t*>(buffer),
                                              reinterpret_cast<std::uint8_t*>(buffer) + size);
                g_free(buffer);
                return ClipboardImage(std::move(png));
              });
            }, request.release());
          } else {
            // Nothing attachable: the caller pastes text instead.
            self->Finish(current, Outcome{});
          }
        },
        new Request{weak_from_this(), current});
  }

  void OpenUris(std::uint64_t current, std::vector<std::string> uris, bool pasted = false,
                GdkAtom text_target = GDK_NONE) {
    if (pasted) {
      if (auto links = LinkText(uris)) {
        if (text_target == GDK_NONE) {
          Outcome value;
          value.result.clipboard_text = std::move(links);
          Finish(current, std::move(value));
          return;
        }
        struct TextRequest { Request request; std::string links; };
        gtk_clipboard_request_contents(gtk_clipboard_get(GDK_SELECTION_CLIPBOARD), text_target,
            [](GtkClipboard*, GtkSelectionData* selection, gpointer data) {
              std::unique_ptr<TextRequest> request(static_cast<TextRequest*>(data));
              if (auto self = Lock(&request->request)) {
                Outcome value;
                g_autofree guchar* text = gtk_selection_data_get_text(selection);
                value.result.clipboard_text = text && *text ? reinterpret_cast<char*>(text)
                                                            : std::move(request->links);
                self->Finish(request->request.ticket, std::move(value));
              }
            }, new TextRequest{{weak_from_this(), current}, std::move(*links)});
        return;
      }
    }
    try {
      auto paths = LocalPaths(uris);
      if (paths.empty()) {
        Finish(current, Outcome{});
        return;
      }
      Work(current, [paths = std::move(paths)] { return OpenFiles(paths); });
    } catch (const FileFailure& failure) {
      Finish(current, Outcome::Of(LinuxFileResult::Failed(failure.message)));
    }
  }

  void Dropped(std::vector<std::string> uris, LinuxDropContext captured) {
    Start([uris = std::move(uris)](const std::shared_ptr<State>& self, std::uint64_t current) mutable {
      self->OpenUris(current, std::move(uris));
    }, [weak = weak_from_this(), captured](LinuxFileResult result) {
      auto self = weak.lock();
      if (!self) return;
      // The destination may have changed while the files were opened.
      if (self->disposed || self->context != captured || !self->drop ||
          result.status == LinuxFileResult::Status::kCancelled ||
          (result.status == LinuxFileResult::Status::kSucceeded && result.files.empty())) {
        self->Release(result);
        return;
      }
      auto drop = self->drop;
      drop(std::move(result), captured);
    });
  }

  void AttachDropTarget(GtkWidget* widget) {
    static const GtkTargetEntry kTargets[] = {{const_cast<gchar*>("text/uri-list"), 0, 0}};
    gtk_drag_dest_set(widget, static_cast<GtkDestDefaults>(0), kTargets, 1, GDK_ACTION_COPY);
    handlers[0] = g_signal_connect(widget, "drag-motion", G_CALLBACK(+[](
        GtkWidget* widget, GdkDragContext* drag, gint, gint, guint time, gpointer data) -> gboolean {
      auto* self = static_cast<State*>(data);
      const bool offered = gtk_drag_dest_find_target(widget, drag, nullptr) != GDK_NONE;
      gdk_drag_status(drag, self->context && offered ? GDK_ACTION_COPY : static_cast<GdkDragAction>(0), time);
      return TRUE;
    }), this);
    handlers[1] = g_signal_connect(widget, "drag-drop", G_CALLBACK(+[](
        GtkWidget* widget, GdkDragContext* drag, gint, gint, guint time, gpointer data) -> gboolean {
      auto* self = static_cast<State*>(data);
      const auto target = gtk_drag_dest_find_target(widget, drag, nullptr);
      if (!self->context || target == GDK_NONE) {
        gtk_drag_finish(drag, FALSE, FALSE, time);
        return TRUE;
      }
      self->accepted = self->context;
      gtk_drag_get_data(widget, drag, target, time);
      return TRUE;
    }), this);
    handlers[2] = g_signal_connect(widget, "drag-data-received", G_CALLBACK(+[](
        GtkWidget*, GdkDragContext* drag, gint, gint, GtkSelectionData* selection, guint, guint time,
        gpointer data) {
      auto* self = static_cast<State*>(data);
      auto captured = std::move(self->accepted);
      self->accepted.reset();
      g_auto(GStrv) uris = gtk_selection_data_get_uris(selection);
      gtk_drag_finish(drag, uris != nullptr && captured.has_value(), FALSE, time);
      if (uris == nullptr || !captured) return;
      std::vector<std::string> values;
      for (auto** uri = uris; *uri != nullptr; ++uri) values.emplace_back(*uri);
      self->Dropped(std::move(values), *captured);
    }), this);
  }

  void Dispose() {
    if (disposed) return;
    disposed = true;
    g_autoptr(GObject) widget = G_OBJECT(g_weak_ref_get(&target));
    if (widget != nullptr) {
      for (auto& handler : handlers)
        if (handler != 0) g_signal_handler_disconnect(widget, handler);
      gtk_drag_dest_unset(GTK_WIDGET(widget));
    }
    for (auto& handler : handlers) handler = 0;
    context.reset();
    std::vector<Completion> cancelled;
    for (auto* lane : {&interactive, &transfers}) {
      for (auto& done : lane->queue.Close()) cancelled.push_back(std::move(done));
      if (lane->active) cancelled.push_back(std::move(lane->completion));
      lane->completion = nullptr;
      lane->active = false;
    }
    {
      // In-flight workers keep their own references until their I/O ends.
      std::lock_guard<std::mutex> lock(registry->mutex);
      registry->readers.clear();
      registry->writers.clear();
    }
    drop = nullptr;
    auto self = shared_from_this();
    for (auto& done : cancelled)
      if (done) done(LinuxFileResult::Cancelled());
  }
};

LinuxFiles::LinuxFiles(GtkWindow* parent, GtkWidget* drop_target, Drop drop, Chooser chooser)
    : state_(std::make_shared<State>()) {
  g_weak_ref_init(&state_->parent, parent);
  g_weak_ref_init(&state_->target, drop_target);
  state_->drop = std::move(drop);
  state_->chooser = std::move(chooser);
  if (drop_target != nullptr) state_->AttachDropTarget(drop_target);
}

LinuxFiles::~LinuxFiles() {
  Dispose();
  g_weak_ref_clear(&state_->parent);
  g_weak_ref_clear(&state_->target);
}

bool LinuxFiles::Pick(Completion completion) {
  return state_->Start([](const std::shared_ptr<State>& self, std::uint64_t current) {
    self->Choose(current, false, {}, [](const std::shared_ptr<State>& self, std::uint64_t current,
                                        std::vector<std::string> paths) {
      self->Work(current, [paths = std::move(paths)] { return OpenFiles(paths); });
    });
  }, std::move(completion));
}

bool LinuxFiles::Paste(Completion completion) {
  return state_->Start([](const std::shared_ptr<State>& self, std::uint64_t current) {
    self->Paste(current);
  }, std::move(completion));
}

bool LinuxFiles::Save(std::string name, std::vector<std::uint8_t> bytes, Completion completion) {
  if (bytes.empty() || bytes.size() > kMaxBytes)
    throw std::invalid_argument("Files must contain between 1 byte and 16 MiB.");
  std::string suggested;
  try {
    suggested = SuggestedName(name);
  } catch (const FileFailure& failure) {
    throw std::invalid_argument(failure.message);
  }
  auto shared = std::make_shared<std::vector<std::uint8_t>>(std::move(bytes));
  return state_->Start([suggested, shared](const std::shared_ptr<State>& self, std::uint64_t current) {
    self->Choose(current, true, suggested, [shared](const std::shared_ptr<State>& self,
                                                    std::uint64_t current, std::vector<std::string> paths) {
      self->Work(current, [path = paths.front(), shared] { return SaveToPath(path, *shared); });
    });
  }, std::move(completion));
}

bool LinuxFiles::BeginSave(std::string name, Completion completion) {
  std::string suggested;
  try {
    suggested = SuggestedName(name);
  } catch (const FileFailure& failure) {
    throw std::invalid_argument(failure.message);
  }
  return state_->Start([suggested](const std::shared_ptr<State>& self, std::uint64_t current) {
    self->Choose(current, true, suggested, [](const std::shared_ptr<State>& self,
                                              std::uint64_t current, std::vector<std::string> paths) {
      self->Work(current, [path = paths.front()] {
        Outcome outcome;
        outcome.writer = OpenExport(path);
        return outcome;
      });
    });
  }, std::move(completion));
}

bool LinuxFiles::UpdateSave(LinuxSaveOperation operation, std::string id,
                            std::vector<std::uint8_t> bytes, Completion completion) {
  if (operation == LinuxSaveOperation::kWrite && (bytes.empty() || bytes.size() > kMaxChunk))
    throw std::invalid_argument("Invalid file export chunk.");
  return state_->Start([operation, id = std::move(id), bytes = std::move(bytes)](
      const std::shared_ptr<State>& self, std::uint64_t current) mutable {
    self->Work(current, [registry = self->registry, operation, id = std::move(id),
                         bytes = std::move(bytes)]() -> Outcome {
      std::shared_ptr<Export> writer;
      {
        std::lock_guard<std::mutex> lock(registry->mutex);
        const auto found = registry->writers.find(id);
        if (operation == LinuxSaveOperation::kCancel) {
          if (found != registry->writers.end()) registry->writers.erase(found);
          return {};
        }
        if (found == registry->writers.end()) throw FileFailure{"The file export is closed."};
        writer = found->second;
        // A failed or committed export is closed; only writes keep it open.
        if (operation == LinuxSaveOperation::kCommit) registry->writers.erase(found);
      }
      try {
        if (operation == LinuxSaveOperation::kWrite) WriteAll(writer->fd, bytes.data(), bytes.size());
        else CommitExport(*writer);
      } catch (...) {
        std::lock_guard<std::mutex> lock(registry->mutex);
        registry->writers.erase(id);
        throw;
      }
      return {};
    });
  }, std::move(completion), true);
}

bool LinuxFiles::ReadSource(std::string id, std::uint64_t offset, std::uint32_t length,
                            bool close, Completion completion) {
  return state_->Start([id = std::move(id), offset, length, close](
      const std::shared_ptr<State>& self, std::uint64_t current) mutable {
    if (close) {
      std::shared_ptr<Source> closed;
      {
        std::lock_guard<std::mutex> lock(self->registry->mutex);
        const auto found = self->registry->readers.find(id);
        if (found != self->registry->readers.end()) {
          closed = std::move(found->second);
          self->registry->readers.erase(found);
        }
      }
      self->Finish(current, Outcome{});
      return;
    }
    self->Work(current, [registry = self->registry, id = std::move(id), offset, length]() -> Outcome {
      std::shared_ptr<Source> source;
      {
        std::lock_guard<std::mutex> lock(registry->mutex);
        const auto found = registry->readers.find(id);
        if (found == registry->readers.end()) throw FileFailure{"The file source is closed."};
        source = found->second;
      }
      Outcome outcome;
      LinuxFile chunk;
      chunk.bytes = source->Read(offset, length);
      outcome.result.files.push_back(std::move(chunk));
      outcome.sources.push_back(nullptr);
      return outcome;
    });
  }, std::move(completion), true);
}

void LinuxFiles::SetDropContext(std::optional<LinuxDropContext> context) {
  if (!state_->disposed) state_->context = std::move(context);
}

void LinuxFiles::DropUris(std::vector<std::string> uris) {
  if (!state_->disposed && state_->context) state_->Dropped(std::move(uris), *state_->context);
}

void LinuxFiles::Dispose() { state_->Dispose(); }

LinuxFiles::Chooser LinuxFiles::NativeChooser() {
  return [](GtkWindow* parent, bool save, const std::string& suggested, ChooserReply reply) {
    auto* dialog = gtk_file_chooser_native_new(save ? "Save File" : "Choose Files", parent,
        save ? GTK_FILE_CHOOSER_ACTION_SAVE : GTK_FILE_CHOOSER_ACTION_OPEN,
        save ? "_Save" : "_Open", "_Cancel");
    auto* chooser = GTK_FILE_CHOOSER(dialog);
    gtk_native_dialog_set_modal(GTK_NATIVE_DIALOG(dialog), TRUE);
    gtk_file_chooser_set_local_only(chooser, TRUE);
    if (save) {
      gtk_file_chooser_set_do_overwrite_confirmation(chooser, TRUE);
      gtk_file_chooser_set_current_name(chooser, suggested.c_str());
    } else {
      gtk_file_chooser_set_select_multiple(chooser, TRUE);
    }
    g_signal_connect_data(dialog, "response", G_CALLBACK(+[](
        GtkNativeDialog* dialog, gint response, gpointer data) {
      auto callback = std::move(*static_cast<ChooserReply*>(data));
      std::optional<std::vector<std::string>> paths;
      if (response == GTK_RESPONSE_ACCEPT) {
        paths.emplace();
        GSList* names = gtk_file_chooser_get_filenames(GTK_FILE_CHOOSER(dialog));
        for (auto* name = names; name != nullptr; name = name->next)
          paths->emplace_back(static_cast<const char*>(name->data));
        g_slist_free_full(names, g_free);
      }
      g_object_unref(dialog);
      if (callback) callback(std::move(paths));
    }), new ChooserReply(std::move(reply)), [](gpointer data, GClosure*) {
      delete static_cast<ChooserReply*>(data);
    }, static_cast<GConnectFlags>(0));
    gtk_native_dialog_show(GTK_NATIVE_DIALOG(dialog));
  };
}

}  // namespace desktop_services

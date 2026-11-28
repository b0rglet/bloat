// LinuxFiles with private temporary files. The default mode is headless and
// supplies dialog selections directly. `--desktop` additionally exercises the
// real GTK clipboard and an X11 drag and drop; run it on a disposable display
// (for example `xvfb-run -a linux_files_test --desktop`) with xdotool.
#undef NDEBUG
#include <fcntl.h>
#include <glib/gstdio.h>
#include <sys/stat.h>
#ifdef __linux__
#include <sys/xattr.h>
#endif
#include <unistd.h>

#include <cassert>
#include <atomic>
#include <cstdarg>
#include <cerrno>
#include <chrono>
#include <cstdio>
#include <cstring>
#include <deque>
#include <functional>
#include <optional>
#include <stdexcept>
#include <string>
#include <thread>
#include <vector>

#include "../linux_files.h"
#ifdef __linux__
#include "app_quit_deadline.h"

// Simulate a destination without O_TMPFILE without altering the production
// code or requiring a special mount. All named-file operations remain real.
static std::atomic<bool> force_named{false};
extern "C" int __real_open(const char*, int, ...);
extern "C" int __wrap_open(const char* path, int flags, ...) {
  const bool temporary = (flags & O_TMPFILE) == O_TMPFILE;
  if (temporary && force_named) { errno = EOPNOTSUPP; return -1; }
  if (temporary || (flags & O_CREAT)) {
    va_list args;
    va_start(args, flags);
    const mode_t mode = va_arg(args, mode_t);
    va_end(args);
    return __real_open(path, flags, mode);
  }
  return __real_open(path, flags);
}
#endif

using namespace desktop_services;
using Status = LinuxFileResult::Status;
using Bytes = std::vector<std::uint8_t>;

namespace {

std::string root;

void Pump() { while (g_main_context_iteration(nullptr, FALSE)) {} }

void Until(const std::function<bool()>& condition, int seconds = 10) {
  const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(seconds);
  while (!condition() && std::chrono::steady_clock::now() < deadline) {
    Pump();
    std::this_thread::sleep_for(std::chrono::milliseconds(1));
  }
  assert(condition());
}

std::string Path(const std::string& name) { return root + "/" + name; }

void WriteFile(const std::string& path, const std::string& contents, mode_t mode = 0644) {
  assert(g_file_set_contents(path.c_str(), contents.c_str(), static_cast<gssize>(contents.size()), nullptr));
  assert(chmod(path.c_str(), mode) == 0);
}

std::string ReadFile(const std::string& path) {
  gchar* contents = nullptr;
  gsize length = 0;
  assert(g_file_get_contents(path.c_str(), &contents, &length, nullptr));
  std::string value(contents, length);
  g_free(contents);
  return value;
}

Bytes Of(const std::string& text) { return Bytes(text.begin(), text.end()); }

int ExpectedStagingFiles() {
#ifdef __linux__
  if (access("/proc/self/fd", X_OK) == 0) {
    const int fd = open(root.c_str(), O_TMPFILE | O_WRONLY | O_CLOEXEC, 0600u);
    if (fd >= 0) { close(fd); return 0; }
  }
#endif
  return 1;
}

// Files in `root` other than fixtures: staging must never survive.
int StagingFiles() {
  int count = 0;
  GDir* dir = g_dir_open(root.c_str(), 0, nullptr);
  assert(dir != nullptr);
  while (const char* name = g_dir_read_name(dir))
    if (g_str_has_prefix(name, ".bloat-export-")) ++count;
  g_dir_close(dir);
  return count;
}

// Chooser that records requests and replies when told to.
struct ScriptedChooser {
  struct Request {
    bool save;
    std::string suggested;
    LinuxFiles::ChooserReply reply;
  };
  std::deque<Request> requests;
  LinuxFiles::Chooser Get() {
    return [this](GtkWindow*, bool save, const std::string& suggested, LinuxFiles::ChooserReply reply) {
      requests.push_back({save, suggested, std::move(reply)});
    };
  }
  Request Next() {
    Until([&] { return !requests.empty(); });
    auto request = std::move(requests.front());
    requests.pop_front();
    return request;
  }
  void Answer(std::optional<std::vector<std::string>> paths) { Next().reply(std::move(paths)); }
};

struct Outcome {
  std::optional<LinuxFileResult> value;
  LinuxFiles::Completion Done() {
    return [this](LinuxFileResult result) {
      assert(!value);  // Exactly once.
      value = std::move(result);
    };
  }
  LinuxFileResult Wait() {
    Until([&] { return value.has_value(); });
    return *value;
  }
};

std::string ReadAll(LinuxFiles& files, const LinuxFile& file) {
  std::string contents;
  for (std::uint64_t offset = 0; offset < file.size;) {
    const auto length = static_cast<std::uint32_t>(std::min<std::uint64_t>(file.size - offset, LinuxFiles::kMaxChunk));
    Outcome chunk;
    assert(files.ReadSource(file.id, offset, length, false, chunk.Done()));
    const auto result = chunk.Wait();
    assert(result.status == Status::kSucceeded && result.files.size() == 1);
    const auto& bytes = result.files[0].bytes;
    assert(bytes.size() == length);
    contents.append(bytes.begin(), bytes.end());
    offset += length;
  }
  return contents;
}

void Close(LinuxFiles& files, const std::string& id) {
  Outcome closed;
  assert(files.ReadSource(id, 0, 0, true, closed.Done()));
  assert(closed.Wait().status == Status::kSucceeded);
}

void TestNames() {
  assert(FileMimeType("Photo.PNG") == "image/png");
  assert(FileMimeType("clip.mkv") == "video/x-matroska");
  assert(FileMimeType("README") == "application/octet-stream");
  assert(FileDisplayName("/tmp/a\nb.txt") == "a_b.txt");
  assert(FileDisplayName("/tmp/plain.txt") == "plain.txt");
}

void TestPick() {
  ScriptedChooser chooser;
  LinuxFiles files(nullptr, nullptr, nullptr, chooser.Get());
  const std::string large(LinuxFiles::kMaxChunk * 2 + 17, 'L');
  WriteFile(Path("photo.png"), "png-bytes");
  WriteFile(Path("large.bin"), large);
  Outcome picked;
  assert(files.Pick(picked.Done()));
  auto request = chooser.Next();
  assert(!request.save);
  request.reply(std::vector<std::string>{Path("photo.png"), Path("large.bin")});
  auto result = picked.Wait();
  assert(result.status == Status::kSucceeded && result.files.size() == 2);
  assert(result.files[0].name == "photo.png" && result.files[0].mime == "image/png");
  assert(result.files[0].size == 9 && !result.files[0].id.empty() && result.files[0].bytes.empty());
  assert(result.files[1].size == large.size());
  // The open descriptor is the selection: replacing the path changes nothing.
  assert(g_rename(Path("photo.png").c_str(), Path("renamed.png").c_str()) == 0);
  WriteFile(Path("photo.png"), "replacement");
  assert(ReadAll(files, result.files[0]) == "png-bytes");
  assert(ReadAll(files, result.files[1]) == large);
  // Invalid ranges and closed sources fail without affecting others.
  Outcome invalid;
  assert(files.ReadSource(result.files[0].id, 9, 1, false, invalid.Done()));
  assert(invalid.Wait().error == "Invalid file read range.");
  Close(files, result.files[0].id);
  Outcome closed;
  assert(files.ReadSource(result.files[0].id, 0, 1, false, closed.Done()));
  assert(closed.Wait().error == "The file source is closed.");
  // A file truncated after selection cannot be read past its new end.
  assert(truncate(Path("large.bin").c_str(), 10) == 0);
  Outcome truncated;
  assert(files.ReadSource(result.files[1].id, LinuxFiles::kMaxChunk, 16, false, truncated.Done()));
  assert(truncated.Wait().error == "Could not read the selected file.");
  Close(files, result.files[1].id);

  Outcome cancelled;
  assert(files.Pick(cancelled.Done()));
  chooser.Answer(std::nullopt);
  assert(cancelled.Wait().status == Status::kCancelled);

  WriteFile(Path("empty.txt"), "");
  assert(mkfifo(Path("pipe").c_str(), 0600) == 0);
  const std::vector<std::pair<std::vector<std::string>, std::string>> failures = {
      {{Path("photo.png"), Path("photo.png"), Path("photo.png"), Path("photo.png"), Path("photo.png")},
       "Choose at most four files."},
      {{root}, "Folders cannot be attached."},
      {{Path("empty.txt")}, "Choose a nonempty regular file."},
      {{Path("pipe")}, "Choose a nonempty regular file."},
      {{Path("missing")}, "The selected file could not be opened."},
  };
  for (const auto& [paths, message] : failures) {
    Outcome failed;
    assert(files.Pick(failed.Done()));
    chooser.Answer(paths);
    const auto value = failed.Wait();
    assert(value.status == Status::kFailed && value.error == message);
  }
  for (const auto* name : {"photo.png", "renamed.png", "large.bin", "empty.txt", "pipe"})
    assert(g_remove(Path(name).c_str()) == 0);
}

void TestOpenSourceLimit() {
  ScriptedChooser chooser;
  LinuxFiles files(nullptr, nullptr, nullptr, chooser.Get());
  WriteFile(Path("one.txt"), "1");
  const std::vector<std::string> four(4, Path("one.txt"));
  std::vector<std::string> ids;
  for (std::size_t i = 0; i < LinuxFiles::kMaxOpenSources / 4; ++i) {
    Outcome picked;
    assert(files.Pick(picked.Done()));
    chooser.Answer(four);
    const auto result = picked.Wait();
    assert(result.status == Status::kSucceeded);
    for (const auto& file : result.files) ids.push_back(file.id);
  }
  Outcome refused;
  assert(files.Pick(refused.Done()));
  chooser.Answer(std::vector<std::string>{Path("one.txt")});
  assert(refused.Wait().error ==
         "Too many selected files are still open. Send or remove attachments, then try again.");
  Close(files, ids.front());
  Outcome accepted;
  assert(files.Pick(accepted.Done()));
  chooser.Answer(std::vector<std::string>{Path("one.txt")});
  assert(accepted.Wait().status == Status::kSucceeded);
  assert(g_remove(Path("one.txt").c_str()) == 0);
}

mode_t Mode(const std::string& path) {
  struct stat info {};
  assert(lstat(path.c_str(), &info) == 0);
  return info.st_mode & 07777;
}

void TestSave() {
  ScriptedChooser chooser;
  LinuxFiles files(nullptr, nullptr, nullptr, chooser.Get());
  const auto mask = umask(022);
  Outcome saved;
  assert(files.Save("folder/report.txt", Of("hello"), saved.Done()));
  auto request = chooser.Next();
  assert(request.save && request.suggested == "report.txt");
  request.reply(std::vector<std::string>{Path("report.txt")});
  assert(saved.Wait().status == Status::kSucceeded);
  assert(ReadFile(Path("report.txt")) == "hello" && Mode(Path("report.txt")) == 0644);

  // Replacing keeps the destination's permissions.
  assert(chmod(Path("report.txt").c_str(), 0600) == 0);
  Outcome replaced;
  assert(files.Save("report.txt", Of("second"), replaced.Done()));
  chooser.Answer(std::vector<std::string>{Path("report.txt")});
  assert(replaced.Wait().status == Status::kSucceeded);
  assert(ReadFile(Path("report.txt")) == "second" && Mode(Path("report.txt")) == 0600);

  Outcome cancelled;
  assert(files.Save("report.txt", Of("x"), cancelled.Done()));
  chooser.Answer(std::nullopt);
  assert(cancelled.Wait().status == Status::kCancelled);

  assert(symlink(Path("report.txt").c_str(), Path("link.txt").c_str()) == 0);
  assert(link(Path("report.txt").c_str(), Path("hard.txt").c_str()) == 0);
  const std::vector<std::pair<std::string, std::string>> refused = {
      {Path("link.txt"), "This destination is a link. Choose another filename."},
      {Path("hard.txt"), "This destination has other hard links. Choose another filename."},
      {root, "Choose a regular file as the destination."},
      {Path("missing-folder/x.txt"), "A temporary file could not be created in the selected folder."},
  };
  for (const auto& [path, message] : refused) {
    Outcome failed;
    assert(files.Save("x.txt", Of("never"), failed.Done()));
    chooser.Answer(std::vector<std::string>{path});
    const auto value = failed.Wait();
    assert(value.status == Status::kFailed && value.error == message);
  }
  assert(ReadFile(Path("report.txt")) == "second");
  assert(StagingFiles() == 0);

  bool threw = false;
  try { files.Save("x.txt", {}, nullptr); } catch (const std::invalid_argument&) { threw = true; }
  assert(threw);
  threw = false;
  try { files.Save("folder/..", Of("x"), nullptr); } catch (const std::invalid_argument&) { threw = true; }
  assert(threw);
  umask(mask);
  for (const auto* name : {"report.txt", "link.txt", "hard.txt"}) assert(g_remove(Path(name).c_str()) == 0);
}

#ifdef __linux__
void SetAcl(const std::string& path, const char* entry) {
  const gchar* command[] = {"setfacl", "-m", entry, path.c_str(), nullptr};
  gint status = -1;
  assert(g_spawn_sync(nullptr, const_cast<gchar**>(command), nullptr, G_SPAWN_SEARCH_PATH,
                      nullptr, nullptr, nullptr, nullptr, &status, nullptr) && status == 0);
}

void TestExportAcl() {
  ScriptedChooser chooser;
  LinuxFiles files(nullptr, nullptr, nullptr, chooser.Get());
  const auto path = Path("acl.txt");
  WriteFile(path, "old");
  SetAcl(path, "u:65534:---");
  auto acl = [&]() {
    std::uint8_t value[1024];
    const auto size = getxattr(path.c_str(), "system.posix_acl_access", value, sizeof(value));
    assert(size > 0);
    return Bytes(value, value + size);
  };
  const auto original = acl();
  Outcome saved;
  assert(files.Save("acl.txt", Of("updated"), saved.Done()));
  chooser.Answer(std::vector<std::string>{path});
  assert(saved.Wait().status == Status::kSucceeded);
  assert(acl() == original && ReadFile(path) == "updated");
  assert(g_remove(path.c_str()) == 0);

  const auto folder = Path("default-acl");
  assert(g_mkdir(folder.c_str(), 0700) == 0);
  const auto plain = folder + "/plain.txt";
  WriteFile(plain, "old", 0640);
  SetAcl(folder, "d:u:65534:r--");
  Outcome plain_saved;
  assert(files.Save("plain.txt", Of("updated"), plain_saved.Done()));
  chooser.Answer(std::vector<std::string>{plain});
  assert(plain_saved.Wait().status == Status::kSucceeded);
  assert(getxattr(plain.c_str(), "system.posix_acl_access", nullptr, 0) < 0 && errno == ENODATA);
  assert(Mode(plain) == 0640 && ReadFile(plain) == "updated");
  assert(g_remove(plain.c_str()) == 0 && g_rmdir(folder.c_str()) == 0);
}
#endif

void TestStreamedSave() {
  const int expected_staging = ExpectedStagingFiles();
  std::printf("Testing %s export staging\n", expected_staging ? "named" : "anonymous");
  ScriptedChooser chooser;
  LinuxFiles files(nullptr, nullptr, nullptr, chooser.Get());
  WriteFile(Path("export.bin"), "old", 0640);
  Outcome begun;
  assert(files.BeginSave("export.bin", begun.Done()));
  chooser.Answer(std::vector<std::string>{Path("export.bin")});
  const auto transfer = begun.Wait().transfer;
  assert(!transfer.empty() && StagingFiles() == expected_staging);
  for (const auto* chunk : {"first,", "second"}) {
    Outcome written;
    assert(files.UpdateSave(LinuxSaveOperation::kWrite, transfer, Of(chunk), written.Done()));
    assert(written.Wait().status == Status::kSucceeded);
  }
  assert(ReadFile(Path("export.bin")) == "old");  // Unchanged until commit.
  Outcome committed;
  assert(files.UpdateSave(LinuxSaveOperation::kCommit, transfer, {}, committed.Done()));
  assert(committed.Wait().status == Status::kSucceeded);
  assert(ReadFile(Path("export.bin")) == "first,second" && Mode(Path("export.bin")) == 0640);
  assert(StagingFiles() == 0);
  Outcome late;
  assert(files.UpdateSave(LinuxSaveOperation::kWrite, transfer, Of("x"), late.Done()));
  assert(late.Wait().error == "The file export is closed.");

  Outcome second;
  assert(files.BeginSave("export.bin", second.Done()));
  chooser.Answer(std::vector<std::string>{Path("export.bin")});
  const auto abandoned = second.Wait().transfer;
  Outcome written;
  assert(files.UpdateSave(LinuxSaveOperation::kWrite, abandoned, Of("discarded"), written.Done()));
  assert(written.Wait().status == Status::kSucceeded);
  Outcome cancelled;
  assert(files.UpdateSave(LinuxSaveOperation::kCancel, abandoned, {}, cancelled.Done()));
  assert(cancelled.Wait().status == Status::kSucceeded);
  assert(ReadFile(Path("export.bin")) == "first,second" && StagingFiles() == 0);

  for (bool existed : {false, true}) {
    const auto path = Path("changed.bin");
    if (existed) WriteFile(path, "keep", 0640);
    Outcome starting;
    assert(files.BeginSave("changed.bin", starting.Done()));
    chooser.Answer(std::vector<std::string>{path});
    const auto handle = starting.Wait().transfer;
    if (existed) {
      assert(chmod(path.c_str(), 0600) == 0);
    } else {
      WriteFile(path, "keep", 0600);
    }
    Outcome finished;
    assert(files.UpdateSave(LinuxSaveOperation::kCommit, handle, {}, finished.Done()));
    assert(finished.Wait().status == Status::kFailed);
    assert(ReadFile(path) == "keep" && Mode(path) == 0600 && StagingFiles() == 0);
    assert(g_remove(path.c_str()) == 0);
  }

  Outcome begin_cancel;
  assert(files.BeginSave("export.bin", begin_cancel.Done()));
  chooser.Answer(std::nullopt);
  const auto value = begin_cancel.Wait();
  assert(value.status == Status::kCancelled && value.transfer.empty());

  // Disposal removes an export that was never committed.
  Outcome open;
  assert(files.BeginSave("export.bin", open.Done()));
  chooser.Answer(std::vector<std::string>{Path("export.bin")});
  assert(!open.Wait().transfer.empty() && StagingFiles() == expected_staging);
  files.Dispose();
  assert(StagingFiles() == 0 && ReadFile(Path("export.bin")) == "first,second");

#ifdef __linux__
  if (expected_staging == 0) {
    // Abandoning an anonymous export leaves neither a partial destination nor a name.
    g_autofree char* self = g_file_read_link("/proc/self/exe", nullptr);
    assert(self != nullptr);
    for (const auto* name : {"export.bin", "fresh.bin"}) {
      const auto path = Path(name);
      const gchar* command[] = {self, "--abandon-export", path.c_str(), nullptr};
      gint status = -1;
      assert(g_spawn_sync(nullptr, const_cast<gchar**>(command), nullptr, G_SPAWN_DEFAULT,
                          nullptr, nullptr, nullptr, nullptr, &status, nullptr));
      assert(g_spawn_check_wait_status(status, nullptr));
      assert(StagingFiles() == 0);
    }
    assert(ReadFile(Path("export.bin")) == "first,second");
    assert(!g_file_test(Path("fresh.bin").c_str(), G_FILE_TEST_EXISTS));
  }
#endif
  if (expected_staging == 1) {
    LinuxFiles staging(nullptr, nullptr, nullptr, chooser.Get());
    Outcome staged;
    assert(staging.BeginSave("export.bin", staged.Done()));
    chooser.Answer(std::vector<std::string>{Path("export.bin")});
    assert(!staged.Wait().transfer.empty() && HasUnpublishedExports() && StagingFiles() == 1);
    DiscardUnpublishedExports();
    assert(!HasUnpublishedExports() && StagingFiles() == 0);
  }
  assert(g_remove(Path("export.bin").c_str()) == 0);
}

// Where neither RENAME_NOREPLACE nor hard links exist, a new file is published
// by reserving the destination with O_EXCL and renaming the staged file over
// that placeholder; an entry created since the dialog is still never replaced.
void TestLinklessSave() {
  SimulateLinklessFilesystemForTesting(true);
#ifdef __linux__
  force_named = true;  // Unnamed O_TMPFILE files are published by linking.
#endif
  ScriptedChooser chooser;
  LinuxFiles files(nullptr, nullptr, nullptr, chooser.Get());
  const auto mask = umask(022);
  Outcome saved;
  assert(files.Save("fresh.txt", Of("fresh"), saved.Done()));
  chooser.Answer(std::vector<std::string>{Path("fresh.txt")});
  assert(saved.Wait().status == Status::kSucceeded);
  // The staged file itself is published, not the 0600 placeholder.
  assert(ReadFile(Path("fresh.txt")) == "fresh" && Mode(Path("fresh.txt")) == 0644);
  assert(StagingFiles() == 0);

  Outcome begun;
  assert(files.BeginSave("streamed.bin", begun.Done()));
  chooser.Answer(std::vector<std::string>{Path("streamed.bin")});
  const auto transfer = begun.Wait().transfer;
  assert(!transfer.empty());
  Outcome written;
  assert(files.UpdateSave(LinuxSaveOperation::kWrite, transfer, Of("streamed"), written.Done()));
  assert(written.Wait().status == Status::kSucceeded);
  Outcome committed;
  assert(files.UpdateSave(LinuxSaveOperation::kCommit, transfer, {}, committed.Done()));
  assert(committed.Wait().status == Status::kSucceeded);
  assert(ReadFile(Path("streamed.bin")) == "streamed" && StagingFiles() == 0);

  Outcome late;
  assert(files.BeginSave("late.bin", late.Done()));
  chooser.Answer(std::vector<std::string>{Path("late.bin")});
  const auto handle = late.Wait().transfer;
  WriteFile(Path("late.bin"), "keep", 0600);
  Outcome refused;
  assert(files.UpdateSave(LinuxSaveOperation::kCommit, handle, {}, refused.Done()));
  assert(refused.Wait().error == "The completed file could not be saved at the selected destination.");
  assert(ReadFile(Path("late.bin")) == "keep" && Mode(Path("late.bin")) == 0600 && StagingFiles() == 0);

  // Replacing an existing file is unchanged.
  Outcome replaced;
  assert(files.Save("fresh.txt", Of("second"), replaced.Done()));
  chooser.Answer(std::vector<std::string>{Path("fresh.txt")});
  assert(replaced.Wait().status == Status::kSucceeded);
  assert(ReadFile(Path("fresh.txt")) == "second" && StagingFiles() == 0);
  umask(mask);
#ifdef __linux__
  force_named = false;
#endif
  SimulateLinklessFilesystemForTesting(false);
  for (const auto* name : {"fresh.txt", "streamed.bin", "late.bin"}) assert(g_remove(Path(name).c_str()) == 0);
}

#ifdef __linux__
// The child of the test above: begin an export, write part of it, then exit
// the way an approved quit does.
enum class ExitMode { kCrash, kQuit, kBlockedQuit };

int AbandonExport(const std::string& path, ExitMode mode) {
  force_named = mode != ExitMode::kCrash;
  ScriptedChooser chooser;
  LinuxFiles files(nullptr, nullptr, nullptr, chooser.Get());
  Outcome begun;
  assert(files.BeginSave(FileDisplayName(path), begun.Done()));
  chooser.Answer(std::vector<std::string>{path});
  const auto transfer = begun.Wait().transfer;
  assert(!transfer.empty());
  Outcome written;
  assert(files.UpdateSave(LinuxSaveOperation::kWrite, transfer, Of("partial plaintext"),
                          written.Done()));
  assert(written.Wait().status == Status::kSucceeded);
  if (mode != ExitMode::kCrash) {
    root = path.substr(0, path.rfind('/'));
    assert(StagingFiles() == 1);
    std::atomic<bool> cleaning{false};
    bloat::AppQuitDeadline deadline([&] { _exit(cleaning ? 0 : 2); }, [&] {
      cleaning = true;
      // A stalled filesystem never returns from the unlink before the deadline.
      if (mode == ExitMode::kBlockedQuit) std::this_thread::sleep_for(std::chrono::seconds(5));
      DiscardUnpublishedExports();
    }, HasUnpublishedExports);
    std::printf("%" G_GINT64_FORMAT "\n", g_get_monotonic_time());
    std::fflush(stdout);
    deadline.Arm();
    std::this_thread::sleep_for(std::chrono::seconds(6));
    _exit(3);
  }
  _exit(0);
}

void TestNamedExportQuit(bool blocked) {
  const auto path = Path("blocked.bin");
  WriteFile(path, "original");
  g_autofree char* self = g_file_read_link("/proc/self/exe", nullptr);
  const gchar* command[] = {self, blocked ? "--blocked-export-quit" : "--export-quit", path.c_str(), nullptr};
  gint status = -1;
  g_autofree gchar* armed_at = nullptr;
  assert(g_spawn_sync(nullptr, const_cast<gchar**>(command), nullptr, G_SPAWN_DEFAULT,
                      nullptr, nullptr, &armed_at, nullptr, &status, nullptr));
  assert(g_spawn_check_wait_status(status, nullptr) && armed_at);
  const auto elapsed_ms = (g_get_monotonic_time() - g_ascii_strtoll(armed_at, nullptr, 10)) / 1000;
  std::printf("%s named-export quit: %lld ms\n",
              blocked ? "Blocked" : "Responsive", static_cast<long long>(elapsed_ms));
  assert(elapsed_ms >= 150 && elapsed_ms < 1000);
  assert(ReadFile(path) == "original" && StagingFiles() == (blocked ? 1 : 0));
  GDir* dir = g_dir_open(root.c_str(), 0, nullptr);
  assert(dir);
  while (const char* name = g_dir_read_name(dir))
    if (g_str_has_prefix(name, ".bloat-export-")) assert(g_remove(Path(name).c_str()) == 0);
  g_dir_close(dir);
  assert(g_remove(path.c_str()) == 0);
}
#endif

void TestOrderingAndDisposal() {
  ScriptedChooser chooser;
  auto files = std::make_unique<LinuxFiles>(nullptr, nullptr, nullptr, chooser.Get());
  WriteFile(Path("a.txt"), "a");
  std::vector<std::string> order;
  Outcome first, second, third;
  assert(files->Pick([&](LinuxFileResult result) {
    order.push_back("first");
    first.value = result;
    // Work started by a completion queues behind earlier requests.
    assert(files->Pick(third.Done()));
  }));
  assert(files->Pick([&](LinuxFileResult result) {
    order.push_back("second");
    second.value = result;
  }));
  Pump();
  assert(chooser.requests.size() == 1);  // One dialog at a time.
  chooser.Answer(std::vector<std::string>{Path("a.txt")});
  first.Wait();
  chooser.Answer(std::nullopt);
  second.Wait();
  assert((order == std::vector<std::string>{"first", "second"}));
  // The third request is waiting in its dialog; disposal cancels it once and a
  // late selection is ignored.
  auto pending = chooser.Next();
  files->Dispose();
  assert(third.value && third.value->status == Status::kCancelled);
  pending.reply(std::vector<std::string>{Path("a.txt")});
  Pump();
  Outcome refused;
  assert(!files->Pick(refused.Done()));
  files.reset();
  assert(g_remove(Path("a.txt").c_str()) == 0);
}

// A file dialog left open holds the interactive lane; source reads and export
// updates in flight keep going meanwhile, and other dialogs still wait.
void TestTransfersDuringDialog() {
  ScriptedChooser chooser;
  LinuxFiles files(nullptr, nullptr, nullptr, chooser.Get());
  WriteFile(Path("source.txt"), "source");
  Outcome picked;
  assert(files.Pick(picked.Done()));
  chooser.Answer(std::vector<std::string>{Path("source.txt")});
  const auto source = picked.Wait().files.at(0);
  Outcome begun;
  assert(files.BeginSave("held.bin", begun.Done()));
  chooser.Answer(std::vector<std::string>{Path("held.bin")});
  const auto transfer = begun.Wait().transfer;
  assert(!transfer.empty());

  Outcome dialog, queued;
  assert(files.Pick(dialog.Done()));
  auto open = chooser.Next();  // Left unanswered.
  assert(files.Pick(queued.Done()));
  Outcome read;
  assert(files.ReadSource(source.id, 0, 6, false, read.Done()));
  const auto chunk = read.Wait();
  assert(chunk.status == Status::kSucceeded && chunk.files.size() == 1);
  assert(std::string(chunk.files[0].bytes.begin(), chunk.files[0].bytes.end()) == "source");
  Outcome written;
  assert(files.UpdateSave(LinuxSaveOperation::kWrite, transfer, Of("written"), written.Done()));
  assert(written.Wait().status == Status::kSucceeded);
  Outcome committed;
  assert(files.UpdateSave(LinuxSaveOperation::kCommit, transfer, {}, committed.Done()));
  assert(committed.Wait().status == Status::kSucceeded && ReadFile(Path("held.bin")) == "written");
  Pump();
  assert(!dialog.value && !queued.value && chooser.requests.empty());

  open.reply(std::nullopt);
  assert(dialog.Wait().status == Status::kCancelled);
  chooser.Answer(std::nullopt);
  assert(queued.Wait().status == Status::kCancelled);
  Close(files, source.id);
  for (const auto* name : {"source.txt", "held.bin"}) assert(g_remove(Path(name).c_str()) == 0);
}

void TestDrops() {
  ScriptedChooser chooser;
  std::vector<std::pair<LinuxFileResult, LinuxDropContext>> drops;
  LinuxFiles files(nullptr, nullptr, [&](LinuxFileResult result, LinuxDropContext context) {
    drops.emplace_back(std::move(result), std::move(context));
  }, chooser.Get());
  WriteFile(Path("dropped.txt"), "dropped");
  g_autofree char* uri = g_filename_to_uri(Path("dropped.txt").c_str(), nullptr, nullptr);
  files.DropUris({uri});  // No destination: refused.
  Pump();
  assert(drops.empty());
  files.SetDropContext(LinuxDropContext{"room-a", 1});
  files.DropUris({"# comment", uri});
  Until([&] { return drops.size() == 1; });
  assert((drops[0].second == LinuxDropContext{"room-a", 1}));
  assert(drops[0].first.status == Status::kSucceeded && drops[0].first.files.size() == 1);
  assert(ReadAll(files, drops[0].first.files[0]) == "dropped");
  // The destination changed while the files were opened: discarded.
  files.DropUris({uri});
  files.SetDropContext(LinuxDropContext{"room-a", 2});
  Outcome barrier;  // Queued behind the drop.
  assert(files.Pick(barrier.Done()));
  chooser.Answer(std::nullopt);
  barrier.Wait();
  assert(drops.size() == 1);
  files.DropUris({"sftp://example.invalid/file.txt"});
  Until([&] { return drops.size() == 2; });
  assert(drops[1].first.error == "Only files on this computer can be attached.");
  files.DropUris({uri, uri, uri, uri, uri});
  Until([&] { return drops.size() == 3; });
  assert(drops[2].first.error == "Choose at most four files.");
  const auto remote = std::string("file://other.invalid") + Path("dropped.txt");
  files.DropUris({remote});
  Until([&] { return drops.size() == 4; });
  assert(drops[3].first.status == Status::kFailed && drops[3].first.files.empty());
  files.DropUris({std::string("file://localhost") + Path("dropped.txt")});
  Until([&] { return drops.size() == 5; });
  assert(ReadAll(files, drops[4].first.files[0]) == "dropped");
  // Some sources name this computer by its host name.
  files.DropUris({std::string("file://") + g_get_host_name() + Path("dropped.txt")});
  Until([&] { return drops.size() == 6; });
  assert(drops[5].first.status == Status::kSucceeded);
  assert(ReadAll(files, drops[5].first.files[0]) == "dropped");
  assert(g_remove(Path("dropped.txt").c_str()) == 0);
}

// ---- Display mode ----

struct ClipboardData {
  std::string target;
  Bytes bytes;
};

void Offer(const std::vector<ClipboardData>& offers) {
  static std::vector<ClipboardData> current;
  current = offers;
  std::vector<GtkTargetEntry> targets;
  for (std::size_t i = 0; i < current.size(); ++i)
    targets.push_back({const_cast<gchar*>(current[i].target.c_str()), 0, static_cast<guint>(i)});
  assert(gtk_clipboard_set_with_data(gtk_clipboard_get(GDK_SELECTION_CLIPBOARD), targets.data(),
      static_cast<guint>(targets.size()),
      [](GtkClipboard*, GtkSelectionData* selection, guint info, gpointer) {
        const auto& offer = current.at(info);
        gtk_selection_data_set(selection, gdk_atom_intern(offer.target.c_str(), FALSE), 8,
                               offer.bytes.data(), static_cast<gint>(offer.bytes.size()));
      }, nullptr, nullptr));
}

LinuxFileResult Paste(LinuxFiles& files) {
  Outcome pasted;
  assert(files.Paste(pasted.Done()));
  return pasted.Wait();
}

Bytes Encode(GdkPixbuf* image, const char* type) {
  gchar* buffer = nullptr;
  gsize size = 0;
  assert(gdk_pixbuf_save_to_buffer(image, &buffer, &size, type, nullptr, nullptr));
  Bytes bytes(buffer, buffer + size);
  g_free(buffer);
  return bytes;
}

void TestClipboard() {
  LinuxFiles files(nullptr, nullptr, nullptr, [](GtkWindow*, bool, const std::string&, LinuxFiles::ChooserReply) {});
  WriteFile(Path("copied.txt"), "copied");
  g_autofree char* uri = g_filename_to_uri(Path("copied.txt").c_str(), nullptr, nullptr);
  Offer({{"text/uri-list", Of(std::string(uri) + "\r\n")}, {"text/plain", Of("ignored")}});
  auto result = Paste(files);
  assert(result.status == Status::kSucceeded && result.files.size() == 1);
  assert(result.files[0].name == "copied.txt" && ReadAll(files, result.files[0]) == "copied");
  // Files copied in a file manager are not clipboard images.
  assert(!result.files[0].clipboard_image);
  Offer({{"x-special/gnome-copied-files", Of(std::string("copy\n") + uri)}});
  result = Paste(files);
  assert(result.files.size() == 1 && ReadAll(files, result.files[0]) == "copied");
  assert(!result.files[0].clipboard_image);

  g_autoptr(GdkPixbuf) image = gdk_pixbuf_new(GDK_COLORSPACE_RGB, TRUE, 8, 3, 2);
  gdk_pixbuf_fill(image, 0x11223344);
  const auto png = Encode(image, "png");
  Offer({{"image/png", png}, {"text/plain", Of("caption")}});
  result = Paste(files);
  assert(result.files.size() == 1 && result.files[0].name == "clipboard.png");
  assert(result.files[0].mime == "image/png" && result.files[0].bytes == png && result.files[0].id.empty());
  assert(result.files[0].clipboard_image);
  // Other image formats are converted to PNG.
  Offer({{"image/bmp", Encode(image, "bmp")}});
  result = Paste(files);
  assert(result.status == Status::kSucceeded && result.files.size() == 1 && result.files[0].clipboard_image);
  g_autoptr(GdkPixbufLoader) loader = gdk_pixbuf_loader_new_with_type("png", nullptr);
  assert(gdk_pixbuf_loader_write(loader, result.files[0].bytes.data(), result.files[0].bytes.size(), nullptr));
  assert(gdk_pixbuf_loader_close(loader, nullptr));
  auto* decoded = gdk_pixbuf_loader_get_pixbuf(loader);
  assert(gdk_pixbuf_get_width(decoded) == 3 && gdk_pixbuf_get_height(decoded) == 2);

  Offer({{"text/plain", Of("just text")}});
  result = Paste(files);
  assert(result.status == Status::kSucceeded && result.files.empty());
  // A copied web link is a URI list too: nothing to attach, so it pastes as
  // text. Files on another computer are refused.
  Offer({{"text/uri-list", Of("https://example.invalid/page\r\n")}, {"text/plain", Of("link")}});
  result = Paste(files);
  assert(result.status == Status::kSucceeded && result.files.empty() && result.clipboard_text == "link");
  Offer({{"text/uri-list", Of("# comment\r\nmailto:someone@example.invalid\r\nHTTPS://example.invalid/Page\r\n")}});
  result = Paste(files);
  assert(result.status == Status::kSucceeded && result.files.empty());
  assert(result.clipboard_text == "mailto:someone@example.invalid\nHTTPS://example.invalid/Page");
  Offer({{"text/uri-list", Of("sftp://example.invalid/file.txt\r\n")}});
  assert(Paste(files).error == "Only files on this computer can be attached.");
  Offer({{"text/uri-list", Of("https://example.invalid/page\r\nsftp://example.invalid/file.txt\r\n")}});
  assert(Paste(files).error == "Only files on this computer can be attached.");
  Offer({{"x-special/gnome-copied-files", Of("copy\nfile://other.invalid" + Path("copied.txt"))}});
  result = Paste(files);
  assert(result.status == Status::kFailed && result.files.empty());
  assert(g_remove(Path("copied.txt").c_str()) == 0);
}

GtkWidget* Window(const char* title, int x, int y) {
  auto* window = gtk_window_new(GTK_WINDOW_TOPLEVEL);
  gtk_window_set_title(GTK_WINDOW(window), title);
  gtk_window_set_default_size(GTK_WINDOW(window), 200, 200);
  gtk_window_move(GTK_WINDOW(window), x, y);
  auto* area = gtk_event_box_new();
  gtk_container_add(GTK_CONTAINER(window), area);
  gtk_widget_show_all(window);
  return area;
}

void Drag(int from_x, int from_y, int to_x, int to_y) {
  const auto command = "xdotool mousemove " + std::to_string(from_x) + " " + std::to_string(from_y) +
      " mousedown 1 sleep 0.2 mousemove " + std::to_string(from_x + 20) + " " + std::to_string(from_y + 20) +
      " sleep 0.2 mousemove " + std::to_string(to_x) + " " + std::to_string(to_y) +
      " sleep 0.3 mousemove " + std::to_string(to_x + 5) + " " + std::to_string(to_y + 5) +
      " sleep 0.3 mouseup 1";
  g_auto(GStrv) argv = nullptr;
  assert(g_shell_parse_argv(command.c_str(), nullptr, &argv, nullptr));
  GPid pid;
  assert(g_spawn_async(nullptr, argv, nullptr, G_SPAWN_SEARCH_PATH, nullptr, nullptr, &pid, nullptr));
  g_spawn_close_pid(pid);
}

void TestRealDrop() {
  WriteFile(Path("dragged.txt"), "dragged");
  static std::string uri_list;
  g_autofree char* uri = g_filename_to_uri(Path("dragged.txt").c_str(), nullptr, nullptr);
  uri_list = std::string(uri) + "\r\n";
  auto* source = Window("Drag source", 50, 50);
  static const GtkTargetEntry kTargets[] = {{const_cast<gchar*>("text/uri-list"), 0, 0}};
  gtk_drag_source_set(source, GDK_BUTTON1_MASK, kTargets, 1, GDK_ACTION_COPY);
  g_signal_connect(source, "drag-data-get", G_CALLBACK(+[](GtkWidget*, GdkDragContext*,
      GtkSelectionData* selection, guint, guint, gpointer) {
    gtk_selection_data_set(selection, gdk_atom_intern_static_string("text/uri-list"), 8,
        reinterpret_cast<const guchar*>(uri_list.data()), static_cast<gint>(uri_list.size()));
  }), nullptr);
  auto* target = Window("Drop target", 400, 50);
  std::vector<std::pair<LinuxFileResult, LinuxDropContext>> drops;
  LinuxFiles files(nullptr, target, [&](LinuxFileResult result, LinuxDropContext context) {
    drops.emplace_back(std::move(result), std::move(context));
  }, [](GtkWindow*, bool, const std::string&, LinuxFiles::ChooserReply) {});
  Until([&] { return gtk_widget_get_mapped(source) && gtk_widget_get_mapped(target); });
  for (int i = 0; i < 20; ++i) {
    Pump();
    std::this_thread::sleep_for(std::chrono::milliseconds(25));
  }
  // Refused while no destination accepts drops.
  Drag(150, 150, 500, 150);
  const auto refused_until = std::chrono::steady_clock::now() + std::chrono::seconds(3);
  while (std::chrono::steady_clock::now() < refused_until) {
    Pump();
    std::this_thread::sleep_for(std::chrono::milliseconds(5));
  }
  assert(drops.empty());
  files.SetDropContext(LinuxDropContext{"composer", 7});
  Drag(150, 150, 500, 150);
  Until([&] { return drops.size() == 1; });
  assert((drops[0].second == LinuxDropContext{"composer", 7}));
  assert(drops[0].first.status == Status::kSucceeded && drops[0].first.files.size() == 1);
  assert(drops[0].first.files[0].name == "dragged.txt");
  assert(ReadAll(files, drops[0].first.files[0]) == "dragged");
  files.Dispose();
  assert(g_remove(Path("dragged.txt").c_str()) == 0);
}

}  // namespace

int main(int argc, char** argv) {
#ifdef __linux__
  if (argc == 3 && std::strcmp(argv[1], "--abandon-export") == 0) return AbandonExport(argv[2], ExitMode::kCrash);
  if (argc == 3 && std::strcmp(argv[1], "--export-quit") == 0) return AbandonExport(argv[2], ExitMode::kQuit);
  if (argc == 3 && std::strcmp(argv[1], "--blocked-export-quit") == 0) return AbandonExport(argv[2], ExitMode::kBlockedQuit);
#endif
  setvbuf(stdout, nullptr, _IONBF, 0);
  const bool display = argc == 2 && std::strcmp(argv[1], "--desktop") == 0;
  if (argc != 1 && !display) {
    std::fputs("Usage: linux_files_test [--desktop]\n", stderr);
    return 2;
  }
  if (display && !gtk_init_check(&argc, &argv)) {
    std::fputs("--desktop requires an X11 display.\n", stderr);
    return 2;
  }
  g_autofree char* directory = g_dir_make_tmp("linux-files-test-XXXXXX", nullptr);
  assert(directory != nullptr);
  root = directory;
  if (display) {
    std::puts("Clipboard files and images");
    TestClipboard();
    std::puts("Drag and drop");
    TestRealDrop();
  } else {
    std::puts("Names and media types");
    TestNames();
    std::puts("Picked file sources");
    TestPick();
    std::puts("Open source limit");
    TestOpenSourceLimit();
    std::puts("Atomic saves");
    TestSave();
#ifdef __linux__
    TestExportAcl();
#endif
    std::puts("Streamed saves");
    TestStreamedSave();
    std::puts("Saves without no-replace renames or hard links");
    TestLinklessSave();
#ifdef __linux__
    if (ExpectedStagingFiles() != 0) {
      // The primary test directory may be on NFS. Try a local tmpfs for the
      // anonymous crash case, without assuming either filesystem supports it.
      char tmpfs[] = "/dev/shm/bloat-files-XXXXXX";
      if (g_mkdtemp(tmpfs)) {
        const auto original_root = root;
        root = tmpfs;
        if (ExpectedStagingFiles() == 0) TestStreamedSave();
        root = original_root;
        assert(g_rmdir(tmpfs) == 0);
      }
    }
    force_named = true;
    TestStreamedSave();
    force_named = false;
    TestNamedExportQuit(false);
    TestNamedExportQuit(true);
#endif
    std::puts("Ordering and disposal");
    TestOrderingAndDisposal();
    std::puts("Transfers while a dialog is open");
    TestTransfersDuringDialog();
    std::puts("Drops");
    TestDrops();
  }
  assert(StagingFiles() == 0);
  assert(g_rmdir(directory) == 0);
  std::puts(display ? "Linux file display tests passed" : "Linux file tests passed");
}

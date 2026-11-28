#include "app_quit_deadline.h"
#include "desktop_preferences.h"
#include "instance_lease.h"
#include "quit_signals.h"
#include "startup_refusal.h"

#include <glib.h>
#include <fcntl.h>
#include <signal.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

#include <atomic>
#include <cassert>
#include <chrono>
#include <cstdio>
#include <functional>
#include <stdexcept>
#include <string>
#include <thread>
#include <vector>

namespace {

class Directory {
 public:
  Directory() {
    g_autofree gchar* value = g_dir_make_tmp("bloat-linux-policy-XXXXXX", nullptr);
    assert(value);
    path = value;
  }
  ~Directory() {
    unlink((path + "/notifications.ini").c_str());
    unlink((path + "/instance.lock").c_str());
    unlink((path + "/other").c_str());
    rmdir(path.c_str());
  }
  std::string path;
};

void Throws(const std::function<void()>& callback) {
  bool failed = false;
  try { callback(); } catch (const std::runtime_error&) { failed = true; }
  assert(failed);
}

void Put(const std::string& path, const std::string& value) {
  const int descriptor = open(path.c_str(), O_CREAT | O_TRUNC | O_WRONLY, 0600);
  assert(descriptor >= 0);
  assert(write(descriptor, value.data(), value.size()) ==
         static_cast<ssize_t>(value.size()));
  close(descriptor);
}

void TestLease() {
  Directory directory;
  {
    desktop_services::InstanceLease first;
    assert(first.Acquire(directory.path));
    assert(first.Acquire(directory.path));
    desktop_services::InstanceLease second;
    assert(!second.Acquire(directory.path));
    const pid_t child = fork();
    assert(child >= 0);
    if (child == 0) {
      desktop_services::InstanceLease other_process;
      _exit(other_process.Acquire(directory.path) ? 1 : 0);
    }
    int status;
    assert(waitpid(child, &status, 0) == child);
    assert(WIFEXITED(status) && WEXITSTATUS(status) == 0);
  }
  desktop_services::InstanceLease replacement;
  assert(replacement.Acquire(directory.path));
  struct stat status {};
  assert(stat((directory.path + "/instance.lock").c_str(), &status) == 0);
  assert((status.st_mode & 0777) == 0600);
}

void TestUnsafeLeasePaths() {
  Directory directory;
  const std::string alias = directory.path + "-alias";
  assert(symlink(directory.path.c_str(), alias.c_str()) == 0);
  desktop_services::InstanceLease lease;
  Throws([&] { lease.Acquire(alias); });
  unlink(alias.c_str());
  assert(chmod(directory.path.c_str(), 0755) == 0);
  Throws([&] { lease.Acquire(directory.path); });
  assert(chmod(directory.path.c_str(), 0700) == 0);
  const auto path = directory.path + "/instance.lock";
  Put(directory.path + "/other", "untouched");
  assert(symlink("other", path.c_str()) == 0);
  Throws([&] { lease.Acquire(directory.path); });
  unlink(path.c_str());
  assert(link((directory.path + "/other").c_str(), path.c_str()) == 0);
  Throws([&] { lease.Acquire(directory.path); });
  unlink(path.c_str());
  Put(path, "");
  assert(chmod(path.c_str(), 0644) == 0);
  Throws([&] { lease.Acquire(directory.path); });
}

void TestPreferences() {
  Directory directory;
  bloat::DesktopPreferences preferences(directory.path);
  assert((preferences.Read() ==
          bloat::NotificationPreferences{true, false, true, true, false}));
  const bloat::NotificationPreferences changed = {true, true, false, false, true};
  preferences.Write(changed);
  assert(preferences.Read() == changed);
  preferences.Write({false, false, true, true, false});
  assert((bloat::DesktopPreferences(directory.path).Read() ==
          bloat::NotificationPreferences{false, false, true, true, false}));
  struct stat status {};
  assert(stat((directory.path + "/notifications.ini").c_str(), &status) == 0);
  assert((status.st_mode & 0777) == 0600);
  Put(directory.path + "/notifications.ini", "[notifications]\nenabled=maybe\n");
  Throws([&] { preferences.Read(); });
  Throws([&] { preferences.Write(changed); });
  Put(directory.path + "/notifications.ini", std::string(4097, 'x'));
  Throws([&] { preferences.Read(); });
  unlink((directory.path + "/notifications.ini").c_str());
  assert(symlink("other", (directory.path + "/notifications.ini").c_str()) == 0);
  Put(directory.path + "/other", "untouched");
  Throws([&] { preferences.Write(changed); });
  g_autofree gchar* data = nullptr;
  assert(g_file_get_contents((directory.path + "/other").c_str(), &data,
                            nullptr, nullptr));
  assert(std::string(data) == "untouched");
  unlink((directory.path + "/notifications.ini").c_str());
  assert(mkfifo((directory.path + "/notifications.ini").c_str(), 0600) == 0);
  Throws([&] { preferences.Read(); });
}

void TestDeadlineCancellation() {
  std::atomic<int> fired{0}, cleaned{0};
  std::atomic<bool> staged{true};
  bloat::AppQuitDeadline deadline([&] { ++fired; }, [&] { ++cleaned; },
                                  [&] { return staged.load(); });
  deadline.Arm();
  assert(deadline.armed());
  assert(deadline.Cancel());
  std::this_thread::sleep_for(std::chrono::milliseconds(250));
  assert(!deadline.armed());
  assert(fired == 0 && cleaned == 0);
  staged = false;
  deadline.Arm();
  std::this_thread::sleep_for(std::chrono::milliseconds(100));
  deadline.Arm();
  std::this_thread::sleep_for(std::chrono::milliseconds(150));
  assert(fired == 1 && cleaned == 0);  // Repeated quit preserves the original deadline.
}

void TestCommittedQuitRefusesCancel() {
  // Once named-export cleanup starts, activation can no longer cancel the quit
  // (the runner then ignores it), and the deadline still ends the process.
  std::atomic<int> fired{0};
  std::atomic<bool> cleaning{false};
  bloat::AppQuitDeadline deadline([&] { ++fired; }, [&] { cleaning = true; }, [] { return true; });
  const auto armed_at = std::chrono::steady_clock::now();
  deadline.Arm();
  while (!cleaning && std::chrono::steady_clock::now() - armed_at < std::chrono::seconds(1))
    std::this_thread::sleep_for(std::chrono::milliseconds(1));
  const auto committed_after = std::chrono::duration_cast<std::chrono::milliseconds>(
      std::chrono::steady_clock::now() - armed_at);
  assert(cleaning && fired == 0 && committed_after.count() >= 140);
  assert(!deadline.Cancel());
  assert(deadline.armed());
  std::this_thread::sleep_for(std::chrono::milliseconds(150));
  assert(fired == 1 && !deadline.armed());
  // The deadline is uncommitted again for the next quit.
  cleaning = false;
  deadline.Arm();
  assert(deadline.Cancel());
  std::this_thread::sleep_for(std::chrono::milliseconds(250));
  assert(fired == 1 && !cleaning);
}

void TestBlockedMainThreadQuit() {
  // The child main thread never services GTK or Dart. The native deadline must
  // still terminate the whole process, retaining no helper after user quit.
  const auto start = std::chrono::steady_clock::now();
  const pid_t child = fork();
  assert(child >= 0);
  if (child == 0) {
    bloat::AppQuitDeadline deadline([] { _exit(0); });
    deadline.Arm();
    std::this_thread::sleep_for(std::chrono::seconds(5));
    _exit(1);
  }
  int status;
  assert(waitpid(child, &status, 0) == child);
  assert(WIFEXITED(status) && WEXITSTATUS(status) == 0);
  const auto elapsed = std::chrono::duration_cast<std::chrono::milliseconds>(
      std::chrono::steady_clock::now() - start);
  assert(elapsed.count() >= 150 && elapsed.count() < 1000);
  std::printf("Blocked main-thread quit completed in %lld ms\n",
              static_cast<long long>(elapsed.count()));
}

// A termination signal takes the checked quit: the stand-in for the runner's
// quit request arms the deadline, which ends the process after its delay
// instead of the signal ending it at once.
void TestQuitSignals() {
  for (const int number : {SIGTERM, SIGINT, SIGHUP}) {
    int ready[2];
    assert(pipe(ready) == 0);
    const pid_t child = fork();
    assert(child >= 0);
    if (child == 0) {
      close(ready[0]);
      bloat::AppQuitDeadline deadline([] { _exit(0); });
      int requests = 0;
      bloat::QuitSignals signals([&] { ++requests; deadline.Arm(); });
      if (write(ready[1], "r", 1) != 1) _exit(4);
      const auto until = g_get_monotonic_time() + 5 * G_USEC_PER_SEC;
      while (g_get_monotonic_time() < until) {
        g_main_context_iteration(nullptr, FALSE);
        g_usleep(1000);
      }
      _exit(requests == 0 ? 2 : 3);
    }
    close(ready[1]);
    char byte = 0;
    assert(read(ready[0], &byte, 1) == 1 && byte == 'r');
    close(ready[0]);
    const auto sent = std::chrono::steady_clock::now();
    assert(kill(child, number) == 0);
    // A repeated signal keeps the first deadline.
    std::this_thread::sleep_for(std::chrono::milliseconds(50));
    assert(kill(child, number) == 0);
    int status;
    assert(waitpid(child, &status, 0) == child);
    const auto elapsed = std::chrono::duration_cast<std::chrono::milliseconds>(
        std::chrono::steady_clock::now() - sent);
    assert(WIFEXITED(status) && WEXITSTATUS(status) == 0);
    assert(elapsed.count() >= 150 && elapsed.count() < 1000);
  }
  // Removing the sources restores the default action.
  const pid_t child = fork();
  assert(child >= 0);
  if (child == 0) {
    { bloat::QuitSignals signals([] {}); }
    kill(getpid(), SIGTERM);
    g_usleep(G_USEC_PER_SEC);
    _exit(0);
  }
  int status;
  assert(waitpid(child, &status, 0) == child);
  assert(WIFSIGNALED(status) && WTERMSIG(status) == SIGTERM);

  // A signal ignored at startup, as under nohup, is neither taken over nor
  // given back its default action.
  const pid_t ignoring = fork();
  assert(ignoring >= 0);
  if (ignoring == 0) {
    signal(SIGHUP, SIG_IGN);
    int requests = 0;
    {
      bloat::QuitSignals signals([&] { ++requests; });
      kill(getpid(), SIGHUP);
      const auto until = g_get_monotonic_time() + G_USEC_PER_SEC / 5;
      while (g_get_monotonic_time() < until) {
        g_main_context_iteration(nullptr, FALSE);
        g_usleep(1000);
      }
    }
    kill(getpid(), SIGHUP);
    g_usleep(G_USEC_PER_SEC / 5);
    _exit(requests == 0 ? 0 : 5);
  }
  assert(waitpid(ignoring, &status, 0) == ignoring);
  assert(WIFEXITED(status) && WEXITSTATUS(status) == 0);
}

std::vector<std::string>* printed = nullptr;

void TestStartupRefusal() {
  Directory home;
  const std::string directory = home.path + "/app";
  {
    desktop_services::InstanceLease lease;
    auto claim = bloat::ClaimStartup(lease, home.path, directory);
    assert(claim.preferences && claim.refusal.empty());
    // A lease held by another instance is refused.
    desktop_services::InstanceLease other;
    auto held = bloat::ClaimStartup(other, home.path, directory);
    assert(!held.preferences);
    assert(held.refusal == "Bloat is already running in another desktop session.");
  }
  // So is a data directory restored with group or other mode bits.
  assert(chmod(directory.c_str(), 0755) == 0);
  desktop_services::InstanceLease lease;
  auto unsafe = bloat::ClaimStartup(lease, home.path, directory);
  assert(!unsafe.preferences);
  assert(unsafe.refusal == "Bloat could not start safely: The application directory is not private.");
  assert(chmod(directory.c_str(), 0700) == 0);
  assert(unlink((directory + "/instance.lock").c_str()) == 0 && rmdir(directory.c_str()) == 0);
  // And a data home that cannot be created.
  Put(home.path + "/other", "a file");
  auto unavailable =
      bloat::ClaimStartup(lease, home.path + "/other/data", home.path + "/other/data/app");
  assert(!unavailable.preferences);
  assert(unavailable.refusal ==
         "Bloat could not start safely: The application data directory is unavailable.");

  // The message always reaches stderr, and the dialog as well when a display
  // is available.
  std::vector<std::string> output;
  printed = &output;
  const auto previous =
      g_set_printerr_handler([](const gchar* text) { printed->push_back(text); });
  std::vector<std::string> dialogs;
  const auto dialog = [&](const std::string& message) { dialogs.push_back(message); };
  assert(bloat::ReportStartupRefusal(unsafe.refusal, false, dialog) == 1);
  assert(output == std::vector<std::string>{unsafe.refusal + "\n"} && dialogs.empty());
  assert(bloat::ReportStartupRefusal(unsafe.refusal, true, dialog) == 1);
  assert(output.size() == 2 && output.back() == unsafe.refusal + "\n");
  assert(dialogs == std::vector<std::string>{unsafe.refusal});
  assert(bloat::ReportStartupRefusal(unsafe.refusal, true, nullptr) == 1 && output.size() == 3);
  g_set_printerr_handler(previous);
  printed = nullptr;
}

}  // namespace

int main() {
  TestLease();
  TestUnsafeLeasePaths();
  TestPreferences();
  TestDeadlineCancellation();
  TestCommittedQuitRefusesCancel();
  TestBlockedMainThreadQuit();
  TestQuitSignals();
  TestStartupRefusal();
  std::puts("Linux app policy tests passed");
}

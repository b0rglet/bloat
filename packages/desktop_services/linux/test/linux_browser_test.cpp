// Browser sign-in against private desktop entries: a fake https handler
// records the URL it is asked to open, and callbacks arrive through a real
// GApplication "open". Nothing reaches the user's browser or desktop.
#undef NDEBUG
#include <glib/gstdio.h>

#include <cassert>
#include <chrono>
#include <cstdio>
#include <functional>
#include <optional>
#include <string>
#include <thread>

#include "../linux_browser.h"

using namespace desktop_services;

namespace {

std::string root;

void Until(const std::function<bool()>& condition, int seconds = 10) {
  const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(seconds);
  while (!condition() && std::chrono::steady_clock::now() < deadline) {
    while (g_main_context_iteration(nullptr, FALSE)) {}
    std::this_thread::sleep_for(std::chrono::milliseconds(2));
  }
  assert(condition());
}

void Write(const std::string& path, const std::string& contents, int mode = 0644) {
  assert(g_file_set_contents(path.c_str(), contents.c_str(), -1, nullptr));
  assert(g_chmod(path.c_str(), mode) == 0);
}

std::string Opened() {
  gchar* contents = nullptr;
  if (!g_file_get_contents((root + "/opened").c_str(), &contents, nullptr, nullptr)) return {};
  std::string value(contents);
  g_free(contents);
  return value;
}

struct Result {
  bool done = false;
  std::optional<std::string> callback;
  std::string code;
  LinuxBrowserSignIn::Reply Reply() {
    return [this](std::optional<std::string> value, const char* error, const char*) {
      assert(!done);
      done = true;
      callback = std::move(value);
      code = error == nullptr ? "" : error;
    };
  }
};

void RemoveTree(const std::string& path) {
  if (g_file_test(path.c_str(), G_FILE_TEST_IS_DIR) && !g_file_test(path.c_str(), G_FILE_TEST_IS_SYMLINK)) {
    GDir* directory = g_dir_open(path.c_str(), 0, nullptr);
    assert(directory != nullptr);
    while (const char* name = g_dir_read_name(directory)) RemoveTree(path + "/" + name);
    g_dir_close(directory);
  }
  assert(g_remove(path.c_str()) == 0);
}

void Open(GApplication* application, const char* uri) {
  g_autoptr(GFile) file = g_file_new_for_uri(uri);
  GFile* files[] = {file};
  g_application_open(application, files, 1, "");
}

void TestUrls() {
  assert(BrowserUrlAllowed("https://auth.example/authorize?client=1"));
  assert(BrowserUrlAllowed("http://127.0.0.1:8008/oauth"));
  assert(BrowserUrlAllowed("http://localhost/x"));
  assert(BrowserUrlAllowed("http://[::1]:9/x"));
  for (const auto* url : {"", "http://example.com/", "file:///etc/passwd", "https://user@host/",
                          "javascript:alert(1)", "dev.slopbot.bloat:/auth/callback", "https:///path",
                          "https://host/\nx"})
    assert(!BrowserUrlAllowed(url));
}

void TestSignIn() {
  g_autoptr(GApplication) application = g_application_new("dev.slopbot.BrowserTest",
      G_APPLICATION_HANDLES_OPEN);
  assert(g_application_register(application, nullptr, nullptr));
  LinuxBrowserSignIn browser(application);
  assert(browser.Available());
  const std::string callback = "dev.slopbot.browsertest:/auth/callback";

  Result invalid;
  browser.Start("http://example.com/", callback, nullptr, invalid.Reply());
  assert(invalid.done && invalid.code == "invalidInput");
  Result query;
  browser.Start("https://auth.example/", callback + "?x=1", nullptr, query.Reply());
  assert(query.done && query.code == "invalidInput");
  Result unrouted;
  browser.Start("https://auth.example/", "other.scheme:/auth/callback", nullptr, unrouted.Reply());
  assert(unrouted.done && unrouted.code == "failed");

  Result signed_in;
  browser.Start("https://auth.example/authorize?state=s", callback, nullptr, signed_in.Reply());
  Until([] { return Opened() == "https://auth.example/authorize?state=s\n"; });
  Result second;
  browser.Start("https://auth.example/again", callback, nullptr, second.Reply());
  assert(second.done && second.code == "notReady");
  // Another route, a different scheme and non-callback files never complete it.
  Open(application, "dev.slopbot.browsertest:/auth/other?code=x");
  Open(application, "other.scheme:/auth/callback?code=x");
  Open(application, "file:///tmp/document.txt");
  assert(!signed_in.done);
  // Exercise the same desktop URI dispatch as the browser. This entry has
  // no executable. Only the running application's private bus can deliver it.
  assert(g_app_info_launch_default_for_uri(
      "dev.slopbot.browsertest:/auth/callback?code=abc&state=s", nullptr, nullptr));
  Until([&] { return signed_in.done; });
  assert(signed_in.code.empty());
  assert(signed_in.callback == "dev.slopbot.browsertest:/auth/callback?code=abc&state=s");
  // Without a pending request a callback is ignored.
  assert(!browser.Deliver("dev.slopbot.browsertest:/auth/callback?code=late"));

  // GVfs (as on GNOME) rewrites "scheme:/path" as "scheme:///path" before
  // "open". The reply keeps the registered form with the received query.
  Result rewritten;
  browser.Start("https://auth.example/gvfs", callback, nullptr, rewritten.Reply());
  assert(!browser.Deliver("dev.slopbot.browsertest://host/auth/callback?code=x"));
  assert(!browser.Deliver("dev.slopbot.browsertest:///auth/other?code=x"));
  assert(!rewritten.done);
  assert(browser.Deliver("DEV.slopbot.browsertest:///auth/callback?code=a%2Fb&state=s#"));
  assert(rewritten.done && rewritten.code.empty());
  assert(rewritten.callback == "dev.slopbot.browsertest:/auth/callback?code=a%2Fb&state=s#");
  Result bare;
  browser.Start("https://auth.example/bare", callback, nullptr, bare.Reply());
  assert(browser.Deliver("dev.slopbot.browsertest:///auth/callback"));
  assert(bare.done && bare.callback == callback);

  // A launcher that runs Exec starts a second process with the URI; it
  // forwards it to the running instance over the session bus.
  g_autoptr(GApplication) exec_host = g_application_new("dev.slopbot.ExecTest",
                                                        G_APPLICATION_HANDLES_OPEN);
  assert(g_application_register(exec_host, nullptr, nullptr));
  LinuxBrowserSignIn exec_browser(exec_host);
  assert(exec_browser.Available());
  Result forwarded;
  exec_browser.Start("https://auth.example/exec", "dev.slopbot.exectest:/auth/callback",
                     nullptr, forwarded.Reply());
  assert(g_app_info_launch_default_for_uri(
      "dev.slopbot.exectest:/auth/callback?code=exec&state=e", nullptr, nullptr));
  Until([&] { return forwarded.done; });
  assert(forwarded.code.empty());
  assert(forwarded.callback == "dev.slopbot.exectest:/auth/callback?code=exec&state=e");
  exec_browser.Dispose();

  Result cancelled;
  browser.Start("https://auth.example/cancel", callback, nullptr, cancelled.Reply());
  browser.Cancel();
  assert(cancelled.done && cancelled.code == "cancelled");
  Open(application, "dev.slopbot.browsertest:/auth/callback?code=after-cancel");

  // No handler for http in this private desktop: the launch fails.
  Result unlaunched;
  browser.Start("http://127.0.0.1:9/oauth", callback, nullptr, unlaunched.Reply());
  Until([&] { return unlaunched.done; });
  assert(unlaunched.code == "failed");

  Result disposed;
  browser.Start("https://auth.example/dispose", callback, nullptr, disposed.Reply());
  browser.Dispose();
  assert(disposed.done && disposed.code == "cancelled");
  assert(!browser.Available());
  Result after;
  browser.Start("https://auth.example/after", callback, nullptr, after.Reply());
  assert(after.done && after.code == "notReady");
  Until([] { return Opened().find("after") == std::string::npos; }, 1);

  // A host that does not accept "open", or has no desktop entry, cannot sign in.
  g_autoptr(GApplication) closed = g_application_new("dev.slopbot.BrowserTest",
                                                     G_APPLICATION_NON_UNIQUE);
  assert(!LinuxBrowserSignIn(closed).Available());
  g_autoptr(GApplication) unknown = g_application_new("dev.slopbot.Unregistered",
      static_cast<GApplicationFlags>(G_APPLICATION_HANDLES_OPEN | G_APPLICATION_NON_UNIQUE));
  assert(!LinuxBrowserSignIn(unknown).Available());
  assert(!LinuxBrowserSignIn(nullptr).Available());
  // The scheme's default handler must be the host's own desktop entry.
  g_autoptr(GApplication) other = g_application_new("dev.slopbot.OtherTest",
                                                    G_APPLICATION_HANDLES_OPEN);
  assert(g_application_register(other, nullptr, nullptr));
  assert(!LinuxBrowserSignIn(other).Available());
}

}  // namespace

// The runner's forwarding: register, and hand the URI to the primary instance.
int Forward(const char* uri) {
  g_autoptr(GApplication) application = g_application_new("dev.slopbot.ExecTest",
                                                          G_APPLICATION_HANDLES_OPEN);
  if (!g_application_register(application, nullptr, nullptr) ||
      !g_application_get_is_remote(application))
    return 1;
  g_autoptr(GFile) file = g_file_new_for_uri(uri);
  GFile* files[] = {file};
  g_application_open(application, files, 1, "");
  g_dbus_connection_flush_sync(g_application_get_dbus_connection(application), nullptr, nullptr);
  return 0;
}

int main(int argc, char** argv) {
  if (argc == 3 && std::string(argv[1]) == "--forward") return Forward(argv[2]);
  setvbuf(stdout, nullptr, _IONBF, 0);
  g_autofree char* directory = g_dir_make_tmp("linux-browser-test-XXXXXX", nullptr);
  assert(directory != nullptr);
  root = directory;
  for (const auto* sub : {"/data/applications", "/config", "/system"})
    assert(g_mkdir_with_parents((root + sub).c_str(), 0700) == 0);
  Write(root + "/browser", "#!/bin/sh\nprintf '%s\\n' \"$1\" >> '" + root + "/opened'\n", 0700);
  Write(root + "/app", "#!/bin/sh\nexit 0\n", 0700);
  const auto applications = root + "/data/applications/";
  Write(applications + "fake-browser.desktop",
        "[Desktop Entry]\nType=Application\nName=Fake browser\nExec=" + root +
        "/browser %u\nMimeType=x-scheme-handler/https;\n");
  // Application IDs map to desktop file names; the callback scheme is lower case.
  Write(applications + "dev.slopbot.BrowserTest.desktop",
        "[Desktop Entry]\nType=Application\nName=Browser test\nDBusActivatable=true\n"
        "MimeType=x-scheme-handler/dev.slopbot.browsertest;\n");
  // Exec only, as generic xdg-open uses it: this test binary is the second
  // process and forwards the URI like the runner does.
  g_autofree char* self = g_file_read_link("/proc/self/exe", nullptr);
  assert(self != nullptr);
  Write(applications + "dev.slopbot.ExecTest.desktop",
        "[Desktop Entry]\nType=Application\nName=Exec test\nExec=" + std::string(self) +
        " --forward %u\nMimeType=x-scheme-handler/dev.slopbot.exectest;\n");
  // Another application's entry handles this scheme.
  Write(applications + "dev.slopbot.Elsewhere.desktop",
        "[Desktop Entry]\nType=Application\nName=Elsewhere\nExec=" + root +
        "/app %u\nMimeType=x-scheme-handler/dev.slopbot.othertest;\n");
  // As installed: GIO resolves a private scheme from mimeapps.list or an
  // indexed desktop database, not from an unindexed entry alone.
  Write(root + "/config/mimeapps.list",
        "[Default Applications]\nx-scheme-handler/https=fake-browser.desktop\n"
        "x-scheme-handler/dev.slopbot.browsertest=dev.slopbot.BrowserTest.desktop\n"
        "x-scheme-handler/dev.slopbot.exectest=dev.slopbot.ExecTest.desktop\n"
        "x-scheme-handler/dev.slopbot.othertest=dev.slopbot.Elsewhere.desktop\n");
  // Set before GIO builds its desktop file index.
  g_setenv("XDG_DATA_HOME", (root + "/data").c_str(), TRUE);
  g_setenv("XDG_CONFIG_HOME", (root + "/config").c_str(), TRUE);
  g_setenv("XDG_DATA_DIRS", (root + "/system").c_str(), TRUE);
  g_setenv("XDG_CONFIG_DIRS", (root + "/system").c_str(), TRUE);
  g_autoptr(GTestDBus) bus = g_test_dbus_new(G_TEST_DBUS_NONE);
  g_test_dbus_up(bus);
  g_setenv("GIO_USE_VFS", "local", TRUE);
  std::puts("Browser URLs");
  TestUrls();
  std::puts("Browser sign-in");
  TestSignIn();
  g_test_dbus_down(bus);
  // GIO may add its own files (such as caches) under the private directories.
  RemoveTree(root);
  std::puts("Linux browser sign-in tests passed");
}

#ifndef DESKTOP_SERVICES_LINUX_LINUX_BROWSER_H_
#define DESKTOP_SERVICES_LINUX_LINUX_BROWSER_H_

#include <gio/gio.h>

#include <cstdint>
#include <functional>
#include <memory>
#include <optional>
#include <string>

namespace desktop_services {

// Browser sign-in with the desktop's default browser. The authorization server
// redirects to a private-use URI whose scheme the installed desktop entry of
// the host application handles. That launch reaches this process as
// GApplication "open" (the host must set G_APPLICATION_HANDLES_OPEN): directly
// through D-Bus activation, or forwarded over the session bus by a second
// process that a launcher started with the URI. The one URI whose route
// matches the pending callback completes the request and is returned in the
// registered callback's form. The SDK still validates state and PKCE; a URI
// can never start a request. Runs on the owning GLib main context.
class LinuxBrowserSignIn {
 public:
  // Exactly once per started request: the callback URI, or an error code and
  // message. The URI carries an authorization code; the caller wipes it.
  using Reply = std::function<void(std::optional<std::string> callback,
                                   const char* code, const char* message)>;

  explicit LinuxBrowserSignIn(GApplication* application);
  ~LinuxBrowserSignIn();
  LinuxBrowserSignIn(const LinuxBrowserSignIn&) = delete;
  LinuxBrowserSignIn& operator=(const LinuxBrowserSignIn&) = delete;

  // True when the host accepts "open" and the desktop routes the host's own
  // application ID, used as Bloat's callback scheme, to its desktop entry.
  bool Available() const;
  void Start(const std::string& url, const std::string& callback,
             GAppLaunchContext* context, Reply reply);
  void Cancel();
  // A URI received by "open". True if it completed the pending request. GIO
  // may have rewritten "scheme:/path" as "scheme:///path"; the reply uses the
  // callback passed to Start with the received query and fragment.
  bool Deliver(const std::string& uri);
  void Dispose();

 private:
  void Settle(std::optional<std::string> callback, const char* code, const char* message);
  bool Routes(const std::string& scheme) const;

  GWeakRef application_;
  gulong open_handler_ = 0;
  std::uint64_t generation_ = 0;
  std::optional<std::string> route_;
  std::string callback_;
  Reply reply_;
  GCancellable* launch_ = nullptr;
  bool disposed_ = false;
  // Late launch replies hold this weakly; it ends with disposal.
  std::shared_ptr<LinuxBrowserSignIn*> alive_ = std::make_shared<LinuxBrowserSignIn*>(this);
};

// Only https, or http to a loopback host, without user information or line
// breaks: never a file, callback or other local handler.
bool BrowserUrlAllowed(const std::string& url);

}  // namespace desktop_services
#endif

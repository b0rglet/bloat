#include "linux_browser.h"

#include <gio/gdesktopappinfo.h>

#include <memory>
#include <utility>

#include "protected_store.h"
#include "startup_router.h"

namespace desktop_services {
namespace {

std::string Lower(std::string value) {
  for (auto& c : value) c = g_ascii_tolower(c);
  return value;
}

std::string Scheme(const std::string& uri) {
  const auto colon = uri.find(':');
  return colon == std::string::npos ? std::string() : Lower(uri.substr(0, colon));
}

struct Launch {
  std::weak_ptr<LinuxBrowserSignIn*> owner;
  std::uint64_t generation;
};

}  // namespace

bool BrowserUrlAllowed(const std::string& url) {
  if (url.empty() || url.size() > 16384 || url.find_first_of(std::string("\r\n\0", 3)) != std::string::npos)
    return false;
  g_autoptr(GUri) uri = g_uri_parse(url.c_str(), G_URI_FLAGS_NONE, nullptr);
  if (uri == nullptr || g_uri_get_userinfo(uri) != nullptr || g_uri_get_host(uri) == nullptr) return false;
  const std::string scheme = g_uri_get_scheme(uri), host = g_uri_get_host(uri);
  if (host.empty()) return false;
  if (scheme == "https") return true;
  return scheme == "http" && (host == "localhost" || host == "127.0.0.1" || host == "::1");
}

LinuxBrowserSignIn::LinuxBrowserSignIn(GApplication* application) {
  g_weak_ref_init(&application_, application);
  if (application == nullptr) return;
  open_handler_ = g_signal_connect(application, "open", G_CALLBACK(+[](
      GApplication*, GFile** files, gint count, gchar*, gpointer data) {
    auto* self = static_cast<LinuxBrowserSignIn*>(data);
    for (gint i = 0; i < count; ++i) {
      g_autofree char* uri = g_file_get_uri(files[i]);
      if (uri == nullptr) continue;
      std::string value = uri;
      Wipe(uri, value.size());
      self->Deliver(value);
      Wipe(value.data(), value.size());
    }
  }), this);
}

LinuxBrowserSignIn::~LinuxBrowserSignIn() {
  Dispose();
  g_weak_ref_clear(&application_);
}

bool LinuxBrowserSignIn::Routes(const std::string& scheme) const {
  g_autoptr(GObject) object = G_OBJECT(g_weak_ref_get(const_cast<GWeakRef*>(&application_)));
  if (object == nullptr || scheme.empty()) return false;
  auto* application = G_APPLICATION(object);
  const char* identifier = g_application_get_application_id(application);
  if (identifier == nullptr || !g_application_get_is_registered(application) ||
      g_application_get_dbus_connection(application) == nullptr ||
      !(g_application_get_flags(application) & G_APPLICATION_HANDLES_OPEN))
    return false;
  // The host's own desktop entry reaches this instance either way: D-Bus
  // activation calls "open" directly, and a launcher that runs Exec starts a
  // second process, which forwards the URI to this one over the session bus.
  g_autoptr(GAppInfo) handler = g_app_info_get_default_for_uri_scheme(scheme.c_str());
  return handler != nullptr && G_IS_DESKTOP_APP_INFO(handler) &&
         g_app_info_get_id(handler) != nullptr &&
         std::string(g_app_info_get_id(handler)) == std::string(identifier) + ".desktop";
}

bool LinuxBrowserSignIn::Available() const {
  if (disposed_) return false;
  g_autoptr(GObject) object = G_OBJECT(g_weak_ref_get(const_cast<GWeakRef*>(&application_)));
  const char* identifier =
      object == nullptr ? nullptr : g_application_get_application_id(G_APPLICATION(object));
  return identifier != nullptr && Routes(Lower(identifier));
}

void LinuxBrowserSignIn::Start(const std::string& url, const std::string& callback,
                               GAppLaunchContext* context, Reply reply) {
  if (disposed_) {
    reply(std::nullopt, "notReady", "Desktop services have closed.");
    return;
  }
  if (route_) {
    reply(std::nullopt, "notReady", "A browser sign-in is already active.");
    return;
  }
  auto route = CallbackRoute(callback, true);
  if (!BrowserUrlAllowed(url) || !route) {
    reply(std::nullopt, "invalidInput", "A secure URL and registered callback are required.");
    return;
  }
  if (!Routes(Scheme(callback))) {
    reply(std::nullopt, "failed",
          "Browser sign-in needs Bloat's desktop entry. Install Bloat for this desktop, then try again.");
    return;
  }
  route_ = std::move(route);
  callback_ = callback;
  reply_ = std::move(reply);
  const auto generation = ++generation_;
  g_clear_object(&launch_);
  launch_ = g_cancellable_new();
  g_app_info_launch_default_for_uri_async(url.c_str(), context, launch_,
      [](GObject*, GAsyncResult* result, gpointer data) {
        std::unique_ptr<Launch> launch(static_cast<Launch*>(data));
        g_autoptr(GError) error = nullptr;
        if (g_app_info_launch_default_for_uri_finish(result, &error)) return;
        const auto owner = launch->owner.lock();
        if (!owner) return;
        auto* self = *owner;
        if (self->generation_ == launch->generation && self->route_)
          self->Settle(std::nullopt, "failed", "The web browser could not be opened.");
      },
      new Launch{alive_, generation});
}

void LinuxBrowserSignIn::Settle(std::optional<std::string> callback, const char* code,
                                const char* message) {
  auto reply = std::move(reply_);
  reply_ = nullptr;
  route_.reset();
  ++generation_;
  if (reply) reply(std::move(callback), code, message);
}

bool LinuxBrowserSignIn::Deliver(const std::string& uri) {
  if (disposed_ || !route_) return false;
  const auto route = CallbackRoute(uri, false);
  if (!route || *route != *route_) return false;
  // GIO may rewrite the URI on the way. GVfs, as on GNOME, turns
  // "scheme:/path?query" into "scheme:///path?query". The route has matched,
  // so reply in the registered form with the received query and fragment; the
  // SDK compares the callback route exactly.
  const auto suffix = uri.find_first_of("?#");
  std::string callback = callback_;
  if (suffix != std::string::npos) callback.append(uri, suffix, std::string::npos);
  Settle(std::move(callback), nullptr, nullptr);
  return true;
}

void LinuxBrowserSignIn::Cancel() {
  if (route_) Settle(std::nullopt, "cancelled", "Browser sign-in was cancelled.");
}

void LinuxBrowserSignIn::Dispose() {
  if (disposed_) return;
  Cancel();
  disposed_ = true;
  alive_.reset();
  if (launch_ != nullptr) {
    g_cancellable_cancel(launch_);
    g_clear_object(&launch_);
  }
  g_autoptr(GObject) application = G_OBJECT(g_weak_ref_get(&application_));
  if (application != nullptr && open_handler_ != 0) g_signal_handler_disconnect(application, open_handler_);
  open_handler_ = 0;
}

}  // namespace desktop_services

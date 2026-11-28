#include "startup_refusal.h"

#include <glib.h>

#include <exception>
#include <stdexcept>

namespace bloat {

StartupClaim ClaimStartup(desktop_services::InstanceLease& lease,
                          const std::string& data_home,
                          const std::string& directory) {
  StartupClaim claim;
  try {
    if (g_mkdir_with_parents(data_home.c_str(), 0700) != 0)
      throw std::runtime_error("The application data directory is unavailable.");
    if (!lease.Acquire(directory)) {
      claim.refusal = "Bloat is already running in another desktop session.";
      return claim;
    }
    claim.preferences.reset(new DesktopPreferences(directory));
  } catch (const std::exception& failure) {
    claim.refusal = std::string("Bloat could not start safely: ") + failure.what();
  }
  return claim;
}

int ReportStartupRefusal(const std::string& message, bool display_available,
                         const std::function<void(const std::string&)>& show_dialog) {
  g_printerr("%s\n", message.c_str());
  if (display_available && show_dialog) show_dialog(message);
  return 1;
}

}  // namespace bloat

#ifndef BLOAT_STARTUP_REFUSAL_H_
#define BLOAT_STARTUP_REFUSAL_H_

#include <functional>
#include <memory>
#include <string>

#include "desktop_preferences.h"
#include "instance_lease.h"

namespace bloat {

// The outcome of claiming Bloat's private data directory before the engine or
// any account store starts. Exactly one of `preferences` and `refusal` is set.
struct StartupClaim {
  std::unique_ptr<DesktopPreferences> preferences;
  std::string refusal;
};

// Creates `data_home` if needed, takes `lease` on `directory` (Bloat's private
// directory inside it) and opens its notification preferences. A lease held by
// another session and a directory that is not private (for example restored
// with group or other mode bits) are refusals, worded for the person who
// started Bloat.
StartupClaim ClaimStartup(desktop_services::InstanceLease& lease,
                          const std::string& data_home,
                          const std::string& directory);

// Reports a refused start on stderr, which a terminal shows, and, when a
// display is available, through `show_dialog`, because a desktop launcher
// shows no stderr. Returns the process's exit status.
int ReportStartupRefusal(const std::string& message, bool display_available,
                         const std::function<void(const std::string&)>& show_dialog);

}  // namespace bloat

#endif  // BLOAT_STARTUP_REFUSAL_H_

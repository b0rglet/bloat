#ifndef BLOAT_WINDOWS_STARTUP_ARGUMENTS_H_
#define BLOAT_WINDOWS_STARTUP_ARGUMENTS_H_
#include "startup_router.h"

namespace bloat {
// App-owned command grammar; no shell parsing, URL registration or SDK state.
// Normal launches have no arguments. Explicit routes are reserved for the WIP
// host/fixtures until notification and browser services pass native acceptance.
std::optional<desktop_services::Activation> ParseStartupArguments(const std::vector<std::string>& arguments);
}  // namespace bloat
#endif

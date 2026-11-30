#include "startup_arguments.h"

namespace bloat {
std::optional<desktop_services::Activation> ParseStartupArguments(const std::vector<std::string>& args) {
  using namespace desktop_services;
  Activation value{ActivationKind::kShow, {}, {}, {}, {}};
  if (args.empty() || (args.size() == 1 && args[0] == "--bloat-show")) return value;
  // COM appends -Embedding to the registered "<exe>" -Embedding command, so a
  // toast activation that starts Bloat passes the flag twice.
  if (args.size() <= 2 && args.front() == "-Embedding" && args.back() == "-Embedding") return value;
  if (args.size() == 2 && args[0] == "--bloat-callback") {
    value.kind = ActivationKind::kBrowser;
    value.uri = args[1];
  } else if (args.size() == 4 && args[0] == "--bloat-notification") {
    value.kind = ActivationKind::kNotification;
    value.scope = args[1];
    value.target = args[2];
    value.marker = args[3];
  } else return std::nullopt;
  if (!EncodeActivation(value)) return std::nullopt;
  return value;
}
}  // namespace bloat

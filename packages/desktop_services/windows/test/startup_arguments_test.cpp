#include "../../../../apps/bloat/windows/runner/startup_arguments.h"
#include <cstdlib>
#include <iostream>

void Check(bool value) { if (!value) { std::cerr << "Startup argument validation failed.\n"; std::exit(1); } }
int main() {
  using namespace desktop_services;
  using bloat::ParseStartupArguments;
  Check(ParseStartupArguments({})->kind == ActivationKind::kShow);
  Check(ParseStartupArguments({"--bloat-show"})->kind == ActivationKind::kShow);
  Check(ParseStartupArguments({"-Embedding"})->kind == ActivationKind::kShow);
  // COM appends -Embedding to the registered "<exe>" -Embedding command.
  const auto com = ParseStartupArguments({"-Embedding", "-Embedding"});
  Check(com && com->kind == ActivationKind::kShow);
  const auto notification = ParseStartupArguments({"--bloat-notification", "opaque scope", "target&value", "marker"});
  Check(notification && notification->scope == "opaque scope" && notification->target == "target&value");
  const auto browser = ParseStartupArguments({"--bloat-callback", "dev.slopbot.bloat:/auth/callback?code=synthetic&state=opaque"});
  Check(browser && browser->kind == ActivationKind::kBrowser);
  for (const auto& args : std::vector<std::vector<std::string>>{
      {"--unknown"}, {"--bloat-show", "extra"}, {"--bloat-callback"},
      {"-Embedding", "extra"}, {"--bloat-show", "-Embedding"}, {"-Embedding", "-Embedding", "-Embedding"},
      {"--bloat-notification", "scope", "target"}, {"--bloat-notification", "", "target", "marker"},
      {"--bloat-callback", std::string(8193, 'a')}, {"--bloat-callback", std::string("a\0b", 3)},
      {"--bloat-callback=dev.slopbot.bloat:/auth/callback"}}) Check(!ParseStartupArguments(args));
  std::cout << "Startup arguments: explicit bounded routes and literal values passed.\n";
}

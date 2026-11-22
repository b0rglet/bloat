#include <cstring>

#include "my_application.h"

int main(int argc, char** argv) {
  // GApplication parses a copy. A browser sign-in callback (Bloat's own URI
  // scheme) carries a one-time code, so it is cleared from the command line
  // other processes can read (/proc/<pid>/cmdline) for the rest of this
  // process's life, including when it starts Bloat without forwarding it.
  g_auto(GStrv) arguments = g_strdupv(argv);
  for (int i = 1; i < argc; ++i) {
    if (g_ascii_strncasecmp(argv[i], APPLICATION_ID ":", sizeof(APPLICATION_ID)) == 0)
      std::memset(argv[i], 0, std::strlen(argv[i]));
  }
  g_autoptr(MyApplication) app = my_application_new();
  return g_application_run(G_APPLICATION(app), argc, arguments);
}

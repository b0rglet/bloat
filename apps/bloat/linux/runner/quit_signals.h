#ifndef BLOAT_QUIT_SIGNALS_H_
#define BLOAT_QUIT_SIGNALS_H_

#include <glib.h>

#include <functional>
#include <vector>

namespace bloat {

// While alive, SIGTERM, SIGINT and SIGHUP no longer end the process at once:
// each calls `quit` on the default GLib main context, so that a kill, a
// terminal hang-up or a session that stops its processes takes the runner's
// checked quit. Repeated signals call `quit` again. Like a window close, they
// wait for the main context; a stalled GTK thread still needs SIGKILL. A
// signal that Bloat was started with ignored, as nohup ignores SIGHUP and a
// shell ignores SIGINT for a background job, stays ignored.
class QuitSignals {
 public:
  explicit QuitSignals(std::function<void()> quit);
  ~QuitSignals();
  QuitSignals(const QuitSignals&) = delete;
  QuitSignals& operator=(const QuitSignals&) = delete;

 private:
  static gboolean Received(gpointer data);
  std::function<void()> quit_;
  std::vector<guint> sources_;
};

}  // namespace bloat

#endif  // BLOAT_QUIT_SIGNALS_H_

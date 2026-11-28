#include "quit_signals.h"

#include <glib-unix.h>
#include <signal.h>

#include <utility>

namespace bloat {

QuitSignals::QuitSignals(std::function<void()> quit) : quit_(std::move(quit)) {
  for (const int number : {SIGTERM, SIGINT, SIGHUP})
    sources_.push_back(g_unix_signal_add(number, Received, this));
}

QuitSignals::~QuitSignals() {
  // GLib restores the default action once a signal has no remaining source.
  for (const guint source : sources_) g_source_remove(source);
}

gboolean QuitSignals::Received(gpointer data) {
  auto* self = static_cast<QuitSignals*>(data);
  if (self->quit_) self->quit_();
  return G_SOURCE_CONTINUE;
}

}  // namespace bloat

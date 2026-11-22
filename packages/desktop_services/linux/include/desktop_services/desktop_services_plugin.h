#ifndef DESKTOP_SERVICES_LINUX_PLUGIN_H_
#define DESKTOP_SERVICES_LINUX_PLUGIN_H_

#include <flutter_linux/flutter_linux.h>

G_BEGIN_DECLS
G_MODULE_EXPORT void desktop_services_plugin_register_with_registrar(
    FlPluginRegistrar* registrar);

// Removes the staging files of unfinished file exports on filesystems without
// O_TMPFILE. Safe from any thread and without the GLib main loop, for a host
// that ends the process with _exit() when its quit deadline passes; it gives
// up rather than wait if another thread holds the staging registry.
G_MODULE_EXPORT void desktop_services_plugin_discard_unpublished_exports(void);
G_END_DECLS

#endif

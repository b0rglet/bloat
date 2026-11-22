#ifndef DESKTOP_SERVICES_LINUX_PLUGIN_H_
#define DESKTOP_SERVICES_LINUX_PLUGIN_H_

#include <flutter_linux/flutter_linux.h>

G_BEGIN_DECLS
G_MODULE_EXPORT void desktop_services_plugin_register_with_registrar(
    FlPluginRegistrar* registrar);

// Best-effort cleanup at committed shutdown. May block on filesystem I/O.
G_MODULE_EXPORT void desktop_services_plugin_discard_unpublished_exports(void);
// Checks for named staging files without waiting on cleanup or the filesystem.
G_MODULE_EXPORT gboolean desktop_services_plugin_has_unpublished_exports(void);
G_END_DECLS

#endif

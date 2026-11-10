#ifndef DESKTOP_SERVICES_LINUX_PLUGIN_H_
#define DESKTOP_SERVICES_LINUX_PLUGIN_H_

#include <flutter_linux/flutter_linux.h>

G_BEGIN_DECLS
G_MODULE_EXPORT void desktop_services_plugin_register_with_registrar(
    FlPluginRegistrar* registrar);
G_END_DECLS

#endif

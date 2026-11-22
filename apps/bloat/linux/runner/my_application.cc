#include "my_application.h"

#include <flutter_linux/flutter_linux.h>
#include <unistd.h>

#include <exception>
#include <stdexcept>
#include <string>
#ifdef GDK_WINDOWING_X11
#include <gdk/gdkx.h>
#endif

#include "flutter/generated_plugin_registrant.h"
#include <desktop_services/desktop_services_plugin.h>
#include "app_quit_deadline.h"
#include "desktop_preferences.h"
#include "instance_lease.h"

struct _MyApplication {
  GtkApplication parent_instance;
  char** dart_entrypoint_arguments;
  GtkWindow* window;
  FlMethodChannel* desktop_channel;
  FlMethodChannel* quit_channel;
  FlMethodChannel* windows_channel;
  // Settings/About windows that a quit hid, shown again if it is cancelled.
  GPtrArray* withdrawn_windows;
  desktop_services::InstanceLease* lease;
  bloat::DesktopPreferences* preferences;
  bloat::AppQuitDeadline* quit_deadline;
  gboolean withdrawn;
  gboolean exit_pending;
  gboolean first_frame_received;
  // Set by the first frame or the reveal fallback; the window may then map.
  gboolean revealable;
  guint reveal_timeout;
};

G_DEFINE_TYPE(MyApplication, my_application, GTK_TYPE_APPLICATION)

// A window normally maps on Flutter's first frame so it never shows an
// unpainted surface. If a GPU or driver never produces that frame, the hidden
// process would still hold the instance lease and every later launch would only
// activate an invisible window. Reveal it after this bound so the user can see
// and close it.
constexpr guint kRevealFallbackSeconds = 10;

static void reveal(MyApplication* self) {
  if (self->reveal_timeout != 0) {
    g_source_remove(self->reveal_timeout);
    self->reveal_timeout = 0;
  }
  self->revealable = TRUE;
  if (self->window && !self->withdrawn)
    gtk_widget_show(GTK_WIDGET(self->window));
}

// Called when first Flutter frame received.
static void first_frame_cb(MyApplication* self, FlView*) {
  self->first_frame_received = TRUE;
  reveal(self);
}

static gboolean reveal_fallback(gpointer data) {
  auto* self = MY_APPLICATION(data);
  self->reveal_timeout = 0;
  if (!self->first_frame_received)
    g_printerr("Bloat has not drawn its first frame after %u seconds; showing "
               "its window anyway.\n", kRevealFallbackSeconds);
  reveal(self);
  return G_SOURCE_REMOVE;
}

static void set_window_icon(GtkWindow* window);

// Hides the main window and every Settings/About window adopted by the
// application; a quit removes all of Bloat's presentation at once.
static void withdraw(MyApplication* self) {
  self->exit_pending = TRUE;
  self->withdrawn = TRUE;
  if (self->window) gtk_widget_hide(GTK_WIDGET(self->window));
  for (GList* item = gtk_application_get_windows(GTK_APPLICATION(self));
       item != nullptr; item = item->next) {
    auto* window = GTK_WINDOW(item->data);
    if (window == self->window || !gtk_widget_get_visible(GTK_WIDGET(window)))
      continue;
    g_ptr_array_add(self->withdrawn_windows, g_object_ref(window));
    gtk_widget_hide(GTK_WIDGET(window));
  }
}

static void restore(MyApplication* self) {
  if (self->quit_deadline->armed()) return;
  self->withdrawn = FALSE;
  // Auxiliary windows return behind the main window.
  for (guint i = 0; i < self->withdrawn_windows->len; ++i) {
    auto* window = GTK_WINDOW(g_ptr_array_index(self->withdrawn_windows, i));
    if (gtk_window_get_application(window) == GTK_APPLICATION(self))
      gtk_widget_show(GTK_WIDGET(window));
  }
  g_ptr_array_set_size(self->withdrawn_windows, 0);
  if (self->window && self->revealable) {
    gtk_window_deiconify(self->window);
    gtk_window_present(self->window);
  }
}

// The auxiliary toplevel at `windowHandle`: any toplevel for "adopt", only an
// adopted one otherwise; never the main window. The handle is only compared
// with live windows, never dereferenced.
static GtkWindow* auxiliary_window(MyApplication* self, FlValue* arguments,
                                   bool adopted) {
  FlValue* handle = arguments != nullptr &&
                            fl_value_get_type(arguments) == FL_VALUE_TYPE_MAP
                        ? fl_value_lookup_string(arguments, "windowHandle")
                        : nullptr;
  if (handle == nullptr || fl_value_get_type(handle) != FL_VALUE_TYPE_INT)
    return nullptr;
  const auto address = static_cast<guintptr>(fl_value_get_int(handle));
  g_autoptr(GList) toplevels = gtk_window_list_toplevels();
  for (GList* item = toplevels; item != nullptr; item = item->next) {
    auto* window = GTK_WINDOW(item->data);
    if (reinterpret_cast<guintptr>(window) != address || window == self->window)
      continue;
    if (adopted &&
        gtk_window_get_application(window) != GTK_APPLICATION(self))
      return nullptr;
    return window;
  }
  return nullptr;
}

// Flutter's experimental windowing creates Settings/About as plain GTK
// windows. Adopting them into the application gives them its accelerators
// (Ctrl+Q) and lets a quit hide them with the main window. Flutter 3.47
// aborts on X11 when such a view is destroyed (a GLX error), so Bloat hides
// a closed window and presents it again instead.
static void windows_method(FlMethodChannel*, FlMethodCall* call, gpointer data) {
  auto* self = MY_APPLICATION(data);
  const char* name = fl_method_call_get_name(call);
  if (g_str_equal(name, "enabled")) {
    g_autoptr(FlValue) value = fl_value_new_bool(TRUE);
    fl_method_call_respond_success(call, value, nullptr);
    return;
  }
  const bool adopt = g_str_equal(name, "adopt");
  if (!adopt && !g_str_equal(name, "present") && !g_str_equal(name, "hide")) {
    fl_method_call_respond_not_implemented(call, nullptr);
    return;
  }
  GtkWindow* window =
      auxiliary_window(self, fl_method_call_get_args(call), !adopt);
  if (window == nullptr) {
    fl_method_call_respond_error(call, "invalidInput",
                                 "No such auxiliary window.", nullptr, nullptr);
    return;
  }
  if (adopt) {
    gtk_window_set_application(window, GTK_APPLICATION(self));
    set_window_icon(window);
  } else if (g_str_equal(name, "hide")) {
    gtk_widget_hide(GTK_WIDGET(window));
  } else if (!self->withdrawn) {
    gtk_window_present(window);
  }
  fl_method_call_respond_success(call, nullptr, nullptr);
}

// Connected before FlView realizes and installs its own delete-event handler.
// Arm the deadline before allowing Flutter to request checked shutdown.
static gboolean user_close(GtkWidget*, GdkEvent*, MyApplication* self) {
  self->quit_deadline->Arm();
  withdraw(self);
  return FALSE;
}

static void quit_action(GSimpleAction*, GVariant*, gpointer data) {
  auto* self = MY_APPLICATION(data);
  if (self->window) gtk_window_close(self->window);
}

static void desktop_method(FlMethodChannel*, FlMethodCall* call, gpointer data) {
  auto* self = MY_APPLICATION(data);
  const char* name = fl_method_call_get_name(call);
  try {
    if (g_str_equal(name, "status")) {
      const auto preferences = self->preferences->Read();
      g_autoptr(FlValue) values = fl_value_new_map();
      for (size_t i = 0; i < preferences.size(); ++i)
        fl_value_set_string_take(values, bloat::kNotificationPreferenceNames[i],
                                 fl_value_new_bool(preferences[i]));
      g_autoptr(FlValue) result = fl_value_new_map();
      fl_value_set_string_take(result, "preferences", fl_value_ref(values));
      fl_method_call_respond_success(call, result, nullptr);
    } else if (g_str_equal(name, "preferences")) {
      FlValue* arguments = fl_method_call_get_args(call);
      if (fl_value_get_type(arguments) != FL_VALUE_TYPE_MAP)
        throw std::runtime_error("Invalid preferences.");
      bloat::NotificationPreferences preferences;
      for (size_t i = 0; i < preferences.size(); ++i) {
        FlValue* value = fl_value_lookup_string(
            arguments, bloat::kNotificationPreferenceNames[i]);
        if (!value || fl_value_get_type(value) != FL_VALUE_TYPE_BOOL)
          throw std::runtime_error("Invalid preference toggle.");
        preferences[i] = fl_value_get_bool(value);
      }
      self->preferences->Write(preferences);
      fl_method_call_respond_success(call, nullptr, nullptr);
    } else {
      fl_method_call_respond_not_implemented(call, nullptr);
    }
  } catch (const std::exception&) {
    fl_method_call_respond_error(
        call, "storage", "Notification preferences are unavailable. Existing data was preserved.",
        nullptr, nullptr);
  }
}

static void quit_method(FlMethodChannel*, FlMethodCall* call, gpointer data) {
  auto* self = MY_APPLICATION(data);
  const char* name = fl_method_call_get_name(call);
  if (g_str_equal(name, "userInitiated")) {
    g_autoptr(FlValue) value = fl_value_new_bool(self->quit_deadline->armed());
    fl_method_call_respond_success(call, value, nullptr);
    return;
  }
  if (g_str_equal(name, "begin")) {
    withdraw(self);
  } else if (g_str_equal(name, "restore")) {
    restore(self);
  } else if (g_str_equal(name, "finish")) {
    if (!self->quit_deadline->armed()) {
      self->exit_pending = FALSE;
      restore(self);
    }
  } else {
    fl_method_call_respond_not_implemented(call, nullptr);
    return;
  }
  fl_method_call_respond_success(call, nullptr, nullptr);
}

// An installed desktop provides the icon theme entry. A bundle run from its
// build or install directory uses its own copy, so X11 window managers and
// task switchers still show Bloat's icon.
static void set_window_icon(GtkWindow* window) {
  if (gtk_icon_theme_has_icon(gtk_icon_theme_get_default(), APPLICATION_ID)) {
    gtk_window_set_icon_name(window, APPLICATION_ID);
    return;
  }
  g_autofree gchar* executable = g_file_read_link("/proc/self/exe", nullptr);
  if (executable == nullptr) return;
  g_autofree gchar* directory = g_path_get_dirname(executable);
  g_autofree gchar* icon =
      g_build_filename(directory, "share", "icons", "hicolor", "256x256",
                       "apps", APPLICATION_ID ".png", nullptr);
  if (g_file_test(icon, G_FILE_TEST_IS_REGULAR))
    gtk_window_set_icon_from_file(window, icon, nullptr);
}

// Implements GApplication::activate.
static void my_application_activate(GApplication* application) {
  MyApplication* self = MY_APPLICATION(application);
  if (!self->preferences) return;
  if (self->window) {
    if (self->exit_pending || self->quit_deadline->armed()) {
      self->quit_deadline->Cancel();
      if (self->quit_channel)
        fl_method_channel_invoke_method(self->quit_channel, "reopen", nullptr,
                                        nullptr, nullptr, nullptr);
    }
    restore(self);
    return;
  }
  self->first_frame_received = FALSE;
  self->revealable = FALSE;
  GtkWindow* window =
      GTK_WINDOW(gtk_application_window_new(GTK_APPLICATION(application)));
  self->window = window;
  g_object_add_weak_pointer(G_OBJECT(window),
                            reinterpret_cast<gpointer*>(&self->window));
  g_signal_connect(window, "delete-event", G_CALLBACK(user_close), self);

  // Use a header bar when running in GNOME as this is the common style used
  // by applications and is the setup most users will be using (e.g. Ubuntu
  // desktop).
  // If running on X and not using GNOME then just use a traditional title bar
  // in case the window manager does more exotic layout, e.g. tiling.
  // If running on Wayland assume the header bar will work (may need changing
  // if future cases occur).
  gboolean use_header_bar = TRUE;
#ifdef GDK_WINDOWING_X11
  GdkScreen* screen = gtk_window_get_screen(window);
  if (GDK_IS_X11_SCREEN(screen)) {
    const gchar* wm_name = gdk_x11_screen_get_window_manager_name(screen);
    if (g_strcmp0(wm_name, "GNOME Shell") != 0) {
      use_header_bar = FALSE;
    }
  }
#endif
  if (use_header_bar) {
    GtkHeaderBar* header_bar = GTK_HEADER_BAR(gtk_header_bar_new());
    gtk_widget_show(GTK_WIDGET(header_bar));
    gtk_header_bar_set_title(header_bar, "Bloat");
    gtk_header_bar_set_show_close_button(header_bar, TRUE);
    gtk_window_set_titlebar(window, GTK_WIDGET(header_bar));
  } else {
    gtk_window_set_title(window, "Bloat");
  }

  gtk_window_set_default_size(window, 1280, 720);
  set_window_icon(window);

  g_autoptr(FlDartProject) project = fl_dart_project_new();
  if (g_strcmp0(g_getenv("FLUTTER_LINUX_RENDERER"), "software") == 0) {
    // The software surface draws with Skia. Select matching text rendering
    // before starting the engine, including in release builds.
    fl_dart_project_set_enable_impeller(project, FALSE);
  }
  fl_dart_project_set_dart_entrypoint_arguments(
      project, self->dart_entrypoint_arguments);

  FlView* view = fl_view_new(project);
  FlBinaryMessenger* messenger =
      fl_engine_get_binary_messenger(fl_view_get_engine(view));
  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  self->desktop_channel = fl_method_channel_new(
      messenger, "dev.slopbot.bloat/desktop", FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(self->desktop_channel,
                                            desktop_method, self, nullptr);
  self->windows_channel = fl_method_channel_new(
      messenger, "dev.slopbot.bloat/windows", FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(self->windows_channel,
                                            windows_method, self, nullptr);
  self->quit_channel = fl_method_channel_new(
      messenger, "dev.slopbot.bloat/quit", FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(self->quit_channel,
                                            quit_method, self, nullptr);
  GdkRGBA background_color;
  // Background defaults to black, override it here if necessary, e.g. #00000000
  // for transparent.
  gdk_rgba_parse(&background_color, "#000000");
  fl_view_set_background_color(view, &background_color);
  gtk_widget_show(GTK_WIDGET(view));
  gtk_container_add(GTK_CONTAINER(window), GTK_WIDGET(view));

  // Show the window when Flutter renders.
  // Requires the view to be realized so we can start rendering.
  g_signal_connect_swapped(view, "first-frame", G_CALLBACK(first_frame_cb),
                           self);
  gtk_widget_realize(GTK_WIDGET(view));
  self->reveal_timeout =
      g_timeout_add_seconds(kRevealFallbackSeconds, reveal_fallback, self);

  fl_register_plugins(FL_PLUGIN_REGISTRY(view));

  gtk_widget_grab_focus(GTK_WIDGET(view));
}

// Implements GApplication::open. desktop_services completes a pending browser
// sign-in from the "open" signal; the window comes forward like any activation.
static void my_application_open(GApplication* application, GFile**, gint,
                                const gchar*) {
  my_application_activate(application);
}

// Implements GApplication::local_command_line.
static gboolean my_application_local_command_line(GApplication* application,
                                                  gchar*** arguments,
                                                  int* exit_status) {
  MyApplication* self = MY_APPLICATION(application);
  // A browser sign-in callback (Bloat's own URI scheme) reaches the desktop
  // entry. D-Bus activation delivers it to the running instance as "open".
  // Launchers that run Exec instead, such as generic xdg-open and KDE, pass it
  // here. It is forwarded to the running instance over the session bus and is
  // never a Dart entrypoint argument.
  g_autoptr(GPtrArray) dart_arguments = g_ptr_array_new();
  g_autoptr(GPtrArray) callbacks = g_ptr_array_new_with_free_func(g_object_unref);
  for (gchar** argument = *arguments + 1; *argument != nullptr; ++argument) {
    if (g_ascii_strncasecmp(*argument, APPLICATION_ID ":", sizeof(APPLICATION_ID)) == 0)
      g_ptr_array_add(callbacks, g_file_new_for_uri(*argument));
    else
      g_ptr_array_add(dart_arguments, g_strdup(*argument));
  }
  g_ptr_array_add(dart_arguments, nullptr);
  self->dart_entrypoint_arguments =
      reinterpret_cast<gchar**>(g_ptr_array_free(g_steal_pointer(&dart_arguments), FALSE));

  g_autoptr(GError) error = nullptr;
  if (!g_application_register(application, nullptr, &error)) {
    g_warning("Failed to register: %s", error->message);
    *exit_status = 1;
    return TRUE;
  }

  // The running instance completes a pending sign-in from "open". A new
  // instance has no pending sign-in, so it starts without the callback.
  if (g_application_get_is_remote(application) && callbacks->len > 0) {
    g_application_open(application, reinterpret_cast<GFile**>(callbacks->pdata),
                       static_cast<gint>(callbacks->len), "");
    *exit_status = 0;
    return TRUE;
  }

  // Same-session secondary launches are forwarded by GApplication. A private
  // file lease also protects account stores from a second desktop/session bus.
  if (!g_application_get_is_remote(application)) {
    g_autofree gchar* directory =
        g_build_filename(g_get_user_data_dir(), APPLICATION_ID, nullptr);
    try {
      if (g_mkdir_with_parents(g_get_user_data_dir(), 0700) != 0)
        throw std::runtime_error("The application data directory is unavailable.");
      if (!self->lease->Acquire(directory)) {
        g_printerr("Bloat is already running in another desktop session.\n");
        *exit_status = 1;
        return TRUE;
      }
      self->preferences = new bloat::DesktopPreferences(directory);
    } catch (const std::exception& failure) {
      g_printerr("Bloat could not start safely: %s\n", failure.what());
      *exit_status = 1;
      return TRUE;
    }
  }

  g_application_activate(application);
  *exit_status = 0;

  return TRUE;
}

// Implements GApplication::startup.
static void my_application_startup(GApplication* application) {
  G_APPLICATION_CLASS(my_application_parent_class)->startup(application);
  g_autoptr(GSimpleAction) quit = g_simple_action_new("quit", nullptr);
  g_signal_connect(quit, "activate", G_CALLBACK(quit_action), application);
  g_action_map_add_action(G_ACTION_MAP(application), G_ACTION(quit));
  const char* shortcuts[] = {"<Primary>q", nullptr};
  gtk_application_set_accels_for_action(GTK_APPLICATION(application),
                                        "app.quit", shortcuts);
  g_autoptr(GMenu) menu = g_menu_new();
  g_menu_append(menu, "Quit Bloat", "app.quit");
  gtk_application_set_app_menu(GTK_APPLICATION(application), G_MENU_MODEL(menu));
}

// Implements GApplication::shutdown.
static void my_application_shutdown(GApplication* application) {
  auto* self = MY_APPLICATION(application);
  // Approval should end every native worker together. Do not tear down the VM
  // underneath pending native replies or postpone a user quit in destructors.
  if (self->window) _exit(EXIT_SUCCESS);
  G_APPLICATION_CLASS(my_application_parent_class)->shutdown(application);
}

// Implements GObject::dispose.
static void my_application_dispose(GObject* object) {
  MyApplication* self = MY_APPLICATION(object);
  if (self->reveal_timeout != 0) {
    g_source_remove(self->reveal_timeout);
    self->reveal_timeout = 0;
  }
  if (self->window) {
    g_signal_handlers_disconnect_by_data(self->window, self);
    g_object_remove_weak_pointer(G_OBJECT(self->window),
                                 reinterpret_cast<gpointer*>(&self->window));
    self->window = nullptr;
  }
  g_clear_object(&self->desktop_channel);
  g_clear_object(&self->quit_channel);
  g_clear_object(&self->windows_channel);
  g_clear_pointer(&self->withdrawn_windows, g_ptr_array_unref);
  g_clear_pointer(&self->dart_entrypoint_arguments, g_strfreev);
  delete self->preferences;
  self->preferences = nullptr;
  delete self->lease;
  self->lease = nullptr;
  delete self->quit_deadline;
  self->quit_deadline = nullptr;
  G_OBJECT_CLASS(my_application_parent_class)->dispose(object);
}

static void my_application_class_init(MyApplicationClass* klass) {
  G_APPLICATION_CLASS(klass)->activate = my_application_activate;
  G_APPLICATION_CLASS(klass)->open = my_application_open;
  G_APPLICATION_CLASS(klass)->local_command_line =
      my_application_local_command_line;
  G_APPLICATION_CLASS(klass)->startup = my_application_startup;
  G_APPLICATION_CLASS(klass)->shutdown = my_application_shutdown;
  G_OBJECT_CLASS(klass)->dispose = my_application_dispose;
}

static void my_application_init(MyApplication* self) {
  self->withdrawn_windows = g_ptr_array_new_with_free_func(g_object_unref);
  self->lease = new desktop_services::InstanceLease();
  self->quit_deadline = new bloat::AppQuitDeadline([] {
    // An export to a filesystem without O_TMPFILE has a named staging file.
    desktop_services_plugin_discard_unpublished_exports();
    _exit(EXIT_SUCCESS);
  });
}

MyApplication* my_application_new() {
  // Set the program name to the application ID, which helps various systems
  // like GTK and desktop environments map this running application to its
  // corresponding .desktop file. This ensures better integration by allowing
  // the application to be recognized beyond its binary name.
  g_set_prgname(APPLICATION_ID);
  g_set_application_name("Bloat");

  return MY_APPLICATION(g_object_new(my_application_get_type(),
                                     "application-id", APPLICATION_ID, "flags",
                                     G_APPLICATION_HANDLES_OPEN, nullptr));
}

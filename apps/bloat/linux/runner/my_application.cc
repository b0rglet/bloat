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
#include "quit_signals.h"
#include "startup_refusal.h"

struct _MyApplication {
  GtkApplication parent_instance;
  char** dart_entrypoint_arguments;
  GtkWindow* window;
  FlMethodChannel* desktop_channel;
  FlMethodChannel* quit_channel;
  desktop_services::InstanceLease* lease;
  bloat::DesktopPreferences* preferences;
  bloat::AppQuitDeadline* quit_deadline;
  bloat::QuitSignals* quit_signals;
  // Holds the session's logout while a quit it asked for runs.
  guint logout_inhibit;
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

static void withdraw(MyApplication* self) {
  self->exit_pending = TRUE;
  self->withdrawn = TRUE;
  if (self->window) gtk_widget_hide(GTK_WIDGET(self->window));
}

static void restore(MyApplication* self) {
  if (self->quit_deadline->armed()) return;
  self->withdrawn = FALSE;
  if (self->window && self->revealable) {
    gtk_window_deiconify(self->window);
    gtk_window_present(self->window);
  }
}

// Connected before FlView realizes and installs its own delete-event handler.
// Arm the deadline before allowing Flutter to request checked shutdown.
static gboolean user_close(GtkWidget*, GdkEvent*, MyApplication* self) {
  self->quit_deadline->Arm();
  withdraw(self);
  return FALSE;
}

// The checked quit: the delete event that the window's close button sends,
// which arms the quit deadline and asks Dart to save. It is delivered directly,
// so the grab of a modal dialog, which drops a close request, cannot drop a
// termination signal or a session end. Without a window there is no Dart state
// to save, so the application quits directly.
static void request_quit(MyApplication* self) {
  GdkWindow* surface =
      self->window ? gtk_widget_get_window(GTK_WIDGET(self->window)) : nullptr;
  if (surface == nullptr) {
    g_application_quit(G_APPLICATION(self));
    return;
  }
  GdkEvent* event = gdk_event_new(GDK_DELETE);
  event->any.window = GDK_WINDOW(g_object_ref(surface));
  event->any.send_event = TRUE;
  gtk_widget_event(GTK_WIDGET(self->window), event);
  gdk_event_free(event);
}

static void quit_action(GSimpleAction*, GVariant*, gpointer data) {
  request_quit(MY_APPLICATION(data));
}

// The session manager asks before it ends the session (GtkApplication
// "query-end", with "register-session" set). Logout is held while the checked
// quit runs; the process then exits within the quit deadline, which ends the
// hold. Without it, GTK would answer at once and quit directly on the session
// manager's EndSession, cutting the save short.
static void session_query_end(GtkApplication* application, gpointer) {
  auto* self = MY_APPLICATION(application);
  if (!self->window) return;
  if (self->logout_inhibit == 0)
    self->logout_inhibit = gtk_application_inhibit(
        application, self->window, GTK_APPLICATION_INHIBIT_LOGOUT, "Saving before quitting");
  request_quit(self);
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

// A desktop launcher shows no stderr, so a refused start is shown here too.
static void show_startup_refusal(const std::string& message) {
  GtkWidget* dialog = gtk_message_dialog_new(nullptr, GTK_DIALOG_MODAL, GTK_MESSAGE_ERROR,
                                             GTK_BUTTONS_CLOSE, "%s", message.c_str());
  gtk_window_set_title(GTK_WINDOW(dialog), "Bloat");
  set_window_icon(GTK_WINDOW(dialog));
  gtk_dialog_run(GTK_DIALOG(dialog));
  gtk_widget_destroy(dialog);
}

// Implements GApplication::activate.
static void my_application_activate(GApplication* application) {
  MyApplication* self = MY_APPLICATION(application);
  if (!self->preferences) return;
  if (self->window) {
    if (self->exit_pending || self->quit_deadline->armed()) {
      if (!self->quit_deadline->Cancel()) return;
      if (self->logout_inhibit != 0) {
        gtk_application_uninhibit(GTK_APPLICATION(application), self->logout_inhibit);
        self->logout_inhibit = 0;
      }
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
    auto claim = bloat::ClaimStartup(*self->lease, g_get_user_data_dir(), directory);
    if (!claim.preferences) {
      *exit_status = bloat::ReportStartupRefusal(
          claim.refusal, gdk_display_get_default() != nullptr, show_startup_refusal);
      return TRUE;
    }
    self->preferences = claim.preferences.release();
    // Termination signals take the checked quit in the instance that owns
    // Bloat's state, as closing the window does.
    self->quit_signals = new bloat::QuitSignals([self] { request_quit(self); });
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
  // GTK 3.24.8 added "query-end"; older versions still end the session through
  // the shutdown path below.
  if (g_signal_lookup("query-end", GTK_TYPE_APPLICATION) != 0)
    g_signal_connect(application, "query-end", G_CALLBACK(session_query_end), nullptr);
}

// Implements GApplication::shutdown.
static void my_application_shutdown(GApplication* application) {
  auto* self = MY_APPLICATION(application);
  // Approval should end every native worker together. Do not tear down the VM
  // underneath pending native replies or postpone a user quit in destructors.
  if (self->window) {
    self->quit_deadline->Arm();
    // Flutter detaches the window from the application once Dart approves the
    // exit. A quit from anywhere else, such as GTK ending the session for the
    // session manager without asking first, still takes the checked quit here,
    // within the deadline armed above.
    if (gtk_window_get_application(self->window) != nullptr) {
      request_quit(self);
      while (self->window && gtk_window_get_application(self->window) != nullptr)
        g_main_context_iteration(nullptr, TRUE);
    }
    desktop_services_plugin_discard_unpublished_exports();
    _exit(EXIT_SUCCESS);
  }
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
  delete self->quit_signals;
  self->quit_signals = nullptr;
  g_clear_object(&self->desktop_channel);
  g_clear_object(&self->quit_channel);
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
  self->lease = new desktop_services::InstanceLease();
  self->quit_deadline = new bloat::AppQuitDeadline(
      [] { _exit(EXIT_SUCCESS); }, desktop_services_plugin_discard_unpublished_exports,
      desktop_services_plugin_has_unpublished_exports);
}

MyApplication* my_application_new() {
  // Set the program name to the application ID, which helps various systems
  // like GTK and desktop environments map this running application to its
  // corresponding .desktop file. This ensures better integration by allowing
  // the application to be recognized beyond its binary name.
  g_set_prgname(APPLICATION_ID);
  g_set_application_name("Bloat");

  // Registering with the session manager delivers "query-end" before logout.
  return MY_APPLICATION(g_object_new(my_application_get_type(),
                                     "application-id", APPLICATION_ID, "flags",
                                     G_APPLICATION_HANDLES_OPEN,
                                     "register-session", TRUE, nullptr));
}

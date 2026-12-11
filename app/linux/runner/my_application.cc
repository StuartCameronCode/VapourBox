#include "my_application.h"

#include <flutter_linux/flutter_linux.h>
#ifdef GDK_WINDOWING_X11
#include <gdk/gdkx.h>
#endif

#include <desktop_multi_window/desktop_multi_window_plugin.h>
#include <media_kit_libs_linux/media_kit_libs_linux_plugin.h>
#include <media_kit_video/media_kit_video_plugin.h>

#include "flutter/generated_plugin_registrant.h"

struct _MyApplication {
  GtkApplication parent_instance;
  char** dart_entrypoint_arguments;
};

G_DEFINE_TYPE(MyApplication, my_application, GTK_TYPE_APPLICATION)

static GtkWindow* main_window = nullptr;
static void hide_preview_window(GtkWidget* window);

// The player window's own controls (task #169): desktop_multi_window shows
// and hides a window, nothing more. Method names match PreviewWindowControls
// (Dart) and the macOS and Windows runners.
static void preview_window_method_cb(FlMethodChannel* channel,
                                     FlMethodCall* method_call,
                                     gpointer user_data) {
  GtkWidget* view = GTK_WIDGET(user_data);
  GtkWidget* toplevel = gtk_widget_get_toplevel(view);
  const gchar* method = fl_method_call_get_name(method_call);
  FlValue* args = fl_method_call_get_args(method_call);
  g_autoptr(FlMethodResponse) response = nullptr;
  if (!GTK_IS_WINDOW(toplevel)) {
    response = FL_METHOD_RESPONSE(
        fl_method_error_response_new("no_window", nullptr, nullptr));
  } else if (g_strcmp0(method, "setTitle") == 0) {
    FlValue* title = args != nullptr && fl_value_get_type(args) == FL_VALUE_TYPE_MAP
                         ? fl_value_lookup_string(args, "title")
                         : nullptr;
    gtk_window_set_title(GTK_WINDOW(toplevel),
                         title != nullptr && fl_value_get_type(title) == FL_VALUE_TYPE_STRING
                             ? fl_value_get_string(title)
                             : "");
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
  } else if (g_strcmp0(method, "setSize") == 0) {
    auto number = [args](const char* key, double fallback) {
      if (args == nullptr || fl_value_get_type(args) != FL_VALUE_TYPE_MAP) return fallback;
      FlValue* v = fl_value_lookup_string(args, key);
      if (v == nullptr) return fallback;
      if (fl_value_get_type(v) == FL_VALUE_TYPE_FLOAT) return fl_value_get_float(v);
      if (fl_value_get_type(v) == FL_VALUE_TYPE_INT) return static_cast<double>(fl_value_get_int(v));
      return fallback;
    };
    GtkWindow* window = GTK_WINDOW(toplevel);
    gtk_window_resize(window, static_cast<int>(number("width", 960)),
                      static_cast<int>(number("height", 640)));
    if (main_window != nullptr) {
      gtk_window_set_transient_for(window, main_window);
      gtk_window_set_position(window, GTK_WIN_POS_CENTER_ON_PARENT);
    } else {
      gtk_window_set_position(window, GTK_WIN_POS_CENTER);
    }
    // The player takes the keyboard when it first opens (Space, the arrows).
    gtk_window_present(window);
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
  } else if (g_strcmp0(method, "close") == 0) {
    // Hidden, never destroyed: see preview_window_delete_cb.
    hide_preview_window(toplevel);
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
  } else {
    response = FL_METHOD_RESPONSE(fl_method_not_implemented_response_new());
  }
  fl_method_call_respond(method_call, response, nullptr);
}

// Hides the player window, leaving full screen first, and gives the main
// window the focus back (task #169): a full-screen window hidden as it is
// can leave the screen blank until the user switches away and back.
static void hide_preview_window(GtkWidget* window) {
  gtk_window_unfullscreen(GTK_WINDOW(window));
  gtk_widget_hide(window);
  if (main_window != nullptr) gtk_window_present(main_window);
}

// Hides the player window instead of closing it (task #169). Closing would
// destroy its engine while libmpv's threads still call into it: a freed
// callback, and the whole app crashed. Dart is told (closeRequested), stops
// the player and tells the main window, which shows the same window again.
static gboolean preview_window_delete_cb(GtkWidget* window, GdkEvent* event,
                                         gpointer user_data) {
  hide_preview_window(window);
  fl_method_channel_invoke_method(FL_METHOD_CHANNEL(user_data), "closeRequested",
                                  nullptr, nullptr, nullptr, nullptr);
  return TRUE;
}

// The timed preview's player window runs its own engine. It gets only the
// plugins it uses: window_manager acts on the main window from any engine.
static void preview_window_created_cb(FlPluginRegistry* registry) {
  g_autoptr(FlPluginRegistrar) multi_window =
      fl_plugin_registry_get_registrar_for_plugin(registry, "DesktopMultiWindowPlugin");
  desktop_multi_window_plugin_register_with_registrar(multi_window);
  g_autoptr(FlPluginRegistrar) media_kit_libs =
      fl_plugin_registry_get_registrar_for_plugin(registry, "MediaKitLibsLinuxPlugin");
  media_kit_libs_linux_plugin_register_with_registrar(media_kit_libs);
  g_autoptr(FlPluginRegistrar) media_kit_video =
      fl_plugin_registry_get_registrar_for_plugin(registry, "MediaKitVideoPlugin");
  media_kit_video_plugin_register_with_registrar(media_kit_video);

  g_autoptr(FlPluginRegistrar) registrar =
      fl_plugin_registry_get_registrar_for_plugin(registry, "VapourBoxPreviewWindow");
  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  // Kept for the engine's life: the view owns it.
  FlMethodChannel* channel = fl_method_channel_new(
      fl_plugin_registrar_get_messenger(registrar), "vapourbox/preview_window",
      FL_METHOD_CODEC(codec));
  GtkWidget* view = GTK_WIDGET(registry);
  fl_method_channel_set_method_call_handler(channel, preview_window_method_cb,
                                            view, nullptr);
  g_object_set_data_full(G_OBJECT(view), "vapourbox-preview-window-channel",
                         channel, g_object_unref);
  // desktop_multi_window has put the view in its window by now.
  GtkWidget* toplevel = gtk_widget_get_toplevel(view);
  if (GTK_IS_WINDOW(toplevel)) {
    g_signal_connect(toplevel, "delete-event",
                     G_CALLBACK(preview_window_delete_cb), channel);
  }
}

// Called when first Flutter frame received.
static void first_frame_cb(MyApplication* self, FlView* view) {
  gtk_widget_show(gtk_widget_get_toplevel(GTK_WIDGET(view)));
}

// Implements GApplication::activate.
static void my_application_activate(GApplication* application) {
  MyApplication* self = MY_APPLICATION(application);
  GtkWindow* window =
      GTK_WINDOW(gtk_application_window_new(GTK_APPLICATION(application)));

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
    gtk_header_bar_set_title(header_bar, "vapourbox");
    gtk_header_bar_set_show_close_button(header_bar, TRUE);
    gtk_window_set_titlebar(window, GTK_WIDGET(header_bar));
  } else {
    gtk_window_set_title(window, "vapourbox");
  }

  gtk_window_set_default_size(window, 1280, 720);

  g_autoptr(FlDartProject) project = fl_dart_project_new();
  fl_dart_project_set_dart_entrypoint_arguments(
      project, self->dart_entrypoint_arguments);

  FlView* view = fl_view_new(project);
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

  fl_register_plugins(FL_PLUGIN_REGISTRY(view));
  main_window = window;
  desktop_multi_window_plugin_set_window_created_callback(preview_window_created_cb);

  gtk_widget_grab_focus(GTK_WIDGET(view));
}

// Implements GApplication::local_command_line.
static gboolean my_application_local_command_line(GApplication* application,
                                                  gchar*** arguments,
                                                  int* exit_status) {
  MyApplication* self = MY_APPLICATION(application);
  // Strip out the first argument as it is the binary name.
  self->dart_entrypoint_arguments = g_strdupv(*arguments + 1);

  g_autoptr(GError) error = nullptr;
  if (!g_application_register(application, nullptr, &error)) {
    g_warning("Failed to register: %s", error->message);
    *exit_status = 1;
    return TRUE;
  }

  g_application_activate(application);
  *exit_status = 0;

  return TRUE;
}

// Implements GApplication::startup.
static void my_application_startup(GApplication* application) {
  // MyApplication* self = MY_APPLICATION(object);

  // Perform any actions required at application startup.

  G_APPLICATION_CLASS(my_application_parent_class)->startup(application);
}

// Implements GApplication::shutdown.
static void my_application_shutdown(GApplication* application) {
  // MyApplication* self = MY_APPLICATION(object);

  // Perform any actions required at application shutdown.

  G_APPLICATION_CLASS(my_application_parent_class)->shutdown(application);
}

// Implements GObject::dispose.
static void my_application_dispose(GObject* object) {
  MyApplication* self = MY_APPLICATION(object);
  g_clear_pointer(&self->dart_entrypoint_arguments, g_strfreev);
  G_OBJECT_CLASS(my_application_parent_class)->dispose(object);
}

static void my_application_class_init(MyApplicationClass* klass) {
  G_APPLICATION_CLASS(klass)->activate = my_application_activate;
  G_APPLICATION_CLASS(klass)->local_command_line =
      my_application_local_command_line;
  G_APPLICATION_CLASS(klass)->startup = my_application_startup;
  G_APPLICATION_CLASS(klass)->shutdown = my_application_shutdown;
  G_OBJECT_CLASS(klass)->dispose = my_application_dispose;
}

static void my_application_init(MyApplication* self) {}

MyApplication* my_application_new() {
  // Set the program name to the application ID, which helps various systems
  // like GTK and desktop environments map this running application to its
  // corresponding .desktop file. This ensures better integration by allowing
  // the application to be recognized beyond its binary name.
  g_set_prgname(APPLICATION_ID);

  return MY_APPLICATION(g_object_new(my_application_get_type(),
                                     "application-id", APPLICATION_ID, "flags",
                                     G_APPLICATION_NON_UNIQUE, nullptr));
}

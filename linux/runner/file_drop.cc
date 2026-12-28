#include "file_drop.h"

#include <gtk/gtk.h>

static void drag_data_received_cb(GtkWidget* widget, GdkDragContext* context,
                                  gint x, gint y, GtkSelectionData* data,
                                  guint info, guint time, gpointer user_data) {
  g_signal_stop_emission_by_name(widget, "drag-data-received");
  g_autoptr(GString) lines = g_string_new(nullptr);
  g_auto(GStrv) uris = gtk_selection_data_get_uris(data);
  for (gchar** uri = uris; uri != nullptr && *uri != nullptr; uri++) {
    g_string_append_printf(lines, "%s\n", *uri);
  }
  const double point[] = {double(x), double(y)};
  g_autoptr(FlValue) args = fl_value_new_list();
  fl_value_append_take(args, fl_value_new_string(lines->str));
  fl_value_append_take(args, fl_value_new_float_list(point, 2));
  fl_method_channel_invoke_method(FL_METHOD_CHANNEL(user_data),
                                  "performOperation_linux", args, nullptr,
                                  nullptr, nullptr);
}

void file_drop_connect(FlView* view) {
  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  FlMethodChannel* channel = fl_method_channel_new(
      fl_engine_get_binary_messenger(fl_view_get_engine(view)), "desktop_drop",
      FL_METHOD_CODEC(codec));
  g_signal_connect_data(view, "drag-data-received",
                        G_CALLBACK(drag_data_received_cb), channel,
                        [](gpointer data, GClosure*) { g_object_unref(data); },
                        GConnectFlags(0));
}

void file_drop_accept_files(FlView* view) {
  GtkTargetList* targets = gtk_target_list_new(nullptr, 0);
  gtk_target_list_add_uri_targets(targets, 0);
  gtk_drag_dest_set_target_list(GTK_WIDGET(view), targets);
  gtk_target_list_unref(targets);
}

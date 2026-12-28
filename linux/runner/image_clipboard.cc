#include "image_clipboard.h"

#include <gtk/gtk.h>

#include <cstring>

static void method_call_cb(FlMethodChannel* channel, FlMethodCall* call,
                           gpointer user_data) {
  FlValue* args = fl_method_call_get_args(call);
  if (strcmp(fl_method_call_get_name(call), "writeImage") != 0 ||
      fl_value_get_type(args) != FL_VALUE_TYPE_UINT8_LIST) {
    fl_method_call_respond_not_implemented(call, nullptr);
    return;
  }
  g_autoptr(GInputStream) stream = g_memory_input_stream_new_from_data(
      fl_value_get_uint8_list(args), fl_value_get_length(args), nullptr);
  g_autoptr(GError) error = nullptr;
  g_autoptr(GdkPixbuf) image =
      gdk_pixbuf_new_from_stream(stream, nullptr, &error);
  if (image == nullptr) {
    fl_method_call_respond_error(call, "decode", error->message, nullptr,
                                 nullptr);
    return;
  }
  GtkClipboard* clipboard =
      gtk_clipboard_get_default(gdk_display_get_default());
  gtk_clipboard_set_image(clipboard, image);
  // Lets a clipboard manager keep it after the app is closed.
  gtk_clipboard_set_can_store(clipboard, nullptr, 0);
  fl_method_call_respond_success(call, nullptr, nullptr);
}

void image_clipboard_register(FlView* view) {
  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  // Lives as long as the view, whose messenger holds the handler.
  FlMethodChannel* channel = fl_method_channel_new(
      fl_engine_get_binary_messenger(fl_view_get_engine(view)),
      "matterleast/clipboard", FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(channel, method_call_cb, nullptr,
                                            nullptr);
  g_object_set_data_full(G_OBJECT(view), "image-clipboard", channel,
                         g_object_unref);
}

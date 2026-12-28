#ifndef RUNNER_IMAGE_CLIPBOARD_H_
#define RUNNER_IMAGE_CLIPBOARD_H_

#include <flutter_linux/flutter_linux.h>

// Answers "writeImage" on the channel "matterleast/clipboard" by putting the
// encoded image on the clipboard, which pasteboard can't do on Linux.
void image_clipboard_register(FlView* view);

#endif  // RUNNER_IMAGE_CLIPBOARD_H_

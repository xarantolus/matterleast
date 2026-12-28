#ifndef RUNNER_FILE_DROP_H_
#define RUNNER_FILE_DROP_H_

#include <flutter_linux/flutter_linux.h>

// Reads what is dropped on the view before desktop_drop does. That plugin
// takes the raw data for a list of paths, but a file dropped into a Flatpak
// comes as a key for the file transfer portal, which GTK trades for paths
// the sandbox can read. Call before the plugins are registered.
void file_drop_connect(FlView* view);

// Takes files only. The plugin also accepts plain text, which would be
// picked over the portal. Call after the plugins are registered.
void file_drop_accept_files(FlView* view);

#endif  // RUNNER_FILE_DROP_H_

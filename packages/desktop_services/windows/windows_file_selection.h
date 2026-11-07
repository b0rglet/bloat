#ifndef DESKTOP_SERVICES_WINDOWS_FILE_SELECTION_H_
#define DESKTOP_SERVICES_WINDOWS_FILE_SELECTION_H_

#include "windows_files.h"
#include <atomic>

struct IDataObject;

namespace desktop_services {
// Native clipboard/drop decoding, independent of the host window and Flutter.
// The caller owns a live COM apartment; the producer is not retained on return.
std::vector<NativeFile> ReadWindowsFileSelection(IDataObject* object,
                                                 const std::atomic_bool& alive);
}  // namespace desktop_services
#endif

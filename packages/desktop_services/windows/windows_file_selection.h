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
// The CF_DIBV5 bytes for straight-alpha RGBA pixels: a top-down 32-bit bitmap
// whose header names its alpha and sRGB masks, immediately followed by pixels.
StoreBytes WindowsClipboardBitmap(std::int64_t width, std::int64_t height,
                                  const StoreBytes& rgba);
}  // namespace desktop_services
#endif

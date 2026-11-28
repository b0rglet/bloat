#ifndef NOMINMAX
#define NOMINMAX
#endif
#define WIN32_LEAN_AND_MEAN
#include <windows.h>

#include "windows_files.h"
#include "file_operation_queue.h"
#include "windows_file_selection.h"
#include "windows_data_transfer.h"
#include "windows_shell.h"
#include <aclapi.h>
#include <algorithm>
#include <atomic>
#include <cstring>
#include <mutex>
#include <map>
#include <shellapi.h>
#include <shldisp.h>
#include <shlobj.h>
#include <thread>
#include <wincodec.h>
#include <winrt/base.h>

namespace desktop_services {
namespace {
constexpr DWORD kMaxBytes = 16 * 1024 * 1024;
constexpr DWORD kMaxClipboardBytes = 256 * 1024 * 1024;
constexpr DWORD kMaxCount = 4;
constexpr UINT kCancel = WM_APP + 57;
struct FileFailure {
  const char* message;
};
void Check(HRESULT hr) {
  if (FAILED(hr))
    throw FileFailure{"Windows could not read or save the selected file."};
}
struct Handle {
  HANDLE value;
  ~Handle() {
    if (value != INVALID_HANDLE_VALUE) CloseHandle(value);
  }
};
struct ExportSecurity {
  PSECURITY_DESCRIPTOR value = nullptr;
  ~ExportSecurity() { if (value) LocalFree(value); }
};
struct ExportStage {
  HANDLE value = INVALID_HANDLE_VALUE;
  bool published = false;
  ~ExportStage() {
    if (value == INVALID_HANDLE_VALUE) return;
    if (!published) {
      // The creation handle retains DELETE access even when the destination's
      // copied DACL would prevent reopening the temporary file for cleanup.
      FILE_DISPOSITION_INFO disposition{TRUE};
      SetFileInformationByHandle(value, FileDispositionInfo, &disposition,
                                 sizeof(disposition));
    }
    CloseHandle(value);
  }
};
bool SameExportAcl(PACL expected, PACL actual) {
  if (!expected || !actual) return expected == actual;
  if (expected->AclRevision != actual->AclRevision ||
      expected->AceCount != actual->AceCount) return false;
  for (DWORD i = 0; i < expected->AceCount; ++i) {
    void* left = nullptr;
    void* right = nullptr;
    if (!GetAce(expected, i, &left) || !GetAce(actual, i, &right)) return false;
    const auto size = static_cast<ACE_HEADER*>(left)->AceSize;
    if (size != static_cast<ACE_HEADER*>(right)->AceSize ||
        std::memcmp(left, right, size)) return false;
  }
  return true;
}
std::string Name(std::wstring path) {
  const auto slash = path.find_last_of(L"/\\");
  if (slash != std::wstring::npos) path.erase(0, slash + 1);
  if (path.empty() || path.size() > 255 ||
      path.find_first_of(L"\r\n") != std::wstring::npos)
    throw FileFailure{"Invalid file name."};
  return Utf8(path);
}
std::string Mime(std::string name) {
  std::transform(name.begin(), name.end(), name.begin(), [](unsigned char c) {
    return static_cast<char>(c >= 'A' && c <= 'Z' ? c + 32 : c);
  });
  const auto dot = name.find_last_of('.');
  auto ext = dot == std::string::npos ? "" : name.substr(dot);
  if (ext == ".png") return "image/png";
  if (ext == ".jpg" || ext == ".jpeg") return "image/jpeg";
  if (ext == ".gif") return "image/gif";
  if (ext == ".webp") return "image/webp";
  if (ext == ".txt") return "text/plain";
  if (ext == ".pdf") return "application/pdf";
  if (ext == ".mp4") return "video/mp4";
  if (ext == ".mp3") return "audio/mpeg";
  // Windows' registered types vary with installed applications. Supply stable
  // media types for common containers, then consult the system for other files.
  if (ext == ".m4a" || ext == ".m4b") return "audio/mp4";
  if (ext == ".wav" || ext == ".wave") return "audio/wav";
  if (ext == ".flac") return "audio/flac";
  if (ext == ".ogg" || ext == ".oga" || ext == ".opus") return "audio/ogg";
  if (ext == ".aac") return "audio/aac";
  if (ext == ".aif" || ext == ".aiff" || ext == ".aifc") return "audio/aiff";
  if (ext == ".amr") return "audio/amr";
  if (ext == ".weba") return "audio/webm";
  if (ext == ".wma") return "audio/x-ms-wma";
  if (ext == ".mov" || ext == ".qt") return "video/quicktime";
  if (ext == ".m4v") return "video/mp4";
  if (ext == ".webm") return "video/webm";
  if (ext == ".mkv") return "video/x-matroska";
  if (ext == ".avi") return "video/x-msvideo";
  if (ext == ".wmv") return "video/x-ms-wmv";
  if (ext == ".mpg" || ext == ".mpeg" || ext == ".mpe") return "video/mpeg";
  if (ext == ".ogv") return "video/ogg";
  if (ext == ".3gp") return "video/3gpp";
  if (ext == ".3g2") return "video/3gpp2";
  if (ext == ".avif") return "image/avif";
  if (ext == ".heic") return "image/heic";
  if (ext == ".heif") return "image/heif";
  if (ext == ".bmp") return "image/bmp";
  if (ext == ".tif" || ext == ".tiff") return "image/tiff";
  if (ext == ".svg" || ext == ".svgz") return "image/svg+xml";
  if (!ext.empty()) {
    wchar_t type[256]{};
    DWORD length = sizeof(type);
    const auto extension = Wide(ext);
    if (RegGetValueW(HKEY_CLASSES_ROOT, extension.c_str(), L"Content Type",
                     RRF_RT_REG_SZ, nullptr, type, &length) == ERROR_SUCCESS) {
      const auto value = Utf8(type);
      if (value.find('/') != std::string::npos &&
          value.find_first_not_of("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789!#$&^_.+-/") == std::string::npos)
        return value;
    }
  }
  return "application/octet-stream";
}
class DiskFileSource final : public NativeFileSource {
 public:
  explicit DiskFileSource(const std::wstring& path)
      : file_{CreateFileW(path.c_str(), GENERIC_READ, FILE_SHARE_READ, nullptr,
                          OPEN_EXISTING, FILE_FLAG_SEQUENTIAL_SCAN, nullptr)} {
    LARGE_INTEGER size{};
    if (file_.value == INVALID_HANDLE_VALUE || GetFileType(file_.value) != FILE_TYPE_DISK ||
        !GetFileSizeEx(file_.value, &size) || size.QuadPart <= 0)
      throw FileFailure{"Choose a nonempty regular file."};
    size_ = static_cast<std::uint64_t>(size.QuadPart);
  }
  std::uint64_t Size() const override { return size_; }
  StoreBytes Read(std::uint64_t offset, std::uint32_t length) override {
    if (!length || length > 256 * 1024 || offset >= size_ || length > size_ - offset)
      throw FileFailure{"Invalid file read range."};
    LARGE_INTEGER position{};
    position.QuadPart = static_cast<LONGLONG>(offset);
    if (!SetFilePointerEx(file_.value, position, nullptr, FILE_BEGIN))
      throw FileFailure{"Could not seek the selected file."};
    StoreBytes result(length);
    DWORD read = 0;
    if (!ReadFile(file_.value, result.data(), length, &read, nullptr) || read != length)
      throw FileFailure{"Could not read the selected file."};
    return result;
  }
 private:
  Handle file_;
  std::uint64_t size_ = 0;
};
class MemoryFileSource final : public NativeFileSource {
 public:
  explicit MemoryFileSource(StoreBytes bytes) : bytes_(std::move(bytes)) {}
  std::uint64_t Size() const override { return bytes_.size(); }
  StoreBytes Read(std::uint64_t offset, std::uint32_t length) override {
    if (!length || length > 256 * 1024 || offset >= bytes_.size() || length > bytes_.size() - offset)
      throw FileFailure{"Invalid clipboard read range."};
    const auto start = bytes_.begin() + static_cast<std::size_t>(offset);
    return StoreBytes(start, start + length);
  }
 private:
  StoreBytes bytes_;
};
NativeFile Read(const std::wstring& path, const std::atomic_bool& alive) {
  if (!alive) throw FileFailure{"The file operation was cancelled."};
  NativeFile result;
  result.name = Name(path);
  result.mime = Mime(result.name);
  result.source = std::make_shared<DiskFileSource>(path);
  result.size = result.source->Size();
  return result;
}
std::wstring ItemPath(IShellItem* item) {
  PWSTR value = nullptr;
  Check(item->GetDisplayName(SIGDN_FILESYSPATH, &value));
  std::wstring path(value);
  CoTaskMemFree(value);
  return path;
}
struct Medium {
  STGMEDIUM value{};
  ~Medium() {
    // A broken provider can return a null payload with a non-null tymed. Do
    // not dereference it during error cleanup; a release owner still owns it.
    if (value.pUnkForRelease || (value.tymed && value.hGlobal))
      ReleaseStgMedium(&value);
  }
};
bool Data(IDataObject* object, CLIPFORMAT format, Medium& medium,
          LONG index = -1, DWORD storage = TYMED_HGLOBAL) {
  FORMATETC request{format, nullptr, DVASPECT_CONTENT, index, storage};
  if (object->GetData(&request, &medium.value) != S_OK) return false;
  const auto& value = medium.value;
  if (!((value.tymed == TYMED_HGLOBAL && (storage & TYMED_HGLOBAL) &&
         value.hGlobal) ||
        (value.tymed == TYMED_ISTREAM && (storage & TYMED_ISTREAM) &&
         value.pstm)))
    throw FileFailure{"The data provider returned an invalid storage medium."};
  return true;
}
StoreBytes GlobalBytes(HGLOBAL global,
                       std::optional<std::size_t> length = std::nullopt,
                       std::size_t maximum = kMaxBytes) {
  const auto capacity = GlobalSize(global);
  const auto size = length.value_or(capacity);
  if (!size || size > maximum || size > capacity)
    throw FileFailure{"Clipboard data exceeds its safe memory limit. Save it as a file, then attach that file."};
  auto* data = static_cast<const BYTE*>(GlobalLock(global));
  if (!data) throw FileFailure{"Clipboard data is unavailable."};
  StoreBytes bytes(data, data + size);
  GlobalUnlock(global);
  return bytes;
}
std::vector<std::wstring> Paths(HDROP drop) {
  const auto count = DragQueryFileW(drop, 0xffffffff, nullptr, 0);
  if (count > kMaxCount) throw FileFailure{"Choose at most four files."};
  std::vector<std::wstring> out;
  for (UINT i = 0; i < count; ++i) {
    const auto size = DragQueryFileW(drop, i, nullptr, 0);
    if (!size || size > 32767) throw FileFailure{"Invalid dropped file."};
    std::wstring path(size + 1, L'\0');
    DragQueryFileW(drop, i, path.data(), size + 1);
    path.resize(size);
    out.push_back(std::move(path));
  }
  return out;
}
NativeFile Png(StoreBytes source, bool dib) {
  if (dib) {
    if (source.size() < sizeof(BITMAPINFOHEADER))
      throw FileFailure{"Invalid clipboard image."};
    const auto* header =
        reinterpret_cast<const BITMAPINFOHEADER*>(source.data());
    if (header->biSize < sizeof(BITMAPINFOHEADER) ||
        header->biSize > source.size() || header->biPlanes != 1 ||
        header->biWidth <= 0 || header->biHeight == 0 ||
        header->biWidth > 32768 || header->biHeight < -32768 ||
        header->biHeight > 32768 ||
        (header->biCompression != BI_RGB &&
         header->biCompression != BI_BITFIELDS))
      throw FileFailure{"Invalid clipboard image."};
    const auto colors = header->biClrUsed         ? header->biClrUsed
                        : header->biBitCount <= 8 ? 1u << header->biBitCount
                                                  : 0;
    if (colors > 256) throw FileFailure{"Invalid clipboard image."};
    // Three colour masks follow a 40-byte header. Longer headers hold their
    // own masks, but the CF_DIBV5 that Windows synthesizes from another bitmap
    // format repeats them after the header without counting them. Recognise
    // that copy by its content and by the room it needs before the pixels.
    constexpr std::size_t kMasks = 3 * sizeof(DWORD);
    std::size_t masks = 0;
    if (header->biCompression == BI_BITFIELDS) {
      if (header->biSize == sizeof(BITMAPINFOHEADER)) {
        masks = kMasks;
      } else if (header->biSize >= sizeof(BITMAPV4HEADER)) {
        const auto rows = static_cast<std::uint64_t>(
            header->biHeight < 0 ? -static_cast<std::int64_t>(header->biHeight)
                                 : header->biHeight);
        const auto stride =
            (static_cast<std::uint64_t>(header->biWidth) * header->biBitCount +
             31) / 32 * 4;
        if (source.size() >= header->biSize + kMasks +
                                 colors * sizeof(RGBQUAD) + stride * rows &&
            !std::memcmp(source.data() + header->biSize,
                         source.data() + sizeof(BITMAPINFOHEADER), kMasks))
          masks = kMasks;
      }
    }
    const auto offset = sizeof(BITMAPFILEHEADER) + header->biSize +
                        colors * sizeof(RGBQUAD) + masks;
    if (offset > source.size() + sizeof(BITMAPFILEHEADER))
      throw FileFailure{"Invalid clipboard image."};
    BITMAPFILEHEADER file{
        0x4d42, static_cast<DWORD>(source.size() + sizeof(BITMAPFILEHEADER)), 0,
        0, static_cast<DWORD>(offset)};
    source.insert(source.begin(), reinterpret_cast<const BYTE*>(&file),
                  reinterpret_cast<const BYTE*>(&file) + sizeof(file));
  }
  winrt::com_ptr<IWICImagingFactory> factory;
  Check(CoCreateInstance(CLSID_WICImagingFactory, nullptr, CLSCTX_INPROC_SERVER,
                         IID_PPV_ARGS(factory.put())));
  winrt::com_ptr<IWICStream> input;
  Check(factory->CreateStream(input.put()));
  Check(input->InitializeFromMemory(source.data(),
                                    static_cast<DWORD>(source.size())));
  winrt::com_ptr<IWICBitmapDecoder> decoder;
  Check(factory->CreateDecoderFromStream(
      input.get(), nullptr, WICDecodeMetadataCacheOnDemand, decoder.put()));
  winrt::com_ptr<IWICBitmapFrameDecode> frame;
  Check(decoder->GetFrame(0, frame.put()));
  UINT width = 0, height = 0;
  Check(frame->GetSize(&width, &height));
  if (!width || !height || width > 32768 || height > 32768 ||
      static_cast<std::uint64_t>(width) * height > 64 * 1024 * 1024)
    throw FileFailure{"Clipboard image dimensions are too large."};
  auto bitmap = frame.as<IWICBitmapSource>();
  const auto image = [](const char* name, StoreBytes bytes) {
    NativeFile file{name, "image/png", std::move(bytes)};
    file.clipboard_image = true;
    return file;
  };
  // Clipboard PNG data already contains the original pixels. Keep those bytes
  // intact; a pasted DIB is losslessly encoded at its original dimensions.
  if (!dib) return image("Clipboard image.png", std::move(source));
  winrt::com_ptr<IWICFormatConverter> converter;
  Check(factory->CreateFormatConverter(converter.put()));
  Check(converter->Initialize(bitmap.get(), GUID_WICPixelFormat32bppBGRA,
                              WICBitmapDitherTypeNone, nullptr, 0,
                              WICBitmapPaletteTypeCustom));
  winrt::com_ptr<IStream> output;
  Check(CreateStreamOnHGlobal(nullptr, TRUE, output.put()));
  winrt::com_ptr<IWICBitmapEncoder> encoder;
  Check(
      factory->CreateEncoder(GUID_ContainerFormatPng, nullptr, encoder.put()));
  Check(encoder->Initialize(output.get(), WICBitmapEncoderNoCache));
  winrt::com_ptr<IWICBitmapFrameEncode> encoded;
  Check(encoder->CreateNewFrame(encoded.put(), nullptr));
  Check(encoded->Initialize(nullptr));
  Check(encoded->SetSize(width, height));
  auto format = GUID_WICPixelFormat32bppBGRA;
  Check(encoded->SetPixelFormat(&format));
  Check(encoded->WriteSource(converter.get(), nullptr));
  Check(encoded->Commit());
  Check(encoder->Commit());
  STATSTG stat{};
  Check(output->Stat(&stat, STATFLAG_NONAME));
  if (!stat.cbSize.QuadPart || stat.cbSize.QuadPart > kMaxClipboardBytes)
    throw FileFailure{"Clipboard image exceeds its safe memory limit. Save it as a file, then attach that file."};
  StoreBytes bytes(static_cast<std::size_t>(stat.cbSize.QuadPart));
  Check(output->Seek({}, STREAM_SEEK_SET, nullptr));
  ULONG read = 0;
  Check(output->Read(bytes.data(), static_cast<ULONG>(bytes.size()), &read));
  if (read != bytes.size())
    throw FileFailure{"Clipboard image could not be read."};
  return image("clipboard.png", std::move(bytes));
}
}  // namespace
std::vector<NativeFile> ReadWindowsFileSelection(
    IDataObject* object, const std::atomic_bool& alive) {
  Medium files;
  if (Data(object, CF_HDROP, files)) {
    const auto drop = static_cast<HDROP>(files.value.hGlobal);
    const auto count = DragQueryFileW(drop, 0xffffffff, nullptr, 0);
    if (count > kMaxCount) throw FileFailure{"Choose at most four files."};
    std::vector<NativeFile> out;
    for (UINT i = 0; i < count; ++i) {
      const auto size = DragQueryFileW(drop, i, nullptr, 0);
      if (!size || size > 32767) throw FileFailure{"Invalid dropped file."};
      std::wstring path(size + 1, L'\0');
      DragQueryFileW(drop, i, path.data(), size + 1);
      path.resize(size);
      out.push_back(Read(path, alive));
    }
    return out;
  }
  // Outlook/browser virtual files are consumed through bounded streams, with
  // no plaintext staging path and no trust in a producer's advertised length.
  Medium descriptors;
  if (Data(object,
           static_cast<CLIPFORMAT>(
               RegisterClipboardFormatW(CFSTR_FILEDESCRIPTORW)),
           descriptors)) {
    auto bytes = GlobalBytes(descriptors.value.hGlobal);
    if (bytes.size() < sizeof(UINT))
      throw FileFailure{"Invalid virtual file list."};
    const auto* group =
        reinterpret_cast<const FILEGROUPDESCRIPTORW*>(bytes.data());
    if (!group->cItems || group->cItems > kMaxCount ||
        bytes.size() < offsetof(FILEGROUPDESCRIPTORW, fgd) +
                           group->cItems * sizeof(FILEDESCRIPTORW))
      throw FileFailure{"Choose at most four files."};
    std::vector<NativeFile> out;
    for (UINT i = 0; i < group->cItems; ++i) {
      const auto& description = group->fgd[i];
      if (wcsnlen(description.cFileName, MAX_PATH) == MAX_PATH ||
          (description.dwFlags & FD_ATTRIBUTES &&
           description.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY))
        throw FileFailure{"Folders cannot be attached."};
      NativeFile file;
      file.name = Name(description.cFileName);
      file.mime = Mime(file.name);
      Medium content;
      if (!Data(object,
                static_cast<CLIPFORMAT>(
                    RegisterClipboardFormatW(CFSTR_FILECONTENTS)),
                content, static_cast<LONG>(i), TYMED_ISTREAM | TYMED_HGLOBAL))
        throw FileFailure{"Virtual file contents are unavailable."};
      if (content.value.tymed == TYMED_HGLOBAL) {
        std::optional<std::size_t> length;
        if (description.dwFlags & FD_FILESIZE) {
          const auto size =
              (static_cast<std::uint64_t>(description.nFileSizeHigh) << 32) |
              description.nFileSizeLow;
          if (!size || size > kMaxBytes)
            throw FileFailure{"Files must contain between 1 byte and 16 MiB."};
          length = static_cast<std::size_t>(size);
        }
        // GlobalSize is allocation capacity and may include padding. The file
        // descriptor gives the payload size when FD_FILESIZE is present.
        file.bytes = GlobalBytes(content.value.hGlobal, length);
      } else {
        // GetData may leave its stream positioned after the rendered data.
        // Always read the complete virtual file, including that valid case.
        Check(content.value.pstm->Seek({}, STREAM_SEEK_SET, nullptr));
        for (;;) {
          BYTE buffer[65536];
          ULONG read = 0;
          if (!alive) throw FileFailure{"The file operation was cancelled."};
          const auto status =
              content.value.pstm->Read(buffer, sizeof(buffer), &read);
          Check(status);
          if (read > sizeof(buffer))
            throw FileFailure{
                "The data provider returned an invalid read size."};
          if (read > kMaxBytes - file.bytes.size())
            throw FileFailure{"Files must be at most 16 MiB."};
          file.bytes.insert(file.bytes.end(), buffer, buffer + read);
          if (read == 0 || status == S_FALSE) break;
        }
      }
      if (file.bytes.empty())
        throw FileFailure{"Empty files cannot be attached."};
      out.push_back(std::move(file));
    }
    return out;
  }
  Medium png;
  if (Data(object, static_cast<CLIPFORMAT>(RegisterClipboardFormatW(L"PNG")),
           png))
    return {Png(GlobalBytes(png.value.hGlobal, std::nullopt, kMaxClipboardBytes), false)};
  Medium dib;
  if (Data(object, CF_DIBV5, dib) || Data(object, CF_DIB, dib))
    return {Png(GlobalBytes(dib.value.hGlobal, std::nullopt, kMaxClipboardBytes), true)};
  return {};
}
StoreBytes WindowsClipboardBitmap(std::int64_t width, std::int64_t height,
                                  const StoreBytes& rgba) {
  if (width <= 0 || height <= 0 || width > 8192 || height > 8192 ||
      width * height > 16777216 ||
      rgba.size() != static_cast<std::size_t>(width * height * 4))
    throw StoreFailure(StoreError::kInvalid);
  BITMAPV5HEADER header{};
  header.bV5Size = sizeof(header);
  header.bV5Width = static_cast<LONG>(width);
  header.bV5Height = -static_cast<LONG>(height);
  header.bV5Planes = 1;
  header.bV5BitCount = 32;
  header.bV5Compression = BI_BITFIELDS;
  header.bV5SizeImage = static_cast<DWORD>(rgba.size());
  header.bV5RedMask = 0x00ff0000;
  header.bV5GreenMask = 0x0000ff00;
  header.bV5BlueMask = 0x000000ff;
  header.bV5AlphaMask = 0xff000000;
  header.bV5CSType = LCS_sRGB;
  StoreBytes bitmap(sizeof(header) + rgba.size());
  std::memcpy(bitmap.data(), &header, sizeof(header));
  auto* pixels = bitmap.data() + sizeof(header);
  for (std::size_t i = 0; i < rgba.size(); i += 4) {
    pixels[i] = rgba[i + 2];
    pixels[i + 1] = rgba[i + 1];
    pixels[i + 2] = rgba[i];
    pixels[i + 3] = rgba[i + 3];
  }
  return bitmap;
}
namespace {
struct ExportWriter;
struct SaveRegistry {
  using Readers = std::map<std::string, std::shared_ptr<NativeFileSource>>;
  std::mutex mutex;
  std::map<std::string, std::shared_ptr<ExportWriter>> writers;
  Readers readers;
};
struct Worker {
  std::atomic_bool alive{true};
  bool cleanup = false;
  std::mutex mutex;
  HWND cancel = nullptr;
  HWND notify = nullptr;
  IFileDialog* dialog = nullptr;
  std::optional<FileResult> result;
};
LRESULT CALLBACK CancelWindow(HWND window, UINT message, WPARAM wparam,
                              LPARAM lparam) {
  auto* worker =
      reinterpret_cast<Worker*>(GetWindowLongPtrW(window, GWLP_USERDATA));
  if (message == WM_NCCREATE) {
    worker = static_cast<Worker*>(
        reinterpret_cast<CREATESTRUCTW*>(lparam)->lpCreateParams);
    SetWindowLongPtrW(window, GWLP_USERDATA,
                      reinterpret_cast<LONG_PTR>(worker));
  }
  if (message == kCancel && worker && worker->dialog)
    worker->dialog->Close(HRESULT_FROM_WIN32(ERROR_CANCELLED));
  return DefWindowProcW(window, message, wparam, lparam);
}
class DropTarget final : public IDropTarget {
 public:
  std::function<bool(IDataObject*)> accept;
  std::function<bool()> enabled;
  HRESULT STDMETHODCALLTYPE QueryInterface(REFIID id, void** value) override {
    if (!value) return E_POINTER;
    *value = nullptr;
    if (id != IID_IUnknown && id != IID_IDropTarget) return E_NOINTERFACE;
    *value = static_cast<IDropTarget*>(this);
    AddRef();
    return S_OK;
  }
  ULONG STDMETHODCALLTYPE AddRef() override { return ++refs_; }
  ULONG STDMETHODCALLTYPE Release() override {
    auto n = --refs_;
    if (!n) delete this;
    return n;
  }
  HRESULT STDMETHODCALLTYPE DragEnter(IDataObject* object, DWORD, POINTL,
                                      DWORD* effect) override {
    supported_ = false;
    for (const auto format :
         {static_cast<CLIPFORMAT>(CF_HDROP), static_cast<CLIPFORMAT>(CF_DIB),
          static_cast<CLIPFORMAT>(CF_DIBV5),
          static_cast<CLIPFORMAT>(RegisterClipboardFormatW(L"PNG")),
          static_cast<CLIPFORMAT>(
              RegisterClipboardFormatW(CFSTR_FILEDESCRIPTORW))}) {
      FORMATETC request{format, nullptr, DVASPECT_CONTENT, -1, TYMED_HGLOBAL};
      if (object->QueryGetData(&request) == S_OK) supported_ = true;
    }
    *effect = supported_ && enabled && enabled() ? (*effect & DROPEFFECT_COPY)
                                                 : DROPEFFECT_NONE;
    return S_OK;
  }
  HRESULT STDMETHODCALLTYPE DragOver(DWORD, POINTL, DWORD* effect) override {
    *effect = supported_ && enabled && enabled() ? (*effect & DROPEFFECT_COPY)
                                                 : DROPEFFECT_NONE;
    return S_OK;
  }
  HRESULT STDMETHODCALLTYPE DragLeave() override {
    supported_ = false;
    return S_OK;
  }
  HRESULT STDMETHODCALLTYPE Drop(IDataObject* object, DWORD, POINTL,
                                 DWORD* effect) override {
    try {
      *effect =
          (*effect & DROPEFFECT_COPY) && supported_ && accept && accept(object)
              ? DROPEFFECT_COPY
              : DROPEFFECT_NONE;
    } catch (...) {
      *effect = DROPEFFECT_NONE;
    }
    supported_ = false;
    return S_OK;
  }

 private:
  std::atomic<ULONG> refs_{1};
  bool supported_ = false;
};
}  // namespace
struct WindowsFiles::Impl {
  using Operation = std::function<FileResult(Worker&)>;
  using Reply = std::pair<Completion, FileResult>;
  // Each lane runs one operation at a time, in order. Dialogs, drops and
  // pastes use the interactive lane; chunk reads, export writes and cleanup
  // use the transfer lane, so a dialog left open does not stall a transfer.
  struct Lane {
    std::shared_ptr<Worker> worker;
    Completion completion;
    FileOperationQueue<Operation, Completion> pending;
  };
  HWND parent, view;
  Drop drop;
  std::optional<DropContext> context;
  Lane interactive, transfers;
  std::shared_ptr<SaveRegistry> saves = std::make_shared<SaveRegistry>();
  winrt::com_ptr<DropTarget> target;
  bool registered = false, disposed = false, suspended = false;
  void CompleteDrop(FileResult result, const DropContext& captured) {
    if (disposed || suspended || !context ||
        context->context != captured.context ||
        context->epoch != captured.epoch) {
      Discard(std::move(result));
      return;
    }
    // The consumer may dispose this owner while handling the event.
    auto callback = drop;
    if (callback) callback(std::move(result), captured);
  }
  void RegisterFiles(FileResult& result) {
    std::lock_guard<std::mutex> lock(saves->mutex);
    std::vector<SaveRegistry::Readers::iterator> inserted;
    inserted.reserve(result.files.size());
    try { for (auto& file : result.files) {
      if (!file.source && file.bytes.size() > kMaxBytes)
        file.source = std::make_shared<MemoryFileSource>(std::move(file.bytes));
      if (!file.source) continue;
      GUID guid{};
      Check(CoCreateGuid(&guid));
      wchar_t value[40]{};
      if (!StringFromGUID2(guid, value, 40)) throw FileFailure{"Could not open the file source."};
      file.id = Utf8(value);
      file.size = file.source->Size();
      auto [entry, added] = saves->readers.emplace(file.id, std::move(file.source));
      if (!added)
        throw FileFailure{"Could not identify the file source."};
      inserted.push_back(entry);
    } } catch (...) {
      for (const auto& entry : inserted) saves->readers.erase(entry);
      throw;
    }
  }
  void Discard(FileResult result) {
    auto registry = saves;
    if (!registry) return;
    if (result.transfer.empty() && std::none_of(
          result.files.begin(), result.files.end(),
          [](const auto& file) { return !file.id.empty(); })) return;
    auto cleanup = [registry, result = std::move(result)] {
      std::lock_guard<std::mutex> lock(registry->mutex);
      for (const auto& file : result.files) registry->readers.erase(file.id);
      if (!result.transfer.empty()) registry->writers.erase(result.transfer);
    };
    try {
      if (Start([cleanup](Worker&) { cleanup(); return FileResult{}; },
                nullptr, true, true)) return;
    } catch (...) {
      // If a worker cannot start, release the orphaned grants here rather
      // than retaining a hidden plaintext export until engine teardown.
    }
    cleanup();
  }
  bool Start(Operation operation, Completion done, bool cleanup = false,
             bool transfer = false) {
    auto& lane = transfer ? transfers : interactive;
    if (!lane.pending.Allows(cleanup)) return false;
    if (lane.worker)
      return lane.pending.Push(std::move(operation), std::move(done), cleanup);
    return Launch(lane, std::move(operation), std::move(done), cleanup);
  }
  void RunQueued(Lane& lane, std::vector<Reply>& failures) {
    while (!lane.worker) {
      auto next = lane.pending.Next();
      if (!next) return;
      auto reply = next->completion;
      try {
        Launch(lane, std::move(next->operation), std::move(next->completion),
               next->cleanup);
      } catch (...) {
        failures.emplace_back(std::move(reply), FileResult{{}, false,
            "The file operation could not start."});
      }
    }
  }
  bool Launch(Lane& lane, Operation operation, Completion done, bool cleanup) {
    auto state = std::make_shared<Worker>();
    state->cleanup = cleanup;
    state->notify = parent;
    lane.worker = state;
    lane.completion = std::move(done);
    try {
      std::thread([state, operation = std::move(operation)] {
        const auto initialized = OleInitialize(nullptr);
        FileResult result;
        if (SUCCEEDED(initialized)) {
          WNDCLASSW cls{};
          cls.lpfnWndProc = CancelWindow;
          cls.hInstance = GetModuleHandleW(nullptr);
          cls.lpszClassName = L"DesktopServices.FileOperation";
          RegisterClassW(&cls);
          auto cancel = CreateWindowExW(0, cls.lpszClassName, L"", 0, 0, 0, 0,
                                        0, HWND_MESSAGE, nullptr, cls.hInstance,
                                        state.get());
          {
            std::lock_guard<std::mutex> lock(state->mutex);
            state->cancel = cancel;
          }
          try {
            if (!cancel)
              throw FileFailure{"Windows file services are unavailable."};
            result = operation(*state);
          } catch (const FileFailure& error) {
            result.error = error.message;
          } catch (...) {
            result.error = "The file operation failed.";
          }
          {
            std::lock_guard<std::mutex> lock(state->mutex);
            state->cancel = nullptr;
          }
          if (cancel) DestroyWindow(cancel);
          OleUninitialize();
        } else
          result.error = "Windows file services are unavailable.";
        std::lock_guard<std::mutex> lock(state->mutex);
        state->result = std::move(result);
        // Wake the host's existing message loop without a periodic idle timer.
        // The message carries no pointer or payload that could outlive us.
        if (state->notify) PostMessageW(state->notify, WM_NULL, 0, 0);
      }).detach();
    } catch (...) {
      lane.worker.reset();
      lane.completion = nullptr;
      throw;
    }
    return true;
  }
  bool FromObject(IDataObject* object, Completion done) {
    if (disposed || suspended) return false;
    // Capture path lists before returning from Drop. Ordinary file reads then
    // need no COM producer to remain alive, and always happen off the UI
    // thread.
    Medium paths;
    if (Data(object, CF_HDROP, paths)) {
      auto names = Paths(static_cast<HDROP>(paths.value.hGlobal));
      return Start(
          [names = std::move(names)](Worker& state) {
            FileResult result;
            for (const auto& name : names)
              result.files.push_back(Read(name, state.alive));
            return result;
          },
          std::move(done));
    }
    winrt::com_ptr<IDataObjectAsyncCapability> async;
    object->QueryInterface(IID_PPV_ARGS(async.put()));
    BOOL async_mode = FALSE;
    if (!async || FAILED(async->GetAsyncMode(&async_mode)) || !async_mode) {
      // Producers without the asynchronous contract must finish supplying data
      // before Drop returns. Image decoding remains a background operation.
      Medium png, dib;
      bool is_dib = false;
      StoreBytes image;
      if (Data(object,
               static_cast<CLIPFORMAT>(RegisterClipboardFormatW(L"PNG")), png))
        image = GlobalBytes(png.value.hGlobal, std::nullopt, kMaxClipboardBytes);
      else if (Data(object, CF_DIBV5, dib) || Data(object, CF_DIB, dib)) {
        image = GlobalBytes(dib.value.hGlobal, std::nullopt, kMaxClipboardBytes);
        is_dib = true;
      }
      if (!image.empty())
        return Start(
            [image = std::move(image), is_dib](Worker&) {
              return FileResult{{Png(image, is_dib)}, false, {}};
            },
            std::move(done));
      const std::atomic_bool alive{true};
      auto selected = ReadWindowsFileSelection(object, alive);
      return Start([selected = std::move(selected)](
                       Worker&) { return FileResult{selected, false, {}}; },
                   std::move(done));
    }
    auto transfer = WindowsDataTransfer::Begin(object);
    return Start(
        [transfer](Worker& state) {
          if (!state.alive) return FileResult{{}, true, {}};
          auto source = transfer->Unmarshal();
          auto selected = ReadWindowsFileSelection(source.get(), state.alive);
          if (!state.alive) return FileResult{{}, true, {}};
          transfer->Complete();
          return FileResult{std::move(selected), false, {}};
        },
        std::move(done));
  }
};
WindowsFiles::WindowsFiles(void* parent, void* view, Drop drop)
    : impl_(std::make_unique<Impl>()) {
  impl_->parent = static_cast<HWND>(parent);
  impl_->view = static_cast<HWND>(view);
  impl_->drop = std::move(drop);
  impl_->target.attach(new DropTarget());
  impl_->target->enabled = [this] {
    return !impl_->disposed && !impl_->suspended &&
           impl_->context.has_value() && !impl_->interactive.worker;
  };
  impl_->target->accept = [this](IDataObject* object) {
    return AcceptDrop(object);
  };
  Check(RegisterDragDrop(impl_->view, impl_->target.get()));
  impl_->registered = true;
}
WindowsFiles::~WindowsFiles() { Dispose(); }
bool WindowsFiles::AcceptDrop(void* object) {
  if (impl_->disposed || impl_->suspended || !impl_->context) return false;
  const auto context = *impl_->context;
  try {
    return impl_->FromObject(
        static_cast<IDataObject*>(object), [this, context](FileResult result) {
          impl_->CompleteDrop(std::move(result), context);
        });
  } catch (...) {
    impl_->CompleteDrop(
        FileResult{{}, false, "The dropped files could not be read."}, context);
    return false;
  }
}
bool WindowsFiles::Pick(Completion done) {
  auto parent = impl_->parent;
  return impl_->Start(
      [parent](Worker& state) {
        winrt::com_ptr<IFileOpenDialog> dialog;
        Check(CoCreateInstance(CLSID_FileOpenDialog, nullptr,
                               CLSCTX_INPROC_SERVER,
                               IID_PPV_ARGS(dialog.put())));
        FILEOPENDIALOGOPTIONS options{};
        Check(dialog->GetOptions(&options));
        Check(dialog->SetOptions(options | FOS_ALLOWMULTISELECT |
                                 FOS_FORCEFILESYSTEM | FOS_FILEMUSTEXIST |
                                 FOS_NOCHANGEDIR));
        state.dialog = dialog.get();
        auto hr = state.alive ? dialog->Show(parent)
                              : HRESULT_FROM_WIN32(ERROR_CANCELLED);
        state.dialog = nullptr;
        if (hr == HRESULT_FROM_WIN32(ERROR_CANCELLED))
          return FileResult{{}, true, {}};
        Check(hr);
        winrt::com_ptr<IShellItemArray> items;
        Check(dialog->GetResults(items.put()));
        DWORD count = 0;
        Check(items->GetCount(&count));
        if (count > kMaxCount) throw FileFailure{"Choose at most four files."};
        FileResult result;
        for (DWORD i = 0; i < count; ++i) {
          winrt::com_ptr<IShellItem> item;
          Check(items->GetItemAt(i, item.put()));
          result.files.push_back(Read(ItemPath(item.get()), state.alive));
        }
        return result;
      },
      std::move(done));
}
bool WindowsFiles::Paste(Completion done) {
  winrt::com_ptr<IDataObject> object;
  Check(OleGetClipboard(object.put()));
  return impl_->FromObject(object.get(), std::move(done));
}
namespace {
struct ExportWriter {
  Handle destination{INVALID_HANDLE_VALUE};
  ExportStage stage;
  std::wstring path, staging;
  // Named streams of the file being replaced, other than its download mark,
  // as ":name:$DATA". They are copied onto the replacement at commit.
  std::vector<std::wstring> streams;
  FILE_BASIC_INFO metadata{};
  bool replacing = false;
  bool failed = false;
};
constexpr wchar_t kZoneStream[] = L":Zone.Identifier:$DATA";
// The capabilities of the file's volume; empty when Windows cannot say.
std::optional<DWORD> VolumeFlags(HANDLE file) {
  DWORD flags = 0;
  if (!GetVolumeInformationByHandleW(file, nullptr, 0, nullptr, nullptr, &flags,
                                     nullptr, 0))
    return std::nullopt;
  return flags;
}
using VolumeProbe = std::function<std::optional<std::uint32_t>(void*)>;
std::optional<DWORD> Volume(HANDLE file, const VolumeProbe& probe) {
  if (!probe) return VolumeFlags(file);
  const auto flags = probe(file);
  if (!flags) return std::nullopt;
  return static_cast<DWORD>(*flags);
}
// The same file in extended-length form, which MAX_PATH does not limit. With
// long paths off (the Windows default), a staging path that fits within
// MAX_PATH can leave no room for a stream's name after it.
std::wstring ExtendedPath(const std::wstring& path) {
  if (path.rfind(L"\\\\?\\", 0) == 0 || path.rfind(L"\\\\.\\", 0) == 0)
    return path;
  const DWORD size = GetFullPathNameW(path.c_str(), 0, nullptr, nullptr);
  if (size == 0) return path;
  std::wstring full(size, L'\0');
  const DWORD written = GetFullPathNameW(path.c_str(), size, full.data(), nullptr);
  if (written == 0 || written >= size) return path;
  full.resize(written);
  if (full.rfind(L"\\\\", 0) == 0) return L"\\\\?\\UNC\\" + full.substr(2);
  return L"\\\\?\\" + full;
}
// Administrators can turn download marks off for every program that saves
// attachments ("Do not preserve zone information in file attachments").
bool DownloadMarksAllowed() {
  for (const auto root : {HKEY_LOCAL_MACHINE, HKEY_CURRENT_USER}) {
    DWORD value = 0, size = sizeof(value);
    if (RegGetValueW(root,
                     L"Software\\Microsoft\\Windows\\CurrentVersion\\Policies"
                     L"\\Attachments",
                     L"SaveZoneInformation", RRF_RT_REG_DWORD, nullptr, &value,
                     &size) == ERROR_SUCCESS &&
        value == 1)
      return false;
  }
  return true;
}
// Everything Bloat saves was sent by someone else. Mark it as downloaded from
// the Internet zone, as a browser does, so that SmartScreen, Protected View
// and macro blocking apply when it is opened. The mark names no sender, room
// or server. A filesystem without named streams cannot hold it; the save
// proceeds there unmarked, as a browser's does. Such a filesystem can also
// turn the stream's name into that of another file, so nothing is attempted
// on a volume that reports it has no named streams. A volume that cannot say
// is treated as one that has them, as OpenExport inspects it: the mark is
// attempted there too, and if the volume rejects the stream's name as invalid
// or unsupported, as one without named streams does, the save proceeds
// unmarked. Otherwise a stream that cannot be opened or written fails the save
// rather than publishing the file unmarked. A filesystem that cannot report
// its capabilities and silently stores the stream's name as part of another
// file's name would get a stray file; no such Windows filesystem is known.
void MarkDownloaded(HANDLE stage, const std::wstring& staging,
                    const VolumeProbe& probe) {
  const auto volume = Volume(stage, probe);
  if (volume && !(*volume & FILE_NAMED_STREAMS)) return;
  static constexpr char kMark[] = "[ZoneTransfer]\r\nZoneId=3\r\n";
  // The staging handle holds delete access to the whole file, so every other
  // open of it, including one of another stream, must share deletion.
  const Handle stream{CreateFileW(
      (ExtendedPath(staging) + L":Zone.Identifier").c_str(), GENERIC_WRITE,
      FILE_SHARE_READ | FILE_SHARE_DELETE, nullptr, CREATE_ALWAYS,
      FILE_ATTRIBUTE_NORMAL, nullptr)};
  const DWORD open_error =
      stream.value == INVALID_HANDLE_VALUE ? GetLastError() : ERROR_SUCCESS;
  if (!volume && (open_error == ERROR_INVALID_NAME ||
                  open_error == ERROR_INVALID_PARAMETER ||
                  open_error == ERROR_NOT_SUPPORTED))
    return;
  DWORD written = 0;
  if (stream.value == INVALID_HANDLE_VALUE ||
      !WriteFile(stream.value, kMark, sizeof(kMark) - 1, &written, nullptr) ||
      written != sizeof(kMark) - 1)
    throw FileFailure{
        "The file could not be marked as downloaded from the Internet, so it "
        "was not saved. Choose another folder."};
}
// Copies the replaced file's other named streams onto the staging file, so
// that replacing it does not destroy another program's data. Any failure
// fails the save and leaves the destination as it was.
void KeepStreams(const ExportWriter& writer) {
  for (const auto& name : writer.streams) {
    // Both the destination and the staging handle hold delete access to their
    // whole file, so these opens of another stream must share deletion.
    const Handle source{CreateFileW(
        (ExtendedPath(writer.path) + name).c_str(), GENERIC_READ,
        FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, nullptr,
        OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, nullptr)};
    const Handle target{CreateFileW(
        (ExtendedPath(writer.staging) + name).c_str(), GENERIC_WRITE,
        FILE_SHARE_READ | FILE_SHARE_DELETE, nullptr, CREATE_ALWAYS,
        FILE_ATTRIBUTE_NORMAL, nullptr)};
    bool copied = source.value != INVALID_HANDLE_VALUE &&
                  target.value != INVALID_HANDLE_VALUE;
    std::vector<unsigned char> buffer(64 * 1024);
    while (copied) {
      DWORD read = 0, written = 0;
      if (!ReadFile(source.value, buffer.data(),
                    static_cast<DWORD>(buffer.size()), &read, nullptr)) {
        copied = false;
      } else if (read == 0) {
        break;
      } else if (!WriteFile(target.value, buffer.data(), read, &written,
                            nullptr) ||
                 written != read) {
        copied = false;
      }
    }
    if (!copied)
      throw FileFailure{
          "This destination has additional file streams that could not be "
          "kept, so it was not replaced. Choose another filename."};
  }
}
// Renames the staging file over the destination through the staging handle.
bool RenameOver(HANDLE stage, const std::wstring& path, bool posix) {
  FILE_RENAME_INFO rename{};
  if (posix)
    rename.Flags =
        FILE_RENAME_FLAG_REPLACE_IF_EXISTS | FILE_RENAME_FLAG_POSIX_SEMANTICS;
  else
    rename.ReplaceIfExists = TRUE;
  rename.FileNameLength = static_cast<DWORD>(path.size() * sizeof(wchar_t));
  std::vector<unsigned char> buffer(sizeof(rename) + rename.FileNameLength);
  constexpr auto name_offset = offsetof(FILE_RENAME_INFO, FileName);
  std::memcpy(buffer.data(), &rename, name_offset);
  std::memcpy(buffer.data() + name_offset, path.c_str(),
              rename.FileNameLength + sizeof(wchar_t));
  return SetFileInformationByHandle(stage,
                                    posix ? FileRenameInfoEx : FileRenameInfo,
                                    buffer.data(),
                                    static_cast<DWORD>(buffer.size())) != FALSE;
}
std::shared_ptr<ExportWriter> OpenExport(const std::wstring& path,
                                         const VolumeProbe& probe = {}) {
  auto writer = std::make_shared<ExportWriter>();
  writer->path = path;
    const auto slash = path.find_last_of(L"/\\");
    if (slash == std::wstring::npos || slash + 1 == path.size() ||
        path.find(L':', slash + 1) != std::wstring::npos)
      throw FileFailure{"Choose a regular file as the destination."};

    // Open without truncating and exclude other data writers on this file.
    // Allow the final rename while keeping this handle open to exclude writers.
    writer->destination.value = CreateFileW(
        path.c_str(), GENERIC_WRITE | READ_CONTROL,
        FILE_SHARE_READ | FILE_SHARE_DELETE, nullptr, OPEN_EXISTING,
        FILE_FLAG_OPEN_REPARSE_POINT, nullptr);
    auto& destination = writer->destination;
    const auto open_error = GetLastError();
    const bool replacing = destination.value != INVALID_HANDLE_VALUE;
    ExportSecurity security;
    SECURITY_DESCRIPTOR_CONTROL expected_control = 0;
    DWORD revision = 0;
    FILE_BASIC_INFO previous{};
    if (!replacing && open_error != ERROR_FILE_NOT_FOUND &&
        open_error != ERROR_PATH_NOT_FOUND)
      throw FileFailure{"The selected destination could not be opened."};
    if (replacing) {
      if (GetFileType(destination.value) != FILE_TYPE_DISK ||
          !GetFileInformationByHandleEx(destination.value, FileBasicInfo,
                                        &previous, sizeof(previous)))
        throw FileFailure{"The selected destination could not be inspected."};
      constexpr DWORD supported = FILE_ATTRIBUTE_NORMAL | FILE_ATTRIBUTE_ARCHIVE |
          FILE_ATTRIBUTE_NOT_CONTENT_INDEXED | FILE_ATTRIBUTE_TEMPORARY;
      if (previous.FileAttributes & ~supported)
        throw FileFailure{
            "This destination has special file attributes. Choose another filename."};
      struct Streams {
        HANDLE value;
        ~Streams() { if (value != INVALID_HANDLE_VALUE) FindClose(value); }
      } streams{INVALID_HANDLE_VALUE};
      WIN32_FIND_STREAM_DATA stream{};
      // A volume without named streams has none to lose and one without
      // access control lists has none to copy. FAT, exFAT and shares such as
      // WSL's fail those inspections outright, so ask the volume first; one
      // that cannot answer is inspected as before.
      const auto volume = Volume(destination.value, probe);
      const bool has_streams = !volume || (*volume & FILE_NAMED_STREAMS);
      const bool has_acls = !volume || (*volume & FILE_PERSISTENT_ACLS);
      if (has_streams)
        streams.value = FindFirstStreamW(path.c_str(), FindStreamInfoStandard,
                                         &stream, 0);
      else
        SetLastError(ERROR_HANDLE_EOF);
      if (streams.value == INVALID_HANDLE_VALUE) {
        const auto error = GetLastError();
        if (error != ERROR_HANDLE_EOF && error != ERROR_INVALID_PARAMETER)
          throw FileFailure{"The destination's file streams could not be inspected."};
      } else {
        do {
          // A download mark belongs to the file being replaced, and every
          // browser download has one. The replacement gets its own mark at
          // commit. Any other stream (a sync tool's or another program's
          // metadata) is copied onto the replacement before it is published.
          if (std::wstring(stream.cStreamName) != L"::$DATA" &&
              _wcsicmp(stream.cStreamName, kZoneStream) != 0)
            writer->streams.emplace_back(stream.cStreamName);
        } while (FindNextStreamW(streams.value, &stream));
        if (GetLastError() != ERROR_HANDLE_EOF)
          throw FileFailure{"The destination's file streams could not be inspected."};
      }
      if (has_acls &&
          (GetSecurityInfo(destination.value, SE_FILE_OBJECT,
                           DACL_SECURITY_INFORMATION, nullptr, nullptr,
                           nullptr, nullptr, &security.value) != ERROR_SUCCESS ||
           !GetSecurityDescriptorControl(security.value, &expected_control, &revision)))
        throw FileFailure{"The destination's permissions could not be preserved."};
    }

    // Export plaintext only within the chosen directory. CREATE_NEW prevents
    // a collision from truncating an existing file; the DACL applies before
    // any plaintext is written. This is handled-failure cleanup, not a promise
    // to remove staging files after a process kill or power failure.
    SECURITY_ATTRIBUTES attributes{sizeof(SECURITY_ATTRIBUTES), security.value,
                                    FALSE};
    static std::atomic_uint64_t next{0};
    auto& stage = writer->stage;
    auto& staging = writer->staging;
    const bool preserve_inheritance = (expected_control & SE_DACL_AUTO_INHERITED) != 0;
    const DWORD stage_access = GENERIC_WRITE | DELETE | (preserve_inheritance ? WRITE_DAC : 0);
    for (int attempt = 0; attempt < 32; ++attempt) {
      staging = path.substr(0, slash + 1) + L".bloat-export-" +
                std::to_wstring(GetCurrentProcessId()) + L"-" +
                std::to_wstring(GetTickCount64()) + L"-" +
                std::to_wstring(next++) + L".tmp";
      stage.value = CreateFileW(
          staging.c_str(), stage_access, FILE_SHARE_READ | FILE_SHARE_DELETE,
          security.value ? &attributes : nullptr, CREATE_NEW,
          FILE_ATTRIBUTE_NORMAL, nullptr);
      if (stage.value != INVALID_HANDLE_VALUE) break;
      if (GetLastError() != ERROR_FILE_EXISTS) break;
    }
    if (stage.value == INVALID_HANDLE_VALUE)
      throw FileFailure{"A temporary file could not be created in the selected folder."};
    if (replacing && security.value) {
      // Creation may merge inheritable parent ACEs into an unprotected DACL.
      // Refuse any changed permissions before writing plaintext; reproducing
      // arbitrary inheritance policies is outside an attachment export.
      ExportSecurity actual;
      PACL expected_acl = nullptr, actual_acl = nullptr;
      BOOL expected_present = FALSE, actual_present = FALSE, defaulted = FALSE;
      SECURITY_DESCRIPTOR_CONTROL actual_control = 0;
      // CreateFile can copy the ACEs and clear the auto-inherited marker.
      // Reapply the DACL by handle before checking it or writing any data.
      if (!GetSecurityDescriptorDacl(security.value, &expected_present, &expected_acl, &defaulted) ||
          (preserve_inheritance &&
           SetSecurityInfo(stage.value, SE_FILE_OBJECT, DACL_SECURITY_INFORMATION,
                           nullptr, nullptr, expected_acl, nullptr) != ERROR_SUCCESS) ||
          GetSecurityInfo(stage.value, SE_FILE_OBJECT, DACL_SECURITY_INFORMATION,
                          nullptr, nullptr, nullptr, nullptr, &actual.value) != ERROR_SUCCESS ||
          !GetSecurityDescriptorDacl(actual.value, &actual_present, &actual_acl, &defaulted) ||
          !GetSecurityDescriptorControl(actual.value, &actual_control, &revision) ||
          expected_present != actual_present ||
          ((expected_control ^ actual_control) & (SE_DACL_PROTECTED | SE_DACL_AUTO_INHERITED)) ||
          !SameExportAcl(expected_acl, actual_acl))
        throw FileFailure{"The destination's permissions could not be preserved. Choose another filename."};
    }
    writer->metadata.CreationTime = previous.CreationTime;
    writer->metadata.FileAttributes = previous.FileAttributes;
  writer->replacing = replacing;
  return writer;
}
void CommitExport(
    ExportWriter& writer,
    const std::function<bool(void*, const std::wstring&)>& replace = {},
    std::optional<bool> mark = std::nullopt, const VolumeProbe& probe = {}) {
  if (writer.failed)
    throw FileFailure{"The selected destination could not be fully saved."};
  if (mark.value_or(DownloadMarksAllowed()))
    MarkDownloaded(writer.stage.value, writer.staging, probe);
  KeepStreams(writer);
  if (writer.replacing &&
      !SetFileInformationByHandle(writer.stage.value, FileBasicInfo,
                                  &writer.metadata, sizeof(writer.metadata)))
    throw FileFailure{"The destination's file attributes could not be preserved."};
  if (!FlushFileBuffers(writer.stage.value))
    throw FileFailure{"The selected destination could not be fully saved."};
  bool published;
  if (writer.replacing) {
    // Replace by handle while the destination is still open. MoveFileExW
    // rejects an open destination even when it shares delete access.
    published = replace ? replace(writer.stage.value, writer.path)
                        : RenameOver(writer.stage.value, writer.path, true);
    if (!published) {
      const auto error = GetLastError();
      if (error == ERROR_INVALID_PARAMETER || error == ERROR_INVALID_FUNCTION ||
          error == ERROR_NOT_SUPPORTED) {
        // FAT, exFAT and some network filesystems cannot replace an open file
        // this way. Release the destination and replace it by name instead.
        // Only this handle's exclusion of other writers is given up, for the
        // moment between the two calls; a destination that another program
        // holds open, or that became read-only or a directory, still fails.
        CloseHandle(writer.destination.value);
        writer.destination.value = INVALID_HANDLE_VALUE;
        published = RenameOver(writer.stage.value, writer.path, false);
      }
    }
  } else {
    published = MoveFileExW(writer.staging.c_str(), writer.path.c_str(), MOVEFILE_WRITE_THROUGH) != FALSE;
  }
  if (!published)
    throw FileFailure{"The completed file could not replace the selected destination."};
  writer.stage.published = true;
}
}  // namespace
std::wstring WindowsSaveName(std::wstring name) {
  for (auto& c : name) {
    if (c < 0x20 || std::wcschr(L"<>:\"/\\|?*", c)) c = L'_';
  }
  while (!name.empty() && (name.back() == L'.' || name.back() == L' '))
    name.pop_back();
  if (name.empty()) return L"_";
  auto stem = name.substr(0, name.find(L'.'));
  while (!stem.empty() && stem.back() == L' ') stem.pop_back();
  // Windows also counts 0 and the superscript digits 1, 2 and 3 (U+00B9,
  // U+00B2, U+00B3) as port numbers, so those names are devices as well.
  static constexpr const wchar_t* kReserved[] = {
      L"CON",       L"PRN",       L"AUX",       L"NUL",       L"COM0",
      L"COM1",      L"COM2",      L"COM3",      L"COM4",      L"COM5",
      L"COM6",      L"COM7",      L"COM8",      L"COM9",      L"COM\u00b9",
      L"COM\u00b2", L"COM\u00b3", L"LPT0",      L"LPT1",      L"LPT2",
      L"LPT3",      L"LPT4",      L"LPT5",      L"LPT6",      L"LPT7",
      L"LPT8",      L"LPT9",      L"LPT\u00b9", L"LPT\u00b2", L"LPT\u00b3"};
  for (const auto* reserved : kReserved) {
    if (_wcsicmp(stem.c_str(), reserved) == 0) return L"_" + name;
  }
  return name;
}
bool WindowsDownloadMarksAllowed() { return DownloadMarksAllowed(); }
FileResult WindowsFiles::SaveToPath(const std::wstring& path,
                                   const StoreBytes& bytes,
                                   const std::atomic_bool& alive,
                                   const SaveOperations& operations) {
  try {
    if (bytes.empty() || bytes.size() > kMaxBytes)
      throw FileFailure{"Files must contain between 1 byte and 16 MiB."};
    if (!alive) return FileResult{{}, true, {}};
    auto writer = OpenExport(path, operations.volume);
    DWORD written = 0;
    const bool wrote = operations.write
        ? operations.write(writer->stage.value, bytes)
        : (WriteFile(writer->stage.value, bytes.data(), static_cast<DWORD>(bytes.size()),
                      &written, nullptr) && written == bytes.size());
    if (!wrote || (operations.flush && !operations.flush(writer->stage.value)))
      throw FileFailure{"The selected destination could not be fully saved."};
    if (!alive) return FileResult{{}, true, {}};
    CommitExport(*writer, operations.replace, operations.mark,
                 operations.volume);
    return FileResult{};
  } catch (const FileFailure& error) {
    return FileResult{{}, false, error.message};
  }
}
bool WindowsFiles::BeginSave(std::string name, Completion done) {
  auto parent = impl_->parent;
  auto saves = impl_->saves;
  auto suggested = WindowsSaveName(Wide(Name(Wide(name))));
  return impl_->Start([parent, suggested, saves](Worker& state) {
    winrt::com_ptr<IFileSaveDialog> dialog;
    Check(CoCreateInstance(CLSID_FileSaveDialog, nullptr, CLSCTX_INPROC_SERVER,
                           IID_PPV_ARGS(dialog.put())));
    FILEOPENDIALOGOPTIONS options{};
    Check(dialog->GetOptions(&options));
    Check(dialog->SetOptions(options | FOS_FORCEFILESYSTEM |
                             FOS_OVERWRITEPROMPT | FOS_NOCHANGEDIR));
    Check(dialog->SetFileName(suggested.c_str()));
    state.dialog = dialog.get();
    auto hr = state.alive ? dialog->Show(parent)
                          : HRESULT_FROM_WIN32(ERROR_CANCELLED);
    state.dialog = nullptr;
    if (hr == HRESULT_FROM_WIN32(ERROR_CANCELLED)) return FileResult{{}, true, {}};
    Check(hr);
    winrt::com_ptr<IShellItem> item;
    Check(dialog->GetResult(item.put()));
    auto writer = OpenExport(ItemPath(item.get()));
    GUID guid{};
    Check(CoCreateGuid(&guid));
    wchar_t value[40]{};
    if (!StringFromGUID2(guid, value, 40)) throw FileFailure{"Could not create the file export."};
    const auto id = Utf8(value);
    FileResult result;
    result.transfer = id;
    std::lock_guard<std::mutex> lock(saves->mutex);
    if (!state.alive) return FileResult{{}, true, {}};
    if (!saves->writers.emplace(id, std::move(writer)).second)
      throw FileFailure{"Could not identify the file export."};
    return result;
  }, std::move(done));
}
bool WindowsFiles::ReadSource(std::string id, std::uint64_t offset,
                              std::uint32_t length, bool close, Completion done) {
  auto saves = impl_->saves;
  return impl_->Start([saves, id, offset, length, close](Worker&) {
    std::lock_guard<std::mutex> lock(saves->mutex);
    if (close) { saves->readers.erase(id); return FileResult{}; }
    auto found = saves->readers.find(id);
    if (found == saves->readers.end()) throw FileFailure{"The file source is closed."};
    NativeFile chunk;
    chunk.bytes = found->second->Read(offset, length);
    return FileResult{{std::move(chunk)}, false, {}};
  }, std::move(done), close, true);
}
bool WindowsFiles::UpdateSave(std::string operation, std::string id,
                              StoreBytes bytes, Completion done) {
  auto saves = impl_->saves;
  return impl_->Start([saves, operation, id, bytes = std::move(bytes)](Worker& state) {
    std::lock_guard<std::mutex> lock(saves->mutex);
    auto found = saves->writers.find(id);
    if (operation == "files.cancelSave") {
      if (found != saves->writers.end()) saves->writers.erase(found);
      return FileResult{};
    }
    if (found == saves->writers.end()) throw FileFailure{"The file export is closed."};
    try {
      auto& writer = *found->second;
      if (!state.alive) throw FileFailure{"The file export was cancelled."};
      if (operation == "files.writeSave") {
        if (bytes.empty() || bytes.size() > 256 * 1024)
          throw FileFailure{"Invalid file export chunk."};
        DWORD written = 0;
        if (!WriteFile(writer.stage.value, bytes.data(), static_cast<DWORD>(bytes.size()),
                        &written, nullptr) || written != bytes.size())
          throw FileFailure{"Could not write the file export."};
      } else if (operation == "files.commitSave") {
        CommitExport(writer);
        saves->writers.erase(found);
      } else throw FileFailure{"Unknown file export operation."};
      return FileResult{};
    } catch (...) {
      saves->writers.erase(id);
      throw;
    }
  }, std::move(done), operation == "files.cancelSave", true);
}
bool WindowsFiles::Save(std::string name, StoreBytes bytes, Completion done) {
  if (bytes.empty() || bytes.size() > kMaxBytes)
    throw FileFailure{"Files must contain between 1 byte and 16 MiB."};
  auto parent = impl_->parent;
  auto suggested = WindowsSaveName(Wide(Name(Wide(name))));
  return impl_->Start(
      [parent, suggested, bytes = std::move(bytes)](Worker& state) {
        winrt::com_ptr<IFileSaveDialog> dialog;
        Check(CoCreateInstance(CLSID_FileSaveDialog, nullptr,
                               CLSCTX_INPROC_SERVER,
                               IID_PPV_ARGS(dialog.put())));
        FILEOPENDIALOGOPTIONS options{};
        Check(dialog->GetOptions(&options));
        Check(dialog->SetOptions(options | FOS_FORCEFILESYSTEM |
                                 FOS_OVERWRITEPROMPT | FOS_NOCHANGEDIR));
        Check(dialog->SetFileName(suggested.c_str()));
        state.dialog = dialog.get();
        auto hr = state.alive ? dialog->Show(parent)
                              : HRESULT_FROM_WIN32(ERROR_CANCELLED);
        state.dialog = nullptr;
        if (hr == HRESULT_FROM_WIN32(ERROR_CANCELLED))
          return FileResult{{}, true, {}};
        Check(hr);
        winrt::com_ptr<IShellItem> item;
        Check(dialog->GetResult(item.put()));
        auto path = ItemPath(item.get());
        if (!state.alive) return FileResult{{}, true, {}};
        return SaveToPath(path, bytes, state.alive, {});
      },
      std::move(done));
}
void WindowsFiles::SetDropContext(std::optional<DropContext> context) {
  impl_->context = std::move(context);
}
void WindowsFiles::SetSuspended(bool suspended) {
  impl_->suspended = suspended;
  std::vector<Completion> cancelled;
  for (auto* lane : {&impl_->interactive, &impl_->transfers}) {
    for (auto& completion : lane->pending.Suspend(suspended))
      cancelled.push_back(std::move(completion));
    if (suspended && lane->worker && !lane->worker->cleanup) {
      lane->worker->alive = false;
      std::lock_guard<std::mutex> lock(lane->worker->mutex);
      if (lane->worker->cancel)
        PostMessageW(lane->worker->cancel, kCancel, 0, 0);
      cancelled.push_back(std::move(lane->completion));
    }
  }
  // All owner access precedes callbacks: a callback can dispose this object.
  for (auto& completion : cancelled)
    if (completion) completion(FileResult{{}, true, {}});
}
void WindowsFiles::Poll() {
  if (impl_->disposed) return;
  std::vector<Impl::Reply> replies;
  for (auto* lane : {&impl_->interactive, &impl_->transfers}) {
    if (!lane->worker) continue;
    std::optional<FileResult> result;
    {
      std::lock_guard<std::mutex> lock(lane->worker->mutex);
      result = std::move(lane->worker->result);
    }
    if (!result) continue;
    lane->worker.reset();
    auto completion = std::move(lane->completion);
    if (completion) {
      try { impl_->RegisterFiles(*result); }
      catch (...) { result->error = "Could not open the selected file source."; }
      replies.emplace_back(std::move(completion), std::move(*result));
    } else {
      impl_->Discard(std::move(*result));
    }
    impl_->RunQueued(*lane, replies);
  }
  // Launch the next workers before callbacks, which may destroy this owner.
  for (auto& [reply, value] : replies) if (reply) reply(std::move(value));
}
bool WindowsFiles::StartInteractive(std::function<FileResult()> operation,
                                    Completion completion) {
  return impl_->Start(
      [operation = std::move(operation)](Worker&) { return operation(); },
      std::move(completion));
}
void WindowsFiles::Dispose() {
  if (!impl_ || impl_->disposed) return;
  impl_->disposed = true;
  if (impl_->registered) {
    RevokeDragDrop(impl_->view);
    impl_->registered = false;
  }
  if (impl_->target) {
    impl_->target->accept = nullptr;
    impl_->target->enabled = nullptr;
    impl_->target = nullptr;
  }
  impl_->suspended = true;
  std::vector<Completion> cancelled;
  for (auto* lane : {&impl_->interactive, &impl_->transfers}) {
    for (auto& completion : lane->pending.Close())
      cancelled.push_back(std::move(completion));
    if (lane->worker) {
      lane->worker->alive = false;
      std::lock_guard<std::mutex> lock(lane->worker->mutex);
      lane->worker->notify = nullptr;
      if (lane->worker->cancel)
        PostMessageW(lane->worker->cancel, kCancel, 0, 0);
    }
    cancelled.push_back(std::move(lane->completion));
  }
  impl_->drop = nullptr;
  impl_->context.reset();
  // Active workers hold their own registry reference. It is released after
  // their bounded I/O ends; no queued or idle grant survives engine disposal.
  impl_->saves.reset();
  for (auto& completion : cancelled)
    if (completion) completion(FileResult{{}, true, {}});
}
}  // namespace desktop_services

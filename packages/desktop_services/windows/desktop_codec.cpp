#include "desktop_codec.h"
#include <limits>
namespace desktop_services {
namespace {
[[noreturn]] void Invalid() { throw StoreFailure(StoreError::kCorrupt); }
int Hex(char c) {
  if (c >= '0' && c <= '9') return c - '0';
  if (c >= 'a' && c <= 'f') return c - 'a' + 10;
  if (c >= 'A' && c <= 'F') return c - 'A' + 10;
  return -1;
}
class Json {
 public:
  explicit Json(const StoreBytes& bytes) : bytes_(bytes) {}
  void Space() {
    while (at_ < bytes_.size() && (bytes_[at_] == ' ' || bytes_[at_] == '\t' ||
                                   bytes_[at_] == '\r' || bytes_[at_] == '\n'))
      ++at_;
  }
  bool Eat(char c) {
    Space();
    if (at_ < bytes_.size() && bytes_[at_] == c) {
      ++at_;
      return true;
    }
    return false;
  }
  unsigned Next() {
    if (at_ == bytes_.size()) Invalid();
    return bytes_[at_++];
  }
  unsigned Unit() {
    unsigned v = 0;
    for (int i = 0; i < 4; ++i) {
      int h = Hex(static_cast<char>(Next()));
      if (h < 0) Invalid();
      v = v * 16 + h;
    }
    return v;
  }
  std::string String(std::size_t limit) {
    if (!Eat('"')) Invalid();
    std::string s;
    for (;;) {
      auto c = Next();
      if (c == '"') return s;
      if (c < 32) Invalid();
      if (c == '\\') {
        c = Next();
        switch (c) {
          case '"':
          case '\\':
          case '/':
            s += static_cast<char>(c);
            break;
          case 'b':
            s += '\b';
            break;
          case 'f':
            s += '\f';
            break;
          case 'n':
            s += '\n';
            break;
          case 'r':
            s += '\r';
            break;
          case 't':
            s += '\t';
            break;
          case 'u': {
            c = Unit();
            if (c >= 0xd800 && c <= 0xdbff) {
              if (Next() != '\\' || Next() != 'u') Invalid();
              auto low = Unit();
              if (low < 0xdc00 || low > 0xdfff) Invalid();
              c = 0x10000 + ((c - 0xd800) << 10) + low - 0xdc00;
            } else if (c >= 0xdc00 && c <= 0xdfff)
              Invalid();
            if (c < 128)
              s += static_cast<char>(c);
            else {
              if (c >= 0x10000) s += static_cast<char>(0xf0 | (c >> 18));
              if (c >= 0x800)
                s += static_cast<char>((c >= 0x10000 ? 0x80 : 0xe0) |
                                       ((c >> 12) & 63));
              s += static_cast<char>((c >= 0x800 ? 0x80 : 0xc0) |
                                     ((c >> 6) & 63));
              s += static_cast<char>(0x80 | (c & 63));
            }
            break;
          }
          default:
            Invalid();
        }
      } else if (c >= 128) {
        unsigned count = c >= 0xf0 ? 3 : c >= 0xe0 ? 2 : 1;
        if (c < 0xc2 || c > 0xf4) Invalid();
        auto point = c & (0x7f >> count);
        s += static_cast<char>(c);
        for (unsigned i = 0; i < count; ++i) {
          auto b = Next();
          if ((b & 0xc0) != 0x80) Invalid();
          point = (point << 6) | (b & 63);
          s += static_cast<char>(b);
        }
        if ((count == 2 && point < 0x800) || (count == 3 && point < 0x10000) ||
            point > 0x10ffff || (point >= 0xd800 && point <= 0xdfff))
          Invalid();
      } else
        s += static_cast<char>(c);
      if (s.size() > limit) Invalid();
    }
  }
  bool Done() {
    Space();
    return at_ == bytes_.size();
  }

 private:
  const StoreBytes& bytes_;
  std::size_t at_ = 0;
};
}  // namespace
std::map<std::string, std::string> DecodeLegacyRecords(
    const StoreBytes& bytes) {
  if (bytes.size() > ProtectedStore::kMaxPlaintext) Invalid();
  Json json(bytes);
  std::map<std::string, std::string> result;
  try {
    if (!json.Eat('{')) Invalid();
    if (!json.Eat('}'))
      for (;;) {
        auto key = json.String(ProtectedStore::kMaxKey);
        if (key.empty() || key.find('\0') != std::string::npos ||
            result.count(key) || key.compare(0, 17, "desktop_services.") == 0)
          Invalid();
        if (!json.Eat(':')) Invalid();
        result.emplace(std::move(key), json.String(ProtectedStore::kMaxValue));
        if (result.size() > ProtectedStore::kMaxEntries) Invalid();
        if (json.Eat('}')) break;
        if (!json.Eat(',')) Invalid();
      }
    if (!json.Done()) Invalid();
    return result;
  } catch (...) {
    for (auto& e : result) Wipe(e.second.data(), e.second.size());
    throw;
  }
}
std::string EncodeFields(const std::vector<std::string>& fields) {
  std::string out;
  for (const auto& field : fields) {
    if (field.size() > ProtectedStore::kMaxValue ||
        out.size() + field.size() + 4 > ProtectedStore::kMaxValue)
      throw StoreFailure(StoreError::kLimit);
    for (int i = 0; i < 32; i += 8) out += static_cast<char>(field.size() >> i);
    out += field;
  }
  return out;
}
std::vector<std::string> DecodeFields(const std::string& bytes,
                                      std::size_t maximum) {
  if (bytes.size() > ProtectedStore::kMaxValue) Invalid();
  std::vector<std::string> out;
  std::size_t at = 0;
  while (at < bytes.size()) {
    if (bytes.size() - at < 4 || out.size() == maximum) Invalid();
    std::uint32_t size = 0;
    for (int i = 0; i < 32; i += 8)
      size |=
          static_cast<std::uint32_t>(static_cast<unsigned char>(bytes[at++]))
          << i;
    if (size > bytes.size() - at) Invalid();
    out.push_back(bytes.substr(at, size));
    at += size;
  }
  return out;
}
std::string ActivationArgument(const Activation& value) {
  const auto frame = EncodeActivation(value);
  if (!frame) throw StoreFailure(StoreError::kInvalid);
  std::string out = "ds1:";
  for (auto byte : *frame) {
    out += "0123456789abcdef"[byte >> 4];
    out += "0123456789abcdef"[byte & 15];
  }
  return out;
}
std::optional<Activation> ParseActivationArgument(const std::string& value) {
  if (value.size() < 4 || value.size() > 4 + kMaxActivationBytes * 2 ||
      value.compare(0, 4, "ds1:") || value.size() % 2)
    return std::nullopt;
  StoreBytes bytes;
  for (std::size_t i = 4; i < value.size(); i += 2) {
    int a = Hex(value[i]), b = Hex(value[i + 1]);
    if (a < 0 || b < 0) return std::nullopt;
    bytes.push_back(static_cast<std::uint8_t>((a << 4) | b));
  }
  return DecodeActivation(bytes);
}
std::string ClipUtf8(const std::string& value, std::size_t maximum) {
  if (value.size() <= maximum) return value;
  static constexpr char kEllipsis[] = "\xe2\x80\xa6";
  constexpr std::size_t kEllipsisBytes = sizeof(kEllipsis) - 1;
  if (maximum < kEllipsisBytes) return {};
  // value[end] is the first byte left out. Step back over continuation bytes
  // so that no character is split.
  std::size_t end = maximum - kEllipsisBytes;
  while (end > 0 && (static_cast<unsigned char>(value[end]) & 0xc0) == 0x80)
    --end;
  return value.substr(0, end) + kEllipsis;
}
std::string XmlText(const std::string& value) {
  if (value.size() > 8192) throw StoreFailure(StoreError::kLimit);
  std::string out;
  for (std::size_t at = 0; at < value.size(); ++at) {
    const auto c = static_cast<unsigned char>(value[at]);
    // Toast previews contain user text. Omit XML 1.0-forbidden characters
    // instead of losing an otherwise valid notification after admission.
    if (c < 32 && c != '\t' && c != '\n' && c != '\r') continue;
    // Native input already validates UTF-8. Only these two valid BMP code
    // points need filtering beyond C0 controls; retain all other Unicode.
    if (c == 0xef && (value.compare(at, 3, "\xef\xbf\xbe") == 0 ||
                      value.compare(at, 3, "\xef\xbf\xbf") == 0)) {
      at += 2;
      continue;
    }
    switch (c) {
      case '&':
        out += "&amp;";
        break;
      case '<':
        out += "&lt;";
        break;
      case '>':
        out += "&gt;";
        break;
      case '"':
        out += "&quot;";
        break;
      case '\'':
        out += "&apos;";
        break;
      default:
        out += static_cast<char>(c);
    }
  }
  return out;
}
}  // namespace desktop_services

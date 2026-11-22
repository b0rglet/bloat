#include "startup_router.h"

#include <algorithm>
#include <utility>

namespace desktop_services {
namespace {
bool Text(const std::string& text, std::size_t limit, bool empty = true) {
  if ((!empty && text.empty()) || text.size() > limit) return false;
  // Strict UTF-8: no overlong encodings, lone continuations, surrogates, NUL,
  // ASCII controls or values outside Unicode. Check before creating a string
  // for Flutter or interpreting an activation received from another process.
  for (std::size_t i = 0; i < text.size();) {
    const auto first = static_cast<unsigned char>(text[i++]);
    if (first < 0x80) { if (first < 0x20 || first == 0x7f) return false; continue; }
    std::uint32_t value = 0, minimum = 0;
    std::size_t remaining = 0;
    if (first >= 0xc2 && first <= 0xdf) { value = first & 0x1f; minimum = 0x80; remaining = 1; }
    else if (first >= 0xe0 && first <= 0xef) { value = first & 0x0f; minimum = 0x800; remaining = 2; }
    else if (first >= 0xf0 && first <= 0xf4) { value = first & 7; minimum = 0x10000; remaining = 3; }
    else return false;
    if (remaining > text.size() - i) return false;
    while (remaining-- != 0) {
      const auto byte = static_cast<unsigned char>(text[i++]);
      if ((byte & 0xc0) != 0x80) return false;
      value = (value << 6) | (byte & 0x3f);
    }
    if (value < minimum || value > 0x10ffff || (value >= 0xd800 && value <= 0xdfff)) return false;
  }
  return true;
}
bool Valid(const Activation& value) {
  switch (value.kind) {
    case ActivationKind::kShow:
      return value.scope.empty() && value.target.empty() && value.marker.empty() && value.uri.empty();
    case ActivationKind::kNotification:
      return Text(value.scope, 1024, false) && Text(value.target, 2048, false) &&
             Text(value.marker, 2048) && value.uri.empty();
    case ActivationKind::kBrowser:
      return value.scope.empty() && value.target.empty() && value.marker.empty() && Text(value.uri, 8192, false);
  }
  return false;
}
void Word(std::vector<std::uint8_t>& bytes, std::uint32_t value) {
  for (int shift = 0; shift != 32; shift += 8) bytes.push_back(static_cast<std::uint8_t>(value >> shift));
}
char Lower(char value) { return value >= 'A' && value <= 'Z' ? static_cast<char>(value + ('a' - 'A')) : value; }
bool Letter(char value) { value = Lower(value); return value >= 'a' && value <= 'z'; }
bool Digit(char value) { return value >= '0' && value <= '9'; }
bool Hex(char value) { value = Lower(value); return Digit(value) || (value >= 'a' && value <= 'f'); }

// Deliberately strict custom-protocol callback subset. No userinfo, ports,
// query-bearing registration, backslashes or URI normalization aliases. Bloat's
// registered scheme:/auth/callback fits this subset. Other callback forms need
// an explicit extension with tests; do not weaken matching to a string prefix.
std::optional<std::string> Route(const std::string& uri, bool registration) {
  if (!Text(uri, 8192, false) || uri.find(' ') != std::string::npos || uri.find('\\') != std::string::npos) return std::nullopt;
  for (std::size_t i = 0; i < uri.size(); ++i) {
    if (uri[i] == '%') {
      if (i + 2 >= uri.size() || !Hex(uri[i + 1]) || !Hex(uri[i + 2]) ||
          (uri[i + 1] == '0' && uri[i + 2] == '0')) return std::nullopt;
      i += 2;
    }
  }
  const auto colon = uri.find(':');
  if (colon == std::string::npos || colon == 0 || colon > 128 || !Letter(uri[0])) return std::nullopt;
  std::string scheme = uri.substr(0, colon);
  for (auto& ch : scheme) {
    if (!Letter(ch) && !Digit(ch) && ch != '+' && ch != '-' && ch != '.') return std::nullopt;
    ch = Lower(ch);
  }
  if (scheme == "http" || scheme == "https" || scheme == "file") return std::nullopt;
  auto position = colon + 1;
  std::string host;
  if (uri.compare(position, 2, "//") == 0) {
    position += 2;
    const auto end = uri.find_first_of("/?#", position);
    host = uri.substr(position, end == std::string::npos ? end : end - position);
    for (auto& ch : host) {
      if (!Letter(ch) && !Digit(ch) && ch != '.' && ch != '-') return std::nullopt;
      ch = Lower(ch);
    }
    position = end == std::string::npos ? uri.size() : end;
  }
  const auto end = uri.find_first_of("?#", position);
  if (registration && end != std::string::npos) return std::nullopt;
  const auto path = uri.substr(position, end == std::string::npos ? end : end - position);
  if (path.empty() || path[0] != '/') return std::nullopt;
  return scheme + "://" + host + path;
}
}  // namespace

std::optional<std::string> CallbackRoute(const std::string& uri, bool registration) {
  return Route(uri, registration);
}

std::optional<std::vector<std::uint8_t>> EncodeActivation(const Activation& value) {
  if (!Valid(value)) return std::nullopt;
  std::vector<std::uint8_t> bytes;
  Word(bytes, 0x31415344);  // DSA1
  Word(bytes, static_cast<std::uint32_t>(value.kind));
  for (const auto* field : {&value.scope, &value.target, &value.marker, &value.uri}) {
    Word(bytes, static_cast<std::uint32_t>(field->size()));
    bytes.insert(bytes.end(), field->begin(), field->end());
  }
  if (bytes.size() > kMaxActivationBytes) return std::nullopt;
  return bytes;
}

std::optional<Activation> DecodeActivation(const std::vector<std::uint8_t>& frame) {
  if (frame.size() < 24 || frame.size() > kMaxActivationBytes) return std::nullopt;
  std::size_t position = 0;
  const auto word = [&]() -> std::optional<std::uint32_t> {
    if (frame.size() - position < 4) return std::nullopt;
    std::uint32_t value = 0;
    for (int shift = 0; shift != 32; shift += 8) value |= static_cast<std::uint32_t>(frame[position++]) << shift;
    return value;
  };
  if (word() != 0x31415344u) return std::nullopt;
  const auto kind = word();
  if (!kind || *kind < 1 || *kind > 3) return std::nullopt;
  Activation value{static_cast<ActivationKind>(*kind), {}, {}, {}, {}};
  for (auto* field : {&value.scope, &value.target, &value.marker, &value.uri}) {
    const auto size = word();
    if (!size || *size > frame.size() - position) return std::nullopt;
    field->assign(reinterpret_cast<const char*>(frame.data() + position), *size);
    position += *size;
  }
  if (position != frame.size() || !Valid(value)) return std::nullopt;
  return value;
}

std::array<std::uint8_t, 8> EncodeHandoffReply(ActivationResult result) {
  const std::uint8_t status = result == ActivationResult::kAccepted ? 1 :
      result == ActivationResult::kRejected ? 2 : 3;
  return {0x44, 0x53, 0x52, 0x31, status, 0, 0, 0};  // DSR1
}
std::optional<HandoffStatus> DecodeHandoffReply(const std::vector<std::uint8_t>& frame) {
  if (frame.size() != 8 || frame[0] != 0x44 || frame[1] != 0x53 || frame[2] != 0x52 ||
      frame[3] != 0x31 || frame[5] || frame[6] || frame[7]) return std::nullopt;
  switch (frame[4]) {
    case 1: return HandoffStatus::kAccepted;
    case 2: return HandoffStatus::kRejected;
    case 3: return HandoffStatus::kUnavailable;
    default: return std::nullopt;
  }
}

void StartupRouter::EngineReady() { if (primary_ && !disposed_) engine_ready_ = true; }
void StartupRouter::BindScope(std::optional<std::string> scope) {
  if (!primary_ || disposed_) return;
  scope_known_ = true;
  notifications_.Bind(std::move(scope));
}
void StartupRouter::BindScopes(std::set<std::string> scopes) {
  if (!primary_ || disposed_) return;
  scope_known_ = true;
  notifications_.BindScopes(std::move(scopes));
}
ActivationResult StartupRouter::Receive(const Activation& value) {
  if (!primary_) return ActivationResult::kNotPrimary;
  if (disposed_ || quitting_) return ActivationResult::kUnavailable;
  if (!Valid(value)) return ActivationResult::kRejected;
  switch (value.kind) {
    case ActivationKind::kShow: show_ = true; return ActivationResult::kAccepted;
    case ActivationKind::kNotification:
      if (!notifications_.Enqueue({value.scope, value.target, value.marker})) return ActivationResult::kRejected;
      show_ = true;
      return ActivationResult::kAccepted;
    case ActivationKind::kBrowser: {
      const auto route = Route(value.uri, false);
      if (!callback_route_ || !route || *route != *callback_route_ || browser_result_) return ActivationResult::kRejected;
      browser_result_ = value.uri;
      show_ = true;
      return ActivationResult::kAccepted;
    }
  }
  return ActivationResult::kRejected;
}
bool StartupRouter::TakeShow() { return Ready() && std::exchange(show_, false); }
std::vector<NotificationAction> StartupRouter::TakeNotifications() {
  return Ready() && scope_known_ ? notifications_.TakeActions() : std::vector<NotificationAction>{};
}
bool StartupRouter::BeginBrowser(const std::string& callback) {
  if (!Ready() || callback_route_) return false;
  callback_route_ = Route(callback, true);
  return callback_route_.has_value();
}
std::optional<std::string> StartupRouter::TakeBrowser() {
  if (!Ready() || !browser_result_) return std::nullopt;
  auto result = std::move(browser_result_);
  browser_result_.reset();
  callback_route_.reset();
  return result;
}
void StartupRouter::CancelBrowser() {
  if (browser_result_) {
    auto* text = static_cast<volatile char*>(browser_result_->data());
    for (std::size_t i = 0; i != browser_result_->size(); ++i) text[i] = 0;
  }
  browser_result_.reset();
  callback_route_.reset();
}
void StartupRouter::BeginQuit() { quitting_ = true; CancelBrowser(); }
void StartupRouter::CancelQuit() { if (!disposed_) quitting_ = false; }
void StartupRouter::Dispose() {
  if (disposed_) return;
  disposed_ = true;
  show_ = false;
  CancelBrowser();
  if (primary_) notifications_.Dispose();
}
}  // namespace desktop_services

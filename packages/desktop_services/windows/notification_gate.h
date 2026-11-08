#ifndef DESKTOP_SERVICES_WINDOWS_NOTIFICATION_GATE_H_
#define DESKTOP_SERVICES_WINDOWS_NOTIFICATION_GATE_H_

#include <cstdint>
#include <deque>
#include <map>
#include <optional>
#include <set>
#include <string>
#include <utility>
#include <vector>

namespace desktop_services {

struct NotificationAction {
  std::string scope;
  std::string target;
  std::string marker;
  bool operator==(const NotificationAction& other) const;
};

struct NotificationPost {
  std::string identifier;
  std::string scope;
  std::string target;
  std::string marker;
  std::string visibility_target;
};

struct NotificationTicket {
  std::uint64_t epoch;
  NotificationPost post;
};

struct BadgeTicket {
  std::uint64_t epoch;
  std::uint64_t revision;
};

// Native Windows delivery/activation state, independent of Matrix and Flutter.
// All calls belong to the owner platform thread. The OS adapter must
// recheck tickets immediately before submitting a toast or completing cleanup.
// This does not claim the OS can recall a banner that has already appeared.
class NotificationGate {
 public:
  using SeenMarker = std::pair<std::string, std::string>;
  static constexpr std::size_t kSeenLimit = 512;
  static constexpr std::size_t kViewedLimit = 1000;
  static constexpr std::size_t kActionLimit = 32;
  static constexpr std::size_t kHandledLimit = 64;
  static constexpr std::size_t kPendingLimit = 512;

  explicit NotificationGate(std::vector<SeenMarker> seen = {});
  std::uint64_t Configure(bool enabled);
  void Bind(std::optional<std::string> scope);
  void BindScopes(std::set<std::string> scopes);
  std::uint64_t ConfigureScope(const std::string& scope, bool enabled, bool sound);
  bool AllowsSound(const std::string& scope) const;
  bool HasScope(const std::string& scope) const { return scopes_.count(scope) != 0; }
  void UpdateView(std::set<std::string> targets, bool focused);
  void UpdateView(const std::string& scope, std::set<std::string> targets, bool focused);
  void UpdateFocus(bool focused);
  std::optional<NotificationTicket> Begin(NotificationPost post,
                                          std::uint64_t configuration,
                                          bool focused);
  bool Current(const NotificationTicket& ticket, bool focused);
  // Release a completed/failed attempt without invalidating its replacement.
  void Finish(const NotificationTicket& ticket);
  void MarkViewed(const std::vector<std::string>& markers);
  void MarkViewed(const std::string& scope, const std::vector<std::string>& markers);
  bool CanRemove(const std::string& identifier,
                 const std::set<std::string>& markers) const;
  void Forget(const std::string& target);
  void Forget(const std::string& scope, const std::string& target);
  void ClearScope(const std::string& scope);
  void Clear();
  bool Enqueue(NotificationAction action);
  std::vector<NotificationAction> TakeActions();
  BadgeTicket BeginBadgeUpdate();
  bool CurrentBadgeUpdate(BadgeTicket ticket) const;
  void Dispose();
  std::uint64_t epoch() const { return epoch_; }
  std::uint64_t configuration() const { return configuration_; }
  const std::deque<SeenMarker>& seen() const { return seen_; }

 private:
  bool Permitted(const NotificationPost& post, bool focused) const;
  bool bound_ = false;
  bool enabled_ = false;
  bool disposed_ = false;
  std::uint64_t epoch_ = 0;
  std::uint64_t configuration_ = 0;
  std::uint64_t badge_revision_ = 0;
  std::optional<std::string> scope_;
  std::set<std::string> scopes_;
  std::map<std::string, std::set<std::string>> suppressed_;
  struct ScopeConfiguration { std::uint64_t revision; bool enabled; bool sound; };
  std::map<std::string, ScopeConfiguration> scoped_;
  std::uint64_t scope_revision_ = 0;
  std::map<std::string, NotificationPost> latest_;
  std::deque<SeenMarker> seen_;
  std::deque<SeenMarker> viewed_;
  std::deque<NotificationAction> handled_;
  std::deque<NotificationAction> actions_;
};

}  // namespace desktop_services
#endif

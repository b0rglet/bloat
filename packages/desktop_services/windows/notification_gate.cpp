#include "notification_gate.h"

#include <algorithm>

namespace desktop_services {
namespace {
template <typename T>
bool Contains(const std::deque<T>& values, const T& value) {
  return std::find(values.begin(), values.end(), value) != values.end();
}

template <typename T>
void Append(std::deque<T>& values, T value, std::size_t limit) {
  values.push_back(std::move(value));
  while (values.size() > limit) values.pop_front();
}
}  // namespace

bool NotificationAction::operator==(const NotificationAction& other) const {
  return scope == other.scope && target == other.target && marker == other.marker;
}

NotificationGate::NotificationGate(std::vector<SeenMarker> seen) {
  for (auto& marker : seen) Append(seen_, std::move(marker), kSeenLimit);
}

std::uint64_t NotificationGate::Configure(bool enabled) {
  if (disposed_) return configuration_;
  configuration_ = ++epoch_;
  enabled_ = enabled;
  latest_.clear();
  return configuration_;
}

void NotificationGate::Bind(std::optional<std::string> scope) {
  if (disposed_) return;
  ++epoch_;
  bound_ = true;
  scope_ = std::move(scope);
  latest_.clear();
  viewed_.clear();
  suppressed_.clear();
  scoped_.clear();
  BindScopes(scope_ ? std::set<std::string>{*scope_} : std::set<std::string>{});
}

void NotificationGate::BindScopes(std::set<std::string> scopes) {
  if (disposed_) return;
  bound_ = true;
  scopes_ = std::move(scopes);
  scope_ = scopes_.size() == 1 ? std::optional<std::string>(*scopes_.begin()) : std::nullopt;
  for (auto item = latest_.begin(); item != latest_.end();) {
    if (!HasScope(item->second.scope)) item = latest_.erase(item);
    else ++item;
  }
  for (auto item = scoped_.begin(); item != scoped_.end();) {
    if (!HasScope(item->first)) item = scoped_.erase(item);
    else ++item;
  }
  for (auto item = suppressed_.begin(); item != suppressed_.end();) {
    if (!HasScope(item->first)) item = suppressed_.erase(item);
    else ++item;
  }
  actions_.erase(std::remove_if(actions_.begin(), actions_.end(),
                               [this](const NotificationAction& action) {
                                 return !HasScope(action.scope);
                               }),
                 actions_.end());
  ++badge_revision_;
}

std::uint64_t NotificationGate::ConfigureScope(const std::string& scope, bool enabled, bool sound) {
  const auto revision = ++scope_revision_;
  scoped_[scope] = {revision, enabled, sound};
  for (auto item = latest_.begin(); item != latest_.end();) {
    if (item->second.scope == scope) item = latest_.erase(item);
    else ++item;
  }
  return revision;
}

bool NotificationGate::AllowsSound(const std::string& scope) const {
  const auto item = scoped_.find(scope);
  return item == scoped_.end() || item->second.sound;
}

void NotificationGate::UpdateView(std::set<std::string> targets, bool focused) {
  if (disposed_) return;
  if (scope_) UpdateView(*scope_, std::move(targets), focused);
}

void NotificationGate::UpdateView(const std::string& scope, std::set<std::string> targets, bool focused) {
  if (disposed_ || !HasScope(scope)) return;
  suppressed_[scope] = std::move(targets);
  UpdateFocus(focused);
}

void NotificationGate::UpdateFocus(bool focused) {
  if (!focused || disposed_) return;
  for (auto item = latest_.begin(); item != latest_.end();) {
    if (suppressed_[item->second.scope].count(item->second.visibility_target) != 0) {
      item = latest_.erase(item);
    } else {
      ++item;
    }
  }
}

bool NotificationGate::Permitted(const NotificationPost& post, bool focused) const {
  const auto config = scoped_.find(post.scope);
  const auto visible = suppressed_.find(post.scope);
  return !disposed_ && enabled_ && HasScope(post.scope) &&
         (config == scoped_.end() || config->second.enabled) &&
         !Contains(viewed_, SeenMarker{post.scope, post.marker}) &&
         !(focused && visible != suppressed_.end() && visible->second.count(post.visibility_target) != 0);
}

std::optional<NotificationTicket> NotificationGate::Begin(
    NotificationPost post, std::uint64_t configuration, bool focused) {
  const auto config = scoped_.find(post.scope);
  const auto expected = config == scoped_.end() ? configuration_ : config->second.revision;
  if (disposed_ || configuration != expected || !enabled_ || !HasScope(post.scope) ||
      post.identifier.empty() || post.target.empty() ||
      post.marker.empty()) return std::nullopt;
  if (post.visibility_target.empty()) post.visibility_target = post.target;
  UpdateFocus(focused);
  const SeenMarker marker{post.scope, post.marker};
  if (Contains(seen_, marker) || Contains(viewed_, marker)) return std::nullopt;
  // Backpressure must not mark an unadmitted request as seen.
  if (latest_.count(post.identifier) == 0 && latest_.size() == kPendingLimit) {
    return std::nullopt;
  }
  Append(seen_, marker, kSeenLimit);
  if (!Permitted(post, focused)) return std::nullopt;
  latest_[post.identifier] = post;
  return NotificationTicket{epoch_, std::move(post)};
}

bool NotificationGate::Current(const NotificationTicket& ticket, bool focused) {
  UpdateFocus(focused);
  const auto current = latest_.find(ticket.post.identifier);
  return ticket.epoch == epoch_ && current != latest_.end() &&
         current->second.scope == ticket.post.scope &&
         current->second.target == ticket.post.target &&
         current->second.marker == ticket.post.marker &&
         Permitted(ticket.post, focused);
}

void NotificationGate::Finish(const NotificationTicket& ticket) {
  const auto current = latest_.find(ticket.post.identifier);
  if (ticket.epoch == epoch_ && current != latest_.end() &&
      current->second.scope == ticket.post.scope &&
      current->second.target == ticket.post.target &&
      current->second.marker == ticket.post.marker) {
    latest_.erase(current);
  }
}

void NotificationGate::MarkViewed(const std::vector<std::string>& markers) {
  if (disposed_ || !scope_) return;
  MarkViewed(*scope_, markers);
}

void NotificationGate::MarkViewed(const std::string& scope, const std::vector<std::string>& markers) {
  if (disposed_ || !HasScope(scope)) return;
  const std::set<std::string> read(markers.begin(), markers.end());
  // Invalidate pending callbacks permanently, even after the bounded viewed
  // history eventually evicts this marker. Newer replacement cards survive.
  for (auto item = latest_.begin(); item != latest_.end();) {
    if (item->second.scope == scope && read.count(item->second.marker) != 0) item = latest_.erase(item);
    else ++item;
  }
  for (const auto& marker : markers) {
    const SeenMarker key{scope, marker};
    if (!Contains(viewed_, key)) Append(viewed_, key, kViewedLimit);
  }
}

bool NotificationGate::CanRemove(const std::string& identifier,
                                 const std::set<std::string>& markers) const {
  if (disposed_) return false;
  const auto current = latest_.find(identifier);
  return current == latest_.end() || markers.count(current->second.marker) != 0;
}

void NotificationGate::Forget(const std::string& target) {
  if (scope_) Forget(*scope_, target);
}

void NotificationGate::Forget(const std::string& scope, const std::string& target) {
  for (auto item = latest_.begin(); item != latest_.end();) {
    if (item->second.scope == scope && item->second.target == target) item = latest_.erase(item);
    else ++item;
  }
}

void NotificationGate::ClearScope(const std::string& scope) {
  for (auto item = latest_.begin(); item != latest_.end();) {
    if (item->second.scope == scope) item = latest_.erase(item);
    else ++item;
  }
  actions_.erase(std::remove_if(actions_.begin(), actions_.end(),
      [&scope](const NotificationAction& action) { return action.scope == scope; }), actions_.end());
}

void NotificationGate::Clear() {
  ++epoch_;
  latest_.clear();
  actions_.clear();
}

bool NotificationGate::Enqueue(NotificationAction action) {
  if (disposed_ || action.scope.empty() || action.target.empty() ||
      (bound_ && !HasScope(action.scope)) || Contains(handled_, action)) {
    return false;
  }
  Append(handled_, action, kHandledLimit);
  Append(actions_, std::move(action), kActionLimit);
  return true;
}

std::vector<NotificationAction> NotificationGate::TakeActions() {
  std::vector<NotificationAction> result(actions_.begin(), actions_.end());
  actions_.clear();
  return result;
}

BadgeTicket NotificationGate::BeginBadgeUpdate() {
  return {epoch_, ++badge_revision_};
}

bool NotificationGate::CurrentBadgeUpdate(BadgeTicket ticket) const {
  return !disposed_ && ticket.epoch == epoch_ && ticket.revision == badge_revision_;
}

void NotificationGate::Dispose() {
  if (disposed_) return;
  Clear();
  disposed_ = true;
  enabled_ = false;
  bound_ = true;
  scope_.reset();
  scopes_.clear();
  scoped_.clear();
  suppressed_.clear();
  viewed_.clear();
  handled_.clear();
}
}  // namespace desktop_services

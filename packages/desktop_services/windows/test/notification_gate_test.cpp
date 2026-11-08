#include "../notification_gate.h"

#include <cstdlib>
#include <iostream>

using desktop_services::NotificationAction;
using desktop_services::NotificationGate;
using desktop_services::NotificationPost;

void Check(bool value, const char* message) {
  if (!value) { std::cerr << message << '\n'; std::exit(1); }
}

NotificationPost Post(std::string marker, std::string identifier = "main-card",
                      std::string visibility = "main") {
  return {std::move(identifier), "scope", "group", std::move(marker), std::move(visibility)};
}

int main() {
  {
    NotificationGate gate;
    Check(gate.Enqueue({"a", "same-room", "cold-a"}), "first cold account accepted");
    Check(gate.Enqueue({"b", "same-room", "cold-b"}), "second cold account accepted");
    gate.BindScopes({"a", "b"});
    gate.Configure(true);
    const auto a = gate.ConfigureScope("a", true, false);
    const auto b = gate.ConfigureScope("b", true, true);
    Check(gate.TakeActions().size() == 2, "both registered cold accounts survive");
    gate.UpdateView("a", {"same-room"}, true);
    Check(!gate.Begin({"a-card", "a", "same-room", "same-event", "same-room"}, a, true), "visible owner suppressed");
    const auto ticket = gate.Begin({"b-card", "b", "same-room", "same-event", "same-room"}, b, true).value();
    Check(gate.Current(ticket, true), "same room in another account remains eligible");
    gate.MarkViewed("a", {"same-event"});
    gate.ClearScope("a");
    gate.ConfigureScope("a", false, false);
    gate.BindScopes({"b"});
    Check(gate.Current(ticket, true), "other account's privacy/read/logout cannot invalidate a post");
    Check(!gate.Enqueue({"a", "same-room", "after-logout"}), "removed account cannot route");
    Check(gate.Enqueue({"b", "same-room", "still-active"}), "remaining account can route");
    Check(gate.AllowsSound("b"), "remaining account keeps its sound setting");
  }
  {
    NotificationGate gate;
    const NotificationAction action{"scope", "group", "cold"};
    Check(gate.Enqueue(action), "cold action accepted before restoration");
    Check(!gate.Enqueue(action), "duplicate activation rejected");
    gate.Bind("scope");
    Check(gate.TakeActions().size() == 1, "matching cold action survives restore");
    gate.Bind(std::nullopt);
    Check(!gate.Enqueue({"scope", "group", "after-logout"}), "logout is not unbound startup");
    gate.Bind("other");
    Check(!gate.Enqueue(action), "foreign scope cannot navigate");
  }
  for (bool focus_first : {false, true}) {
    NotificationGate gate;
    gate.Bind("scope");
    const auto configuration = gate.Configure(true);
    const auto main = gate.Begin(Post("main"), configuration, false).value();
    const auto side = gate.Begin(Post("side", "side-card", "side"), configuration, false).value();
    const auto hidden = gate.Begin(Post("hidden", "hidden-card", "hidden"), configuration, false).value();
    gate.UpdateView({"main", "side"}, focus_first);
    gate.UpdateFocus(true);
    gate.UpdateFocus(false);
    gate.UpdateView({}, false);
    Check(!gate.Current(main, false) && !gate.Current(side, false), "transient visible focus cannot replay alerts");
    Check(gate.Current(hidden, false), "unseen sibling remains eligible");
    Check(!gate.Begin(Post("side", "side-card", "side"), configuration, false), "suppressed marker remains seen");
    const auto newer = gate.Begin(Post("new-hidden", "hidden-card", "hidden"), configuration, false).value();
    gate.MarkViewed({"hidden"});
    Check(!gate.CanRemove("hidden-card", {"hidden"}), "old read cannot clear new replacement");
    Check(!gate.Current(hidden, false) && gate.Current(newer, false), "latest card wins");
    gate.MarkViewed({"new-hidden"});
    Check(!gate.Current(newer, false), "read suppresses pending delivery");
    Check(gate.CanRemove("hidden-card", {"new-hidden"}), "read removes its own card");
    gate.Configure(false);
    Check(!gate.Begin(Post("stale"), configuration, false), "stale configuration rejected");
    gate.Configure(true);
    Check(!gate.Current(newer, false), "privacy revision cannot revive old post");
    const auto before_logout = gate.Begin(Post("logout"), gate.configuration(), false).value();
    gate.Bind(std::nullopt);
    Check(!gate.Current(before_logout, false), "logout invalidates pending delivery");
  }
  {
    NotificationGate gate;
    gate.Bind("scope");
    gate.Configure(true);
    const auto main = gate.Begin(Post("one"), gate.configuration(), false).value();
    const auto side = gate.Begin(Post("two", "side", "thread"), gate.configuration(), false).value();
    gate.Forget("group");
    Check(!gate.Current(main, false) && !gate.Current(side, false), "leaving clears all routing group cards");
    const auto first = gate.BeginBadgeUpdate();
    const auto cleared = gate.BeginBadgeUpdate();
    Check(!gate.CurrentBadgeUpdate(first) && gate.CurrentBadgeUpdate(cleared), "badge revision rejects delayed positive count");
    gate.Clear();
    Check(!gate.CurrentBadgeUpdate(cleared), "clear invalidates badge callbacks");
    const auto disposed = gate.BeginBadgeUpdate();
    gate.Dispose();
    gate.Dispose();
    gate.Bind("scope");
    gate.Configure(true);
    Check(!gate.CurrentBadgeUpdate(disposed), "dispose invalidates badge callbacks");
    Check(!gate.Enqueue({"scope", "group", "late"}), "dispose is terminal for actions");
    Check(!gate.Begin(Post("late"), gate.configuration(), false), "dispose is terminal for posts");
  }
  {
    NotificationGate gate;
    for (int i = 0; i != 100; ++i) {
      Check(gate.Enqueue({"scope", "group", std::to_string(i)}), "unique cold activation");
    }
    const auto actions = gate.TakeActions();
    Check(actions.size() == NotificationGate::kActionLimit && actions.front().marker == "68", "cold queue bounded to newest actions");
    gate.Bind("scope");
    gate.Configure(true);
    for (std::size_t i = 0; i != NotificationGate::kPendingLimit; ++i) {
      Check(gate.Begin(Post(std::to_string(i), std::to_string(i)), gate.configuration(), false).has_value(), "admit bounded pending cards");
    }
    Check(!gate.Begin(Post("overflow", "overflow"), gate.configuration(), false), "pending cards bounded");
    gate.Forget("group");
    Check(gate.Begin(Post("overflow", "overflow"), gate.configuration(), false).has_value(), "backpressure does not consume unseen marker");
    Check(gate.seen().size() == NotificationGate::kSeenLimit, "seen history bounded");
  }
  {
    NotificationGate gate;
    gate.Bind("scope");
    gate.Configure(true);
    const auto pending = gate.Begin(Post("read"), gate.configuration(), false).value();
    gate.MarkViewed({"read"});
    for (std::size_t i = 0; i != NotificationGate::kViewedLimit; ++i) {
      gate.MarkViewed({std::to_string(i)});
    }
    Check(!gate.Current(pending, false), "evicting viewed history cannot revive a pending toast");
  }
  {
    NotificationGate gate;
    gate.Bind("scope");
    gate.Configure(true);
    for (std::size_t i = 0; i < NotificationGate::kPendingLimit * 3; ++i) {
      const auto value = std::to_string(i);
      const auto ticket = gate.Begin(Post(value, value), gate.configuration(), false);
      Check(ticket.has_value(), "completed posts must not exhaust pending capacity");
      gate.Finish(*ticket);
      Check(!gate.Current(*ticket, false), "completed attempt cannot submit again");
      Check(!gate.Begin(Post(value, value), gate.configuration(), false), "completion retains seen-marker deduplication");
    }
    const auto old = gate.Begin(Post("old"), gate.configuration(), false).value();
    const auto replacement = gate.Begin(Post("new"), gate.configuration(), false).value();
    gate.Finish(old);
    Check(gate.Current(replacement, false), "late completion cannot finish its replacement");
    gate.Finish(replacement);
    gate.Finish(replacement);
    gate.Clear();
    const auto next = gate.Begin(Post("next"), gate.configuration(), false).value();
    gate.Finish(old);
    Check(gate.Current(next, false), "old epoch completion cannot finish a new attempt");
  }
  {
    NotificationGate gate({{"a|b", "c"}});
    gate.Bind("a");
    gate.Configure(true);
    Check(gate.Begin({"card", "a", "group", "b|c", ""}, gate.configuration(), false).has_value(), "opaque scope/marker pairs cannot collide on a delimiter");
  }
  std::cout << "Windows notification state: activation, scope, focus/read/privacy races, bounds and teardown passed.\n";
}

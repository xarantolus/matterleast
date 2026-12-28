import 'dart:async';

import 'package:conversation_shortcuts/conversation_shortcuts.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:matterleast/app/shortcuts.dart';
import 'package:matterleast/domain/conversation_restore.dart';
import 'package:matterleast/domain/conversation_stack.dart';
import 'package:matterleast/domain/open_history.dart';
import 'package:matterleast/domain/panes.dart';
import 'package:matterleast/domain/rail.dart';
import 'package:matterleast/screens/channel/channel_screen.dart';
import 'package:matterleast/screens/channel/conversation_controller.dart';
import 'package:matterleast/screens/channel/reading_places.dart';
import 'package:matterleast/screens/open_page.dart';
import 'package:matterleast/screens/root/conversation_memory.dart';
import 'package:matterleast/screens/root/open_history.dart';
import 'package:matterleast/screens/root/open_panes.dart';
import 'package:matterleast/screens/root/place_reconciler.dart';
import 'package:matterleast/screens/root/rail_selection.dart';
import 'package:matterleast/screens/root/root_providers.dart';
import 'package:matterleast/screens/thread/thread_screen.dart';
import 'package:matterleast/ui/conversation_route.dart';

/// Opens a conversation the user is in, the one way every screen does it:
/// its server and team in the rail, then the channel, or the thread of
/// [rootId], at [highlightPostId] when given. Opening a channel (not a
/// thread) remembers it as the team's last one and marks it viewed. With
/// [instant] it is there at once instead of sliding in. On a narrow screen
/// it goes back to the conversation when it is already open, and takes the
/// place of other conversations rather than piling up on them
/// ([stackStepFor]); on a wide one it opens in the panes. Opened
/// [fromOutside] the app, Back leads to the list unless it is a thread of
/// the open channel. [followed] from a link or a reference in a
/// conversation, or picked in a search, it opens over it, so Back returns
/// there. With
/// [focusComposer] its composer takes the keyboard.
/// With [besideContent] a thread opens in the thread pane of a large window
/// and leaves the content view in the main pane in place.
/// Opens that aren't the user's own ([recordHistory] false) stay out of the
/// Back and Forward history. Completes once the conversation closes.
Future<void> openConversation(
  NavigatorState from, {
  required String url,
  required String channelId,
  required String title,
  String? teamId,
  String? rootId,
  String? highlightPostId,
  bool instant = false,
  bool focusComposer = false,
  bool fromOutside = false,
  bool followed = false,
  bool besideContent = false,
  bool recordHistory = true,
}) async {
  if (!from.mounted) return;
  unawaited(
    const ConversationShortcuts().reportUsed(shortcutId(url, channelId)),
  );
  final navigator = outsidePopout(from);
  final container = ProviderScope.containerOf(navigator.context, listen: false);
  final fromSearch =
      recordHistory && !fromOutside && openSearchPage(container) != null;
  if (recordHistory) settleLocation(container);
  final picked = container.read(railSelectionProvider);
  final team = (teamId?.isNotEmpty ?? false)
      ? teamId
      : (picked?.url == url ? picked?.teamId : null);
  final place = RailTarget(url: url, teamId: team);
  if (fromSearch || followed && !fromOutside) {
    container.read(placeReconcilerProvider).selectKeepingOpen(place);
  } else {
    container.read(railSelectionProvider.notifier).select(place);
  }
  final onScreen =
      highlightPostId != null &&
      _isOnScreen(container, (
        url: url,
        channelId: channelId,
        rootId: rootId,
      ), highlightPostId);
  if (recordHistory && !onScreen) {
    final history = container.read(openHistoryProvider);
    final conversation = SavedConversation(
      url: url,
      channelId: channelId,
      title: title,
      teamId: team,
      rootId: rootId,
    );
    final within =
        highlightPostId != null &&
        (history.current?.isSameSpot(Location(conversation: conversation)) ??
            false);
    history.push(
      Location(
        place: place,
        conversation: conversation,
        highlightPostId: highlightPostId,
        followed: !fromOutside && (followed || fromSearch || within),
      ),
    );
  }
  if (rootId == null) {
    final actions = container.read(channelActionsProvider(url).future);
    unawaited(actions.then((a) => a.open(channelId, teamId: team)));
  }
  final target = rootId != null
      ? ConversationTarget.thread(
          url: url,
          channelId: channelId,
          rootId: rootId,
          channelName: title,
          teamId: team,
          highlightPostId: highlightPostId,
          focusComposer: focusComposer,
        )
      : ConversationTarget.channel(
          url: url,
          channelId: channelId,
          title: title,
          teamId: team,
          highlightPostId: highlightPostId,
          focusComposer: focusComposer,
        );
  final windowClass = windowClassOf(MediaQuery.sizeOf(navigator.context).width);
  if (windowClass.showsPanes) {
    // Whatever covers the panes, and the content views over the
    // conversation, give way to it.
    if (!(besideContent &&
        target is ThreadTarget &&
        windowClass.showsThreadPane)) {
      for (final routes in [
        container.read(paneRoutesProvider),
        container.read(conversationRoutesProvider),
      ]) {
        routes.navigator?.popUntil((route) => route.isFirst);
      }
      navigator.popUntil((route) => route.isFirst);
    }
    final visible = container.read(openPanesProvider).shownIn(windowClass);
    final shown = [
      ?visible.main,
      ?visible.side,
    ].where((t) => sameConversation(t, target)).firstOrNull;
    if (shown != null && _showsPostOnly(target)) {
      _showPost(container, shown, target.highlightPostId!);
      return;
    }
    final panes = container.read(openPanesProvider.notifier);
    // Without a thread pane, a thread kept beside the channel would hide it.
    target is ChannelTarget && !windowClass.showsThreadPane
        ? panes.set(Panes(channel: target))
        : panes.open(target);
    return;
  }
  final open = [
    for (final route in container.read(conversationRoutesProvider).live)
      if (route.navigator == navigator) route,
  ];
  final onTop = open.lastOrNull;
  if (onScreen &&
      onTop != null &&
      _showsPostOnly(target) &&
      sameConversation(onTop.target, target)) {
    _showPost(container, onTop.target, highlightPostId);
    return onTop.popped;
  }
  final step = fromSearch
      ? const StackStep.push()
      : stackStepFor(
          [for (final r in open) r.target],
          target,
          fromOutside: fromOutside,
          followed: followed,
        );
  final route = conversationRoute(
    target,
    instant: instant || step is ReturnToStep,
  );
  switch (step) {
    case PushStep():
      unawaited(navigator.push(route));
    case ReturnToStep(:final index):
      navigator.popUntil((r) => r == open[index]);
      if (!focusComposer) {
        if (target.highlightPostId != null) {
          _showPost(container, open[index].target, target.highlightPostId!);
        }
        await open[index].popped;
        return;
      }
      navigator.replace(oldRoute: open[index], newRoute: route);
    case PushOverStep(:final index):
      navigator.popUntil((r) => r == open[index]);
      unawaited(navigator.push(route));
    case ReplaceStep(:final index):
      navigator.popUntil((r) => r == open[index]);
      unawaited(navigator.pushReplacement(route));
    case OverListStep():
      navigator.popUntil((r) => r.isFirst);
      unawaited(navigator.push(route));
  }
  await route.popped;
  container.read(conversationMemoryProvider).closed(target);
  _railFollowsTop(container, navigator);
}

/// After Back to a conversation of another team, the rail shows its team;
/// one without a team (a direct message) leaves the rail as it is. Back to a
/// search it shows where that was opened.
void _railFollowsTop(ProviderContainer container, NavigatorState navigator) {
  if (openSearchPage(container) case final search?) {
    if (container.read(railSelectionProvider) != search.place) {
      container.read(placeReconcilerProvider).selectKeepingOpen(search.place);
    }
    return;
  }
  final top = container
      .read(conversationRoutesProvider)
      .live
      .where((r) => r.navigator == navigator && r.isCurrent)
      .firstOrNull
      ?.target;
  if (top == null || top.teamId == null) return;
  final place = RailTarget(url: top.url, teamId: top.teamId);
  if (container.read(railSelectionProvider) == place) return;
  container.read(placeReconcilerProvider).selectKeepingOpen(place);
}

/// Whether the reader can see the message [postId] of [conversation], with
/// no page over it.
bool _isOnScreen(
  ProviderContainer container,
  ConversationKey conversation,
  String postId,
) {
  final routes = container.read(conversationRoutesProvider);
  final top = routes.stack.lastOrNull;
  return !routes.modalOnTop &&
      (top == null ||
          top is ConversationRoute &&
              _conversationKey(top.target) == conversation) &&
      container.read(paneRoutesProvider).stack.isEmpty &&
      (container.read(readingPlacesProvider).shows(conversation, postId) ??
          false);
}

ConversationKey _conversationKey(ConversationTarget target) => (
  url: target.url,
  channelId: target.channelId,
  rootId: target is ThreadTarget ? target.rootId : null,
);

bool _showsPostOnly(ConversationTarget target) =>
    target.highlightPostId != null && !target.focusComposer;

/// Shows the message [postId] in the conversation open as [shown].
void _showPost(
  ProviderContainer container,
  ConversationTarget shown,
  String postId,
) {
  final conversation = switch (shown) {
    ChannelTarget() => conversationProvider(
      shown.url,
      shown.channelId,
      highlightPostId: shown.highlightPostId,
    ),
    ThreadTarget() => conversationProvider(
      shown.url,
      shown.channelId,
      rootId: shown.rootId,
      highlightPostId: shown.highlightPostId,
    ),
  };
  container.read(conversation.notifier).showPost(postId);
}

/// Closes the channel [channelId] of [url] and its threads wherever they
/// show, in routes or panes, once the user is no longer in it, with the
/// pages open over them.
void closeChannel(
  NavigatorState navigator, {
  required String url,
  required String channelId,
}) {
  if (!navigator.mounted) return;
  final container = ProviderScope.containerOf(navigator.context, listen: false);
  container.read(openPanesProvider.notifier).close(url, channelId);
  final lowest = container
      .read(conversationRoutesProvider)
      .live
      .where(
        (r) =>
            r.navigator == navigator &&
            r.target.url == url &&
            r.target.channelId == channelId,
      )
      .firstOrNull;
  container.read(paneRoutesProvider).navigator?.popUntil((r) => r.isFirst);
  if (lowest == null) return;
  var passed = false;
  navigator.popUntil((route) {
    if (passed || route.isFirst) return true;
    passed = route == lowest;
    return false;
  });
}

/// Closes every conversation and the pages over them, in routes and panes,
/// so the list shows.
void closeConversations(NavigatorState navigator) {
  if (!navigator.mounted) return;
  closePages(navigator);
  ProviderScope.containerOf(
    navigator.context,
    listen: false,
  ).read(openPanesProvider.notifier).set(Panes.none);
}

/// Closes pages and routes over the list, not the panes.
void closePages(NavigatorState navigator) {
  if (!navigator.mounted) return;
  final container = ProviderScope.containerOf(navigator.context, listen: false);
  for (final routes in [
    container.read(paneRoutesProvider),
    container.read(conversationRoutesProvider),
  ]) {
    routes.navigator?.popUntil((route) => route.isFirst);
  }
}

/// Opens [target] again the way [openConversation] first did.
Future<void> reopenConversation(
  NavigatorState navigator,
  ConversationTarget target, {
  bool instant = false,
}) => switch (target) {
  ChannelTarget() => openConversation(
    navigator,
    url: target.url,
    channelId: target.channelId,
    title: target.title,
    teamId: target.teamId,
    instant: instant,
    recordHistory: false,
  ),
  ThreadTarget() => openConversation(
    navigator,
    url: target.url,
    channelId: target.channelId,
    title: target.channelName,
    teamId: target.teamId,
    rootId: target.rootId,
    instant: instant,
    recordHistory: false,
  ),
};

/// The route of [target] on a narrow screen.
ConversationRoute<void> conversationRoute(
  ConversationTarget target, {
  bool instant = false,
}) => ConversationRoute<void>(
  target: target,
  instant: instant,
  builder: (_) => conversationScreen(target),
);

/// The screen of [target], in a route or a pane.
Widget conversationScreen(ConversationTarget target) => switch (target) {
  ThreadTarget() => ThreadScreen(
    url: target.url,
    channelId: target.channelId,
    rootId: target.rootId,
    channelName: target.channelName,
    highlightPostId: target.highlightPostId,
    focusComposer: target.focusComposer,
  ),
  ChannelTarget() => ChannelScreen(
    url: target.url,
    channelId: target.channelId,
    title: target.title,
    highlightPostId: target.highlightPostId,
    focusComposer: target.focusComposer,
  ),
};

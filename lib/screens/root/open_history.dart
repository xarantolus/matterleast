import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:matterleast/app/providers.dart';
import 'package:matterleast/domain/conversation_restore.dart';
import 'package:matterleast/domain/open_history.dart';
import 'package:matterleast/domain/panes.dart';
import 'package:matterleast/domain/quick_switch.dart';
import 'package:matterleast/domain/rail.dart';
import 'package:matterleast/domain/search_visit.dart';
import 'package:matterleast/log.dart';
import 'package:matterleast/screens/channel/reading_places.dart';
import 'package:matterleast/screens/open_channel.dart';
import 'package:matterleast/screens/place_view.dart';
import 'package:matterleast/screens/root/open_panes.dart';
import 'package:matterleast/screens/root/place_reconciler.dart';
import 'package:matterleast/screens/root/rail_selection.dart';
import 'package:matterleast/screens/root/root_providers.dart';
import 'package:matterleast/screens/search/open_search.dart';
import 'package:matterleast/screens/search/search_keeper.dart';
import 'package:matterleast/screens/search/search_providers.dart';
import 'package:matterleast/ui/conversation_route.dart';
import 'package:matterleast/ui/slide_route.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

part 'open_history.g.dart';

/// Where the user went, across teams and servers, for Back and Forward.
@Riverpod(keepAlive: true)
OpenHistory<Location> openHistory(Ref ref) =>
    OpenHistory(repeats: (entry, current) => entry.repeats(current));

/// The rail's place, the conversation on top and where it is read. A thread
/// beside its channel is on top unless the history is at the channel, as
/// after a link in the thread moved the channel.
Location shownLocation(ProviderContainer container) {
  if (openSearchPage(container) case final search?) {
    return Location(place: search.place, search: search);
  }
  final beside = _channelBeside(container);
  final current = container.read(openHistoryProvider).current?.conversation;
  final onTop = conversationToSave(
    Panes.openNow(
      routes: [
        for (final r in container.read(conversationRoutesProvider).live)
          r.target,
      ],
      panes: container.read(openPanesProvider),
    ),
  );
  final channel = beside == null
      ? null
      : conversationToSave(Panes(channel: beside));
  final open =
      channel != null && current != null && _keyOf(current) == _keyOf(channel)
      ? channel
      : onTop;
  final place = container.read(railSelectionProvider);
  final view = _pageOver(container)?.view;
  if (view != null && open?.rootId == null) {
    return Location(place: place, view: view);
  }
  final places = container.read(readingPlacesProvider);
  return Location(
    place: place,
    conversation: open,
    at: open == null ? null : places.placeOf(_keyOf(open)),
    beside: channel == null || open == channel
        ? null
        : (at: places.placeOf(_keyOf(channel))),
  );
}

/// The channel shown beside its thread on a large window.
ChannelTarget? _channelBeside(ProviderContainer container) {
  final navigator = container.read(conversationRoutesProvider).navigator;
  if (navigator == null) return null;
  final shown = container
      .read(openPanesProvider)
      .shownIn(windowClassOf(MediaQuery.sizeOf(navigator.context).width));
  return switch (shown) {
    (main: final ChannelTarget channel, side: ThreadTarget()) => channel,
    _ => null,
  };
}

ReadPast _readPast(ProviderContainer container) =>
    (conversation, postId) => container
        .read(readingPlacesProvider)
        .placePast(_keyOf(conversation), postId);

/// Whether a link led to the conversation shown, so Back returns to the link.
bool cameByLink(ProviderContainer container) {
  final current = container.read(openHistoryProvider).current;
  return current != null &&
      current.followed &&
      current.isSameSpot(shownLocation(container));
}

/// The content page over the conversations, if one is.
SlideRoute<dynamic>? _pageOver(ProviderContainer container) {
  final page =
      container.read(paneRoutesProvider).stack.lastOrNull ??
      container.read(conversationRoutesProvider).stack.lastOrNull;
  return page is ConversationRoute ? null : page;
}

/// The search on top of the conversations, once it has searched.
SearchVisit? openSearchPage(ProviderContainer container) {
  final search = _pageOver(container)?.search;
  return (search?.searched ?? false) ? search : null;
}

ConversationKey _keyOf(SavedConversation c) =>
    (url: c.url, channelId: c.channelId, rootId: c.rootId);

/// Records where the user is, before they go elsewhere.
void settleLocation(ProviderContainer container) {
  final shown = shownLocation(container);
  if (shown.search case final search?) {
    container.read(searchKeeperProvider).keep(container, search);
  }
  settleHistory(
    container.read(openHistoryProvider),
    shown,
    past: _readPast(container),
  );
}

/// Goes one entry back or forward through the normal open path.
Future<void> stepHistory(
  ProviderContainer container, {
  required bool forward,
}) async {
  final routes = container.read(conversationRoutesProvider);
  final navigator = routes.navigator;
  if (navigator == null || _stepping) return;
  if (routes.modalOnTop) {
    // Back closes what covers the window; it never moves the places under it.
    if (!forward) unawaited(navigator.maybePop());
    return;
  }
  final history = container.read(openHistoryProvider);
  final shown = shownLocation(container);
  noteReading(history, shown, past: _readPast(container));
  final page = _pageOver(container);
  final move = historyMove(
    forward: forward,
    pageOnTop:
        page != null &&
        page.view == null &&
        (page.search == null || page.search != history.current?.search),
    shown: shown,
    current: history.current,
  );
  if (move == HistoryMove.closePage) {
    unawaited(page?.navigator?.maybePop());
    return;
  }
  _stepping = true;
  try {
    final servers = await readOnceIn(container, serversProvider.future);
    final signedIn = {
      for (final s in servers)
        if (s.signedIn) s.url,
    };
    final channels = await _joinedChannels(container, {
      for (final e in history.entries)
        if (e.conversation?.url case final url? when signedIn.contains(url))
          url,
    });
    final teams = await _teamsOf(container, {
      for (final e in history.entries)
        if (e.place?.url case final url? when signedIn.contains(url)) url,
    });
    bool exists(Location e) =>
        locationExists(e, signedIn: signedIn, channels: channels, teams: teams);
    final current = history.current;
    final leaving = move == HistoryMove.step ? current : null;
    final entry =
        move == HistoryMove.reopenCurrent && current != null && exists(current)
        ? current
        : history.step(forward: forward, exists: exists);
    if (entry == null || !navigator.mounted) return;
    _show(
      container,
      navigator,
      entry,
      shown: shown,
      leaving: leaving,
      forward: forward,
    );
  } finally {
    _stepping = false;
  }
}

var _stepping = false;

void _show(
  ProviderContainer container,
  NavigatorState navigator,
  Location entry, {
  required Location shown,
  required Location? leaving,
  required bool forward,
}) {
  if (entry.search case final search?) {
    final pages = container.read(conversationRoutesProvider).stack;
    if (!forward &&
        leaving != null &&
        pages.length > 1 &&
        pages[pages.length - 2].search == search) {
      // What was picked opened over it, so it is still as it was.
      navigator.pop();
      return;
    }
    container.read(placeReconcilerProvider).selectKeepingOpen(entry.place);
    closePages(navigator);
    unawaited(reopenSearch(navigator, search));
    return;
  }
  final conversation = entry.conversation;
  if (conversation == null) {
    container.read(railSelectionProvider.notifier).select(entry.place);
    closePages(navigator);
    if (entry.view case final view?) {
      unawaited(_showView(container, navigator, entry.place, view));
    }
    return;
  }
  final panes = container.read(openPanesProvider.notifier);
  final routes = container.read(conversationRoutesProvider).live;
  if (!forward && leaving != null && routes.length > 1) {
    final below = conversationToSave(
      Panes.fromStack([routes[routes.length - 2].target]),
    );
    if (below != null && _keyOf(below) == _keyOf(conversation)) {
      // What is left opened over it, so it is still where it was.
      navigator.pop();
      return;
    }
  }
  final beside = _channelBeside(container);
  if (!forward &&
      beside != null &&
      shown.conversation?.rootId != null &&
      _keyOf(conversation) ==
          _keyOf(conversationToSave(Panes(channel: beside))!)) {
    // Only the thread closes; the channel stays as the reader has it.
    panes.closeThread();
    return;
  }
  final places = container.read(readingPlacesProvider);
  final at = entry.at;
  final asked = at == null ? entry.highlightPostId : null;
  if (at != null) {
    places.restore(_keyOf(conversation), at);
  } else if (asked == null && entry.isSameSpot(shown)) {
    places.toBottom(_keyOf(conversation));
  }
  if (entry.beside case (at: final was)) {
    final channel = (
      url: conversation.url,
      channelId: conversation.channelId,
      rootId: null,
    );
    final moved = shown.conversation;
    if (moved == null || _keyOf(moved) != channel) {
      if (was != null && beside == null) places.restore(channel, was);
    } else if (!forward && leaving?.highlightPostId != null) {
      // Undoes the jump in the channel that kept the thread beside it.
      was == null ? places.toBottom(channel) : places.restore(channel, was);
    }
  }
  unawaited(
    openConversation(
      navigator,
      url: conversation.url,
      channelId: conversation.channelId,
      title: conversation.title,
      teamId: conversation.teamId,
      rootId: conversation.rootId,
      highlightPostId: asked,
      recordHistory: false,
    ),
  );
  // Back to a channel closes the thread the panes kept.
  if (conversation.rootId == null && !forward) panes.closeThread();
}

Future<void> _showView(
  ProviderContainer container,
  NavigatorState navigator,
  RailTarget? place,
  PlaceView view,
) async {
  if (place == null) return;
  container.read(openPanesProvider.notifier).closeThread();
  final teams = await readOnceIn(
    container,
    railTeamsProvider(place.url).future,
  );
  final id = shownTeam(place, teams);
  if (id == null || !navigator.mounted) return;
  await openPlaceView(
    navigator,
    view,
    url: place.url,
    teamId: id,
    teamName: teams.firstWhere((t) => t.id == id).displayName,
    recordHistory: false,
  );
}

/// The teams each server has; a server that couldn't be asked is missing.
Future<Map<String, Set<String>>> _teamsOf(
  ProviderContainer container,
  Set<String> urls,
) async {
  final result = <String, Set<String>>{};
  for (final url in urls) {
    try {
      final teams = await readOnceIn(
        container,
        railTeamsProvider(url).future,
      ).timeout(const Duration(seconds: 5));
      result[url] = {for (final t in teams) t.id};
    } on Object catch (e) {
      Log.warn('history', 'Could not check the teams of a server', e);
    }
  }
  return result;
}

/// Joined, unarchived channels per server; a server that couldn't be asked is missing.
Future<Map<String, Set<String>>> _joinedChannels(
  ProviderContainer container,
  Set<String> urls,
) async {
  final result = <String, Set<String>>{};
  for (final url in urls) {
    try {
      final items = await readOnceIn(
        container,
        switchItemsProvider(url).future,
      ).timeout(const Duration(seconds: 5));
      result[url] = {
        for (final i in items)
          if (i.joined && i.kind != SwitchKind.archived) i.id,
      };
    } on Object catch (e) {
      Log.warn('history', 'Could not check the channels of a server', e);
    }
  }
  return result;
}

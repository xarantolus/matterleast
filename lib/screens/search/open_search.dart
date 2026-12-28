import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:matterleast/domain/conversation_restore.dart';
import 'package:matterleast/domain/search_visit.dart';
import 'package:matterleast/screens/channel/reading_places.dart';
import 'package:matterleast/screens/open_page.dart';
import 'package:matterleast/screens/root/open_history.dart';
import 'package:matterleast/screens/root/open_panes.dart';
import 'package:matterleast/screens/root/rail_selection.dart';
import 'package:matterleast/screens/search/search_keeper.dart';
import 'package:matterleast/screens/search/search_results_screen.dart';
import 'package:matterleast/ui/content_page.dart';

/// Opens a new search. Back from what is opened in it returns to it as it
/// was, unless it is in a popout, which closes for good.
Future<void> openSearch(NavigatorState navigator, SearchVisit visit) async {
  if (!navigator.mounted) return;
  if (InPopout.contains(navigator.context)) {
    return openPage(navigator, SearchResultsScreen(visit));
  }
  final container = ProviderScope.containerOf(navigator.context, listen: false);
  settleLocation(container);
  container.read(searchKeeperProvider).letGo(container);
  final panes = container.read(openPanesProvider);
  final under = _keyUnder(visit..under = panes);
  visit
    ..place = container.read(railSelectionProvider)
    ..underAt = under == null
        ? null
        : container.read(readingPlacesProvider).placeOf(under);
  await _show(container, navigator, visit);
}

/// Opens [visit] again over what it was opened over.
Future<void> reopenSearch(NavigatorState navigator, SearchVisit visit) async {
  if (!navigator.mounted) return;
  final container = ProviderScope.containerOf(navigator.context, listen: false);
  final wide = container.read(paneRoutesProvider).navigator?.mounted ?? false;
  if (wide) {
    if (_keyUnder(visit) case final under?) {
      final places = container.read(readingPlacesProvider);
      final at = visit.underAt;
      at == null ? places.toBottom(under) : places.restore(under, at);
    }
    container.read(openPanesProvider.notifier).set(visit.under);
  }
  await _show(container, navigator, visit);
}

Future<void> _show(
  ProviderContainer container,
  NavigatorState navigator,
  SearchVisit visit,
) async {
  await openPage(navigator, SearchResultsScreen(visit), search: visit);
  // Closed by the user rather than left: Back goes on from what is under it.
  final history = container.read(openHistoryProvider);
  if (history.current?.search == visit && openSearchPage(container) != visit) {
    history.step(forward: false, exists: (_) => true);
  }
}

ConversationKey? _keyUnder(SearchVisit visit) =>
    switch (conversationToSave(visit.under)) {
      final c? => (url: c.url, channelId: c.channelId, rootId: c.rootId),
      null => null,
    };

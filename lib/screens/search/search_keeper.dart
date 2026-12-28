import 'package:flutter_riverpod/flutter_riverpod.dart'
    show ProviderContainer, ProviderSubscription;
import 'package:matterleast/app/providers.dart';
import 'package:matterleast/domain/message_search.dart';
import 'package:matterleast/domain/search_visit.dart';
import 'package:matterleast/screens/search/search_providers.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

part 'search_keeper.g.dart';

@Riverpod(keepAlive: true)
SearchKeeper searchKeeper(Ref ref) => SearchKeeper();

/// Holds the results of the search left last, so going back to it shows
/// them at once, where they were scrolled to.
class SearchKeeper {
  final _held = <(ProviderOrFamily, ProviderSubscription<Object?>)>[];

  void keep(ProviderContainer container, SearchVisit visit) {
    final before = List.of(_held);
    _held.clear();
    T hold<T>(ProviderListenable<T> listened, ProviderOrFamily provider) {
      final subscription = container.listen<T>(listened, (_, _) {});
      _held.add((provider, subscription));
      return subscription.read();
    }

    final tab = visit.tab ??=
        container.read(searchTabProvider).value ?? SearchTab.messages;
    final query = visit.query;
    final plan = searchPlanProvider(visit.server, visit.scope);
    for (final (:url, :scope)
        in hold(plan, plan).value ?? const <SearchRequest>[]) {
      if (tab == SearchTab.files) {
        final local = localFileResultsProvider(url, scope, query);
        final server = serverFileResultsProvider(url, scope, query);
        final more = moreFilesProvider(url, scope, query);
        hold(local, local);
        hold(server, server);
        hold(more, more);
        continue;
      }
      final local = localPostResultsProvider(url, scope, query);
      final server = serverPostResultsProvider(url, scope, query);
      final stored = hold(local, local).value;
      final answer = hold(server, server);
      final view = searchView<String>(
        local: stored,
        server: answer.value,
        serverLoading: answer.isLoading,
        serverError: answer.hasError ? '' : null,
      );
      if (view case SearchShown(:final results, :final more)) {
        for (final ids in [results, more]) {
          if (ids.isEmpty) continue;
          final items = searchPostItemsProvider(url, ids.join(','));
          hold(items, items);
        }
      }
    }
    for (final (_, subscription) in before) {
      subscription.close();
    }
  }

  /// Drops the results, so a new search for the same words asks again.
  void letGo(ProviderContainer container) {
    for (final (provider, subscription) in _held) {
      subscription.close();
      container.invalidate(provider);
    }
    _held.clear();
  }
}

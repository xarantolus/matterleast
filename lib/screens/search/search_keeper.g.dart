// GENERATED CODE - DO NOT MODIFY BY HAND

part of 'search_keeper.dart';

// **************************************************************************
// RiverpodGenerator
// **************************************************************************

// GENERATED CODE - DO NOT MODIFY BY HAND
// ignore_for_file: type=lint, type=warning

@ProviderFor(searchKeeper)
final searchKeeperProvider = SearchKeeperProvider._();

final class SearchKeeperProvider
    extends $FunctionalProvider<SearchKeeper, SearchKeeper, SearchKeeper>
    with $Provider<SearchKeeper> {
  SearchKeeperProvider._()
    : super(
        from: null,
        argument: null,
        retry: null,
        name: r'searchKeeperProvider',
        isAutoDispose: false,
        dependencies: null,
        $allTransitiveDependencies: null,
      );

  @override
  String debugGetCreateSourceHash() => _$searchKeeperHash();

  @$internal
  @override
  $ProviderElement<SearchKeeper> $createElement($ProviderPointer pointer) =>
      $ProviderElement(pointer);

  @override
  SearchKeeper create(Ref ref) {
    return searchKeeper(ref);
  }

  /// {@macro riverpod.override_with_value}
  Override overrideWithValue(SearchKeeper value) {
    return $ProviderOverride(
      origin: this,
      providerOverride: $SyncValueProvider<SearchKeeper>(value),
    );
  }
}

String _$searchKeeperHash() => r'f65700580c2a21dce532ef3927f8c288a257e46b';

import 'dart:async';
import 'dart:io';

import 'package:drift/drift.dart' show DatabaseConnection;
import 'package:drift/native.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:matterleast/api/generated/export.dart' as api;
import 'package:matterleast/app/app.dart';
import 'package:matterleast/app/file_providers.dart';
import 'package:matterleast/app/image_providers.dart';
import 'package:matterleast/app/keyboard_shortcuts.dart';
import 'package:matterleast/app/mouse_navigation.dart';
import 'package:matterleast/app/providers.dart';
import 'package:matterleast/data/actions/message_search.dart';
import 'package:matterleast/data/app_db/app_database.dart';
import 'package:matterleast/data/files/file_downloads.dart';
import 'package:matterleast/data/images/image_rules.dart';
import 'package:matterleast/data/images/server_image_caches.dart';
import 'package:matterleast/data/servers/server_session.dart';
import 'package:matterleast/data/store/server_store.dart' show PageKind;
import 'package:matterleast/domain/inbox.dart';
import 'package:matterleast/domain/open_history.dart';
import 'package:matterleast/domain/post_files.dart';
import 'package:matterleast/domain/quick_switch.dart';
import 'package:matterleast/domain/rail.dart';
import 'package:matterleast/domain/search_visit.dart';
import 'package:matterleast/domain/server_entry.dart';
import 'package:matterleast/screens/channel/channel_screen.dart';
import 'package:matterleast/screens/gallery/gallery_screen.dart';
import 'package:matterleast/screens/open_channel.dart';
import 'package:matterleast/screens/open_page.dart';
import 'package:matterleast/screens/place_view.dart';
import 'package:matterleast/screens/root/conversation_memory.dart';
import 'package:matterleast/screens/root/open_history.dart';
import 'package:matterleast/screens/root/open_panes.dart';
import 'package:matterleast/screens/root/pane_layout.dart';
import 'package:matterleast/screens/root/place_reconciler.dart';
import 'package:matterleast/screens/root/rail_selection.dart';
import 'package:matterleast/screens/root/rail_switch.dart';
import 'package:matterleast/screens/root/root_providers.dart';
import 'package:matterleast/screens/search/open_search.dart';
import 'package:matterleast/screens/search/search_providers.dart';
import 'package:matterleast/screens/thread/thread_screen.dart';
import 'package:matterleast/screens/threads/team_threads_screen.dart';
import 'package:matterleast/ui/content_page.dart';

import '../support/fake_server.dart';
import '../support/message_look.dart';
import '../support/rail.dart';
import '../support/servers.dart';
import '../support/settle.dart';
import '../support/test_session.dart';

const _xId = 'ch000000000000000000000c10';
const _yId = 'ch000000000000000000000c11';
const _zId = 'ch000000000000000000000c12';
const _otherTeam = 'tm000000000000000000000t02';

/// A message of channel [channel] on server [server] (A or B) that reads as
/// its number, so what is on screen says where it is.
String _text(String channel, int i, String server) =>
    '$channel message $i ($server)';
final _textPattern = RegExp(r'^(\w) message (\d+) \((A|B)\)$');

void main() {
  late FakeServer serverA;
  late FakeServer serverB;
  late ServerSession sessionA;
  late ServerSession sessionB;
  late ProviderContainer container;
  late AppDatabase db;
  late StreamController<List<ServerEntry>> servers;
  late Map<String, StreamController<List<SwitchItem>>> items;
  late Map<String, StreamController<List<RailTeam>>> railTeams;

  /// The words each search asked server A for.
  late List<String> searches;

  String urlA() => serverA.url.toString();
  String urlB() => serverB.url.toString();

  ServerEntry entry(String url) => testServerEntry(url, name: url);

  List<SwitchItem> channelsOf(String url, {Set<String> without = const {}}) => [
    for (final (id, name) in [(_xId, 'x'), (_yId, 'y'), (_zId, 'z')])
      if (!without.contains(id))
        SwitchItem(
          serverUrl: url,
          kind: SwitchKind.channel,
          id: id,
          title: name,
          teamId: teamId,
        ),
  ];

  Future<void> seed(ServerSession session, String server) async {
    final store = session.store;
    final channels = [
      for (final (id, name) in [(_xId, 'x'), (_yId, 'y'), (_zId, 'z')])
        api.Channel.fromJson({
          'id': id,
          'team_id': teamId,
          'type': 'O',
          'name': name,
          'display_name': name,
          'total_msg_count': 40,
        }),
    ];
    await store.applyChannels(
      channels: channels,
      members: [
        for (final c in channels)
          api.ChannelMember.fromJson({
            'channel_id': c.id,
            'user_id': meId,
            'msg_count': 40,
          }),
      ],
    );
    final start = DateTime.utc(2026, 10, 26, 8);
    for (final (id, name) in [(_xId, 'x'), (_yId, 'y'), (_zId, 'z')]) {
      Map<String, Object?> post(int i) => {
        'id': '$name$i',
        'channel_id': id,
        'user_id': 'someone',
        'create_at': start.add(Duration(minutes: i)).millisecondsSinceEpoch,
        'message': _text(name, i, server),
      };
      await store.applyChannelPage(
        channelId: id,
        page: api.PostList.fromJson({
          'order': [for (var i = 40; i >= 1; i--) '$name$i'],
          'posts': {for (var i = 1; i <= 40; i++) '$name$i': post(i)},
        }),
        kind: PageKind.page,
      );
    }
  }

  Future<void> settle(WidgetTester tester, {bool Function()? until}) =>
      settleApp(tester, servers: [serverA, serverB], until: until);

  Future<void> start(WidgetTester tester, {bool panes = false}) async {
    searches = [];
    HttpOverrides.global = null;
    (serverA, serverB, sessionA, sessionB) = (await tester.runAsync(() async {
      final a = await FakeServer.start();
      final b = await FakeServer.start();
      for (final s in [a, b]) {
        s.handle = emptyAnswer;
      }
      final sa = await testSession(a);
      final sb = await testSession(b);
      await seed(sa, 'A');
      await seed(sb, 'B');
      return (a, b, sa, sb);
    }))!;
    db = AppDatabase(DatabaseConnection(NativeDatabase.memory()));
    addTearDown(db.close);
    servers = StreamController<List<ServerEntry>>.broadcast();
    addTearDown(servers.close);
    items = {
      for (final u in [urlA(), urlB()])
        u: StreamController<List<SwitchItem>>.broadcast(),
    };
    railTeams = {
      for (final u in [urlA(), urlB()])
        u: StreamController<List<RailTeam>>.broadcast(),
    };
    addTearDown(() {
      for (final c in [...items.values, ...railTeams.values]) {
        unawaited(c.close());
      }
    });
    const team = RailTeam(
      id: teamId,
      displayName: 'Harbour',
      unread: false,
      mentions: 0,
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          appDatabaseProvider.overrideWithValue(db),
          railSelectionProvider.overrideWith(MemoryRailSelection.new),
          autoLoadProvider(DataKind.image).overrideWith((ref) => false),
          serversProvider.overrideWith((ref) {
            ref.keepAlive();
            return servers.stream;
          }),
          currentTeamProvider.overrideWith((ref, url) async => teamId),
          messageSearchProvider.overrideWith(
            (ref, url) => Completer<MessageSearch>().future,
          ),
          localPostResultsProvider.overrideWith((ref, args) async => const []),
          serverPostResultsProvider.overrideWith((ref, args) async {
            searches.add(args.$3);
            return [for (var i = 40; i >= 1; i--) 'y$i'];
          }),
          searchPostItemsProvider.overrideWith(
            (ref, args) => Stream.value([
              for (var i = 40; i >= 1; i--)
                InboxItem(
                  serverUrl: args.$1,
                  kind: InboxKind.saved,
                  channelId: _yId,
                  teamId: teamId,
                  title: 'y',
                  avatarName: 'y',
                  author: 'wren',
                  preview: 'found $i',
                  place: null,
                  time: DateTime.utc(2026, 10, 26, 8, i),
                  count: 0,
                  unread: false,
                  postId: 'y$i',
                ),
            ]),
          ),
          for (final (url, session) in [
            (urlA(), sessionA),
            (urlB(), sessionB),
          ]) ...[
            serverSessionProvider(url).overrideWith((ref) async => session),
            imageProxyProvider(url).overrideWith((ref) => Stream.value(false)),
            serverImageCachesProvider(url)
                .overrideWith((ref) => Completer<ServerImageCaches>().future),
            fileDownloadsProvider(url)
                .overrideWith((ref) => Completer<FileDownloads>().future),
            switchItemsProvider(url).overrideWith((ref) {
              ref.keepAlive();
              return items[url]!.stream;
            }),
            railTeamsProvider(url).overrideWith((ref) {
              ref.keepAlive();
              return railTeams[url]!.stream;
            }),
          ],
        ],
        child: Consumer(
          builder: (context, ref, _) => MaterialApp(
            theme: MatterleastApp.lightTheme,
            navigatorObservers: [ref.watch(conversationRoutesProvider)],
            builder: (context, child) =>
                AppShortcuts(child: MouseNavigation(child: child!)),
            home: Consumer(
              builder: (context, ref, _) {
                container = ProviderScope.containerOf(context);
                const list = Scaffold(body: SizedBox.expand());
                return panes ? const PaneLayout(list: list) : list;
              },
            ),
          ),
        ),
      ),
    );
    container
      ..listen(serversProvider, (_, _) {})
      ..read(placeReconcilerProvider);
    for (final u in [urlA(), urlB()]) {
      container
        ..listen(switchItemsProvider(u), (_, _) {})
        ..listen(railTeamsProvider(u), (_, _) {});
    }
    servers.add([entry(urlA()), entry(urlB())]);
    for (final u in [urlA(), urlB()]) {
      items[u]!.add(channelsOf(u));
      railTeams[u]!.add(const [team]);
    }
    await tester.runAsync(container.read(conversationMemoryProvider).start);
    await settle(tester);
  }

  Future<void> finish(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await settle(tester);
    await tester.runAsync(() async {
      for (final (session, server) in [
        (sessionA, serverA),
        (sessionB, serverB),
      ]) {
        await closeTestSession(session);
        await server.close();
      }
    });
  }

  NavigatorState navigator(WidgetTester tester) =>
      tester.state<NavigatorState>(find.byType(Navigator).first);

  Future<void> open(
    WidgetTester tester,
    String url,
    String channel, {
    String? rootId,
    String? highlight,
    bool followed = false,
  }) async {
    unawaited(
      openConversation(
        navigator(tester),
        url: url,
        channelId: channel,
        title: channel,
        teamId: teamId,
        rootId: rootId,
        highlightPostId: highlight,
        followed: followed,
      ),
    );
    await settle(tester);
  }

  Future<void> systemBack(WidgetTester tester) async {
    await tester.binding.handlePopRoute();
    await settle(tester);
  }

  Future<void> step(WidgetTester tester, {required bool forward}) async {
    unawaited(stepHistory(container, forward: forward));
    await settle(tester);
  }

  /// The channels and threads that show, as `server channel` and
  /// `server channel root`, read from the messages on their screens.
  List<String> shown(WidgetTester tester) => [
    for (final screen in tester.widgetList(
      find.byWidgetPredicate(
        (w) => w is ChannelScreen || w is ThreadScreen,
        skipOffstage: false,
      ),
    ))
      () {
        final texts = tester.widgetList<RichText>(
          find.descendant(
            of: find.byWidget(screen),
            matching: find.byType(RichText),
            skipOffstage: false,
          ),
        );
        final first = texts
            .map((t) => _textPattern.firstMatch(t.text.toPlainText()))
            .nonNulls
            .firstOrNull;
        if (first == null) return 'nothing readable';
        final (channel, number, server) = (first[1]!, first[2]!, first[3]!);
        return screen is ThreadScreen
            ? '$server $channel $channel$number'
            : '$server $channel';
      }(),
  ];

  /// Where each message of [channel] on screen is, by its number.
  Map<int, double> onScreen(WidgetTester tester, String channel) {
    final name = channel == _xId ? 'x' : (channel == _yId ? 'y' : 'z');
    final found = <int, double>{};
    for (var i = 1; i <= 40; i++) {
      final f = find.textContaining(RegExp('^$name message $i \\('));
      if (f.evaluate().isEmpty) continue;
      final top = tester.getTopLeft(f.first).dy;
      if (top > 80 && top < 560) found[i] = top;
    }
    return found;
  }

  Future<void> scrollUp(WidgetTester tester, [double by = 500]) async {
    await tester.drag(find.byType(ChannelScreen).last, Offset(0, by));
    await settle(tester);
  }

  void expectSameSpot(Map<int, double> before, Map<int, double> after) {
    final common = before.keys.where(after.containsKey);
    expect(
      common,
      isNotEmpty,
      reason: 'the same messages show: $before vs $after',
    );
    for (final i in common) {
      expect(after[i], closeTo(before[i]!, 3), reason: 'message $i');
    }
  }

  RailTarget? place() => container.read(railSelectionProvider);

  group('history of places', () {
    testWidgets('Back and Forward walk servers, channels and a thread', (
      tester,
    ) async {
      await start(tester);
      await open(tester, urlA(), _xId);
      await scrollUp(tester);
      final atX = onScreen(tester, _xId);
      await open(tester, urlB(), _yId);
      await open(tester, urlB(), _yId, rootId: 'y5');
      expect(shown(tester), contains('B y y5'));

      await step(tester, forward: false);
      expect(shown(tester), ['B y']);
      expect(place()?.url, urlB());

      await step(tester, forward: false);
      expect(shown(tester), ['A x']);
      expect(place()?.url, urlA());
      expectSameSpot(atX, onScreen(tester, _xId));

      await step(tester, forward: true);
      expect(shown(tester), ['B y']);
      expect(place()?.url, urlB());

      await step(tester, forward: true);
      expect(shown(tester), contains('B y y5'));
      await finish(tester);
    });

    testWidgets('Back after a link returns to the message that held it', (
      tester,
    ) async {
      await start(tester);
      await open(tester, urlA(), _xId);
      await scrollUp(tester);
      final before = onScreen(tester, _xId);

      await open(tester, urlA(), _zId, highlight: 'z10');
      expect(shown(tester), ['A z']);
      expect(find.text(_text('z', 10, 'A')), findsOneWidget);

      await step(tester, forward: false);
      expect(shown(tester), ['A x']);
      expectSameSpot(before, onScreen(tester, _xId));

      unawaited(stepHistory(container, forward: true));
      final lit = await highlightedWhileSettling(
        tester,
        _text('z', 10, 'A'),
        ({until}) => settle(tester, until: until),
      );
      expect(shown(tester), ['A z']);
      expect(lit, isTrue);
      expect(find.text(_text('z', 10, 'A')), findsOneWidget);
      await finish(tester);
    });

    testWidgets('a permalink to an older message in the same channel can be '
        'left with Back', (tester) async {
      await start(tester);
      await open(tester, urlA(), _xId);
      await scrollUp(tester, 300);
      final before = onScreen(tester, _xId);

      await open(tester, urlA(), _xId, highlight: 'x3');
      expect(find.text(_text('x', 3, 'A')), findsOneWidget);
      expect(onScreen(tester, _xId).keys, isNot(containsAll(before.keys)));

      await step(tester, forward: false);
      expect(shown(tester), ['A x']);
      expectSameSpot(before, onScreen(tester, _xId));
      await finish(tester);
    });

    testWidgets('a link in a thread reply: Back reopens the thread', (
      tester,
    ) async {
      await start(tester);
      await open(tester, urlA(), _xId);
      await open(tester, urlA(), _xId, rootId: 'x5');
      await open(tester, urlA(), _zId, highlight: 'z10');
      expect(shown(tester), ['A z']);

      await step(tester, forward: false);
      expect(shown(tester), contains('A x x5'));
      await finish(tester);
    });

    testWidgets('Back at the start and Forward at the end do nothing', (
      tester,
    ) async {
      await start(tester);
      await open(tester, urlA(), _xId);
      await step(tester, forward: true);
      expect(shown(tester), ['A x']);
      await step(tester, forward: false);
      expect(shown(tester), isEmpty, reason: 'Home before the first channel');
      await step(tester, forward: false);
      expect(shown(tester), isEmpty);
      expect(place(), isNull);
      expect(tester.takeException(), isNull);
      await finish(tester);
    });

    testWidgets('going somewhere new after Back drops what was ahead', (
      tester,
    ) async {
      await start(tester);
      await open(tester, urlA(), _xId);
      await open(tester, urlB(), _yId);
      await step(tester, forward: false);
      await open(tester, urlA(), _zId);
      await step(tester, forward: true);
      expect(shown(tester), ['A z']);
      await step(tester, forward: false);
      expect(shown(tester), ['A x']);
      await finish(tester);
    });

    testWidgets('a signed-out server and a channel that was left are '
        'skipped silently', (tester) async {
      await start(tester);
      await open(tester, urlA(), _xId);
      await open(tester, urlB(), _yId);
      await open(tester, urlA(), _zId);
      servers.add([entry(urlA())]);
      items[urlA()]!.add(channelsOf(urlA(), without: {_zId}));
      await settle(tester);
      await open(tester, urlA(), _xId, highlight: 'x30');
      await step(tester, forward: false);
      expect(shown(tester), [
        'A x',
      ], reason: 'not the left channel, not the signed-out server');
      expect(tester.takeException(), isNull);
      await finish(tester);
    });

    testWidgets('opening the same place twice in a row is one entry', (
      tester,
    ) async {
      await start(tester);
      await open(tester, urlA(), _xId);
      await open(tester, urlA(), _zId);
      await open(tester, urlA(), _zId);
      await step(tester, forward: false);
      expect(shown(tester), ['A x']);
      await finish(tester);
    });

    testWidgets('a message opened from Home: Back returns to Home', (
      tester,
    ) async {
      await start(tester);
      expect(place(), isNull);
      await open(tester, urlA(), _xId, highlight: 'x12');
      expect(shown(tester), ['A x']);
      await step(tester, forward: false);
      expect(shown(tester), isEmpty);
      expect(place(), isNull);
      await step(tester, forward: true);
      expect(shown(tester), ['A x']);
      await finish(tester);
    });

    testWidgets('on a phone the system Back still pops the thread, then the '
        'conversation', (tester) async {
      await start(tester);
      await open(tester, urlA(), _xId);
      await open(tester, urlA(), _xId, rootId: 'x5');
      expect(shown(tester), contains('A x x5'));
      await tester.binding.handlePopRoute();
      await settle(tester);
      expect(shown(tester), ['A x']);
      await tester.binding.handlePopRoute();
      await settle(tester);
      expect(shown(tester), isEmpty);
      await finish(tester);
    });
  });

  group('Back after a link on a phone', () {
    testWidgets('to a message of the same channel returns to the link, then '
        'to the list', (tester) async {
      await start(tester);
      await open(tester, urlA(), _xId);
      await scrollUp(tester, 300);
      final before = onScreen(tester, _xId);

      await open(tester, urlA(), _xId, highlight: 'x3', followed: true);
      expect(onScreen(tester, _xId), contains(3));
      await systemBack(tester);
      expect(shown(tester), ['A x']);
      expectSameSpot(before, onScreen(tester, _xId));
      await systemBack(tester);
      expect(shown(tester), isEmpty);
      await finish(tester);
    });

    testWidgets('a swipe goes back to the link too', (tester) async {
      await start(tester);
      await open(tester, urlA(), _xId);
      await scrollUp(tester, 300);
      final before = onScreen(tester, _xId);
      await open(tester, urlA(), _xId, highlight: 'x3', followed: true);
      await tester.fling(
        find.byType(ChannelScreen).last,
        const Offset(500, 0),
        1500,
      );
      await settle(tester);
      expect(shown(tester), ['A x']);
      expectSameSpot(before, onScreen(tester, _xId));
      await finish(tester);
    });

    testWidgets('a message already on screen is only lit up', (tester) async {
      await start(tester);
      await open(tester, urlA(), _xId);
      final before = onScreen(tester, _xId);
      await open(
        tester,
        urlA(),
        _xId,
        highlight: 'x${before.keys.last - 1}',
        followed: true,
      );
      expect(shown(tester), ['A x']);
      await systemBack(tester);
      expect(shown(tester), isEmpty);
      await finish(tester);
    });

    testWidgets('a message on screen only under the open thread is a step of '
        'its own', (tester) async {
      await start(tester);
      await open(tester, urlA(), _xId);
      await open(tester, urlA(), _xId, rootId: 'x5');
      await open(tester, urlA(), _xId, highlight: 'x38', followed: true);
      await step(tester, forward: false);
      expect(shown(tester), contains('A x x5'));
      expect(find.byType(ThreadScreen).hitTestable(), findsOneWidget);
      await step(tester, forward: true);
      expect(find.byType(ChannelScreen).hitTestable(), findsOneWidget);
      await finish(tester);
    });

    testWidgets('retraces links that lead back to a channel further down', (
      tester,
    ) async {
      await start(tester);
      await open(tester, urlA(), _xId);
      await open(tester, urlA(), _zId, highlight: 'z10', followed: true);
      await open(tester, urlA(), _xId, highlight: 'x3', followed: true);
      expect(onScreen(tester, _xId), contains(3));
      await systemBack(tester);
      expect(onScreen(tester, _zId), contains(10));
      await systemBack(tester);
      expect(onScreen(tester, _xId), contains(40));
      await systemBack(tester);
      expect(shown(tester), isEmpty);
      await finish(tester);
    });

    testWidgets('from a thread to its channel returns to the thread', (
      tester,
    ) async {
      await start(tester);
      await open(tester, urlA(), _xId);
      await open(tester, urlA(), _xId, rootId: 'x5');
      await open(tester, urlA(), _xId, highlight: 'x3', followed: true);
      await systemBack(tester);
      expect(shown(tester), contains('A x x5'));
      await finish(tester);
    });

    testWidgets('on a wide screen returns to the link before it closes', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1000, 700);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await start(tester, panes: true);
      await open(tester, urlA(), _xId);
      await scrollUp(tester, 300);
      final before = onScreen(tester, _xId);
      await open(tester, urlA(), _zId, highlight: 'z10', followed: true);
      await systemBack(tester);
      expect(shown(tester), ['A x']);
      expectSameSpot(before, onScreen(tester, _xId));
      await systemBack(tester);
      expect(shown(tester), isEmpty);
      await finish(tester);
    });

    testWidgets('turning the phone keeps the place the link led to', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(500, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await start(tester, panes: true);
      await open(tester, urlA(), _xId);
      await open(tester, urlA(), _xId, highlight: 'x3', followed: true);
      final newest = onScreen(tester, _xId).keys.last;
      tester.view.physicalSize = const Size(1000, 500);
      await settle(tester);
      expect(onScreen(tester, _xId), isNot(contains(40)));
      expect(onScreen(tester, _xId), contains(newest - 1));
      await finish(tester);
    });
  });

  group('panes follow the place', () {
    final desktop = TargetPlatformVariant.only(TargetPlatform.linux);

    Future<void> wide(WidgetTester tester) async {
      tester.view.physicalSize = const Size(1600, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await start(tester, panes: true);
    }

    testWidgets('signing in to a new server leaves no thread of the old one', (
      tester,
    ) async {
      await wide(tester);
      await open(tester, urlA(), _xId);
      await open(tester, urlA(), _xId, rootId: 'x5');
      expect(shown(tester), hasLength(2));
      container
          .read(railSelectionProvider.notifier)
          .select(RailTarget(url: urlB()));
      await settle(tester);
      expect(shown(tester), isEmpty);
      expect(container.read(openPanesProvider).isEmpty, isTrue);
      await finish(tester);
      await tester.pump(Duration.zero);
    }, variant: desktop);

    testWidgets('signing out of the shown server closes its conversation', (
      tester,
    ) async {
      await wide(tester);
      await open(tester, urlA(), _xId);
      servers.add([entry(urlB())]);
      await settle(tester);
      expect(shown(tester), isEmpty);
      await finish(tester);
      await tester.pump(Duration.zero);
    }, variant: desktop);

    testWidgets('leaving the shown team closes its conversation', (
      tester,
    ) async {
      await wide(tester);
      await open(tester, urlA(), _xId);
      expect(shown(tester), isNotEmpty);
      railTeams[urlA()]!.add(const [
        RailTeam(
          id: _otherTeam,
          displayName: 'Other',
          unread: false,
          mentions: 0,
        ),
      ]);
      await settle(tester);
      expect(shown(tester), isEmpty);
      await finish(tester);
      await tester.pump(Duration.zero);
    }, variant: desktop);

    testWidgets('opening from a notification, link or share into another '
        'place shows only that', (tester) async {
      await wide(tester);
      await open(tester, urlA(), _xId);
      await open(tester, urlA(), _xId, rootId: 'x5');
      await open(tester, urlB(), _yId);
      expect(shown(tester), ['B y']);
      await finish(tester);
      await tester.pump(Duration.zero);
    }, variant: desktop);

    testWidgets('Home and back: nothing of another place shows, and the '
        'place gets its own conversation back', (tester) async {
      await wide(tester);
      final a = RailTarget(url: urlA(), teamId: teamId);
      await open(tester, urlA(), _xId);
      unawaited(showPlace(navigator(tester), null));
      await settle(tester);
      expect(shown(tester), isEmpty);
      unawaited(showPlace(navigator(tester), a));
      await settle(tester);
      expect(shown(tester), ['A x']);
      await finish(tester);
      await tester.pump(Duration.zero);
    }, variant: desktop);

    testWidgets('switching to a place with a remembered conversation changes '
        'nothing until it can open', (tester) async {
      await wide(tester);
      final a = RailTarget(url: urlA(), teamId: teamId);
      await open(tester, urlA(), _xId);
      await open(tester, urlB(), _yId);
      final before = place();
      unawaited(showPlace(navigator(tester), a));
      expect(place(), before);
      expect(shown(tester), ['B y']);
      await settle(tester);
      expect(place(), a);
      expect(shown(tester), ['A x']);
      await finish(tester);
      await tester.pump(Duration.zero);
    }, variant: desktop);

    testWidgets('Back after a jump from the bottom of the same channel goes '
        'to the bottom again', (tester) async {
      await wide(tester);
      await open(tester, urlA(), _xId);
      await open(tester, urlA(), _xId, highlight: 'x3', followed: true);
      expect(onScreen(tester, _xId), isNot(contains(40)));
      await step(tester, forward: false);
      expect(find.text(_text('x', 40, 'A')).hitTestable(), findsOneWidget);
      await finish(tester);
      await tester.pump(Duration.zero);
    }, variant: desktop);

    testWidgets('Back returns to where the reader got to after a jump', (
      tester,
    ) async {
      await wide(tester);
      await open(tester, urlA(), _xId, highlight: 'x3');
      await scrollUp(tester, -700);
      final before = onScreen(tester, _xId);
      expect(before, isNot(contains(3)));
      await open(tester, urlA(), _zId, followed: true);
      await step(tester, forward: false);
      expectSameSpot(before, onScreen(tester, _xId));
      await finish(tester);
      await tester.pump(Duration.zero);
    }, variant: desktop);

    testWidgets('Back after a link in the side thread to its channel moves '
        'the channel back and keeps the thread', (tester) async {
      await wide(tester);
      await open(tester, urlA(), _xId);
      await open(tester, urlA(), _xId, rootId: 'x35');
      await open(tester, urlA(), _xId, highlight: 'x3', followed: true);
      expect(shown(tester), hasLength(2));
      expect(onScreen(tester, _xId), contains(3));
      await step(tester, forward: false);
      expect(shown(tester), hasLength(2));
      expect(onScreen(tester, _xId), isNot(contains(3)));
      await step(tester, forward: false);
      expect(shown(tester), ['A x']);
      await finish(tester);
      await tester.pump(Duration.zero);
    }, variant: desktop);

    testWidgets('Back that closes the side thread leaves the channel where '
        'it was scrolled to', (tester) async {
      await wide(tester);
      await open(tester, urlA(), _xId);
      await scrollUp(tester, 200);
      await open(tester, urlA(), _xId, rootId: 'x35');
      await scrollUp(tester, 700);
      final before = onScreen(tester, _xId);
      await step(tester, forward: false);
      expect(shown(tester), ['A x']);
      expectSameSpot(before, onScreen(tester, _xId));
      await finish(tester);
      await tester.pump(Duration.zero);
    }, variant: desktop);

    testWidgets('history on a wide window: Back closes the thread and moves '
        'the rail', (tester) async {
      await wide(tester);
      await open(tester, urlA(), _xId);
      await open(tester, urlB(), _yId);
      await open(tester, urlB(), _yId, rootId: 'y5');
      expect(shown(tester), hasLength(2));
      await step(tester, forward: false);
      expect(shown(tester), ['B y']);
      await step(tester, forward: false);
      expect(shown(tester), ['A x']);
      expect(place()?.url, urlA());
      await step(tester, forward: true);
      await step(tester, forward: true);
      expect(shown(tester), hasLength(2));
      expect(shown(tester).last, 'B y y5');
      await finish(tester);
      await tester.pump(Duration.zero);
    }, variant: desktop);

    group('with a gallery open', () {
      Future<void> mouse(WidgetTester tester, int button) async {
        final mouse = TestPointer(7, PointerDeviceKind.mouse);
        await tester.sendEventToBinding(
          mouse.down(const Offset(400, 300), buttons: button),
        );
        await tester.sendEventToBinding(mouse.up());
        await settle(tester);
      }

      Future<void> openGalleryOver(WidgetTester tester) async {
        unawaited(
          navigator(tester).push(
            galleryRoute(
              url: urlA(),
              files: const [
                PostFile(
                  id: 'f1',
                  name: 'dunes.png',
                  extension: 'png',
                  mimeType: 'image/png',
                  width: 400,
                  height: 200,
                  hasPreview: true,
                ),
              ],
              initialIndex: 0,
              heroPrefix: 'test',
              author: 'someone',
              sentAt: DateTime(2026),
            ),
          ),
        );
        await settle(tester);
        expect(find.byType(GalleryScreen), findsOneWidget);
      }

      testWidgets('Back closes the gallery and keeps the channel', (
        tester,
      ) async {
        await wide(tester);
        await open(tester, urlA(), _xId);
        await open(tester, urlA(), _yId);
        await openGalleryOver(tester);

        await mouse(tester, kBackMouseButton);
        expect(find.byType(GalleryScreen), findsNothing);
        expect(shown(tester), ['A y']);

        await mouse(tester, kBackMouseButton);
        expect(shown(tester), ['A x']);
        await finish(tester);
        await tester.pump(Duration.zero);
      }, variant: desktop);

      Future<void> alt(WidgetTester tester, LogicalKeyboardKey key) async {
        await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
        await tester.sendKeyEvent(key);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
        await settle(tester);
      }

      testWidgets('Alt+Left closes the gallery, Alt+Right does nothing', (
        tester,
      ) async {
        await wide(tester);
        await open(tester, urlA(), _xId);
        await open(tester, urlA(), _yId);
        await openGalleryOver(tester);

        await alt(tester, LogicalKeyboardKey.arrowRight);
        expect(find.byType(GalleryScreen), findsOneWidget);

        await alt(tester, LogicalKeyboardKey.arrowLeft);
        expect(find.byType(GalleryScreen), findsNothing);
        expect(shown(tester), ['A y']);
        await finish(tester);
        await tester.pump(Duration.zero);
      }, variant: desktop);

      testWidgets('Forward does nothing', (tester) async {
        await wide(tester);
        await open(tester, urlA(), _xId);
        await open(tester, urlA(), _yId);
        await step(tester, forward: false);
        expect(shown(tester), ['A x']);
        await openGalleryOver(tester);

        await mouse(tester, kForwardMouseButton);
        expect(find.byType(GalleryScreen), findsOneWidget);
        expect(shown(tester), ['A x']);
        await finish(tester);
        await tester.pump(Duration.zero);
      }, variant: desktop);
    });

    group('with a popout open', () {
      Future<void> mouseBack(WidgetTester tester) async {
        final mouse = TestPointer(7, PointerDeviceKind.mouse);
        await tester.sendEventToBinding(
          mouse.down(const Offset(400, 300), buttons: kBackMouseButton),
        );
        await tester.sendEventToBinding(mouse.up());
        await settle(tester);
      }

      testWidgets('Back goes back inside it first, then closes it', (
        tester,
      ) async {
        await wide(tester);
        await open(tester, urlA(), _xId);
        unawaited(
          openPage(
            navigator(tester),
            Scaffold(
              body: Builder(
                builder: (context) => TextButton(
                  onPressed: () => openPage(
                    Navigator.of(context),
                    const Scaffold(body: Text('Second page')),
                  ),
                  child: const Text('First page'),
                ),
              ),
            ),
            popout: true,
          ),
        );
        await settle(tester);
        await tester.tap(find.text('First page'));
        await settle(tester);
        expect(find.text('Second page'), findsOneWidget);

        await mouseBack(tester);
        expect(find.text('Second page'), findsNothing);
        expect(find.text('First page'), findsOneWidget);

        await mouseBack(tester);
        expect(find.text('First page'), findsNothing);
        expect(shown(tester), ['A x']);
        await finish(tester);
        await tester.pump(Duration.zero);
      }, variant: desktop);
    });

    group('with pages that are entries', () {
      Future<void> openThreads(WidgetTester tester, String url) async {
        unawaited(
          openPlaceView(
            navigator(tester),
            PlaceView.threads,
            url: url,
            teamId: teamId,
            teamName: 'Harbour',
          ),
        );
        await settle(tester);
        expect(find.byType(TeamThreadsScreen), findsOneWidget);
      }

      testWidgets('Back from Threads lands on the channel, Forward returns', (
        tester,
      ) async {
        await wide(tester);
        await open(tester, urlA(), _xId);
        await open(tester, urlB(), _yId);
        await openThreads(tester, urlB());

        await step(tester, forward: false);
        expect(find.byType(TeamThreadsScreen), findsNothing);
        expect(shown(tester), ['B y']);
        expect(place()?.url, urlB());

        await step(tester, forward: true);
        expect(find.byType(TeamThreadsScreen), findsOneWidget);
        await finish(tester);
        await tester.pump(Duration.zero);
      }, variant: desktop);

      testWidgets('Back from a thread opened in Threads shows Threads', (
        tester,
      ) async {
        await wide(tester);
        await open(tester, urlB(), _yId);
        await openThreads(tester, urlB());
        unawaited(
          openConversation(
            navigator(tester),
            url: urlB(),
            channelId: _yId,
            title: 'y',
            teamId: teamId,
            rootId: 'y5',
            besideContent: true,
          ),
        );
        await settle(tester);
        expect(shown(tester), contains('B y y5'));

        await step(tester, forward: false);
        expect(find.byType(TeamThreadsScreen), findsOneWidget);
        expect(shown(tester), ['B y']);
        await finish(tester);
        await tester.pump(Duration.zero);
      }, variant: desktop);

      testWidgets('Back after a rail switch to a bare list returns to the '
          'channel just left', (tester) async {
        await wide(tester);
        await open(tester, urlA(), _xId);
        await open(tester, urlB(), _yId);
        unawaited(showPlace(navigator(tester), RailTarget(url: urlA())));
        await settle(tester);
        expect(shown(tester), isEmpty);

        await step(tester, forward: false);
        expect(shown(tester), ['B y']);
        await finish(tester);
        await tester.pump(Duration.zero);
      }, variant: desktop);

      testWidgets('Back after closing a channel returns to it', (tester) async {
        await wide(tester);
        await open(tester, urlA(), _xId);
        await open(tester, urlA(), _yId);
        container.read(openPanesProvider.notifier).back();
        await settle(tester);
        expect(shown(tester), isEmpty);

        await step(tester, forward: false);
        expect(shown(tester), ['A y']);
        await finish(tester);
        await tester.pump(Duration.zero);
      }, variant: desktop);

      testWidgets('Back with a page over the channel closes only the page', (
        tester,
      ) async {
        await wide(tester);
        await open(tester, urlA(), _xId);
        await open(tester, urlA(), _yId);
        unawaited(
          openPage(
            navigator(tester),
            const ContentPage(title: Text('Info'), body: Text('Info body')),
          ),
        );
        await settle(tester);
        expect(find.text('Info body'), findsOneWidget);

        await step(tester, forward: false);
        expect(find.text('Info body'), findsNothing);
        expect(shown(tester), ['A y']);

        await step(tester, forward: false);
        expect(shown(tester), ['A x']);
        await finish(tester);
        await tester.pump(Duration.zero);
      }, variant: desktop);

      testWidgets('an entry for a team that is gone is skipped', (
        tester,
      ) async {
        await wide(tester);
        await open(tester, urlB(), _yId);
        await open(tester, urlA(), _xId);
        await open(tester, urlB(), _zId);
        railTeams[urlA()]!.add(const [
          RailTeam(
            id: _otherTeam,
            displayName: 'Other',
            unread: false,
            mentions: 0,
          ),
        ]);
        await settle(tester);

        await step(tester, forward: false);
        expect(shown(tester), ['B y']);
        await finish(tester);
        await tester.pump(Duration.zero);
      }, variant: desktop);
    });
  });

  group('Back to the search', () {
    Finder result(int i) => find.textContaining(RegExp('found $i\$'));

    /// Searches for boats on one day and scrolls down the results; the
    /// answer is the result to pick and where it is.
    Future<(Finder, double)> search(WidgetTester tester) async {
      unawaited(
        openSearch(navigator(tester), SearchVisit(url: urlA(), teamId: teamId)),
      );
      await settle(tester);
      await tester.enterText(find.byType(TextField).last, 'boats');
      await tester.testTextInput.receiveAction(TextInputAction.search);
      await settle(tester);
      await tester.ensureVisible(find.text('On'));
      await tester.pump();
      await tester.tap(find.text('On'));
      await settle(tester);
      await tester.tap(find.text('OK'));
      await settle(tester, until: () => result(40).evaluate().isNotEmpty);
      expect(result(40), findsOneWidget);
      await tester.drag(result(40), const Offset(0, -900));
      await settle(tester);
      expect(result(40), findsNothing);
      for (var i = 39; i >= 1; i--) {
        final row = result(i).hitTestable();
        if (row.evaluate().isEmpty) continue;
        final top = tester.getTopLeft(row).dy;
        if (top > 300) return (row, top);
      }
      throw StateError('no result on screen');
    }

    void expectAsLeft(WidgetTester tester, (Finder, double) left) {
      expect(find.text('boats').hitTestable(), findsOneWidget);
      expect(find.textContaining(RegExp('^On .')), findsOneWidget);
      expect(left.$1, findsOneWidget);
      expect(tester.getTopLeft(left.$1).dy, left.$2);
    }

    for (final wide in [false, true]) {
      final window = wide ? 'wide' : 'narrow';

      Future<void> begin(WidgetTester tester) async {
        tester.view.physicalSize = wide
            ? const Size(1400, 900)
            : const Size(400, 800);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        await start(tester, panes: wide);
        await open(tester, urlA(), _xId);
      }

      testWidgets('it is as it was left, then the channel it was opened '
          'over, $window', (tester) async {
        await begin(tester);
        final left = await search(tester);
        final asked = searches.length;
        await tester.tap(left.$1);
        await settle(tester);
        expect(find.text('boats').hitTestable(), findsNothing);
        expect(shown(tester), contains('A y'));

        await systemBack(tester);
        expectAsLeft(tester, left);
        expect(searches, hasLength(asked));

        await systemBack(tester);
        expect(find.text('boats'), findsNothing);
        expect(shown(tester), ['A x']);
        await finish(tester);
      });

      testWidgets('Back and Forward of the mouse step through it, $window', (
        tester,
      ) async {
        await begin(tester);
        final left = await search(tester);
        await tester.tap(left.$1);
        await settle(tester);

        await step(tester, forward: false);
        expectAsLeft(tester, left);
        await step(tester, forward: false);
        expect(find.text('boats'), findsNothing);
        expect(shown(tester), ['A x']);
        await step(tester, forward: true);
        expectAsLeft(tester, left);
        await step(tester, forward: true);
        expect(find.text('boats').hitTestable(), findsNothing);
        expect(shown(tester), contains('A y'));
        await finish(tester);
      });

      testWidgets('a result in the channel it was opened over comes back to '
          'it too, $window', (tester) async {
        await begin(tester);
        await open(tester, urlA(), _yId);
        final left = await search(tester);
        await tester.tap(left.$1);
        await settle(tester);
        expect(find.text('boats').hitTestable(), findsNothing);
        await systemBack(tester);
        expectAsLeft(tester, left);
        await finish(tester);
      });

      testWidgets('a new search for the same words asks again, $window', (
        tester,
      ) async {
        await begin(tester);
        final left = await search(tester);
        await tester.tap(left.$1);
        await settle(tester);
        final asked = searches.length;
        await search(tester);
        expect(searches.length, greaterThan(asked));
        await finish(tester);
      });
    }

    testWidgets('closed again after coming back, Back goes on from the '
        'channel', (tester) async {
      tester.view.physicalSize = const Size(1400, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await start(tester, panes: true);
      await open(tester, urlA(), _zId);
      await open(tester, urlA(), _xId);
      final left = await search(tester);
      await tester.tap(left.$1);
      await settle(tester);
      await step(tester, forward: false);
      expectAsLeft(tester, left);
      await systemBack(tester);
      expect(shown(tester), ['A x']);
      await step(tester, forward: false);
      expect(shown(tester), ['A z']);
      await finish(tester);
    });
  });
}

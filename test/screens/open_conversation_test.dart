import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:matterleast/api/generated/export.dart' as api;
import 'package:matterleast/api/websocket/dialog.dart';
import 'package:matterleast/api/websocket/server_events.dart';
import 'package:matterleast/app/composer_providers.dart';
import 'package:matterleast/app/keyboard_shortcuts.dart';
import 'package:matterleast/app/live_providers.dart';
import 'package:matterleast/app/providers.dart';
import 'package:matterleast/app/restore_conversation.dart';
import 'package:matterleast/data/app_db/app_database.dart';
import 'package:matterleast/data/app_db/settings.dart';
import 'package:matterleast/data/outbox/outbox_sender.dart';
import 'package:matterleast/data/server_db/server_database.dart';
import 'package:matterleast/data/servers/server_session.dart';
import 'package:matterleast/data/store/server_store.dart' show PageKind;
import 'package:matterleast/data/sync/sync_runner.dart';
import 'package:matterleast/domain/inbox.dart';
import 'package:matterleast/domain/quick_switch.dart';
import 'package:matterleast/domain/rail.dart';
import 'package:matterleast/domain/server_features.dart';
import 'package:matterleast/domain/user_profile.dart';
import 'package:matterleast/notifications/in_app_notifications.dart';
import 'package:matterleast/notifications/notification_launch.dart';
import 'package:matterleast/notifications/notifier.dart';
import 'package:matterleast/notifications/notify_rules.dart';
import 'package:matterleast/screens/channel/channel_screen.dart';
import 'package:matterleast/screens/channel/composer.dart';
import 'package:matterleast/screens/channel/conversation_view.dart';
import 'package:matterleast/screens/channel/dialog_screen.dart';
import 'package:matterleast/screens/channel/link_opener.dart';
import 'package:matterleast/screens/home/home_providers.dart';
import 'package:matterleast/screens/open_channel.dart';
import 'package:matterleast/screens/open_page.dart';
import 'package:matterleast/screens/reopen_swipe.dart';
import 'package:matterleast/screens/root/conversation_memory.dart';
import 'package:matterleast/screens/root/gone_channels.dart';
import 'package:matterleast/screens/root/open_history.dart';
import 'package:matterleast/screens/root/open_panes.dart';
import 'package:matterleast/screens/root/pane_layout.dart';
import 'package:matterleast/screens/root/place_reconciler.dart';
import 'package:matterleast/screens/root/rail_selection.dart';
import 'package:matterleast/screens/root/rail_switch.dart';
import 'package:matterleast/screens/root/root_providers.dart';
import 'package:matterleast/screens/root/root_shortcuts.dart';
import 'package:matterleast/screens/search/search_providers.dart';
import 'package:matterleast/screens/thread/thread_screen.dart';
import 'package:matterleast/screens/threads/team_threads_screen.dart';
import 'package:matterleast/screens/you/profile_providers.dart';
import 'package:matterleast/screens/you/user_profile_sheet.dart';
import 'package:matterleast/ui/conversation_route.dart';
import 'package:matterleast/ui/slide_route.dart';

import '../support/fake_server.dart';
import '../support/memory_database.dart';
import '../support/message_look.dart';
import '../support/pump_with_server.dart';
import '../support/rail.dart';
import '../support/servers.dart';
import '../support/settle.dart';
import '../support/test_session.dart';

void main() {
  late FakeServer server;
  late ServerSession session;
  late ProviderContainer container;
  late WidgetRef widgetRef;
  late AppDatabase db;
  late ServerHarness h;

  Future<void> start(
    WidgetTester tester, {
    List<Override> Function(String url)? more,
    bool panes = false,
    bool keys = false,
    Duration watchInterval = const Duration(milliseconds: 100),
  }) async {
    db = memoryAppDatabase();
    addTearDown(db.close);
    h = await pumpWithServer(
      tester,
      settle: false,
      trackRoutes: true,
      appDatabase: db,
      watchInterval: watchInterval,
      builder: keys ? (_, child) => AppShortcuts(child: child!) : null,
      overrides: (url) => [
        railSelectionProvider.overrideWith(MemoryRailSelection.new),
        ...?more?.call(url),
        userProfileProvider(
          url,
          _pat.id,
        ).overrideWith((ref) => Stream.value(_pat)),
        profileRefreshProvider(url, _pat.id).overrideWith((ref) async {}),
      ],
      home: (_) => Consumer(
        builder: (context, ref, _) {
          widgetRef = ref;
          container = ProviderScope.containerOf(context);
          const list = Scaffold(body: ReopenSwipe(child: SizedBox.expand()));
          final layout = panes ? const PaneLayout(list: list) : list;
          return keys
              ? RootShortcuts(onSwitcher: () {}, child: layout)
              : layout;
        },
      ),
    );
    server = h.server;
    session = h.session;
    container.read(placeReconcilerProvider);
    await tester.runAsync(container.read(conversationMemoryProvider).start);
  }

  /// The server signed in and its channel list, [channelId] in it as
  /// [kind].
  List<Override> Function(String url) known({
    SwitchKind kind = SwitchKind.channel,
    Stream<List<SwitchItem>>? listed,
  }) =>
      (url) => [
        serversOverride([testServerEntry(url)]),
        if (listed != null)
          switchItemsProvider(url).overrideWith((ref) {
            ref.keepAlive();
            return listed;
          })
        else
          switchItemsOverride(url, [
            SwitchItem(
              serverUrl: url,
              kind: kind,
              id: channelId,
              title: 'Boats',
              teamId: teamId,
            ),
          ]),
      ];

  NavigatorState navigator(WidgetTester tester) =>
      tester.state<NavigatorState>(find.byType(Navigator).first);

  Future<void> open(
    WidgetTester tester, {
    String channel = channelId,
    String? rootId,
    String? highlight,
  }) async {
    unawaited(
      openConversation(
        navigator(tester),
        url: server.url.toString(),
        channelId: channel,
        title: 'Boats',
        teamId: teamId,
        rootId: rootId,
        highlightPostId: highlight,
      ),
    );
    await h.settle(tester);
  }

  Future<void> back(WidgetTester tester) async {
    navigator(tester).pop();
    await h.settle(tester);
  }

  /// A page such as a channel's info or its pinned messages.
  Future<void> page(WidgetTester tester, String title) async {
    unawaited(
      navigator(tester).push(
        SlideRoute<void>(
          builder: (_) => Scaffold(appBar: AppBar(title: Text(title))),
        ),
      ),
    );
    await h.settle(tester);
  }

  Finder conversations() => find.byWidgetPredicate(
    (w) => w is ChannelScreen || w is ThreadScreen,
    skipOffstage: false,
  );

  /// The user may post, so the composer shows.
  Future<void> mayPost(WidgetTester tester) => tester.runAsync(() async {
    await session.db.setSyncText(SyncKeys.currentUserRoles, 'system_user');
    await session.store.applyRoles([
      api.Role.fromJson({
        'id': 'rl000000000000000000000r01',
        'name': 'system_user',
        'permissions': ['create_post'],
      }),
    ]);
  });

  /// A message in [channel] that the user sees once it is open.
  Future<void> seedMessage(WidgetTester tester, String channel, String text) =>
      tester.runAsync(
        () => session.store.applyChannelPage(
          channelId: channel,
          page: api.PostList.fromJson({
            'order': ['seed-$channel'],
            'posts': {
              'seed-$channel': {
                'id': 'seed-$channel',
                'channel_id': channel,
                'user_id': 'someone',
                'create_at': DateTime.utc(
                  2026,
                  10,
                  25,
                  9,
                ).millisecondsSinceEpoch,
                'message': text,
              },
            },
          }),
          kind: PageKind.page,
        ),
      );

  /// Whether what the user types goes into the composer of the [screen].
  Future<bool> typingIn(WidgetTester tester, Type screen) async {
    if (!tester.testTextInput.isVisible) return false;
    tester.testTextInput.enterText('typed words');
    await tester.pump();
    return find
        .descendant(of: find.byType(screen), matching: find.text('typed words'))
        .evaluate()
        .isNotEmpty;
  }

  testWidgets('a message picked under a channel\'s info opens in that '
      'channel, and Back leads to where it was read, then to the list', (
    tester,
  ) async {
    await start(tester);
    await open(tester);
    await page(tester, 'Info');
    await page(tester, 'Pinned');
    await open(tester, highlight: 'old1');
    expect(find.text('Pinned'), findsNothing);
    await back(tester);
    expect(find.text('Info'), findsNothing);
    expect(conversations(), findsOneWidget);
    await back(tester);
    expect(conversations(), findsNothing);
    expect(find.byType(ReopenSwipe), findsOneWidget);
    await h.close(tester);
  });

  testWidgets('a direct message opened at a message names the other person', (
    tester,
  ) async {
    await start(tester);
    await tester.runAsync(() async {
      await session.db.setSyncText(SyncKeys.currentUserId, _me);
      await session.store.applyUsers([
        api.User.fromJson({
          'id': _pat.id,
          'username': 'pat',
          'first_name': 'Pat',
          'last_name': 'Doe',
        }),
      ]);
      await session.store.applyChannel(
        api.Channel.fromJson({
          'id': _directId,
          'type': 'D',
          'name': '${_pat.id}__$_me',
          'display_name': '',
        }),
      );
      await session.store.applyChannelMember(
        api.ChannelMember.fromJson({
          'channel_id': _directId,
          'user_id': _me,
          'roles': '',
        }),
      );
    });
    unawaited(
      openConversation(
        navigator(tester),
        url: server.url.toString(),
        channelId: _directId,
        title: '',
        highlightPostId: 'old1',
      ),
    );
    await h.settle(tester);
    expect(
      find.descendant(
        of: find.byType(ChannelScreen),
        matching: find.textContaining('pat'),
      ),
      findsWidgets,
    );
    await back(tester);
    await h.close(tester);
  });

  testWidgets('another conversation takes the place of the open one', (
    tester,
  ) async {
    await start(tester);
    await seedMessage(tester, channelId, 'boats message');
    await seedMessage(tester, _directId, 'pat message');
    await open(tester);
    expect(find.text('boats message'), findsOneWidget);
    await open(tester, rootId: 'old1');
    await page(tester, 'Profile');
    await open(tester, channel: _directId);
    expect(conversations(), findsOneWidget);
    expect(find.text('pat message'), findsOneWidget);
    expect(find.text('boats message'), findsNothing);
    await back(tester);
    expect(conversations(), findsNothing);
    await h.close(tester);
  });

  group('a message picked under a page over its open conversation', () {
    final start_ = DateTime.utc(2026, 10, 26, 8);
    Map<String, Object?> post(int i, {String rootId = ''}) => {
      'id': 'n$i',
      'channel_id': channelId,
      'root_id': rootId,
      'user_id': 'someone',
      'create_at': start_.add(Duration(minutes: i)).millisecondsSinceEpoch,
      'message': 'message $i',
    };

    Map<String, Object?> posts(
      int newest,
      int oldest, {
      String rootId = '',
    }) => {
      'order': [for (var i = newest; i >= oldest; i--) 'n$i'],
      'posts': {
        for (var i = newest; i >= oldest; i--) 'n$i': post(i, rootId: rootId),
      },
    };

    Reply answer(SeenRequest r) {
      if (r.path == '/api/v4/posts/n50') return ok(post(50));
      if (r.path == '/api/v4/posts/n1/thread') {
        return ok({
          'order': ['n1'],
          'posts': {
            'n1': post(1),
            for (var i = 2; i <= 50; i++) 'n$i': post(i, rootId: 'n1'),
          },
        });
      }
      if (r.path == '/api/v4/channels/$channelId/posts') {
        final query = r.raw.uri.queryParameters;
        if (query['before'] == 'n50') return ok(posts(49, 20));
        if (query['after'] == 'n50') return ok(posts(80, 51));
        return ok(posts(200, 141));
      }
      if (r.path == '/api/v4/users/ids') return ok(<Object?>[]);
      return emptyAnswer(r);
    }

    Finder message(int i) => find.text('message $i').hitTestable();

    Future<void> pick(WidgetTester tester, int i, {String? rootId}) async {
      unawaited(
        openPage(
          navigator(tester),
          const Scaffold(body: Text('Search results')),
        ),
      );
      await h.settle(tester);
      expect(find.text('Search results'), findsOneWidget);
      await open(tester, rootId: rootId, highlight: 'n$i');
      expect(find.text('Search results'), findsNothing);
    }

    Future<void> scrollAway(WidgetTester tester) async {
      await tester.drag(
        find.byType(ConversationView).last,
        const Offset(0, -20000),
      );
      await h.settle(tester);
    }

    for (final wide in [false, true]) {
      Future<void> openAtBottom(WidgetTester tester, {String? rootId}) async {
        tester.view.physicalSize = wide
            ? const Size(1400, 900)
            : const Size(400, 800);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        await start(tester, panes: wide);
        server.handle = answer;
        await open(tester, rootId: rootId);
      }

      final window = wide ? 'wide' : 'narrow';

      testWidgets('is shown when it is loaded but far off screen, '
          '$window', (tester) async {
        await openAtBottom(tester);
        expect(message(200), findsOneWidget);
        expect(message(150), findsNothing);
        await pick(tester, 150);
        expect(message(150), findsOneWidget);

        await scrollAway(tester);
        expect(message(150), findsNothing);
        await pick(tester, 150);
        expect(message(150), findsOneWidget);
        await h.close(tester);
      });

      testWidgets('is shown when it was sent from here or arrived live, '
          '$window', (tester) async {
        await openAtBottom(tester);
        // Such answers and events carry the sender's own id for the message.
        await tester.runAsync(() async {
          await session.store.applyLivePost(
            api.Post.fromJson(post(201)..['pending_post_id'] = 'someone:1'),
            fromSelf: false,
            mentionsMe: false,
          );
          for (var i = 202; i <= 260; i++) {
            await session.store.applyLivePost(
              api.Post.fromJson(post(i)),
              fromSelf: false,
              mentionsMe: false,
            );
          }
        });
        await h.settle(tester);
        expect(message(260), findsOneWidget);
        expect(message(201), findsNothing);
        await pick(tester, 201);
        expect(message(201), findsOneWidget);
        await h.close(tester);
      });

      for (final asked in [199, 200, 220]) {
        testWidgets(
          'is shown when more arrived under the page, message $asked, '
          '$window',
          (tester) async {
            await openAtBottom(tester);
            unawaited(
              openPage(
                navigator(tester),
                const Scaffold(body: Text('Search results')),
              ),
            );
            await h.settle(tester);
            await tester.runAsync(() async {
              for (var i = 201; i <= 260; i++) {
                await session.store.applyLivePost(
                  api.Post.fromJson(post(i)),
                  fromSelf: false,
                  mentionsMe: false,
                );
              }
            });
            await h.settle(tester);
            await open(tester, highlight: 'n$asked');
            expect(message(asked), findsOneWidget);
            await h.close(tester);
          },
        );
      }

      testWidgets('is shown when it has to be fetched, $window', (
        tester,
      ) async {
        await openAtBottom(tester);
        await pick(tester, 50);
        expect(message(50), findsOneWidget);
        await h.close(tester);
      });

      testWidgets('is shown when it is a reply in the open thread, '
          '$window', (tester) async {
        await openAtBottom(tester, rootId: 'n1');
        expect(message(10), findsNothing);
        await pick(tester, 10, rootId: 'n1');
        expect(message(10), findsOneWidget);
        await h.close(tester);
      });
    }

    testWidgets('leaves what arrived before at its full height, back at the '
        'bottom', (tester) async {
      // Low enough for the way down to be a jump instead of a scroll.
      tester.view.physicalSize = const Size(1400, 400);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await start(
        tester,
        panes: true,
        watchInterval: const Duration(milliseconds: 1),
      );
      server.handle = answer;
      await open(tester);
      await tester.runAsync(
        () => session.store.applyLivePost(
          api.Post.fromJson(post(201)),
          fromSelf: false,
          mentionsMe: false,
        ),
      );
      await h.settle(tester);
      final row = find.text('message 201');
      final top = tester.getTopLeft(row).dy;
      await pick(tester, 150);
      expect(row, findsNothing);

      await tester.tap(find.byTooltip('Jump to latest'));
      await tester.pump();
      expect(tester.getTopLeft(row).dy, top);
      await h.close(tester);
    });

    testWidgets('is shown when a thread hides its channel in a window '
        'without a thread pane', (tester) async {
      tester.view.physicalSize = const Size(1000, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await start(tester, panes: true);
      server.handle = answer;
      await open(tester);
      await open(tester, rootId: 'n1');
      expect(find.byType(ChannelScreen), findsNothing);
      await pick(tester, 150);
      expect(message(150), findsOneWidget);
      await h.close(tester);
    });
  });

  group('a conversation under a page', () {
    const view = '/api/v4/channels/members/me/view';

    Future<void> openIn(WidgetTester tester, {required bool wide}) async {
      tester.view.physicalSize = wide
          ? const Size(1400, 900)
          : const Size(400, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      // What a fetch stored counts as history for three intervals.
      await start(
        tester,
        panes: wide,
        watchInterval: const Duration(milliseconds: 5),
      );
      await seedMessage(tester, channelId, 'boats message');
      await open(tester);
    }

    Future<void> cover(WidgetTester tester) async {
      unawaited(
        openPage(navigator(tester), const Scaffold(body: Text('Settings'))),
      );
      await h.settle(tester);
    }

    Future<void> uncover(WidgetTester tester) async {
      (container.read(paneRoutesProvider).navigator ?? navigator(tester)).pop();
      await h.settle(tester);
    }

    int reads() => server.paths.where((p) => p == view).length;

    Future<void> someonePosts(WidgetTester tester) async {
      await tester.runAsync(
        () => session.connection.events.add(
          decodeEvent(
            SocketFrame.fromJson({
              'event': 'posted',
              'data': {
                'post': jsonEncode({
                  'id': 'live1',
                  'channel_id': channelId,
                  'user_id': 'someone',
                  'create_at': DateTime.utc(
                    2026,
                    10,
                    25,
                    10,
                  ).millisecondsSinceEpoch,
                  'message': 'ahoy',
                }),
              },
              'broadcast': {'channel_id': channelId},
              'seq': 1,
            }),
          ),
        ),
      );
      await h.settle(tester);
    }

    for (final wide in [false, true]) {
      final window = wide ? 'wide' : 'narrow';

      testWidgets('keeps what arrives unread until it shows again, $window', (
        tester,
      ) async {
        await openIn(tester, wide: wide);
        await cover(tester);
        final before = reads();
        await someonePosts(tester);
        expect(reads(), before);
        await uncover(tester);
        expect(find.text('ahoy'), findsOneWidget);
        expect(reads(), before + 1);
        await h.close(tester);
      });

      testWidgets('is notified about like any other, $window', (tester) async {
        await openIn(tester, wide: wide);
        NoticeRoute route() => container.read(noticeRouterProvider)(
          h.url,
          const ConversationKey(channelId),
        );
        expect(route(), NoticeRoute.none);
        await cover(tester);
        expect(route(), NoticeRoute.banner);
        await uncover(tester);
        expect(route(), NoticeRoute.none);
        await h.close(tester);
      });
    }

    for (final wide in [false, true]) {
      testWidgets('opens one dialog for a command, with a thread '
          '${wide ? 'beside' : 'over'} the channel', (tester) async {
        await openIn(tester, wide: wide);
        await open(tester, rootId: 'seed-$channelId');
        session.connection.dialogs
          ..expect('t1')
          ..offer(
            OpenDialog.fromJson({
              'trigger_id': 't1',
              'url': 'https://integration.invalid/submit',
              'dialog': {'callback_id': 'cb', 'title': 'Form'},
            }),
          );
        await h.settle(tester);
        expect(find.byType(DialogScreen, skipOffstage: false), findsOneWidget);
        navigator(tester).pop();
        await h.settle(tester);
        if (!wide) await back(tester);
        expect(find.byType(DialogScreen, skipOffstage: false), findsNothing);
        await h.close(tester);
      });

      testWidgets('tells once of a refused message, with a thread '
          '${wide ? 'beside' : 'over'} the channel', (tester) async {
        final refused = StreamController<PostRejected>.broadcast();
        addTearDown(refused.close);
        tester.view.physicalSize = wide
            ? const Size(1400, 900)
            : const Size(400, 800);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        await start(
          tester,
          panes: wide,
          more: (url) => [
            rejectedPostsProvider(url).overrideWith((ref) => refused.stream),
          ],
        );
        await seedMessage(tester, channelId, 'boats message');
        await open(tester);
        await open(tester, rootId: 'seed-$channelId');
        refused.add(
          const PostRejected(pendingPostId: 'p1', channelId: channelId),
        );
        await h.settle(tester);
        final told = find.textContaining("didn't accept");
        expect(told, findsOneWidget);
        await tester.pump(const Duration(seconds: 5));
        await h.settle(tester);
        await tester.pump(const Duration(seconds: 1));
        expect(told, findsNothing);
        await h.close(tester);
      });
    }
  });

  group('Esc on a wide window', () {
    final desktop = TargetPlatformVariant.only(TargetPlatform.linux);

    /// F6 moves the focus between the parts of the window.
    Future<void> focusIn(WidgetTester tester, Type screen) async {
      final focused = find.descendant(
        of: find.byType(screen),
        matching: find.byWidgetPredicate(
          (w) => w is Focus && (w.focusNode?.hasPrimaryFocus ?? false),
        ),
      );
      for (var i = 0; i < 6 && focused.evaluate().isEmpty; i++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.f6);
        await tester.pump();
      }
      expect(focused, findsOneWidget, reason: 'F6 reaches the $screen');
    }

    Future<void> esc(WidgetTester tester) async {
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await h.settle(tester);
    }

    testWidgets('closes the thread, never the channel, from the message list', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1400, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await start(tester, panes: true, keys: true);
      await open(tester);
      await open(tester, rootId: 'old1');
      expect(find.byType(ThreadScreen), findsOneWidget);
      await focusIn(tester, ThreadScreen);
      await esc(tester);
      expect(find.byType(ThreadScreen), findsNothing);
      expect(find.byType(ChannelScreen), findsOneWidget);
      await focusIn(tester, ChannelScreen);
      await esc(tester);
      expect(find.byType(ChannelScreen), findsOneWidget);
      await h.close(tester);
      await tester.pump(Duration.zero);
    }, variant: desktop);

    testWidgets('typing with nothing focused goes to the open thread\'s '
        'composer, not the channel\'s', (tester) async {
      tester.view.physicalSize = const Size(1400, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await start(tester, panes: true, keys: true);
      await mayPost(tester);
      await open(tester);
      await open(tester, rootId: 'old1');
      FocusManager.instance.primaryFocus?.unfocus();
      await tester.pump();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.keyH, character: 'h');
      await tester.sendKeyUpEvent(LogicalKeyboardKey.keyH);
      await tester.pump();
      expect(
        find.descendant(
          of: find.byType(ThreadScreen),
          matching: find.text('h'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byType(ChannelScreen),
          matching: find.text('h'),
        ),
        findsNothing,
      );
      closeConversations(navigator(tester));
      await h.settle(tester);
      await h.close(tester);
      await tester.pump(Duration.zero);
    }, variant: desktop);

    testWidgets('from an empty composer the first Esc leaves it, the second '
        'closes the thread', (tester) async {
      tester.view.physicalSize = const Size(1400, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await start(tester, panes: true, keys: true);
      await mayPost(tester);
      await open(tester);
      await open(tester, rootId: 'old1');
      final field = find.descendant(
        of: find.byType(ThreadScreen),
        matching: find.byType(EditableText),
      );
      await tester.tap(field);
      await tester.pump();
      expect(await typingIn(tester, ThreadScreen), isTrue);
      tester.testTextInput.enterText('');
      await tester.pump();
      await esc(tester);
      expect(await typingIn(tester, ThreadScreen), isFalse);
      expect(find.byType(ThreadScreen), findsOneWidget);
      await esc(tester);
      expect(find.byType(ThreadScreen), findsNothing);
      closeConversations(navigator(tester));
      await h.settle(tester);
      await h.close(tester);
      await tester.pump(Duration.zero);
    }, variant: desktop);
  });

  testWidgets('a thread opens over its channel; a right swipe goes back to '
      'the channel, the next to the list', (tester) async {
    await start(tester);
    await open(tester);
    await open(tester, rootId: 'old1');
    expect(find.byType(ThreadScreen), findsOneWidget);
    await tester.fling(find.byType(ThreadScreen), const Offset(300, 0), 1000);
    await h.settle(tester);
    expect(find.byType(ThreadScreen), findsNothing);
    expect(find.byType(ChannelScreen), findsOneWidget);
    await open(tester, rootId: 'old1');
    await open(tester, rootId: 'old2');
    await back(tester);
    expect(find.byType(ChannelScreen), findsOneWidget);
    expect(find.byType(ThreadScreen), findsNothing);
    await back(tester);
    expect(conversations(), findsNothing);
    await h.close(tester);
  });

  testWidgets('a channel slides in, its team is picked and it is remembered', (
    tester,
  ) async {
    await start(tester);
    final url = server.url.toString();
    final opening = openConversation(
      navigator(tester),
      url: url,
      channelId: channelId,
      title: 'Boats',
      teamId: teamId,
    );
    await h.settle(tester);
    expect(find.byType(ChannelScreen), findsOneWidget);
    expect(
      ModalRoute.of(tester.element(find.byType(ChannelScreen))),
      isA<ConversationRoute<void>>(),
    );
    expect(
      container.read(railSelectionProvider),
      RailTarget(url: url, teamId: teamId),
    );
    final last = await tester.runAsync(
      () => session.db.syncText(SyncKeys.lastChannel(teamId)),
    );
    expect(last, channelId);
    navigator(tester).pop();
    await h.settle(tester);
    await opening;
    await h.close(tester);
  });

  testWidgets('a thread slides in the same way and leaves the channel be', (
    tester,
  ) async {
    await start(tester);
    final opening = openConversation(
      navigator(tester),
      url: server.url.toString(),
      channelId: channelId,
      title: 'Boats',
      teamId: teamId,
      rootId: 'old1',
    );
    await h.settle(tester);
    expect(find.byType(ThreadScreen), findsOneWidget);
    expect(
      ModalRoute.of(tester.element(find.byType(ThreadScreen))),
      isA<ConversationRoute<void>>(),
    );
    final last = await tester.runAsync(
      () => session.db.syncText(SyncKeys.lastChannel(teamId)),
    );
    expect(last, isNull);
    navigator(tester).pop();
    await h.settle(tester);
    await opening;
    await h.close(tester);
  });

  testWidgets("Message in someone's profile opens the direct message", (
    tester,
  ) async {
    await start(tester);
    await seedMessage(tester, _directId, 'pat message');
    server.handle = (request) => request.path == '/api/v4/channels/direct'
        ? ok({
            'id': _directId,
            'type': 'D',
            'name': '${_pat.id}__$meId',
            'display_name': '',
          })
        : emptyAnswer(request);
    unawaited(
      showUserProfile(
        tester.element(find.byType(Scaffold)),
        url: server.url.toString(),
        userId: _pat.id,
      ),
    );
    await h.settle(tester);
    await tester.tap(find.text('Message'));
    await h.settle(tester);
    expect(find.byType(UserProfileSheet), findsNothing);
    expect(find.byType(ChannelScreen), findsOneWidget);
    expect(find.text('pat message'), findsOneWidget);
    navigator(tester).pop();
    await h.settle(tester);
    await h.close(tester);
  });

  testWidgets('a left swipe brings back the conversation just closed', (
    tester,
  ) async {
    await start(tester, more: known());
    unawaited(
      openConversation(
        navigator(tester),
        url: server.url.toString(),
        channelId: channelId,
        title: 'Boats',
        teamId: teamId,
        highlightPostId: 'old1',
      ),
    );
    await h.settle(tester);
    navigator(tester).pop();
    await h.settle(tester);
    expect(find.byType(ChannelScreen), findsNothing);
    await tester.drag(find.byType(ReopenSwipe), const Offset(-200, 0));
    await h.settle(tester);
    expect(find.byType(ChannelScreen), findsOneWidget);
    expect(find.text('morning'), findsOneWidget);
    expect(isHighlighted(tester, 'morning'), isFalse);
    navigator(tester).pop();
    await h.settle(tester);
    await h.close(tester);
  });

  testWidgets('a left swipe brings the conversation back where it was read, '
      'even after a new message arrived', (tester) async {
    await start(tester, more: known());
    final at = DateTime.utc(2026, 10, 25, 10);
    // The last one arrives after the reader left, later than any clock.
    Map<String, Object?> post(int i) => {
      'id': 'p$i',
      'channel_id': channelId,
      'user_id': 'someone',
      'create_at':
          (i == 120 ? DateTime.utc(2100) : at.add(Duration(minutes: i)))
              .millisecondsSinceEpoch,
      'message': 'line $i',
    };
    await tester.runAsync(
      () => session.store.applyChannelPage(
        channelId: channelId,
        page: api.PostList.fromJson({
          'order': [for (var i = 119; i >= 0; i--) 'p$i'],
          'posts': {for (var i = 0; i < 120; i++) 'p$i': post(i)},
        }),
        kind: PageKind.page,
        requested: 120,
      ),
    );
    unawaited(
      openConversation(
        navigator(tester),
        url: server.url.toString(),
        channelId: channelId,
        title: 'Boats',
        teamId: teamId,
      ),
    );
    await h.settle(tester);
    for (var i = 0; i < 4; i++) {
      await tester.drag(find.byType(Scrollable).first, const Offset(0, 400));
      await h.settle(tester);
    }
    final top = [
      for (var i = 0; i < 120; i++)
        if (find.text('line $i').evaluate().isNotEmpty &&
            tester.getTopLeft(find.text('line $i')).dy > 100)
          'line $i',
    ].first;
    final before = tester.getTopLeft(find.text(top)).dy;

    navigator(tester).pop();
    await h.settle(tester);
    await tester.runAsync(
      () => session.store.applyChannelPage(
        channelId: channelId,
        page: api.PostList.fromJson({
          'order': ['p120'],
          'posts': {'p120': post(120)},
        }),
        kind: PageKind.since,
      ),
    );
    await tester.drag(find.byType(ReopenSwipe), const Offset(-200, 0));
    await h.settle(tester);

    expect(find.text(top), findsOneWidget);
    expect(tester.getTopLeft(find.text(top)).dy, closeTo(before, 0.5));
    navigator(tester).pop();
    await h.settle(tester);
    await h.close(tester);
  });

  testWidgets('an agent citation link opens its post highlighted', (
    tester,
  ) async {
    const postId = 'harbourpost0000000000000a1';
    await start(tester, more: known());
    await tester.runAsync(
      () => session.store.applyChannelPage(
        channelId: channelId,
        page: api.PostList.fromJson({
          'order': [postId],
          'posts': {
            postId: {
              'id': postId,
              'channel_id': channelId,
              'user_id': 'someone',
              'create_at': DateTime.utc(
                2026,
                10,
                25,
                10,
              ).millisecondsSinceEpoch,
              'message': 'cited',
            },
          },
        }),
        kind: PageKind.page,
      ),
    );
    // The rail keeps the server list alive in the app.
    final servers = container.listen(serversProvider, (_, _) {});
    addTearDown(servers.close);
    await h.settle(tester);
    unawaited(
      openLinkFromMessage(
        navigator(tester),
        server.url.replace(
          path: '/_redirect/pl/$postId',
          query: 'view=citation',
        ),
      ),
    );
    expect(
      await highlightedWhileSettling(
        tester,
        'cited',
        ({until}) => h.settle(tester, until: until),
      ),
      isTrue,
    );
    navigator(tester).pop();
    await h.settle(tester);
    await h.close(tester);
  });

  testWidgets('a tapped notification opens its conversation', (tester) async {
    await start(tester, more: known());
    final opening = openNotice(
      navigator(tester),
      widgetRef,
      NoticeTarget(
        serverUrl: server.url.toString(),
        channelId: channelId,
        postId: 'old1',
        newestAt: DateTime(2026),
      ),
    );
    expect(
      await highlightedWhileSettling(
        tester,
        'morning',
        ({until}) => h.settle(tester, until: until),
      ),
      isTrue,
    );
    navigator(tester).pop();
    await h.settle(tester);
    await opening;
    await h.close(tester);
  });

  testWidgets("a left swipe doesn't bring back a channel the user left", (
    tester,
  ) async {
    await start(tester, more: known(kind: SwitchKind.joinable));
    await open(tester);
    await back(tester);
    await tester.drag(find.byType(ReopenSwipe), const Offset(-200, 0));
    await h.settle(tester);
    expect(conversations(), findsNothing);
    await h.close(tester);
  });

  testWidgets('leaving a channel closes it and its thread in the panes', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1800, 1200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await start(tester);
    await open(tester);
    await open(tester, rootId: 'old1');
    expect(container.read(openPanesProvider).isEmpty, isFalse);
    closeChannel(
      navigator(tester),
      url: server.url.toString(),
      channelId: channelId,
    );
    expect(container.read(openPanesProvider).isEmpty, isTrue);
    await h.close(tester);
  });

  testWidgets('leaving a channel closes its routes and its threads', (
    tester,
  ) async {
    await start(tester);
    await open(tester);
    await open(tester, rootId: 'old1');
    closeChannel(
      navigator(tester),
      url: server.url.toString(),
      channelId: channelId,
    );
    await h.settle(tester);
    expect(conversations(), findsNothing);
    await h.close(tester);
  });

  testWidgets('a restored channel opens like any other: team picked, '
      'remembered, and a left swipe brings it back', (tester) async {
    await start(tester, more: known());
    final url = server.url.toString();
    await tester.runAsync(() async {
      await db.writeSetting(
        Settings.lastRailTarget.key,
        '{"url":"$url","teamId":"$teamId"}',
      );
      await db.writeSetting(
        Settings.openConversations.key,
        '{"open":{"$url $teamId":{"url":"$url","channelId":"$channelId",'
        '"title":"Old","teamId":"$teamId"}}}',
      );
    });
    container
      ..listen(serversProvider, (_, _) {})
      ..listen(switchItemsProvider(url), (_, _) {});
    await tester.pump();
    final restoring = restoreConversation(
      widgetRef,
      navigator(tester),
      launchedByIntent: Future.value(false),
    );
    await h.settle(tester);
    await restoring;
    expect(find.byType(ChannelScreen), findsOneWidget);
    expect(
      container.read(railSelectionProvider),
      RailTarget(url: url, teamId: teamId),
    );
    final last = await tester.runAsync(
      () => session.db.syncText(SyncKeys.lastChannel(teamId)),
    );
    expect(last, channelId);
    navigator(tester).pop();
    await h.settle(tester);
    expect(find.byType(ChannelScreen), findsNothing);
    await tester.drag(find.byType(ReopenSwipe), const Offset(-200, 0));
    await h.settle(tester);
    expect(find.byType(ChannelScreen), findsOneWidget);
    navigator(tester).pop();
    await h.settle(tester);
    await h.close(tester);
  });

  group('each team keeps its own conversation', () {
    const shipsId = 'ch000000000000000000000c02';
    const otherTeam = 'tm000000000000000000000t02';
    late StreamController<List<SwitchItem>> listed;

    List<SwitchItem> channels(String url, {bool boats = true}) => [
      if (boats)
        SwitchItem(
          serverUrl: url,
          kind: SwitchKind.channel,
          id: channelId,
          title: 'Boats',
          teamId: teamId,
        ),
      SwitchItem(
        serverUrl: url,
        kind: SwitchKind.channel,
        id: shipsId,
        title: 'Ships',
        teamId: otherTeam,
      ),
    ];

    Future<String> begin(WidgetTester tester) async {
      listed = StreamController<List<SwitchItem>>.broadcast();
      addTearDown(listed.close);
      await start(
        tester,
        more: (url) => [
          ...known(listed: listed.stream)(url),
          railTeamsProvider(url).overrideWith(
            (ref) => Stream.value([
              for (final id in [teamId, otherTeam])
                RailTeam(id: id, displayName: id, unread: false, mentions: 0),
            ]),
          ),
        ],
      );
      final url = server.url.toString();
      container.listen(switchItemsProvider(url), (_, _) {});
      listed.add(channels(url));
      return url;
    }

    Future<void> show(WidgetTester tester, String url, String team) async {
      unawaited(
        showPlace(navigator(tester), RailTarget(url: url, teamId: team)),
      );
      await h.settle(tester);
    }

    String? shownChannel(WidgetTester tester) => tester
        .widgetList<ChannelScreen>(
          find.byType(ChannelScreen, skipOffstage: false),
        )
        .map((w) => w.channelId)
        .firstOrNull;

    Future<void> openShips(WidgetTester tester, String url) async {
      unawaited(
        openConversation(
          navigator(tester),
          url: url,
          channelId: shipsId,
          title: 'Ships',
          teamId: otherTeam,
        ),
      );
      await h.settle(tester);
    }

    Future<void> step(WidgetTester tester, {required bool forward}) async {
      unawaited(stepHistory(container, forward: forward));
      await h.settle(tester);
    }

    testWidgets('Back and Forward walk what was opened, across teams', (
      tester,
    ) async {
      final url = await begin(tester);
      await open(tester);
      await openShips(tester, url);
      expect(container.read(railSelectionProvider)?.teamId, otherTeam);
      await step(tester, forward: false);
      expect(shownChannel(tester), channelId);
      expect(container.read(railSelectionProvider)?.teamId, teamId);
      await step(tester, forward: true);
      expect(shownChannel(tester), shipsId);
      expect(container.read(railSelectionProvider)?.teamId, otherTeam);
      await step(tester, forward: false);
      await open(tester, channel: _directId);
      await step(tester, forward: true);
      expect(shownChannel(tester), _directId);
      await h.close(tester);
    });

    testWidgets('Back from a link followed into another team returns to '
        'the conversation it was in', (tester) async {
      final url = await begin(tester);
      await open(tester);
      unawaited(
        openConversation(
          navigator(tester),
          url: url,
          channelId: shipsId,
          title: 'Ships',
          teamId: otherTeam,
          followed: true,
        ),
      );
      await h.settle(tester);
      String top() => tester
          .widgetList<ChannelScreen>(find.byType(ChannelScreen))
          .last
          .channelId;
      expect(top(), shipsId);
      expect(container.read(railSelectionProvider)?.teamId, otherTeam);
      await back(tester);
      expect(top(), channelId);
      expect(container.read(railSelectionProvider)?.teamId, teamId);
      await back(tester);
      expect(conversations(), findsNothing);
      await h.close(tester);
    });

    testWidgets('Back skips a channel that is gone', (tester) async {
      final url = await begin(tester);
      await open(tester);
      await openShips(tester, url);
      listed.add(channels(url, boats: false));
      await h.settle(tester);
      await step(tester, forward: false);
      expect(shownChannel(tester), isNull, reason: 'Home, not the lost one');
      await step(tester, forward: true);
      expect(shownChannel(tester), shipsId);
      await h.close(tester);
    });

    Future<void> swipeBack(WidgetTester tester) async {
      await tester.drag(find.byType(ReopenSwipe), const Offset(-200, 0));
      await h.settle(tester);
    }

    testWidgets('switching team closes the open conversation; switching back '
        'shows the list, and a swipe opens it again', (tester) async {
      final url = await begin(tester);
      await open(tester);
      await show(tester, url, otherTeam);
      expect(conversations(), findsNothing);
      await show(tester, url, teamId);
      expect(conversations(), findsNothing);
      await swipeBack(tester);
      expect(shownChannel(tester), channelId);
      await show(tester, url, otherTeam);
      await h.close(tester);
    });

    testWidgets("a team shows what was open in it, never another team's", (
      tester,
    ) async {
      final url = await begin(tester);
      await open(tester);
      await show(tester, url, otherTeam);
      unawaited(
        openConversation(
          navigator(tester),
          url: url,
          channelId: shipsId,
          title: 'Ships',
          teamId: otherTeam,
        ),
      );
      await h.settle(tester);
      expect(shownChannel(tester), shipsId);
      await show(tester, url, teamId);
      await swipeBack(tester);
      expect(shownChannel(tester), channelId);
      await show(tester, url, otherTeam);
      await swipeBack(tester);
      expect(shownChannel(tester), shipsId);
      await h.close(tester);
    });

    testWidgets('a channel left since shows the list instead', (tester) async {
      final url = await begin(tester);
      await open(tester);
      await show(tester, url, otherTeam);
      listed.add(channels(url, boats: false));
      await h.settle(tester);
      await show(tester, url, teamId);
      expect(conversations(), findsNothing);
      await h.close(tester);
    });

    testWidgets("the swipe back brings only this team's closed "
        'conversation', (tester) async {
      final url = await begin(tester);
      await open(tester);
      await back(tester);
      await show(tester, url, otherTeam);
      await tester.drag(find.byType(ReopenSwipe), const Offset(-200, 0));
      await h.settle(tester);
      expect(conversations(), findsNothing);
      await show(tester, url, teamId);
      await tester.drag(find.byType(ReopenSwipe), const Offset(-200, 0));
      await h.settle(tester);
      expect(shownChannel(tester), channelId);
      // The harness hangs closing a reopened conversation's database.
      await show(tester, url, otherTeam);
      await h.close(tester);
    });

    testWidgets('on a wide window the panes follow the team, channel and '
        'thread', (tester) async {
      tester.view.physicalSize = const Size(1400, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final url = await begin(tester);
      await open(tester);
      await open(tester, rootId: 'old1');
      expect(container.read(openPanesProvider).thread?.rootId, 'old1');
      await show(tester, url, otherTeam);
      expect(container.read(openPanesProvider).isEmpty, isTrue);
      await show(tester, url, teamId);
      final panes = container.read(openPanesProvider);
      expect(panes.channel?.channelId, channelId);
      expect(panes.thread?.rootId, 'old1');
      await h.close(tester);
    });
  });

  testWidgets('a channel, a thread and the Threads list have headers of '
      'one height', (tester) async {
    Rect header(Type screen) => tester.getRect(
      find.descendant(of: find.byType(screen), matching: find.byType(AppBar)),
    );
    await start(tester);
    await open(tester);
    final channel = header(ChannelScreen);
    await open(tester, rootId: 'old1');
    expect(header(ThreadScreen).height, channel.height);
    await back(tester);
    unawaited(
      openPage(
        navigator(tester),
        TeamThreadsScreen(
          url: server.url.toString(),
          teamId: teamId,
          teamName: 'Harbor',
        ),
      ),
    );
    await h.settle(tester);
    expect(header(TeamThreadsScreen).height, channel.height);
    await back(tester);
    await back(tester);
    await h.close(tester);
  });

  group('the Threads list', () {
    List<Override> threadsOf(String url) => [
      teamThreadsProvider(url, teamId).overrideWith(
        (ref) => Stream.value([
          InboxItem(
            serverUrl: url,
            kind: InboxKind.thread,
            channelId: channelId,
            teamId: teamId,
            title: 'Slipway repairs',
            avatarName: 'wren',
            author: 'wren',
            preview: 'Needs two more planks',
            place: '#boats',
            time: DateTime.utc(2026, 3, 1, 9),
            count: 0,
            unread: false,
            rootId: 'old1',
          ),
        ]),
      ),
      syncStatusProvider(url)
          .overrideWith((ref) => const Stream<SyncStatus>.empty()),
      knownPresenceProvider(url).overrideWithValue(const {}),
      featuresProvider(url)
          .overrideWith((ref) => Stream.value(const ServerFeatures())),
    ];

    Future<void> openList(WidgetTester tester) async {
      unawaited(
        openPage(
          navigator(tester),
          TeamThreadsScreen(
            url: server.url.toString(),
            teamId: teamId,
            teamName: 'Harbor',
          ),
        ),
      );
      await h.settle(tester);
    }

    Future<void> pickThread(WidgetTester tester) async {
      await tester.tap(find.textContaining('Slipway repairs'));
      await h.settle(tester);
    }

    testWidgets('on a large window a picked thread opens beside the list', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1400, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await start(tester, panes: true, more: threadsOf);
      await openList(tester);
      await pickThread(tester);
      expect(find.byType(TeamThreadsScreen), findsOneWidget);
      expect(find.byType(ThreadScreen), findsOneWidget);
      expect(
        tester.getRect(find.byType(ThreadScreen)).left,
        greaterThan(tester.getRect(find.byType(TeamThreadsScreen)).left),
        reason: 'in the thread pane',
      );
      closeConversations(navigator(tester));
      await h.settle(tester);
      await h.close(tester);
      await tester.pump(Duration.zero);
    });

    testWidgets('on a phone a picked thread slides in over the list', (
      tester,
    ) async {
      await start(tester, more: threadsOf);
      await openList(tester);
      await pickThread(tester);
      expect(find.byType(ThreadScreen), findsOneWidget);
      await back(tester);
      expect(find.byType(ThreadScreen), findsNothing);
      await h.close(tester);
    });

    testWidgets("the channel in a thread's header opens that channel", (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1400, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await start(tester, panes: true);
      await open(tester);
      await open(tester, rootId: 'old1');
      expect(find.byType(ThreadScreen), findsOneWidget);
      await tester.tap(
        find.descendant(
          of: find.byType(ThreadScreen),
          matching: find.textContaining('Boats', findRichText: true),
        ),
      );
      // Frame by frame: no step may leave the panes without the channel.
      for (var i = 0; i < 3; i++) {
        await tester.pump();
        final panes = container.read(openPanesProvider);
        expect(panes.channel?.channelId, channelId);
        expect(panes.thread, isNull);
        expect(find.text('No conversation open'), findsNothing);
      }
      await h.settle(tester);
      expect(find.byType(ThreadScreen), findsNothing);
      expect(find.byType(ChannelScreen), findsOneWidget);
      closeConversations(navigator(tester));
      await h.settle(tester);
      await h.close(tester);
      await tester.pump(Duration.zero);
    });
  });

  testWidgets('on a wide window the channel and thread header strips line '
      'up', (tester) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    Rect header(Type screen) => tester.getRect(
      find.descendant(
        of: find.byType(screen, skipOffstage: false),
        matching: find.byType(AppBar, skipOffstage: false),
      ),
    );
    await start(tester, panes: true);
    await open(tester);
    await open(tester, rootId: 'old1');
    final channel = header(ChannelScreen);
    final thread = header(ThreadScreen);
    expect(thread.left, greaterThan(channel.left), reason: 'side by side');
    expect(thread.top, channel.top);
    expect(thread.height, channel.height);
    closeConversations(navigator(tester));
    await h.settle(tester);
    await h.close(tester);
    // Drift closes the pane's queries on a zero timer.
    await tester.pump(Duration.zero);
  });

  testWidgets('on a wide window the thread pane closes at the end of its '
      'header', (tester) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await start(tester, panes: true);
    await open(tester);
    await open(tester, rootId: 'old1');
    final thread = find.byType(ThreadScreen);
    final close = find.descendant(
      of: thread,
      matching: find.byTooltip('Close the thread'),
    );
    final title = find.descendant(of: thread, matching: find.text('Thread'));
    expect(
      tester.getRect(close).left,
      greaterThan(tester.getRect(title).right),
    );
    expect(
      tester.getRect(close).right,
      closeTo(tester.getRect(thread).right, 24),
      reason: 'at the pane edge',
    );
    closeConversations(navigator(tester));
    await h.settle(tester);
    await h.close(tester);
    await tester.pump(Duration.zero);
  });

  testWidgets('suggestions float above the composer; the list keeps its size', (
    tester,
  ) async {
    await start(tester);
    await tester.runAsync(() async {
      await session.db.setSyncText(SyncKeys.currentUserRoles, 'system_user');
      await session.store.applyRoles([
        api.Role.fromJson({
          'id': 'rl000000000000000000000r01',
          'name': 'system_user',
          'permissions': ['create_post'],
        }),
      ]);
    });
    unawaited(
      openConversation(
        navigator(tester),
        url: server.url.toString(),
        channelId: channelId,
        title: 'Boats',
        teamId: teamId,
      ),
    );
    await h.settle(tester);
    final list = find.byType(ConversationView);
    final field = find.byType(TextField);
    final before = tester.getRect(list);

    await tester.enterText(field, ':smil');
    await h.settle(tester);

    final suggestions = find.byType(SuggestionList);
    expect(suggestions, findsOneWidget);
    expect(tester.getRect(list), before);
    expect(
      tester.getBottomLeft(suggestions).dy,
      lessThanOrEqualTo(tester.getTopLeft(field).dy),
    );
    await tester.tap(find.textContaining(':smile:').first);
    await h.settle(tester);
    expect(suggestions, findsNothing);
    // The pick replaced the typed word.
    expect(tester.widget<TextField>(field).controller!.text, isNot(':smil'));
    navigator(tester).pop();
    await h.settle(tester);
    await h.close(tester);
  });

  testWidgets('Reply in the message menu opens the thread ready to type; '
      'tapping the message opens it with the keyboard down', (tester) async {
    await start(tester);
    await mayPost(tester);
    await open(tester);
    await tester.longPress(find.text('morning'));
    await h.settle(tester);
    await tester.tap(find.text('Reply'));
    await h.settle(tester);
    expect(find.byType(ThreadScreen), findsOneWidget);
    expect(await typingIn(tester, ThreadScreen), isTrue);
    await back(tester);
    expect(find.byType(ThreadScreen), findsNothing);
    expect(tester.testTextInput.isVisible, isFalse);
    await tester.tap(find.text('morning'));
    await h.settle(tester);
    expect(find.byType(ThreadScreen), findsOneWidget);
    expect(tester.testTextInput.isVisible, isFalse);
    await back(tester);
    await back(tester);
    await h.close(tester);
  });

  testWidgets('closing the message menu gives the keyboard back to the '
      'composer it was in', (tester) async {
    await start(tester);
    await mayPost(tester);
    await open(tester);
    await tester.showKeyboard(find.byType(TextField));
    await h.settle(tester);
    await tester.longPress(find.text('morning'));
    await h.settle(tester);
    expect(tester.testTextInput.isVisible, isFalse);
    navigator(tester).pop();
    await h.settle(tester);
    expect(await typingIn(tester, ChannelScreen), isTrue);
    await back(tester);
    await h.close(tester);
  });

  testWidgets('a notification for a thread of the open channel opens over '
      'it, and Back leads to the channel', (tester) async {
    await start(tester, more: known());
    await open(tester);
    await page(tester, 'Info');
    unawaited(
      openNotice(
        navigator(tester),
        widgetRef,
        NoticeTarget(
          serverUrl: server.url.toString(),
          channelId: channelId,
          rootId: 'old1',
          postId: 'old1',
          newestAt: DateTime(2026),
        ),
      ),
    );
    await h.settle(tester);
    expect(find.byType(ThreadScreen), findsOneWidget);
    expect(find.text('Info', skipOffstage: false), findsNothing);
    await back(tester);
    expect(find.byType(ChannelScreen), findsOneWidget);
    await back(tester);
    expect(conversations(), findsNothing);
    await h.close(tester);
  });

  testWidgets('a notification for another channel opens over the list, not '
      'over the page that was open', (tester) async {
    await start(tester, more: known());
    await page(tester, 'Settings');
    unawaited(
      openNotice(
        navigator(tester),
        widgetRef,
        NoticeTarget(
          serverUrl: server.url.toString(),
          channelId: channelId,
          postId: 'old1',
          newestAt: DateTime(2026),
        ),
      ),
    );
    await h.settle(tester);
    expect(find.byType(ChannelScreen), findsOneWidget);
    await back(tester);
    expect(conversations(), findsNothing);
    expect(find.text('Settings'), findsNothing);
    await h.close(tester);
  });

  testWidgets('a notification for a channel not stored yet opens it from '
      'the server', (tester) async {
    await start(tester, more: known());
    server.handle = (request) => switch (request.path) {
      '/api/v4/posts/new1/info' => ok({
        'channel_id': _directId,
        'channel_type': 'D',
        'channel_display_name': 'pat',
        'has_joined_channel': true,
        'team_id': '',
      }),
      '/api/v4/posts/new1' => ok({
        'id': 'new1',
        'channel_id': _directId,
        'user_id': _pat.id,
        'message': 'hello there',
        'create_at': DateTime.utc(2026, 10, 26).millisecondsSinceEpoch,
      }),
      _ => emptyAnswer(request),
    };
    unawaited(
      openNotice(
        navigator(tester),
        widgetRef,
        NoticeTarget(
          serverUrl: server.url.toString(),
          channelId: _directId,
          postId: 'new1',
          newestAt: DateTime(2026),
        ),
      ),
    );
    await h.settle(tester);
    expect(find.text('hello there'), findsOneWidget);
    await back(tester);
    await h.close(tester);
  });

  testWidgets('a message link the server takes a while to find says it is '
      'opening, then opens it', (tester) async {
    await start(tester);
    final found = Completer<void>();
    server.handle = (request) async {
      if (request.path == '/api/v4/posts/far1/info') {
        await found.future;
        return ok({
          'channel_id': channelId,
          'team_id': teamId,
          'has_joined_team': true,
          'has_joined_channel': true,
          'channel_display_name': 'Boats',
        });
      }
      final far = {
        'id': 'far1',
        'channel_id': channelId,
        'user_id': 'someone',
        'message': 'far back',
        'create_at': DateTime.utc(2026, 1, 2).millisecondsSinceEpoch,
      };
      if (request.path == '/api/v4/posts/far1') return ok(far);
      if (request.path == '/api/v4/channels/$channelId/posts') {
        return ok({
          'order': ['far1'],
          'posts': {'far1': far},
        });
      }
      return emptyAnswer(request);
    };
    unawaited(openPost(navigator(tester), server.url.toString(), 'far1'));
    await settleApp(
      tester,
      until: () => find.text('Opening the message…').evaluate().isNotEmpty,
      quietRounds: 1,
      animationRounds: 1,
    );
    expect(find.text('Opening the message…'), findsOneWidget);
    found.complete();
    expect(
      await highlightedWhileSettling(
        tester,
        'far back',
        ({until}) => h.settle(tester, until: until),
      ),
      isTrue,
    );
    expect(find.text('Opening the message…'), findsNothing);
    await back(tester);
    await h.close(tester);
  });

  testWidgets('going back to a conversation that is open completes once it '
      'closes', (tester) async {
    await start(tester);
    await open(tester);
    var closed = false;
    unawaited(
      openConversation(
        navigator(tester),
        url: server.url.toString(),
        channelId: channelId,
        title: 'Boats',
        teamId: teamId,
      ).then((_) => closed = true),
    );
    await h.settle(tester);
    expect(find.byType(ChannelScreen), findsOneWidget);
    expect(closed, isFalse);
    await back(tester);
    expect(closed, isTrue);
    await h.close(tester);
  });

  group('removed from an open channel', () {
    late StreamController<List<SwitchItem>> listed;

    Future<void> startListing(WidgetTester tester) async {
      listed = StreamController.broadcast();
      addTearDown(listed.close);
      await start(tester, more: known(listed: listed.stream));
      final gone = GoneChannels(widgetRef, navigator(tester))..start();
      addTearDown(gone.dispose);
    }

    SwitchItem boats() => SwitchItem(
      serverUrl: server.url.toString(),
      kind: SwitchKind.channel,
      id: channelId,
      title: 'Boats',
      teamId: teamId,
    );

    testWidgets('the channel, its thread and the pages over them close, and '
        'the user is told', (tester) async {
      await startListing(tester);
      await open(tester);
      await open(tester, rootId: 'old1');
      await page(tester, 'Thread info');
      listed.add([boats()]);
      await h.settle(tester);
      expect(find.text('Thread info'), findsOneWidget);
      listed.add(const []);
      await h.settle(tester);
      expect(conversations(), findsNothing);
      expect(find.text('Thread info'), findsNothing);
      expect(find.text('You were removed from Boats.'), findsOneWidget);
      await h.close(tester);
    });

    testWidgets('a conversation opened before its channel is listed stays', (
      tester,
    ) async {
      await startListing(tester);
      await open(tester);
      listed.add(const []);
      await h.settle(tester);
      expect(find.byType(ChannelScreen), findsOneWidget);
      await back(tester);
      await h.close(tester);
    });
  });
}

const _me = 'me0000000000000000000000m1';
const _directId = 'dm000000000000000000000d01';

const _pat = UserProfile(
  id: 'pt000000000000000000000p01',
  name: 'Pat Doe',
  username: 'pat',
  nickname: '',
  firstName: 'Pat',
  lastName: 'Doe',
  position: '',
  status: 'online',
  isBot: false,
  isMe: false,
);

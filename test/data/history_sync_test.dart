import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:matterleast/api/generated/export.dart' as api;
import 'package:matterleast/app/providers.dart';
import 'package:matterleast/data/actions/conversation_actions.dart';
import 'package:matterleast/data/servers/server_session.dart';
import 'package:matterleast/data/store/server_store.dart';
import 'package:matterleast/data/sync/inbox_sync.dart';
import 'package:matterleast/data/views/conversation_views.dart';
import 'package:matterleast/data/views/inbox_views.dart';
import 'package:matterleast/screens/channel/conversation_controller.dart';

import '../support/fake_server.dart';
import '../support/test_session.dart';
import '../support/wait.dart';

const channelPosts = '/api/v4/channels/$channelId/posts';
final start = DateTime.utc(2026, 11, 2, 10);
int ms(int second) =>
    start.add(Duration(seconds: second)).millisecondsSinceEpoch;

/// A message "[id]" written [second]s into the day.
Map<String, Object?> msg(
  String id,
  int second, {
  String root = '',
  int? deleted,
  int replies = 0,
}) => {
  'id': id,
  'channel_id': channelId,
  'user_id': meId,
  'root_id': root,
  'create_at': ms(second),
  'update_at': ms(deleted ?? second),
  if (deleted != null) 'delete_at': ms(deleted),
  'reply_count': replies,
  'message': deleted == null ? id : '',
};

/// Newest first, as the server orders a page.
Map<String, Object?> answer(
  List<Map<String, Object?>> posts, {
  bool? hasNext,
  String older = '',
}) => {
  'order': [for (final p in posts) p['id']],
  'posts': {for (final p in posts) p['id']! as String: p},
  'prev_post_id': older,
  'has_next': ?hasNext,
};

api.PostList list(List<Map<String, Object?>> posts) =>
    api.PostList.fromJson(answer(posts));

List<Map<String, Object?>> replies(int from, int to) => [
  for (var i = to; i >= from; i--) msg('r$i', i, root: 'root'),
];

List<Map<String, Object?>> thread(List<Map<String, Object?>> replies) => [
  msg('root', 0, replies: replies.length),
  ...replies,
];

void main() {
  late FakeServer server;
  late ServerSession session;
  late ConversationActions actions;

  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    // The controller asks the binding whether the app is in front; the
    // binding must not fake the fake server's HTTP.
    HttpOverrides.global = null;
    (server, session) = await startServerSession();
    actions = ConversationActions(session);
  });

  ServerStore store() => session.store;
  ConversationViews views() => ConversationViews(session.db);

  Future<DateTime> openedNow({String? rootId}) async =>
      (await views().openFacts(channelId, rootId: rootId)).deletedUpTo;

  /// The messages on screen, oldest first; a deleted one's placeholder is
  /// marked with a dash. Without [since] as on opening now.
  Future<List<String>> shown({String? rootId, DateTime? since}) async {
    final upTo = since ?? await openedNow(rootId: rootId);
    final window = rootId == null
        ? await views().channel(channelId, limit: 500, deletedUpTo: upTo).first
        : await views().thread(rootId, limit: 500, deletedUpTo: upTo).first;
    return [
      for (final p in window.posts.reversed) p.deleted ? '-${p.id}' : p.message,
    ];
  }

  Future<void> storeThread(List<Map<String, Object?>> posts) =>
      store().applyThreadPage(
        rootId: 'root',
        page: list(thread(posts)),
        reachesStart: true,
      );

  Future<void> storePage(List<Map<String, Object?>> posts, {int size = 60}) =>
      store().applyChannelPage(
        channelId: channelId,
        page: list(posts),
        kind: PageKind.page,
        requested: size,
      );

  Future<void> live(Map<String, Object?> post) => store().applyLivePost(
    api.Post.fromJson(post),
    fromSelf: false,
    mentionsMe: false,
  );

  void serve(Reply? Function(SeenRequest r) handle) =>
      server.handle = (r) => handle(r) ?? emptyAnswer(r);

  group('messages deleted while away', () {
    test('replies the thread no longer has leave it, the newest too, as '
        'placeholders while it is open', () async {
      await storeThread(replies(1, 4));
      serve(
        (r) => r.path.endsWith('/thread')
            ? ok(
                answer(
                  thread([replies(3, 3).single, replies(1, 1).single]),
                  hasNext: false,
                ),
              )
            : null,
      );
      final before = await openedNow(rootId: 'root');
      await actions.refreshThread('root');

      expect(await shown(rootId: 'root', since: before), [
        'r1',
        '-r2',
        'r3',
        '-r4',
      ]);
      expect(await shown(rootId: 'root'), ['r1', 'r3']);
      final root = await store().post('root');
      expect(root?.replyCount, 2, reason: "the server's count, as it came");
    });

    test('all replies of a thread', () async {
      await storeThread(replies(1, 2));
      serve(
        (r) => r.path.endsWith('/thread')
            ? ok(answer(thread([]), hasNext: false))
            : null,
      );
      await actions.refreshThread('root');
      expect(await shown(rootId: 'root'), isEmpty);
    });

    test('a reply an answer left out by mistake comes back with the next '
        'one', () async {
      await storeThread(replies(1, 1));
      await live(msg('r2', 2, root: 'root'));
      var page = thread(replies(1, 1));
      serve(
        (r) => r.path.endsWith('/thread')
            ? ok(answer(page, hasNext: false))
            : null,
      );
      await actions.refreshThread('root');
      expect(await shown(rootId: 'root'), ['r1']);
      page = thread(replies(1, 2));
      await actions.refreshThread('root');
      expect(await shown(rootId: 'root'), ['r1', 'r2']);
    });

    group('replies older than the newest page', () {
      /// A thread of 100 replies whose newest 60 are a page of their own.
      var all = replies(1, 100);
      late List<SeenRequest> updates;

      Reply? serveThread(SeenRequest r) {
        if (!r.path.endsWith('/thread')) return null;
        final query = r.raw.uri.queryParameters;
        if (query['updatesOnly'] == 'true') {
          updates.add(r);
          final since = int.parse(query['fromUpdateAt']!);
          final changed = [
            for (final p in all)
              if ((p['update_at']! as int) >= since) p,
          ];
          return ok(answer(thread(changed), hasNext: false));
        }
        final from = int.parse(query['fromCreateAt'] ?? '0');
        final left = [
          for (final p in all)
            if (p['delete_at'] == null &&
                (from == 0 || (p['create_at']! as int) < from))
              p,
        ];
        return ok(
          answer(thread(left.take(60).toList()), hasNext: left.length > 60),
        );
      }

      Future<void> openAll(String version) async {
        all = replies(1, 100);
        updates = [];
        serve(serveThread);
        await store().applyConfig('client_config', {'Version': version});
        await actions.refreshThread('root');
        await actions.olderInThread(
          'root',
          oldestId: 'r41',
          oldestAt: DateTime.fromMillisecondsSinceEpoch(ms(41), isUtc: true),
        );
        expect(await shown(rootId: 'root'), contains('r5'));
      }

      void delete(int i, {required int at}) => all = [
        for (final p in all)
          p['id'] == 'r$i' ? msg('r$i', i, root: 'root', deleted: at) : p,
      ];

      test('leave too, from 12.1 on', () async {
        await openAll('12.1.0');
        delete(5, at: 200);
        // A newer reply must not hide that the deletion was missed.
        all = [msg('r101', 300, root: 'root'), ...all];
        await live(all.first);
        await actions.refreshThread('root');

        final now = await shown(rootId: 'root');
        expect(now, isNot(contains('r5')));
        expect(now, containsAll(['r4', 'r6', 'r101']));
      });

      test('are not asked for where the server leaves them out', () async {
        await openAll('12.0.1');
        delete(5, at: 200);
        await actions.refreshThread('root');
        expect(updates, isEmpty);
      });
    });

    test('a reply that arrives while the thread is fetched stays', () async {
      await storeThread(replies(1, 2));
      server.handle = (r) async {
        if (!r.path.endsWith('/thread')) return emptyAnswer(r);
        await live(msg('r3', 3, root: 'root'));
        return ok(answer(thread(replies(1, 1)), hasNext: false));
      };
      await actions.refreshThread('root');
      expect(await shown(rootId: 'root'), ['r1', 'r3']);
    });

    test('a page of older channel messages drops the one it leaves out, and '
        'keeps unsent ones', () async {
      await storePage([msg('c3', 3), msg('c2', 2), msg('c1', 1)], size: 3);
      await storePage([msg('c6', 6), msg('c5', 5), msg('c4', 4)], size: 3);
      await store().queuePost(
        pendingPostId: 'unsent',
        channelId: channelId,
        rootId: '',
        userId: meId,
        message: 'unsent',
        createAt: start.add(const Duration(milliseconds: 2500)),
      );
      serve(
        (r) => r.path == channelPosts
            ? ok(answer([msg('c3', 3), msg('c1', 1)]))
            : null,
      );
      await actions.olderInChannel(
        channelId,
        oldestId: 'c4',
        oldestAt: start.add(const Duration(seconds: 4)),
      );
      expect(await shown(), ['c1', 'unsent', 'c3', 'c4', 'c5', 'c6']);
    });

    test('a short page with more before it says nothing about older '
        'messages', () async {
      await storePage([msg('c2', 2), msg('c1', 1)]);
      serve(
        (r) => r.path == channelPosts
            ? ok(answer([msg('c4', 4), msg('c2', 2)], older: 'c1'))
            : null,
      );
      await store().applyChannelPage(
        channelId: channelId,
        page: api.PostList.fromJson(
          answer([msg('c4', 4), msg('c2', 2)], older: 'c1'),
        ),
        kind: PageKind.page,
        newestStored: start.add(const Duration(seconds: 2)),
      );
      expect(await shown(), contains('c1'));
    });

    test('an empty channel page removes nothing', () async {
      await storePage([msg('c1', 1)]);
      await store().applyChannelPage(
        channelId: channelId,
        page: list([]),
        kind: PageKind.page,
        newestStored: start.add(const Duration(seconds: 1)),
      );
      expect(await shown(), ['c1']);
    });

    test('a first message deleted while offline takes its replies and its '
        'place under Threads with it', () async {
      await storePage([msg('root', 1, replies: 1)]);
      await storeThread(replies(2, 2));
      await store().applyThreads(teamId, [
        api.UserThread.fromJson({
          'id': 'root',
          'reply_count': 1,
          'last_reply_at': ms(2),
          'post': msg('root', 0),
        }),
      ]);
      await store().applyChannelPage(
        channelId: channelId,
        page: list([msg('root', 0, deleted: 9)]),
        kind: PageKind.since,
      );
      expect(await shown(rootId: 'root'), isEmpty);
      final threads = await InboxViews(
        session.db,
        serverUrl: '${session.url}',
      ).teamThreads(teamId).first;
      expect(threads, isEmpty);
    });
  });

  group('history with a gap', () {
    test('replies missed before a live one stay a gap that older pages '
        'fill', () async {
      var older = false;
      serve((r) {
        if (!r.path.endsWith('/thread')) return null;
        if ((r.raw.uri.queryParameters['fromPost'] ?? '').isNotEmpty) {
          older = true;
          return ok(answer(thread(replies(1, 70)), hasNext: false));
        }
        return ok(answer(thread(replies(71, 130)), hasNext: true));
      });
      await storeThread(replies(1, 3));
      await live(msg('r130', 130, root: 'root'));
      await actions.refreshThread('root');

      var list = await shown(rootId: 'root');
      expect(list.first, 'r71', reason: 'not r1 with a hole after r3');
      expect(list, hasLength(60));

      await actions.olderInThread(
        'root',
        oldestId: 'r71',
        oldestAt: start.add(const Duration(seconds: 71)),
      );
      expect(older, isTrue);
      list = await shown(rootId: 'root');
      expect(list, [for (var i = 1; i <= 130; i++) 'r$i']);
    });

    test('more channel changes than one answer holds leave a gap, also after '
        'a live message', () async {
      await storePage([msg('c2', 2), msg('c1', 1)], size: 2);
      await live(msg('c5000', 5000));
      serve((r) {
        if (r.path != channelPosts) return null;
        final since = r.raw.uri.queryParameters.containsKey('since');
        return ok(
          answer([
            for (var i = since ? 1000 : 60; i >= 1; i--)
              msg('c${4940 + i}', 4940 + i),
          ], older: 'c4940'),
        );
      });
      expect(await actions.refreshChannel(channelId), isTrue);
      final list = await shown();
      expect(list, isNot(contains('c2')));
      expect(list, contains('c5000'));
    });
  });

  group('the watermark', () {
    String? sinceAsked() => server.seen
        .where((r) => r.path == channelPosts)
        .map((r) => r.raw.uri.queryParameters['since'])
        .nonNulls
        .lastOrNull;

    final morning = DateTime.utc(2026, 10, 25, 9).millisecondsSinceEpoch;

    test('stays put when a message is opened from a link', () async {
      serve((r) {
        if (r.path == '/api/v4/posts/c50') return ok(msg('c50', 50));
        final query = r.raw.uri.queryParameters;
        if (r.path == channelPosts && query.containsKey('before')) {
          return ok(answer([msg('c49', 49)], older: 'c48'));
        }
        return null;
      });
      await actions.aroundInChannel(channelId, 'c50');
      await actions.refreshChannel(channelId);
      expect(sinceAsked(), '$morning');
    });

    test('stays put when the newest page after too many changes '
        'fails', () async {
      serve((r) {
        if (r.path != channelPosts) return null;
        if (!r.raw.uri.queryParameters.containsKey('since')) {
          return error(500, 'broken');
        }
        return ok(answer([for (var i = 1000; i >= 1; i--) msg('c$i', i)]));
      });
      await expectLater(actions.refreshChannel(channelId), throwsA(anything));
      await expectLater(actions.refreshChannel(channelId), throwsA(anything));
      expect(sinceAsked(), '$morning');
    });
  });

  test('a channel left and joined again starts over, without what was '
      'missed in between', () async {
    await storePage([msg('c2', 2), msg('c1', 1)]);
    await storeThread(replies(3, 3));
    await store().applyThreads(teamId, [
      api.UserThread.fromJson({
        'id': 'root',
        'last_reply_at': ms(3),
        'post': msg('root', 0),
      }),
    ]);
    await store().removeChannel(channelId);
    expect(await store().rangesFor('channel', channelId), isEmpty);
    expect(await store().rangesFor('thread', 'root'), isEmpty);
    expect(
      await InboxViews(
        session.db,
        serverUrl: '${session.url}',
      ).teamThreads(teamId).first,
      isEmpty,
    );
    await live(msg('c9', 9));
    expect(await shown(), isNot(contains('c1')));
  });

  test('a reconnect while the open conversation is still loading fetches '
      'again afterwards', () async {
    final first = Completer<void>();
    var asked = 0;
    server.handle = (r) async {
      if (r.path == channelPosts) {
        final n = ++asked;
        if (n == 1) await first.future;
        return ok(answer(n == 1 ? [] : [msg('between', 1)], older: 'earlier'));
      }
      if (r.path == '/api/v4/users/me') {
        return ok({'id': meId, 'username': 'river'});
      }
      if (r.path == '/api/v4/users/me/teams') {
        return ok([
          {'id': teamId, 'name': 'harbour'},
        ]);
      }
      if (r.path == '/api/v4/users/me/teams/members') {
        return ok([
          {'team_id': teamId, 'user_id': meId},
        ]);
      }
      final boats = {
        'id': channelId,
        'team_id': teamId,
        'type': 'O',
        'name': 'boats',
      };
      if (r.path == '/api/v4/users/me/teams/$teamId/channels') {
        return ok([boats]);
      }
      if (r.path == '/api/v4/users/me/teams/$teamId/channels/members') {
        return ok([
          {'channel_id': channelId, 'user_id': meId},
        ]);
      }
      return emptyAnswer(r);
    };
    final container = ProviderContainer(
      overrides: [
        serverSessionProvider('${session.url}')
            .overrideWith((ref) async => session),
      ],
    );
    addTearDown(container.dispose);
    final open = conversationProvider('${session.url}', channelId);
    container.listen(open, (_, _) {});
    await eventually(() => asked == 1);

    var caughtUp = false;
    unawaited(session.connection.caughtUp.first.then((_) => caughtUp = true));
    session.connection.refreshAll(quiet: true);
    await eventually(() => caughtUp);
    first.complete();

    await eventually(
      () =>
          container.read(open).window?.posts.any((p) => p.id == 'between') ??
          false,
      reason: 'the message sent in between never showed',
    );
  });

  group('followed threads', () {
    Map<String, Object?> followed(String id, int lastReply) => {
      'id': id,
      'reply_count': 1,
      'last_reply_at': ms(lastReply),
      'post': msg(id, 0),
    };

    Future<void> follow(List<Map<String, Object?>> threads) =>
        store().applyThreads(teamId, [
          for (final t in threads) api.UserThread.fromJson(t),
        ]);

    Future<List<String>> listed() async => [
      for (final t in await InboxViews(
        session.db,
        serverUrl: '${session.url}',
      ).teamThreads(teamId).first)
        t.rootId!,
    ]..sort();

    void threads(List<Object?> page, {required int total}) => serve(
      (r) =>
          r.path.endsWith('/threads') &&
              r.raw.uri.queryParameters['unread'] != 'true'
          ? ok({'threads': page, 'total': total})
          : null,
    );

    test('one unfollowed elsewhere leaves the list', () async {
      await follow([followed('a', 10), followed('b', 20)]);
      threads([followed('a', 10)], total: 1);
      await session.connection.inbox.refreshTeamThreads(teamId);
      expect(await listed(), ['a']);
    });

    test('the last one too', () async {
      await follow([followed('a', 10)]);
      threads([], total: 0);
      await session.connection.inbox.refreshTeamThreads(teamId);
      expect(await listed(), isEmpty);
    });

    test('older ones beyond the first page stay', () async {
      await follow([
        followed('old', 5),
        followed('gone', 30),
        followed('a', 20),
      ]);
      final page = [
        for (var i = 0; i < InboxSync.pageSize - 1; i++)
          followed('b${10 + i}', 40 + i),
        followed('a', 20),
      ];
      threads(page, total: 90);
      await session.connection.inbox.refreshTeamThreads(teamId);
      expect(await listed(), [
        'a',
        for (final t in page.take(page.length - 1)) t['id'],
        'old',
      ]);
    });

    test('one whose entry in the list could not be read stays', () async {
      await follow([followed('a', 10), followed('odd', 20), followed('b', 30)]);
      threads([followed('b', 30), 'unreadable', followed('a', 10)], total: 3);
      await session.connection.inbox.refreshTeamThreads(teamId);
      expect(await listed(), ['a', 'b', 'odd']);
    });

    test('one without replies, which the list never names, stays', () async {
      await follow([followed('a', 10)]);
      await store().applyThreadFollow(
        'quiet',
        following: true,
        channelId: channelId,
      );
      await store().applyThreads(teamId, [
        api.UserThread.fromJson({'id': 'silent', 'post': msg('silent', 0)}),
      ]);
      threads([followed('a', 10)], total: 1);
      await session.connection.inbox.refreshTeamThreads(teamId);
      expect(await listed(), ['a', 'silent']);
    });

    test('one followed while the list is fetched stays', () async {
      await follow([followed('a', 10)]);
      server.handle = (r) async {
        if (!r.path.endsWith('/threads') ||
            r.raw.uri.queryParameters['unread'] == 'true') {
          return emptyAnswer(r);
        }
        await follow([followed('new', 5)]);
        return ok({
          'threads': [followed('a', 10)],
          'total': 1,
        });
      };
      await session.connection.inbox.refreshTeamThreads(teamId);
      expect(await listed(), ['a', 'new']);
    });
  });
}

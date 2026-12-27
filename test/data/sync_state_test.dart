import 'dart:async';
import 'dart:convert';

import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:flutter_test/flutter_test.dart';
import 'package:matterleast/api/generated/export.dart' as api;
import 'package:matterleast/api/websocket/server_events.dart';
import 'package:matterleast/data/actions/conversation_actions.dart';
import 'package:matterleast/data/server_db/server_config.dart';
import 'package:matterleast/data/server_db/server_database.dart';
import 'package:matterleast/data/servers/server_session.dart';
import 'package:matterleast/data/store/server_store.dart';
import 'package:matterleast/data/views/root_views.dart';

import '../support/fake_server.dart';
import '../support/test_session.dart';
import '../support/wait.dart';

/// After any interruption the app ends up in the server's state, and an
/// answer overtaken by events or by the user's reading never undoes them.
void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  late FakeServer server;
  late ServerSession session;

  setUp(() async {
    (server, session) = await startServerSession();
    server.handle = emptyAnswer;
    // The rail counts a team from its channels once they were listed.
    await session.db.setSyncInt(SyncKeys.channelsSince(teamId), 1);
  });

  int ms(int minute) =>
      DateTime.utc(2026, 10, 25, 9, minute).millisecondsSinceEpoch;
  DateTime at(int minute) =>
      DateTime.fromMillisecondsSinceEpoch(ms(minute), isUtc: true);

  Map<String, Object?> post(
    String id,
    int minute, {
    String? rootId,
    String channel = channelId,
    String userId = 'someone',
  }) => {
    'id': id,
    'channel_id': channel,
    'user_id': userId,
    'root_id': ?rootId,
    'create_at': ms(minute),
    'update_at': ms(minute),
    'message': 'text',
  };

  api.Post asPost(Map<String, Object?> json) => api.Post.fromJson(json);

  Map<String, Object?> channelJson({int total = 1, int lastPost = 0}) => {
    'id': channelId,
    'team_id': teamId,
    'type': 'O',
    'name': 'boats',
    'display_name': 'Boats',
    'total_msg_count': total,
    'total_msg_count_root': total,
    'last_post_at': ms(lastPost),
    'last_root_post_at': ms(lastPost),
  };

  Map<String, Object?> memberJson({
    int read = 1,
    int mentions = 0,
    int viewed = 0,
  }) => {
    'channel_id': channelId,
    'user_id': meId,
    'msg_count': read,
    'msg_count_root': read,
    'mention_count': mentions,
    'mention_count_root': mentions,
    'last_viewed_at': ms(viewed),
  };

  /// The entry data of the seeded team, with one channel.
  Reply? entry(
    SeenRequest r, {
    Map<String, Object?>? channel,
    Map<String, Object?>? member,
  }) => switch (r.path) {
    '/api/v4/users/me' => ok({'id': meId, 'username': 'river'}),
    '/api/v4/users/me/teams' => ok([
      {'id': teamId, 'name': 'harbour', 'display_name': 'Harbour'},
    ]),
    '/api/v4/users/me/teams/members' => ok([
      {'team_id': teamId, 'user_id': meId},
    ]),
    '/api/v4/users/me/teams/$teamId/channels' => ok([channel ?? channelJson()]),
    '/api/v4/users/me/teams/$teamId/channels/members' => ok([
      member ?? memberJson(),
    ]),
    '/api/v4/users/me/teams/$teamId/channels/categories' => ok({
      'categories': <Object?>[],
      'order': <Object?>[],
    }),
    '/api/v4/users/me/teams/$teamId/threads' => ok({'threads': <Object?>[]}),
    '/api/v4/channels/$channelId' => ok(channel ?? channelJson()),
    '/api/v4/channels/$channelId/members/me' => ok(member ?? memberJson()),
    _ => emptyAnswer(r),
  };

  Future<({bool unread, int mentions})> badge() async {
    final team = (await RootViews(session.db).railTeams().first).single;
    return (unread: team.unread, mentions: team.mentions);
  }

  Future<MyChannelRow> mine() => (session.db.select(
    session.db.myChannels,
  )..where((m) => m.channelId.equals(channelId))).getSingle();

  int requests(String path) => server.paths.where((p) => p == path).length;

  ServerEvent event(
    String name,
    Map<String, Object?> data, {
    String? channel,
  }) => decodeEvent(
    SocketFrame.fromJson({
      'event': name,
      'data': data,
      'broadcast': {'channel_id': channel ?? '', 'user_id': meId},
      'seq': 1,
    }),
  );

  ServerEvent posted(Map<String, Object?> p) => event('posted', {
    'post': jsonEncode(p),
  }, channel: p['channel_id']! as String);

  Future<void> connect() async {
    server.acceptSockets = true;
    session.connection.foreground();
    await eventually(() => session.connection.live.value);
  }

  void hello() => server.sendToSockets({
    'event': 'hello',
    'data': {'connection_id': 'c1'},
    'broadcast': <String, Object?>{},
    'seq': 0,
  });

  group('catching up', () {
    test('a catch-up that failed is repeated until it succeeds, and open '
        'conversations catch up although it failed', () async {
      var failing = true;
      server.handle = (r) => r.path == '/api/v4/users/me' && failing
          ? error(500, 'down')
          : entry(r, channel: channelJson(total: 3, lastPost: 20));
      var caughtUp = 0;
      var entered = 0;
      final subs = [
        session.connection.caughtUp.listen((_) => caughtUp++),
        session.connection.entered.listen((_) => entered++),
      ];
      addTearDown(() => Future.wait([for (final s in subs) s.cancel()]));
      await connect();
      hello();
      await eventually(() => requests('/api/v4/users/me') >= 2);
      await eventually(() => caughtUp > 0);
      expect((await badge()).unread, isFalse);
      expect(entered, 0, reason: 'nothing to take as history yet');
      failing = false;
      await eventually(() async => (await badge()).unread);
      await eventually(() => entered > 0);
    });

    test('a catch-up after lost events does not settle for a run whose '
        'answers were already on their way', () async {
      final held = Completer<void>();
      var asked = 0;
      server.handle = (r) async {
        if (r.path == '/api/v4/users/me/teams/$teamId/channels') {
          if (++asked == 1) {
            await held.future;
            return entry(r);
          }
          return entry(r, channel: channelJson(total: 3, lastPost: 20));
        }
        return entry(r);
      };
      await connect();
      session.connection.refreshAll();
      await eventually(() => asked == 1);
      hello();
      await afterWork();
      held.complete();
      await eventually(() async => (await badge()).unread);
    });

    test('coming back within the grace period checks the socket at '
        'once', () async {
      await connect();
      await afterWork();
      final pings = <Object?>[];
      server.onAction = pings.add;
      session.connection.background();
      session.connection.foreground();
      await eventually(() => pings.contains('ping'));
    });
  });

  group('threads', () {
    setUp(() async {
      await session.store.applyConfig(ConfigKeys.clientConfig, {
        'CollapsedThreads': 'always_on',
      });
    });

    Map<String, Object?> thread(String id, {int unread = 1}) => {
      'id': id,
      'reply_count': 1,
      'unread_replies': unread,
      'unread_mentions': unread,
      'last_reply_at': ms(5),
      'last_viewed_at': ms(unread > 0 ? 1 : 6),
      'post': post(id, 1),
    };

    Future<void> store(String id, {int unread = 1}) =>
        session.store.applyThreads(teamId, [
          api.UserThread.fromJson(thread(id, unread: unread)),
        ]);

    /// Fetches the unread threads, holding the answer while [then] happens.
    Future<void> overtaken(
      List<Map<String, Object?>> answer,
      Future<void> Function() then,
    ) async {
      final held = Completer<void>();
      server.handle = (r) async {
        if (r.path != '/api/v4/users/me/teams/$teamId/threads' ||
            r.raw.uri.queryParameters['unread'] != 'true') {
          return r.path == '/api/v4/users/me/teams/$teamId/threads'
              ? ok({'threads': <Object?>[]})
              : emptyAnswer(r);
        }
        await held.future;
        return ok({'threads': answer});
      };
      final refresh = session.connection.inbox.refreshTeamThreads(teamId);
      await eventually(
        () => requests('/api/v4/users/me/teams/$teamId/threads') > 0,
      );
      await then();
      held.complete();
      await refresh;
    }

    test('a thread read while its unread answer was out stays read', () async {
      await store('old1');
      await overtaken([thread('old1')], () async {
        await session.store.applyThreadRead(
          teamId: teamId,
          threadId: 'old1',
          lastViewedAt: at(6),
        );
      });
      expect((await badge()).mentions, 0);
    });

    test('a thread that became unread while the answer was out stays '
        'unread', () async {
      await store('old1', unread: 0);
      await overtaken(const [], () => store('old1'));
      expect((await badge()).mentions, 1);
    });

    test('a full answer of unread threads leaves the others alone', () async {
      await store('old1');
      await overtaken([
        for (var i = 0; i < 200; i++) thread('t$i', unread: 0),
      ], () async {});
      expect((await badge()).mentions, 1);
    });
  });

  group('channel counts', () {
    Future<void> overtakenTeam(
      Future<void> Function() then, {
      Map<String, Object?>? channel,
      Map<String, Object?>? member,
    }) async {
      final held = Completer<void>();
      server.handle = (r) async {
        if (r.path == '/api/v4/users/me/teams/$teamId/channels') {
          await held.future;
        }
        return entry(r, channel: channel, member: member);
      };
      final refresh = session.connection.entry.refreshTeam(teamId);
      await eventually(
        () => requests('/api/v4/users/me/teams/$teamId/channels/members') > 0,
      );
      await then();
      held.complete();
      await refresh;
    }

    test('a mention that arrived while the channels were fetched is '
        'kept', () async {
      await overtakenTeam(
        () => session.store.applyLivePost(
          asPost(post('m1', 10)),
          fromSelf: false,
          mentionsMe: true,
        ),
      );
      expect(await badge(), (unread: true, mentions: 1));
    });

    test('a mention the answer already contains is not counted '
        'twice', () async {
      await overtakenTeam(
        () => session.store.applyLivePost(
          asPost(post('m1', 10)),
          fromSelf: false,
          mentionsMe: true,
        ),
        channel: channelJson(total: 2, lastPost: 10),
        member: memberJson(mentions: 1),
      );
      expect(await badge(), (unread: true, mentions: 1));
      expect((await mine()).mentionCount, 1);
    });

    test('a count that was too high heals with the next answer', () async {
      await session.store.applyChannels(
        channels: [api.Channel.fromJson(channelJson(total: 5))],
        members: const [],
      );
      expect((await badge()).unread, isTrue);
      server.handle = (r) =>
          entry(r, channel: channelJson(total: 3), member: memberJson(read: 3));
      await session.connection.entry.refreshTeam(teamId);
      expect((await badge()).unread, isFalse);
    });

    test('marking unread while the channels were fetched wins', () async {
      await overtakenTeam(
        () => session.store.applyMarkedUnread(
          api.ChannelMember.fromJson(memberJson(read: 0, mentions: 1)),
        ),
      );
      expect((await mine()).mentionCount, 1);
    });

    test('a message a search stored before its event still counts, once, '
        'and joins the loaded history', () async {
      final mention = asPost(post('m1', 10));
      await session.store.applyPostList(
        PostListNames.mentions,
        api.PostList(order: const ['m1'], posts: {'m1': mention}),
        fetchedAt: at(11),
      );
      for (var i = 0; i < 2; i++) {
        await session.store.applyLivePost(
          mention,
          fromSelf: false,
          mentionsMe: true,
        );
      }
      expect((await mine()).mentionCount, 1);
      expect(await badge(), (unread: true, mentions: 1));
      final ranges = await session.store.rangesFor('channel', channelId);
      expect(ranges.last.latest, at(10));
    });

    test('a channel viewed elsewhere keeps a newer message unread and does '
        'not move the read time back', () async {
      for (final (id, minute) in [('m1', 10), ('m2', 20)]) {
        await session.store.applyLivePost(
          asPost(post(id, minute)),
          fromSelf: false,
          mentionsMe: true,
        );
      }
      await session.store.applyChannelsViewed({channelId: at(10)});
      expect(await badge(), (unread: true, mentions: 1));
      await session.store.applyChannelsViewed({channelId: at(20)});
      expect(await badge(), (unread: false, mentions: 0));
      await session.store.applyChannelsViewed({channelId: at(10)});
      expect((await mine()).lastViewedAt, at(20));
    });
  });

  group('reading without the server', () {
    const view = '/api/v4/channels/members/me/view';

    setUp(
      () => session.store.applyChannelMember(
        api.ChannelMember.fromJson(memberJson()),
      ),
    );

    /// A server that answers again: the member is read once a view arrived.
    Reply? back(
      SeenRequest r, {
      Map<String, Object?>? channel,
      Map<String, Object?>? member,
    }) => entry(
      r,
      channel: channel ?? channelJson(total: 2, lastPost: 10),
      member:
          member ??
          (server.seen.where((s) => s.path == view).length > 1
              ? memberJson(read: 2, viewed: 10)
              : memberJson()),
    );

    /// Receives a message, reads it while the server fails, then refreshes
    /// with the server answering [channel] and [member].
    Future<void> readOffline({
      Map<String, Object?>? channel,
      Map<String, Object?>? member,
    }) async {
      await session.store.applyLivePost(
        asPost(post('m1', 10)),
        fromSelf: false,
        mentionsMe: true,
      );
      server.handle = (_) => error(500, 'down');
      await session.channels.view(channelId);
      await eventually(() => requests(view) == 1);
      await eventually(() => !session.runner.isBusy);
      server.handle = (r) => back(r, channel: channel, member: member);
      await session.connection.entry.run();
    }

    test('is reported once the server answers, and the refresh does not '
        'undo it', () async {
      await readOffline();
      expect(requests(view), 2);
      expect(await badge(), (unread: false, mentions: 0));
    });

    test('is not reported for a channel that had nothing to show', () async {
      await session.db.delete(session.db.postRanges).go();
      await readOffline();
      expect(requests(view), 1);
      expect((await badge()).unread, isTrue);
    });

    test('is dropped when the server has something newer', () async {
      await readOffline(
        channel: channelJson(total: 3, lastPost: 30),
        member: memberJson(mentions: 1),
      );
      expect(requests(view), 1);
      expect(await badge(), (unread: true, mentions: 1));
    });

    test('is dropped for something newer even after an unsent message '
        'from a device whose clock is ahead', () async {
      await session.store.queuePost(
        pendingPostId: 'mine',
        channelId: channelId,
        rootId: '',
        userId: meId,
        message: 'text',
        createAt: at(50),
      );
      await readOffline(
        channel: channelJson(total: 3, lastPost: 30),
        member: memberJson(mentions: 1),
      );
      expect(requests(view), 1);
      expect(await badge(), (unread: true, mentions: 1));
    });

    test('gives way to marking unread elsewhere', () async {
      await session.store.applyChannelMember(
        api.ChannelMember.fromJson(memberJson(viewed: 5)),
      );
      await readOffline(member: memberJson(read: 0, mentions: 2, viewed: 1));
      expect(requests(view), 1);
      expect(await badge(), (unread: true, mentions: 2));
    });

    test('survives a restart', () async {
      await session.store.applyLivePost(
        asPost(post('m1', 10)),
        fromSelf: false,
        mentionsMe: true,
      );
      server.handle = (_) => error(500, 'down');
      await session.channels.view(channelId);
      await eventually(() => requests(view) == 1);
      await eventually(() => !session.runner.isBusy);
      server.handle = back;
      final restarted = await testSession(server, db: session.db);
      addTearDown(() async {
        await restarted.connection.close();
        restarted.runner.close();
      });
      await restarted.connection.entry.run();
      expect(requests(view), 2);
      expect(await badge(), (unread: false, mentions: 0));
    });

    test('a thread read is reported later too', () async {
      await session.store.applyConfig(ConfigKeys.clientConfig, {
        'CollapsedThreads': 'always_on',
      });
      final thread = {
        'id': 'old1',
        'reply_count': 1,
        'unread_replies': 1,
        'unread_mentions': 1,
        'last_reply_at': ms(5),
        'last_viewed_at': ms(1),
        'post': post('old1', 1),
      };
      await session.store.applyThreads(teamId, [
        api.UserThread.fromJson(thread),
      ]);
      server.handle = (_) => error(500, 'down');
      await expectLater(
        ConversationActions(session).markThreadRead(teamId, 'old1'),
        throwsA(anything),
      );
      final read = {
        ...thread,
        'unread_replies': 0,
        'unread_mentions': 0,
        'last_viewed_at': ms(6),
      };
      server.handle = (r) => switch (r.path) {
        '/api/v4/users/me/teams/$teamId/threads/old1' => ok(thread),
        // Only the unread ones are asked for: none once it is read.
        '/api/v4/users/me/teams/$teamId/threads' => ok({
          'threads': [
            if (!server.seen.any(
              (s) => s.method == 'PUT' && s.path.contains('/threads/old1/'),
            ))
              thread
            else
              read,
          ],
        }),
        '/api/v4/config/client' => ok({'CollapsedThreads': 'always_on'}),
        _ => entry(r),
      };
      await session.connection.entry.run();
      await eventually(() => !session.runner.isBusy);
      expect(
        server.seen.where(
          (r) => r.method == 'PUT' && r.path.contains('/threads/old1/read/'),
        ),
        hasLength(2),
      );
      expect((await badge()).mentions, 0);
    });
  });

  group('events', () {
    const other = 'ch000000000000000000000c09';
    final otherJson = {
      'id': other,
      'team_id': teamId,
      'type': 'O',
      'name': 'quay',
      'display_name': 'Quay',
      'total_msg_count': 2,
      'last_post_at': 0,
    };

    Reply? otherChannel(SeenRequest r) => switch (r.path) {
      '/api/v4/channels/$other' => ok(otherJson),
      '/api/v4/channels/$other/members/me' => ok({
        'channel_id': other,
        'user_id': meId,
        'msg_count': 0,
      }),
      _ => emptyAnswer(r),
    };

    test('a slow channel fetch does not hold up later events, fetches once, '
        'and keeps every post', () async {
      final held = Completer<void>();
      server.handle = (r) async {
        if (r.path == '/api/v4/channels/$other') await held.future;
        return otherChannel(r);
      };
      final applied = <ServerEvent>[];
      final sub = session.connection.applied.listen(applied.add);
      addTearDown(sub.cancel);
      session.connection.receive(posted(post('q1', 10, channel: other)));
      session.connection.receive(posted(post('q2', 11, channel: other)));
      session.connection.receive(posted(post('m1', 12)));
      await eventually(() async => await session.store.post('m1') != null);
      expect(applied, hasLength(1));
      held.complete();
      await eventually(() => applied.length == 3);
      expect(await session.store.post('q1'), isNotNull);
      expect(await session.store.post('q2'), isNotNull);
      expect(requests('/api/v4/channels/$other'), 1);
    });

    test('a channel that could not be fetched is fetched by a later '
        'catch-up, and its post is not announced before', () async {
      var failing = true;
      server.handle = (r) {
        if (failing && r.path.contains('channels')) return error(500, 'down');
        if (r.path.startsWith('/api/v4/channels/$other')) {
          return otherChannel(r);
        }
        if (r.path == '/api/v4/users/me/teams/$teamId/channels') {
          return ok([channelJson(), otherJson]);
        }
        if (r.path == '/api/v4/users/me/teams/$teamId/channels/members') {
          return ok([
            memberJson(),
            {'channel_id': other, 'user_id': meId},
          ]);
        }
        return entry(r);
      };
      final applied = <ServerEvent>[];
      final sub = session.connection.applied.listen(applied.add);
      addTearDown(sub.cancel);
      await connect();
      session.connection.receive(posted(post('q1', 10, channel: other)));
      await eventually(() => requests('/api/v4/channels/$other') == 1);
      await afterWork();
      expect(applied, isEmpty);
      failing = false;
      await eventually(
        () async => (await session.db.select(session.db.channels).get()).any(
          (c) => c.id == other,
        ),
      );
    });

    test('a message deleted while its page was on the way stays '
        'gone', () async {
      final held = Completer<void>();
      server.handle = (r) async {
        if (r.path != '/api/v4/channels/$channelId/posts') {
          return emptyAnswer(r);
        }
        await held.future;
        return ok({
          'order': ['m1'],
          'posts': {'m1': post('m1', 10)},
        });
      };
      final refresh = ConversationActions(session).refreshChannel(channelId);
      await eventually(() => requests('/api/v4/channels/$channelId/posts') > 0);
      await session.connection.events.add(
        event('post_deleted', {
          'post': jsonEncode({...post('m1', 10), 'delete_at': ms(11)}),
        }, channel: channelId),
      );
      held.complete();
      await refresh;
      expect(await session.store.post('m1'), isNull);
    });
  });
}

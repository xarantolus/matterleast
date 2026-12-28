import 'dart:math' as math;

import 'package:drift/drift.dart';
import 'package:matterleast/api/api_error.dart';
import 'package:matterleast/api/generated/export.dart' as api;
import 'package:matterleast/data/server_db/server_database.dart';
import 'package:matterleast/data/servers/server_session.dart';
import 'package:matterleast/data/store/server_store.dart';
import 'package:matterleast/data/sync/read_reports.dart';
import 'package:matterleast/data/sync/sync_runner.dart';
import 'package:matterleast/domain/conversation_open.dart';
import 'package:matterleast/domain/post_attributes.dart';

/// Fetches the history of an open channel or thread through the sync
/// runner and stores it; the screen follows from the database. Each fetch
/// is coalesced by its key and dropped when [owner] leaves.
class ConversationActions {
  ConversationActions(this.session);

  final ServerSession session;

  static const pageSize = 60;
  static const aroundSize = 30;

  ServerDatabase get _db => session.db;
  ServerStore get _store => session.store;
  api.MattermostClient get _client => session.api.client;

  /// With [afterRunning], a job of [key] that already runs is not joined,
  /// as its answer may be old; this one runs after it.
  Future<void> _run(
    String key,
    Object? owner,
    Future<void> Function() run, {
    bool afterRunning = false,
  }) => session.runner.enqueue(
    SyncJob(
      key: key,
      priority: SyncPriority.p0,
      owner: owner,
      run: run,
      rerun: afterRunning,
    ),
  );

  Future<T> _call<T>(Future<T> Function() request) => session.api.call(request);

  /// The group whose values the server adds to posts; null when it has none.
  Future<String?> _attributes() async =>
      (await _db.features()).postAttributes ? postAttributeGroup : null;

  /// Brings the channel up to date: changes since the last fetch, or the
  /// newest page when nothing is stored. Returns true when more changed
  /// than one answer holds, so the newest page went into a range of its
  /// own and the stored history ends at a gap.
  Future<bool> refreshChannel(
    String channelId, {
    Object? owner,
    bool afterRunning = false,
  }) async {
    var capped = false;
    Future<void> refresh() async {
      final ranges = await _store.rangesFor('channel', channelId);
      final plan = refreshPlan(
        hasRange: ranges.isNotEmpty,
        postsFetchedAt: await _postsFetchedAt(channelId),
      );
      final crt = await _db.collapsedThreads();
      final group = await _attributes();
      switch (plan) {
        case FetchNewestPage():
          await _newestPage(channelId, crt);
        case FetchSince(:final since):
          final page = await _call(
            () => _client.posts.getPostsForChannel(
              propertyGroup: group,
              channelId: channelId,
              since: since.millisecondsSinceEpoch,
              page: null,
              perPage: null,
              collapsedThreads: crt,
              collapsedThreadsExtended: crt,
            ),
          );
          final outcome = await _store.applyChannelPage(
            channelId: channelId,
            page: page,
            kind: PageKind.since,
          );
          if (outcome.capped) {
            capped = true;
            await _newestPage(channelId, crt);
          }
      }
      await _missingUsers(channelId: channelId);
    }

    await _run(
      'channel-refresh:$channelId',
      owner,
      refresh,
      afterRunning: afterRunning,
    );
    return capped;
  }

  Future<void> _newestPage(String channelId, bool crt) async {
    final group = await _attributes();
    final newestStored = await _store.newestServerPostAt(channelId: channelId);
    final page = await _call(
      () => _client.posts.getPostsForChannel(
        propertyGroup: group,
        channelId: channelId,
        perPage: pageSize,
        collapsedThreads: crt,
        collapsedThreadsExtended: crt,
      ),
    );
    await _store.applyChannelPage(
      channelId: channelId,
      page: page,
      kind: PageKind.page,
      newestStored: newestStored,
      requested: pageSize,
    );
  }

  /// The page before [oldest] (the oldest message shown).
  Future<void> olderInChannel(
    String channelId, {
    required String oldestId,
    required DateTime oldestAt,
    Object? owner,
  }) => _run('channel-older:$channelId', owner, () async {
    final crt = await _db.collapsedThreads();
    final group = await _attributes();
    final page = await _call(
      () => _client.posts.getPostsForChannel(
        propertyGroup: group,
        channelId: channelId,
        before: oldestId,
        perPage: pageSize,
        collapsedThreads: crt,
        collapsedThreadsExtended: crt,
      ),
    );
    await _store.applyChannelPage(
      channelId: channelId,
      page: page,
      kind: PageKind.before,
      anchor: oldestAt,
      requested: pageSize,
    );
    await _missingUsers(channelId: channelId);
  });

  /// The page after [newestId], towards the newest messages.
  Future<void> newerInChannel(
    String channelId, {
    required String newestId,
    required DateTime newestAt,
    Object? owner,
  }) => _run('channel-newer:$channelId', owner, () async {
    final crt = await _db.collapsedThreads();
    final group = await _attributes();
    final page = await _call(
      () => _client.posts.getPostsForChannel(
        propertyGroup: group,
        channelId: channelId,
        after: newestId,
        perPage: pageSize,
        collapsedThreads: crt,
        collapsedThreadsExtended: crt,
      ),
    );
    await _store.applyChannelPage(
      channelId: channelId,
      page: page,
      kind: PageKind.after,
      anchor: newestAt,
      requested: pageSize,
    );
    await _missingUsers(channelId: channelId);
  });

  /// The messages around [postId], stored as a range of their own when
  /// they are not next to stored history. Returns the message's time.
  Future<DateTime?> aroundInChannel(
    String channelId,
    String postId, {
    Object? owner,
  }) async {
    DateTime? at;
    await _run('channel-around:$postId', owner, () async {
      final crt = await _db.collapsedThreads();
      final group = await _attributes();
      final post = await _call(() => _client.posts.getPost(postId: postId));
      at = post.createAt;
      final pages = await Future.wait([
        for (final (before, after) in [(postId, null), (null, postId)])
          _call(
            () => _client.posts.getPostsForChannel(
              propertyGroup: group,
              channelId: channelId,
              before: before,
              after: after,
              perPage: aroundSize,
              collapsedThreads: crt,
              collapsedThreadsExtended: crt,
            ),
          ),
      ]);
      await _store.applyChannelPage(
        channelId: channelId,
        page: api.PostList(
          order: [...pages[1].order, postId, ...pages[0].order],
          posts: {...?pages[0].posts, ...?pages[1].posts, postId: post},
        ),
        kind: PageKind.around,
      );
      await _missingUsers(channelId: channelId);
    });
    return at;
  }

  Future<void> channelStats(String channelId, {Object? owner}) =>
      session.connection.entry.channelStats(channelId, owner: owner);

  /// The newest replies of a thread, with its first message.
  Future<void> refreshThread(
    String rootId, {
    Object? owner,
    bool afterRunning = false,
  }) => _run(
    'thread-refresh:$rootId',
    owner,
    afterRunning: afterRunning,
    () async {
      final crt = await _db.collapsedThreads();
      final group = await _attributes();
      final newestStored = await _store.newestServerPostAt(rootId: rootId);
      final api.PostList page;
      try {
        page = await _call(
          () => _client.posts.getPostThread(
            propertyGroup: group,
            postId: rootId,
            perPage: pageSize,
            direction: 'up',
            collapsedThreads: crt,
            collapsedThreadsExtended: crt,
          ),
        );
      } on ServerError catch (e) {
        if (!e.isNotFound) rethrow;
        // Deleted while no event could tell us, replies and all.
        final root = await _store.post(rootId);
        if (root == null) rethrow;
        await _store.applyDelete(rootId, at: root.updateAt ?? root.createAt);
        return;
      }
      await _store.applyThreadPage(
        rootId: rootId,
        page: page,
        reachesStart: !(page.hasNext ?? false),
        newestStored: newestStored,
      );
      await _threadUpdates(rootId, page);
      await _missingUsers(rootId: rootId);
    },
  );

  /// Edits and deletions of stored replies older than [newest], the page
  /// just fetched, made while no event could tell us.
  Future<void> _threadUpdates(String rootId, api.PostList newest) async {
    // Older servers leave the deleted ones out.
    if (!(await _db.features()).atLeast(12, 1)) return;
    final key = SyncKeys.threadUpdatesSince(rootId);
    final since = await _db.syncInt(key);
    var upTo = _lastUpdate(newest, since ?? 0);
    if (since != null &&
        (newest.hasNext ?? false) &&
        await _store.hasRepliesBefore(rootId, newest)) {
      final crt = await _db.collapsedThreads();
      final group = await _attributes();
      var from = since;
      for (;;) {
        final page = await _call(
          () => _client.posts.getPostThread(
            propertyGroup: group,
            postId: rootId,
            perPage: pageSize,
            fromUpdateAt: from,
            updatesOnly: true,
            direction: 'down',
            collapsedThreads: crt,
            collapsedThreadsExtended: crt,
          ),
        );
        await _store.applyThreadUpdates(page);
        final last = _lastUpdate(page, from);
        if (last > upTo) upTo = last;
        // The time itself is asked for again, so none sharing it is missed.
        if (!(page.hasNext ?? false) || last <= from) break;
        from = last;
      }
    }
    await _db.setSyncInt(key, upTo);
  }

  static int _lastUpdate(api.PostList page, int atLeast) =>
      (page.posts ?? const {}).values
          .map((p) => p.updateAt?.millisecondsSinceEpoch ?? 0)
          .fold(atLeast, math.max);

  Future<void> olderInThread(
    String rootId, {
    required String oldestId,
    required DateTime oldestAt,
    Object? owner,
  }) => _run('thread-older:$rootId', owner, () async {
    final crt = await _db.collapsedThreads();
    final group = await _attributes();
    final page = await _call(
      () => _client.posts.getPostThread(
        propertyGroup: group,
        postId: rootId,
        perPage: pageSize,
        fromPost: oldestId,
        fromCreateAt: oldestAt.millisecondsSinceEpoch,
        direction: 'up',
        collapsedThreads: crt,
        collapsedThreadsExtended: crt,
      ),
    );
    await _store.applyThreadPage(
      rootId: rootId,
      page: page,
      kind: PageKind.before,
      anchor: oldestAt,
      reachesStart: !(page.hasNext ?? false),
    );
    await _missingUsers(rootId: rootId);
  });

  /// Marks the thread read up to its newest reply, here and on the server.
  Future<void> markThreadRead(String teamId, String rootId) async {
    final newest = await _db.newestPostAt(rootId: rootId);
    if (newest == null) return;
    // The server counts a mention at exactly the viewed time as unread.
    final now = newest.add(const Duration(milliseconds: 1));
    await _store.markThreadReadHere(teamId, rootId, now);
    await session.runner.enqueue(
      SyncJob(
        key: 'thread-read:$rootId',
        priority: SyncPriority.p0,
        visible: false,
        rerun: true,
        run: () => ReadReports(
          server: session.api,
          store: _store,
        ).readThread(teamId, rootId, now.millisecondsSinceEpoch),
      ),
    );
  }

  /// Marks every thread of [teamId] read once the server agreed, as the
  /// Threads list's "Mark all as read" in the official app does.
  Future<void> markAllThreadsRead(String teamId) async {
    // Not in the generated client: no body and an OK answer.
    await _call(
      () => session.api.dio.put<Object?>(
        '/api/v4/users/me/teams/$teamId/threads/read',
      ),
    );
    await _store.applyAllThreadsRead(teamId);
  }

  Future<DateTime?> _postsFetchedAt(String channelId) async =>
      (await (_db.select(
            _db.myChannels,
          )..where((m) => m.channelId.equals(channelId))).getSingleOrNull())
          ?.postsFetchedAt;

  /// Authors of stored messages in the conversation that aren't stored yet.
  Future<void> _missingUsers({String? channelId, String? rootId}) async {
    final known = _db.selectOnly(_db.users)..addColumns([_db.users.id]);
    final authors = _db.selectOnly(_db.posts, distinct: true)
      ..addColumns([_db.posts.userId])
      ..where(
        (channelId != null
                ? _db.posts.channelId.equals(channelId)
                : _db.posts.rootId.equals(rootId!) |
                      _db.posts.id.equals(rootId)) &
            _db.posts.userId.isNotInQuery(known) &
            _db.posts.userId.equals('').not(),
      );
    await session.users.ensure([
      for (final row in await authors.get()) ?row.read(_db.posts.userId),
    ]);
  }
}

import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:drift/drift.dart';
import 'package:matterleast/api/generated/export.dart' as api;
import 'package:matterleast/data/server_db/server_config.dart';
import 'package:matterleast/data/server_db/server_database.dart';
import 'package:matterleast/data/store/mappers.dart';
import 'package:matterleast/domain/autocomplete.dart';
import 'package:matterleast/domain/burn_on_read.dart';
import 'package:matterleast/domain/inbox.dart';
import 'package:matterleast/domain/notify_props.dart';
import 'package:matterleast/domain/outbox.dart';
import 'package:matterleast/domain/post_ranges.dart';
import 'package:matterleast/domain/preference_keys.dart';
import 'package:matterleast/domain/read_report.dart';
import 'package:matterleast/domain/server_features.dart';
import 'package:matterleast/domain/system_message.dart';
import 'package:matterleast/log.dart';

/// How a page of posts was fetched, which decides how it joins the cached
/// history (see [PostRange]).
enum PageKind {
  /// Newest page of a channel or thread (`page=0`).
  page,

  /// Older than an anchor post (`before=`).
  before,

  /// Newer than an anchor post (`after=`).
  after,

  /// Everything changed since a watermark (`since=`), on the newest range.
  since,

  /// The window around a permalinked post.
  around,
}

/// Outcome of applying a page: whether a `since` answer hit the server's
/// cap, in which case the newest range was not extended and the caller
/// fetches a fresh first page.
class PageOutcome {
  const PageOutcome({required this.stored, required this.capped});

  final int stored;
  final bool capped;
}

const sinceCap = 1000;

/// The most unread threads one answer holds; a full one may not list all.
const unreadThreadsPage = 200;

/// A post that arrived live, as far as counting it goes.
typedef _LivePost = ({
  int generation,
  DateTime at,
  bool root,
  bool counts,
  bool mention,
  bool urgent,
});

/// A channel ([channelId]) or a thread ([rootId]) read; a thread mark
/// with an empty [rootId] means all threads, a channel mark with an empty
/// [rootId] a channel that is gone, with all its threads.
typedef ReadMark = ({String? channelId, String? rootId});

abstract final class PostListNames {
  static const mentions = 'mentions';
  static const saved = 'saved';

  /// A channel's pinned messages.
  static String pinned(String channelId) => 'pinned:$channelId';
}

/// The only write path into a server database. Each method is one
/// transaction, so a watcher wakes once per logical change.
class ServerStore {
  ServerStore(this.db, {DateTime Function()? clock})
    : _clock = clock ?? (() => DateTime.now().toUtc());

  final ServerDatabase db;
  final DateTime Function() _clock;

  /// Orders what happens here against requests in flight, without a clock:
  /// each local change takes the next number and a request remembers the
  /// number it started at, so what happened while it was out is applied over
  /// its answer. One isolate writes a server's database: the background check
  /// skips its work while the app is visible, so no other writer races these
  /// numbers.
  var _generation = 0;

  /// Channels stored, read or removed.
  final _changedAt = <String, int>{};

  /// Channels stored from a server answer.
  final _answeredAt = <String, int>{};
  final _threadChangedAt = <String, int>{};

  /// Live posts by channel and id: what an older answer lacks, and what a
  /// replayed event must not count again.
  final _livePosts = <String, Map<String, _LivePost>>{};
  static const _livePostsKept = 200;

  /// The newest post the server's counts of a channel's messages and of the
  /// user's mentions are known to include.
  final _messagesCounted = <String, DateTime>{};
  final _mentionsCounted = <String, DateTime>{};

  /// Posts deleted before they were ever stored.
  final _deletedUnseen = <String>{};

  /// The number to give [applyTeamChannels] as the start of a request.
  int get generation => _generation;

  void _changed(String channelId) => _changedAt[channelId] = ++_generation;

  bool _changedSince(String channelId, int started) =>
      (_changedAt[channelId] ?? 0) > started;

  static void _raise(Map<String, DateTime> marks, String id, DateTime? at) {
    if (at == null) return;
    if (marks[id]?.isAfter(at) != true) marks[id] = at;
  }

  /// The live posts since [started] that an answer whose newest post is at
  /// [newest] can't contain.
  List<_LivePost> _missingFrom(
    String channelId,
    int started,
    DateTime? newest,
  ) => [
    for (final p in (_livePosts[channelId] ?? const {}).values)
      if (p.generation > started && (newest == null || p.at.isAfter(newest))) p,
  ];

  static MyChannelsCompanion _withMentions(
    MyChannelsCompanion answer,
    List<_LivePost> missing,
  ) {
    final mentions = missing.where((p) => p.mention);
    if (mentions.isEmpty) return answer;
    Value<int> plus(Value<int> value, int more) =>
        value.present ? Value(value.value + more) : value;
    return answer.copyWith(
      mentionCount: plus(answer.mentionCount, mentions.length),
      mentionCountRoot: plus(
        answer.mentionCountRoot,
        mentions.where((p) => p.root).length,
      ),
      urgentMentionCount: plus(
        answer.urgentMentionCount,
        mentions.where((p) => p.urgent).length,
      ),
    );
  }

  Future<Map<String, ReadReport>> _reads(String prefix) async => {
    for (final row in await (db.select(
      db.syncState,
    )..where((s) => s.key.like('$prefix%'))).get())
      if (row.valueText case final text?)
        row.key.substring(prefix.length): ReadReport.fromJson(
          jsonDecode(text) as Map<String, Object?>,
        ),
  };

  Future<Map<String, ReadReport>> channelReads() =>
      _reads(SyncKeys.channelRead);

  Future<Map<String, ReadReport>> threadReads() => _reads(SyncKeys.threadRead);

  Future<ReadReport?> _storedRead(String key) async {
    final text = await db.syncText(key);
    return text == null
        ? null
        : ReadReport.fromJson(jsonDecode(text) as Map<String, Object?>);
  }

  /// Forgets a read, unless more was read than [upTo] meanwhile.
  Future<void> _dropRead(String key, {int? upTo}) => db.transaction(() async {
    final report = await _storedRead(key);
    if (report == null || (upTo != null && report.upTo > upTo)) return;
    await (db.delete(db.syncState)..where((s) => s.key.equals(key))).go();
  });

  Future<void> dropChannelRead(String channelId, {int? upTo}) =>
      _dropRead('${SyncKeys.channelRead}$channelId', upTo: upTo);

  Future<void> dropThreadRead(String rootId, {int? upTo}) =>
      _dropRead('${SyncKeys.threadRead}$rootId', upTo: upTo);

  /// [markViewed] for a read by the user, remembered until the server has it.
  Future<void> markReadHere(String channelId) => db.transaction(() async {
    final mine = await (db.select(
      db.myChannels,
    )..where((m) => m.channelId.equals(channelId))).getSingleOrNull();
    // The end of the loaded history: a channel that showed nothing has
    // nothing to report as read. An unsent post stretches it to the device's
    // clock, so never past the server's newest message.
    final shown = newestRange(await rangesFor('channel', channelId))?.latest;
    final newest = await db.newestPostAt(channelId: channelId);
    final upTo = shown == null || newest == null
        ? null
        : math.min(shown.millisecondsSinceEpoch, newest.millisecondsSinceEpoch);
    await markViewed(channelId);
    if (mine == null || upTo == null) return;
    final key = '${SyncKeys.channelRead}$channelId';
    final report = ReadReport(
      upTo: upTo,
      viewedBefore:
          (await _storedRead(key))?.viewedBefore ??
          mine.lastViewedAt?.millisecondsSinceEpoch ??
          0,
    );
    await db.setSyncText(key, jsonEncode(report.toJson()));
  });

  /// A thread read by the user up to [upTo], remembered until the server has
  /// it.
  Future<void> markThreadReadHere(
    String teamId,
    String rootId,
    DateTime upTo,
  ) => db.transaction(() async {
    final thread = await (db.select(
      db.threads,
    )..where((t) => t.rootId.equals(rootId))).getSingleOrNull();
    final key = '${SyncKeys.threadRead}$rootId';
    final report = ReadReport(
      upTo: upTo.millisecondsSinceEpoch,
      viewedBefore:
          (await _storedRead(key))?.viewedBefore ??
          thread?.lastViewedAt?.millisecondsSinceEpoch ??
          0,
      teamId: teamId,
    );
    await applyThreadRead(teamId: teamId, threadId: rootId, lastViewedAt: upTo);
    await db.setSyncText(key, jsonEncode(report.toJson()));
  });

  /// A deletion of a post not stored here: an answer already on its way must
  /// not store it as alive.
  Future<void> noteDeleted(String postId) => db.transaction(() async {
    if (await post(postId) == null) _deletedUnseen.add(postId);
  });

  final _read = StreamController<ReadMark>.broadcast(sync: true);

  /// Conversations marked read here or elsewhere, so their notifications
  /// go away.
  Stream<ReadMark> get read => _read.stream;

  void close() => unawaited(_read.close());

  void _markRead(ReadMark mark) {
    if (!_read.isClosed) _read.add(mark);
  }

  /// The signed-in user. Their account notification settings are kept in
  /// one place: [notifyProps] when the server's whole map is at hand,
  /// otherwise the keys the typed user carries over the ones stored.
  Future<void> applyMe(api.User me, {Map<String, String>? notifyProps}) =>
      db.transaction(() async {
        await db.into(db.users).insertOnConflictUpdate(userCompanion(me));
        await db.setSyncText(SyncKeys.currentUserId, me.id);
        if (me.roles case final roles?) {
          await db.setSyncText(SyncKeys.currentUserRoles, roles);
        }
        if (me.authService case final service?) {
          await db.setSyncText(SyncKeys.currentUserAuthService, service);
        }
        final props =
            notifyProps ??
            {
              ...NotifyProps.fromJsonText(
                await db.syncText(SyncKeys.accountNotifyProps),
              ).raw,
              ...NotifyProps.fromJson(me.notifyProps?.toJson()).raw,
            };
        await db.setSyncText(SyncKeys.accountNotifyProps, jsonEncode(props));
        if (me.username case final username? when username.isNotEmpty) {
          await db.setSyncText(
            SyncKeys.mentionTerms,
            mentionTerms(
              username: username,
              firstName: me.firstName ?? '',
              mentionKeys: props['mention_keys'],
              firstNameKey: props['first_name'],
            ),
          );
        }
      });

  /// The signed-in user's system roles, space-separated.
  Future<void> applyMyRoles(String roles) =>
      db.setSyncText(SyncKeys.currentUserRoles, roles);

  /// A user's props, such as their custom status changed here.
  Future<void> applyUserProps(String userId, Map<String, Object?>? props) =>
      (db.update(db.users)..where((u) => u.id.equals(userId))).write(
        UsersCompanion(props: Value(props)),
      );

  Future<void> applyUsers(Iterable<api.User> users) => db.batch((b) {
    b.insertAllOnConflictUpdate(db.users, [
      for (final u in users)
        if (u.id != null) userCompanion(u),
    ]);
  });

  Future<void> applyConfig(String key, Map<String, Object?> json) => db
      .into(db.config)
      .insertOnConflictUpdate(
        ConfigCompanion.insert(
          key: key,
          json: jsonEncode(json),
          fetchedAt: DateTime.now().toUtc(),
        ),
      );

  Future<void> applyPlugins(List<api.PluginManifestWebapp> plugins) =>
      applyConfig(ConfigKeys.plugins, StoredPlugins.encode(plugins));

  /// The server answered [feature]'s endpoint as unavailable: it stays off
  /// until the server is opened again.
  Future<void> turnOff(OptionalFeature feature) => db.transaction(() async {
    final row = await (db.select(
      db.config,
    )..where((c) => c.key.equals(ConfigKeys.turnedOff))).getSingleOrNull();
    final current = TurnedOff.of(row?.json);
    if (current.contains(feature)) return;
    Log.info('features', '${feature.name} is unavailable on this server');
    await applyConfig(
      ConfigKeys.turnedOff,
      TurnedOff(features: {...current, feature}).toJson(),
    );
  });

  /// Features turned off last session get another chance.
  Future<void> clearTurnedOff() => (db.delete(
    db.config,
  )..where((c) => c.key.equals(ConfigKeys.turnedOff))).go();

  Future<void> applyTeams(
    Iterable<api.Team> teams,
    Iterable<api.TeamMember> members,
  ) => db.batch((b) {
    b.insertAllOnConflictUpdate(db.teams, [
      for (final t in teams)
        if (t.id != null) teamCompanion(t),
    ]);
    b.insertAllOnConflictUpdate(db.myTeams, [
      for (final m in members)
        if (m.teamId != null) myTeamCompanion(m),
    ]);
  });

  /// Channels and memberships of one team (or the server's DMs when
  /// [categories] is null). Local-only columns such as the posts watermark
  /// and the collapse state survive because absent values are not written.
  /// Without [startedAt], the generation the request started at, the answer
  /// may be older than the stored counts, which then only go up.
  Future<void> applyChannels({
    required Iterable<api.Channel> channels,
    required Iterable<api.ChannelMember> members,
    api.OrderedSidebarCategories? categories,
    int? startedAt,
  }) => db.transaction(() async {
    final stored = {
      for (final row in await (db.select(
        db.channels,
      )..where((c) => c.id.isIn([for (final c in channels) ?c.id]))).get())
        row.id: row,
    };
    final incoming = {for (final c in channels) ?c.id: c};
    // Read here after the request began: the answer's read state is older.
    final readHere = {
      for (final id in incoming.keys)
        if (startedAt != null &&
            stored.containsKey(id) &&
            _changedSince(id, startedAt))
          id,
    };
    final overtaken = {
      for (final id in incoming.keys)
        if (startedAt == null || (_answeredAt[id] ?? 0) > startedAt) id,
    };
    final missing = {
      if (startedAt != null)
        for (final MapEntry(key: id, value: c) in incoming.entries)
          id: _missingFrom(id, startedAt, c.lastPostAt),
    };
    final rows = [
      for (final MapEntry(key: id, value: c) in incoming.entries)
        _channelRow(
          c,
          stored[id],
          overtaken: overtaken.contains(id),
          missing: missing[id] ?? const [],
        ),
    ];
    final reads = await channelReads();
    final crt = reads.isNotEmpty && await db.collapsedThreads();
    final memberRows = <MyChannelsCompanion>[];
    for (final m in members) {
      final id = m.channelId;
      if (id == null) continue;
      var keep = readHere.contains(id);
      final channel = incoming[id];
      if (!keep && channel != null) {
        if (reads[id] case final report?) {
          final newest = crt ? channel.lastRootPostAt : channel.lastPostAt;
          keep = channelReadStands(
            report,
            newestPostAt: newest?.millisecondsSinceEpoch ?? 0,
            lastViewedAt: m.lastViewedAt?.millisecondsSinceEpoch ?? 0,
          );
          if (!keep) await dropChannelRead(id);
        }
      }
      if (keep) {
        memberRows.add(myChannelKeepingReadState(myChannelCompanion(m)));
      } else {
        memberRows.add(
          _withMentions(myChannelCompanion(m), missing[id] ?? const []),
        );
        _raise(_mentionsCounted, id, channel?.lastPostAt);
      }
    }
    for (final MapEntry(key: id, value: c) in incoming.entries) {
      _changed(id);
      _answeredAt[id] = _generation;
      _raise(_messagesCounted, id, c.lastPostAt);
    }
    await db.batch((b) {
      b.insertAllOnConflictUpdate(db.channels, rows);
      b.insertAllOnConflictUpdate(db.myChannels, memberRows);
    });
    if (categories != null) await _applyCategories(categories);
  });

  /// The server's counts, plus the live posts its answer lacks. An answer
  /// overtaken by a newer one only raises them.
  ChannelsCompanion _channelRow(
    api.Channel channel,
    ChannelRow? stored, {
    required bool overtaken,
    required List<_LivePost> missing,
  }) {
    final row = channelKeepingNewer(
      channelCompanion(channel),
      stored,
      counts: overtaken,
    );
    final counted = missing.where((p) => p.counts);
    if (overtaken || counted.isEmpty) return row;
    return row.copyWith(
      totalMsgCount: row.totalMsgCount.present
          ? Value(row.totalMsgCount.value + counted.length)
          : row.totalMsgCount,
      totalMsgCountRoot: row.totalMsgCountRoot.present
          ? Value(
              row.totalMsgCountRoot.value + counted.where((p) => p.root).length,
            )
          : row.totalMsgCountRoot,
    );
  }

  Future<void> _applyCategories(api.OrderedSidebarCategories ordered) async {
    final order = ordered.order;
    final teamIds = ordered.categories.map((c) => c.teamId).nonNulls.toSet();
    final ids = ordered.categories.map((c) => c.id).nonNulls.toList();
    await db.batch((b) {
      b.insertAllOnConflictUpdate(db.categories, [
        for (final c in ordered.categories)
          if (c.id != null) categoryCompanion(c, order.indexOf(c.id!)),
      ]);
    });
    for (final teamId in teamIds) {
      await (db.delete(
        db.categories,
      )..where((c) => c.teamId.equals(teamId) & c.id.isNotIn(ids))).go();
    }
    await (db.delete(
      db.categoryChannels,
    )..where((cc) => cc.categoryId.isIn(ids))).go();
    await db.batch((b) {
      b.insertAll(db.categoryChannels, [
        for (final c in ordered.categories)
          if (c.id != null)
            for (final (i, channelId) in c.channelIds.indexed)
              CategoryChannelsCompanion.insert(
                categoryId: c.id!,
                channelId: channelId,
                sortOrder: Value(i),
              ),
      ], mode: InsertMode.insertOrIgnore);
    });
  }

  Future<void> applyPreferences(Iterable<api.Preference> preferences) =>
      db.batch((b) {
        b.insertAllOnConflictUpdate(db.preferences, [
          for (final p in preferences)
            if (p.category != null) preferenceCompanion(p),
        ]);
      });

  /// Applies preferences, and when that turns collapsed reply threads on
  /// or off, drops the history and threads stored the other way, as the
  /// official app does; unsent posts stay. True when the caller has to
  /// fetch again.
  Future<bool> applyPreferencesCheckingThreads(
    Iterable<api.Preference> preferences, {
    bool deleted = false,
  }) => db.transaction(() async {
    final before = await db.collapsedThreads();
    if (deleted) {
      await deletePreferences(preferences);
    } else {
      await applyPreferences(preferences);
    }
    if (await db.collapsedThreads() == before) return false;
    await (db.delete(db.posts)..where((p) => p.sendState.isNull())).go();
    for (final table in <TableInfo<Table, Object?>>[
      db.postRanges,
      db.threads,
      db.threadTeams,
      db.threadSync,
    ]) {
      await db.delete(table).go();
    }
    await db
        .update(db.myChannels)
        .write(const MyChannelsCompanion(postsFetchedAt: Value(null)));
    return true;
  });

  Future<void> applyCustomEmoji(Iterable<api.Emoji> emoji) =>
      db.batch((b) => _upsertEmoji(b, emoji));

  Future<void> removeCustomEmoji(String id) =>
      (db.delete(db.customEmoji)..where((e) => e.id.equals(id))).go();

  void _upsertEmoji(Batch b, Iterable<api.Emoji> emoji) {
    final usable = [
      for (final e in emoji)
        if (e.id != null && e.name != null && e.deleteAt == null) e,
    ];
    if (usable.isEmpty) return;
    // A name freed by a deleted emoji can come back under a new id; the
    // old row would otherwise clash with the unique name.
    b.deleteWhere(
      db.customEmoji,
      (row) =>
          row.name.isIn([for (final e in usable) e.name!]) &
          row.id.isNotIn([for (final e in usable) e.id!]),
    );
    b.insertAllOnConflictUpdate(db.customEmoji, [
      for (final e in usable) emojiCompanion(e),
    ]);
  }

  /// The first part of an entry sync: config, licence, preferences, the
  /// user and their teams. Teams the user is no longer in go, with
  /// everything in them.
  Future<void> applyEntry({
    required Map<String, Object?>? config,
    required Map<String, Object?>? license,
    required List<api.Preference> preferences,
    required api.User me,
    required List<api.Team> teams,
    required List<api.TeamMember> members,
  }) => db.transaction(() async {
    if (config != null) await applyConfig(ConfigKeys.clientConfig, config);
    if (license != null) await applyConfig(ConfigKeys.license, license);
    await db.delete(db.preferences).go();
    await applyPreferences(preferences);
    await applyMe(me);
    final joined = {
      for (final m in members)
        if (m.teamId != null && m.deleteAt == null) m.teamId!,
    };
    for (final mine in await db.select(db.myTeams).get()) {
      if (!joined.contains(mine.teamId)) await removeTeam(mine.teamId);
    }
    await applyTeams(
      teams.where((t) => joined.contains(t.id)),
      members.where((m) => joined.contains(m.teamId)),
    );
  });

  /// Channels, memberships and categories of one team as the server listed
  /// them, which includes the user's direct and group messages. Channels no
  /// longer listed are gone (left elsewhere); archived ones stay, since the
  /// server only lists those archived after [since].
  Future<void> applyTeamChannels({
    required String teamId,
    required List<api.Channel> channels,
    required List<api.ChannelMember> members,
    required api.OrderedSidebarCategories categories,
    required int startedAt,
  }) => db.transaction(() async {
    final memberOf = {for (final m in members) ?m.channelId};
    final ids = db.channels.id;
    final known = {
      for (final row in await (db.selectOnly(
        db.channels,
      )..addColumns([ids])).get())
        row.read(ids)!,
    };
    // Changed here since the request started yet not stored: removed
    // meanwhile, and the older answer must not bring it back.
    final listed = [
      for (final c in channels)
        if (memberOf.contains(c.id) &&
            (known.contains(c.id) || !_changedSince(c.id!, startedAt)))
          c,
    ];
    final listedIds = [for (final c in listed) c.id!];
    final stale =
        await (db.select(db.channels)..where(
              (c) =>
                  (c.teamId.equals(teamId) | c.teamId.equals('')) &
                  c.deleteAt.isNull() &
                  c.id.isNotIn(listedIds),
            ))
            .get();
    for (final channel in stale) {
      if (_changedSince(channel.id, startedAt)) continue;
      await removeChannel(channel.id);
    }
    await applyChannels(
      channels: listed,
      members: members.where((m) => listedIds.contains(m.channelId)),
      categories: categories,
      startedAt: startedAt,
    );
    // The server's newest time in the answer: anything archived later is
    // archived after this sync.
    final since = await db.syncInt(SyncKeys.channelsSince(teamId)) ?? 0;
    final newest = [
      since,
      for (final c in channels)
        for (final at in [c.updateAt, c.deleteAt, c.lastPostAt])
          ?at?.millisecondsSinceEpoch,
    ].reduce(math.max);
    await db.setSyncInt(SyncKeys.channelsSince(teamId), newest);
  });

  Future<void> applyTeamUnreads(Iterable<api.TeamUnread> unreads) =>
      db.batch((b) {
        for (final u in unreads) {
          if (u.teamId == null) continue;
          b.update(
            db.myTeams,
            MyTeamsCompanion(
              msgCount: Value(u.msgCount ?? 0),
              mentionCount: Value(u.mentionCount ?? 0),
              msgCountRoot: Value(u.msgCountRoot ?? 0),
              mentionCountRoot: Value(u.mentionCountRoot ?? 0),
            ),
            where: (t) => t.teamId.equals(u.teamId!),
          );
        }
      });

  Future<Set<String>> roleNames() async => {
    for (final r in await db.select(db.roles).get()) r.name,
  };

  Future<void> applyRoles(Iterable<api.Role> roles) => db.batch((b) {
    b.insertAllOnConflictUpdate(db.roles, [
      for (final r in roles)
        if (r.name != null) roleCompanion(r),
    ]);
  });

  /// Presence by user id; users not stored yet are skipped.
  Future<void> applyStatuses(Map<String, String> statusByUser) => db.batch((b) {
    for (final MapEntry(key: userId, value: status) in statusByUser.entries) {
      b.update(
        db.users,
        UsersCompanion(status: Value(status)),
        where: (u) => u.id.equals(userId) & u.status.equals(status).not(),
      );
    }
  });

  Future<void> applyChannel(api.Channel channel) async {
    if (channel.id == null) return;
    final stored = await (db.select(
      db.channels,
    )..where((c) => c.id.equals(channel.id!))).getSingleOrNull();
    await db
        .into(db.channels)
        .insertOnConflictUpdate(
          channelKeepingNewer(channelCompanion(channel), stored),
        );
    _answeredAt[channel.id!] = ++_generation;
    _raise(_messagesCounted, channel.id!, channel.lastPostAt);
  }

  Future<void> applyChannelMember(api.ChannelMember member) =>
      db.transaction(() async {
        final id = member.channelId;
        if (id == null) return;
        var row = myChannelCompanion(member);
        if ((await channelReads())[id] case final report?) {
          final newest = await (db.select(
            db.channels,
          )..where((c) => c.id.equals(id))).getSingleOrNull();
          final at = await db.collapsedThreads()
              ? newest?.lastRootPostAt
              : newest?.lastPostAt;
          if (channelReadStands(
            report,
            newestPostAt: at?.millisecondsSinceEpoch ?? 0,
            lastViewedAt: member.lastViewedAt?.millisecondsSinceEpoch ?? 0,
          )) {
            row = myChannelKeepingReadState(row);
          } else {
            await dropChannelRead(id);
          }
        }
        await db.into(db.myChannels).insertOnConflictUpdate(row);
      });

  /// The user's notification settings for a channel.
  Future<void> applyNotifyProps(
    String channelId,
    api.ChannelNotifyProps? props,
  ) => (db.update(db.myChannels)..where((m) => m.channelId.equals(channelId)))
      .write(MyChannelsCompanion(notifyProps: Value(props)));

  /// Archives the channel, or restores it when [at] is null.
  Future<void> applyChannelArchived(String channelId, DateTime? at) =>
      (db.update(db.channels)..where((c) => c.id.equals(channelId))).write(
        ChannelsCompanion(deleteAt: Value(at)),
      );

  /// The user left the channel or was removed from it.
  Future<void> removeChannel(String channelId) => db.transaction(() async {
    _changed(channelId);
    await _forgetHistory(channelId);
    await (db.delete(db.channels)..where((c) => c.id.equals(channelId))).go();
    await (db.delete(
      db.myChannels,
    )..where((m) => m.channelId.equals(channelId))).go();
    await (db.delete(
      db.categoryChannels,
    )..where((cc) => cc.channelId.equals(channelId))).go();
    _markRead((channelId: channelId, rootId: ''));
  });

  /// Nothing says what is missed from now on, so the loaded stretches and
  /// followed threads go. The posts stay for Home's lists; no screen shows
  /// them as history until a fetched page covers them again.
  Future<void> _forgetHistory(String channelId) async {
    final roots = db.selectOnly(db.posts)
      ..addColumns([db.posts.id])
      ..where(db.posts.channelId.equals(channelId));
    final threads = db.selectOnly(db.threads)
      ..addColumns([db.threads.rootId])
      ..where(db.threads.channelId.equals(channelId));
    await (db.delete(db.postRanges)..where(
          (r) =>
              r.scope.equals('channel') & r.scopeId.equals(channelId) |
              r.scope.equals('thread') &
                  (r.scopeId.isInQuery(roots) | r.scopeId.isInQuery(threads)),
        ))
        .go();
    await (db.delete(
      db.threadTeams,
    )..where((t) => t.rootId.isInQuery(threads))).go();
    await (db.delete(
      db.threads,
    )..where((t) => t.channelId.equals(channelId))).go();
  }

  /// The user left the team, or it was archived.
  Future<void> removeTeam(String teamId) => db.transaction(() async {
    final channels = await (db.select(
      db.channels,
    )..where((c) => c.teamId.equals(teamId))).get();
    for (final c in channels) {
      await removeChannel(c.id);
    }
    await (db.delete(
      db.drafts,
    )..where((d) => d.channelId.isIn([for (final c in channels) c.id]))).go();
    final categoryIds = [
      for (final c in await (db.select(
        db.categories,
      )..where((c) => c.teamId.equals(teamId))).get())
        c.id,
    ];
    await (db.delete(
      db.categoryChannels,
    )..where((cc) => cc.categoryId.isIn(categoryIds))).go();
    await (db.delete(
      db.categories,
    )..where((c) => c.teamId.equals(teamId))).go();
    await (db.delete(
      db.threadTeams,
    )..where((t) => t.teamId.equals(teamId))).go();
    await (db.delete(db.myTeams)..where((t) => t.teamId.equals(teamId))).go();
    await (db.delete(db.teams)..where((t) => t.id.equals(teamId))).go();
    await (db.delete(
      db.syncState,
    )..where((s) => s.key.equals(SyncKeys.channelsSince(teamId)))).go();
  });

  /// Channels read elsewhere (another device or tab).
  Future<void> applyChannelsViewed(Map<String, DateTime> viewedAt) =>
      db.transaction(() async {
        for (final MapEntry(key: channelId, value: at) in viewedAt.entries) {
          await markViewed(channelId, at: at);
        }
      });

  /// Categories changed elsewhere; their order among the others and the
  /// local collapse state stay.
  Future<void> applyCategoryUpdates(
    Iterable<api.SidebarCategoryWithChannels> categories,
  ) => db.transaction(() async {
    final updated = [
      for (final c in categories)
        if (c.id != null) c,
    ];
    if (updated.isEmpty) return;
    final ids = [for (final c in updated) c.id!];
    await db.batch((b) {
      for (final c in updated) {
        b.insert(
          db.categories,
          categoryCompanion(c, 0),
          onConflict: DoUpdate(
            (_) => categoryCompanion(
              c,
              0,
            ).copyWith(sortOrder: const Value.absent()),
          ),
        );
      }
      b.deleteWhere(db.categoryChannels, (cc) => cc.categoryId.isIn(ids));
      b.insertAll(db.categoryChannels, [
        for (final c in updated)
          for (final (i, channelId) in c.channelIds.indexed)
            CategoryChannelsCompanion.insert(
              categoryId: c.id!,
              channelId: channelId,
              sortOrder: Value(i),
            ),
      ], mode: InsertMode.insertOrIgnore);
    });
  });

  Future<void> deletePreferences(Iterable<api.Preference> preferences) =>
      db.batch((b) {
        for (final p in preferences) {
          if (p.category == null) continue;
          b.deleteWhere(
            db.preferences,
            (row) =>
                row.category.equals(p.category!) &
                row.name.equals(p.name ?? ''),
          );
        }
      });

  /// Followed threads of a team. With [allUnread], [threads] are all its
  /// unread threads, so any other stored thread of the team counts as read,
  /// unless the answer is full. [startedAt] is the generation the request
  /// started at; without it, [threads] are an event's.
  Future<void> applyThreads(
    String teamId,
    Iterable<api.UserThread> threads, {
    bool allUnread = false,
    int? startedAt,
  }) => db.transaction(() async {
    final usable = [
      for (final t in threads)
        if (t.id != null && t.post?.channelId != null) t,
    ];
    final changed = {
      if (startedAt != null)
        for (final MapEntry(:key, :value) in _threadChangedAt.entries)
          if (value > startedAt) key,
    };
    if (allUnread && threads.length < unreadThreadsPage) {
      final teamThreads = db.selectOnly(db.threadTeams)
        ..addColumns([db.threadTeams.rootId])
        ..where(db.threadTeams.teamId.equals(teamId));
      await (db.update(db.threads)..where(
            (t) =>
                t.rootId.isInQuery(teamThreads) &
                t.rootId.isNotIn([...changed, for (final t in usable) t.id!]),
          ))
          .write(
            const ThreadsCompanion(
              unreadReplies: Value(0),
              unreadMentions: Value(0),
            ),
          );
    }
    final reads = await threadReads();
    final rows = <ThreadsCompanion>[];
    for (final t in usable) {
      var keep = changed.contains(t.id);
      if (!keep) {
        if (reads[t.id] case final report?) {
          if (!threadReadStands(
            report,
            lastViewedAt: t.lastViewedAt?.millisecondsSinceEpoch ?? 0,
          )) {
            await dropThreadRead(t.id!);
          } else {
            keep = (t.lastReplyAt?.millisecondsSinceEpoch ?? 0) <= report.upTo;
          }
        }
      }
      final row = threadCompanion(t, t.post!.channelId!);
      rows.add(
        keep
            ? row.copyWith(
                lastViewedAt: const Value.absent(),
                unreadReplies: const Value.absent(),
                unreadMentions: const Value.absent(),
              )
            : row,
      );
      _threadChangedAt[t.id!] = ++_generation;
    }
    await _upsertPosts([for (final t in usable) t.post!]);
    await db.batch((b) {
      // A thread's post comes without its reply count; the thread has it.
      for (final t in usable) {
        b.update(
          db.posts,
          PostsCompanion(
            replyCount: Value(t.replyCount ?? 0),
            participantIds: Value([for (final u in t.participants) ?u.id]),
          ),
          where: (p) => p.id.equals(t.id!),
        );
      }
      for (final row in rows) {
        b.insert(db.threads, row, onConflict: DoUpdate((_) => row));
      }
      b.insertAll(db.threadTeams, [
        for (final t in usable)
          ThreadTeamsCompanion.insert(teamId: teamId, rootId: t.id!),
      ], mode: InsertMode.insertOrIgnore);
    });
  });

  /// The threads listed as followed under [teamId], direct messages' ones
  /// included, each with its newest reply.
  Future<Map<String, DateTime?>> followedThreads(String teamId) async {
    final listed = db.selectOnly(db.threadTeams)
      ..addColumns([db.threadTeams.rootId])
      ..where(db.threadTeams.teamId.isIn([teamId, '']));
    final rows =
        await (db.select(db.threads)..where(
              (t) => t.isFollowing.equals(true) & t.rootId.isInQuery(listed),
            ))
            .get();
    return {for (final t in rows) t.rootId: t.lastReplyAt};
  }

  /// [page], the newest followed threads by last reply, is the truth down
  /// to its oldest one: a thread of [before] (the [followedThreads] from
  /// before it was asked for) in that stretch and not in it was unfollowed
  /// or deleted elsewhere. The list never names a followed message without
  /// replies, so one of those is not judged. A page shorter than [requested]
  /// that isn't all of them had threads that couldn't be read: it says
  /// nothing.
  Future<void> unfollowAbsent(
    Map<String, DateTime?> before,
    api.UserThreads page, {
    required int requested,
  }) async {
    final total = page.total;
    final all = total != null && total <= page.threads.length;
    if (!all && page.threads.length < requested) return;
    final times = [for (final t in page.threads) ?t.lastReplyAt]..sort();
    final oldest = times.firstOrNull;
    final present = {for (final t in page.threads) t.id};
    final gone = [
      for (final MapEntry(key: id, value: at) in before.entries)
        if (at != null &&
            !present.contains(id) &&
            (all || (oldest != null && at.isAfter(oldest))))
          id,
    ];
    if (gone.isEmpty) return;
    await (db.update(db.threads)..where((t) => t.rootId.isIn(gone))).write(
      const ThreadsCompanion(
        isFollowing: Value(false),
        unreadReplies: Value(0),
        unreadMentions: Value(0),
      ),
    );
  }

  /// Every thread of [teamId] counts as read up to its newest reply.
  Future<void> applyAllThreadsRead(String teamId) async {
    final teamThreads = db.selectOnly(db.threadTeams)
      ..addColumns([db.threadTeams.rootId])
      ..where(db.threadTeams.teamId.equals(teamId));
    await (db.update(db.threads)..where(
          (t) =>
              t.rootId.isInQuery(teamThreads) &
              t.lastReplyAt.isNotNull() &
              (t.lastViewedAt.isNull() |
                  t.lastViewedAt.isSmallerThan(t.lastReplyAt)),
        ))
        .write(ThreadsCompanion.custom(lastViewedAt: db.threads.lastReplyAt));
    await applyThreadRead(teamId: teamId);
  }

  /// A thread was read elsewhere; a null [threadId] means all of the team's.
  Future<void> applyThreadRead({
    required String teamId,
    String? threadId,
    DateTime? lastViewedAt,
    int unreadReplies = 0,
    int unreadMentions = 0,
  }) async {
    final ids = threadId != null
        ? [threadId]
        : [
            for (final row in await (db.select(
              db.threadTeams,
            )..where((t) => t.teamId.equals(teamId))).get())
              row.rootId,
          ];
    for (final id in ids) {
      _threadChangedAt[id] = ++_generation;
      // Marked unread since: the read is no longer to be reported.
      if (unreadReplies > 0) await dropThreadRead(id);
    }
    final update = db.update(db.threads);
    if (threadId != null) {
      update.where((t) => t.rootId.equals(threadId));
    } else {
      final teamThreads = db.selectOnly(db.threadTeams)
        ..addColumns([db.threadTeams.rootId])
        ..where(db.threadTeams.teamId.equals(teamId));
      update.where((t) => t.rootId.isInQuery(teamThreads));
    }
    await update.write(
      ThreadsCompanion(
        lastViewedAt: lastViewedAt == null
            ? const Value.absent()
            : Value(lastViewedAt),
        unreadReplies: Value(unreadReplies),
        unreadMentions: Value(unreadMentions),
      ),
    );
    if (unreadReplies == 0) {
      _markRead((channelId: null, rootId: threadId ?? ''));
    }
  }

  /// With [channelId], a thread not stored yet is added, as following one
  /// from its screen does.
  Future<void> applyThreadFollow(
    String threadId, {
    required bool following,
    int? replyCount,
    String? channelId,
  }) {
    final changes = ThreadsCompanion(
      isFollowing: Value(following),
      replyCount: replyCount == null ? const Value.absent() : Value(replyCount),
    );
    if (channelId == null) {
      return (db.update(
        db.threads,
      )..where((t) => t.rootId.equals(threadId))).write(changes);
    }
    return db
        .into(db.threads)
        .insert(
          changes.copyWith(
            rootId: Value(threadId),
            channelId: Value(channelId),
          ),
          onConflict: DoUpdate((_) => changes),
        );
  }

  Future<void> setCategoryCollapsed(
    String categoryId, {
    required bool collapsed,
  }) => (db.update(db.categories)..where((c) => c.id.equals(categoryId))).write(
    CategoriesCompanion(collapsed: Value(collapsed)),
  );

  /// A team's categories in the user's [order].
  Future<void> applyCategoryOrder(List<String> order) => db.batch((b) {
    for (final (i, id) in order.indexed) {
      b.update(
        db.categories,
        CategoriesCompanion(sortOrder: Value(i)),
        where: (c) => c.id.equals(id),
      );
    }
  });

  /// Replaces the id list [list] (`mentions`, `saved`) with [page]'s order
  /// and stores its posts. They stay outside any channel range, so they
  /// never show up as channel history.
  Future<void> applyPostList(
    String list,
    api.PostList page, {
    required DateTime fetchedAt,
  }) => db.transaction(() async {
    final posts = [
      for (final p in (page.posts ?? const <String, api.Post>{}).values)
        if (p.id != null && p.createAt != null && p.channelId != null) p,
    ];
    await _upsertPosts(posts);
    final stored = {for (final p in posts) p.id!};
    await (db.delete(db.postLists)..where((l) => l.list.equals(list))).go();
    await db.batch((b) {
      b.insertAll(db.postLists, [
        for (final (rank, id) in page.order.where(stored.contains).indexed)
          PostListsCompanion.insert(list: list, postId: id, rank: rank),
      ], mode: InsertMode.insertOrIgnore);
    });
    await db.setSyncInt(
      SyncKeys.listFetchedAt(list),
      fetchedAt.millisecondsSinceEpoch,
    );
  });

  /// Puts a stored post at the top of [list].
  Future<void> _prependToList(String list, String postId) async {
    final top = db.postLists.rank.min();
    final current =
        await (db.selectOnly(db.postLists)
              ..addColumns([top])
              ..where(db.postLists.list.equals(list)))
            .map((row) => row.read(top))
            .getSingle();
    await db
        .into(db.postLists)
        .insert(
          PostListsCompanion.insert(
            list: list,
            postId: postId,
            rank: (current ?? 0) - 1,
          ),
          mode: InsertMode.insertOrIgnore,
        );
  }

  /// Messages saved or unsaved elsewhere, from `flagged_post` preferences.
  /// Returns the ids of newly saved posts that are not stored yet, which
  /// need the saved list fetched again.
  Future<List<String>> applySavedChanges(
    Iterable<api.Preference> preferences, {
    required bool deleted,
  }) => db.transaction(() async {
    final missing = <String>[];
    for (final p in preferences) {
      if (p.category != Prefs.flaggedPost || p.name == null) continue;
      final postId = p.name!;
      if (deleted || p.value != 'true') {
        await (db.delete(db.postLists)..where(
              (l) =>
                  l.list.equals(PostListNames.saved) & l.postId.equals(postId),
            ))
            .go();
        continue;
      }
      final known = await (db.select(
        db.posts,
      )..where((row) => row.id.equals(postId))).getSingleOrNull();
      if (known == null) {
        missing.add(postId);
      } else {
        await _prependToList(PostListNames.saved, postId);
      }
    }
    return missing;
  });

  /// Remembers the channel opened last in [teamId].
  Future<void> setLastChannel(String teamId, String channelId) =>
      db.setSyncText(SyncKeys.lastChannel(teamId), channelId);

  Future<void> setCurrentTeam(String teamId) =>
      db.setSyncText(SyncKeys.currentTeamId, teamId);

  Future<List<PostRange>> rangesFor(String scope, String scopeId) async {
    final rows = await (db.select(
      db.postRanges,
    )..where((r) => r.scope.equals(scope) & r.scopeId.equals(scopeId))).get();
    return [
      for (final r in rows)
        PostRange(
          earliest: r.earliest,
          latest: r.latest,
          confirmed: r.confirmed,
          reachesStart: r.reachesStart,
        ),
    ];
  }

  Future<void> _writeRanges(
    String scope,
    String scopeId,
    List<PostRange> ranges,
  ) async {
    await (db.delete(
      db.postRanges,
    )..where((r) => r.scope.equals(scope) & r.scopeId.equals(scopeId))).go();
    await db.batch((b) {
      b.insertAll(db.postRanges, [
        for (final r in ranges)
          PostRangesCompanion.insert(
            scope: scope,
            scopeId: scopeId,
            earliest: r.earliest,
            latest: r.latest,
            confirmed: Value(r.confirmed),
            reachesStart: Value(r.reachesStart),
          ),
      ]);
    });
  }

  /// Stores a page of channel posts and joins it to the cached history.
  /// [anchor] is the create time of the `before`/`after` anchor post;
  /// [requested] the page size asked for; [newestStored] the
  /// [newestServerPostAt] from before a newest page was asked for.
  Future<PageOutcome> applyChannelPage({
    required String channelId,
    required api.PostList page,
    required PageKind kind,
    DateTime? anchor,
    DateTime? newestStored,
    int requested = 60,
  }) => db.transaction(() async {
    final posts = [
      for (final id in page.order)
        if (page.posts?[id] case final api.Post p
            when p.id != null && p.createAt != null && p.channelId != null)
          p,
    ];
    final others = [
      for (final e in (page.posts ?? const {}).entries)
        if (!page.order.contains(e.key) &&
            e.value.id != null &&
            e.value.createAt != null &&
            e.value.channelId != null)
          e.value,
    ];
    await _upsertPosts([...posts, ...others]);

    final times = posts.map((p) => p.createAt!).toList()..sort();
    final earliest = times.isEmpty ? null : times.first;
    final latest = times.isEmpty ? null : times.last;
    final ranges = await rangesFor('channel', channelId);
    var capped = false;
    final updated = switch (kind) {
      PageKind.page => withNewestPage(
        ranges,
        earliest: earliest,
        latest: latest,
        reachesStart: posts.length < requested,
      ),
      PageKind.around => withPage(
        ranges,
        earliest: earliest,
        latest: latest,
        reachesStart: false,
      ),
      PageKind.before => withOlder(
        ranges,
        anchor: anchor!,
        earliest: earliest,
        reachesStart: posts.length < requested,
      ),
      PageKind.after => withNewer(ranges, anchor: anchor!, latest: latest),
      PageKind.since => () {
        if (posts.length >= sinceCap) {
          capped = true;
          return ranges;
        }
        final newest = newestRange(ranges);
        if (newest == null) {
          return withPage(
            ranges,
            earliest: earliest,
            latest: latest,
            reachesStart: false,
          );
        }
        // Everything since the watermark confirms the stretch.
        return withNewer(ranges, anchor: newest.confirmedEnd, latest: latest);
      }(),
    };
    await _writeRanges('channel', channelId, updated);
    await _dropAbsentFromChannel(
      channelId,
      page,
      kind: kind,
      earliest: earliest,
      latest: latest,
      anchor: anchor,
      newestStored: newestStored,
      requested: requested,
    );

    // Only these two know every change up to their newest one.
    if (kind == PageKind.page || (kind == PageKind.since && !capped)) {
      await _advanceWatermark(channelId, [...posts, ...others]);
    }
    return PageOutcome(stored: posts.length + others.length, capped: capped);
  });

  /// Stores a thread (root plus replies) and records its loaded range: the
  /// newest replies for [PageKind.page], older ones than [anchor] for
  /// [PageKind.before]. [reachesStart] says the oldest reply is among them;
  /// [newestStored] is as in [applyChannelPage].
  Future<void> applyThreadPage({
    required String rootId,
    required api.PostList page,
    PageKind kind = PageKind.page,
    bool reachesStart = false,
    DateTime? anchor,
    DateTime? newestStored,
  }) => db.transaction(() async {
    final posts = [
      for (final p in (page.posts ?? const {}).values)
        if (p.id != null && p.createAt != null && p.channelId != null) p,
    ];
    await _upsertPosts(posts);
    final replyTimes =
        posts.where((p) => p.rootId == rootId).map((p) => p.createAt!).toList()
          ..sort();
    final ranges = await rangesFor('thread', rootId);
    final earliest = replyTimes.firstOrNull;
    final latest = replyTimes.lastOrNull;
    await _writeRanges('thread', rootId, switch (kind) {
      PageKind.before when ranges.isNotEmpty => withOlder(
        ranges,
        anchor: newestRange(ranges)!.earliest,
        earliest: earliest,
        reachesStart: reachesStart,
      ),
      PageKind.page => withNewestPage(
        ranges,
        earliest: earliest,
        latest: latest,
        reachesStart: reachesStart,
      ),
      _ => withPage(
        ranges,
        earliest: earliest,
        latest: latest,
        reachesStart: reachesStart,
      ),
    });
    await _dropAbsentFromThread(
      rootId,
      page,
      kind: kind,
      earliest: earliest,
      anchor: anchor,
      newestStored: newestStored,
    );
  });

  /// Whether replies older than [page] are stored.
  Future<bool> hasRepliesBefore(String rootId, api.PostList page) async {
    final times = [
      for (final p in (page.posts ?? const {}).values)
        if (p.rootId == rootId) ?p.createAt?.millisecondsSinceEpoch,
    ]..sort();
    if (times.isEmpty) return false;
    final older =
        await (db.select(db.posts)
              ..where(
                (p) =>
                    p.rootId.equals(rootId) &
                    p.deleteAt.isNull() &
                    p.createAt.isSmallerThanValue(times.first),
              )
              ..limit(1))
            .get();
    return older.isNotEmpty;
  }

  /// Changes to replies, deletions included. Only stored ones are changed:
  /// a reply not loaded yet belongs to a stretch that isn't either.
  Future<void> applyThreadUpdates(api.PostList updates) =>
      db.transaction(() async {
        final changed = updates.posts ?? const <String, api.Post>{};
        final stored = await (db.select(
          db.posts,
        )..where((p) => p.id.isIn(changed.keys))).get();
        await _upsertPosts([
          for (final row in stored)
            if (changed[row.id] case final p?
                when p.createAt != null && p.channelId != null)
              p,
        ]);
      });

  /// The create time of the newest message the server gave for a channel or
  /// thread: what a newest page asked for now is sure to cover.
  Future<DateTime?> newestServerPostAt({
    String? channelId,
    String? rootId,
  }) async {
    final newest = db.posts.createAt.max();
    final query = db.selectOnly(db.posts)
      ..addColumns([newest])
      ..where(
        db.posts.sendState.isNull() &
            db.posts.type.equals(ephemeralType).not() &
            (rootId != null
                ? db.posts.rootId.equals(rootId)
                : db.posts.channelId.equals(channelId!)),
      );
    final ms = await query.map((row) => row.read(newest)).getSingle();
    return ms == null
        ? null
        : DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true);
  }

  Future<void> _dropAbsentFromChannel(
    String channelId,
    api.PostList page, {
    required PageKind kind,
    required DateTime? earliest,
    required DateTime? latest,
    required DateTime? anchor,
    required DateTime? newestStored,
    required int requested,
  }) async {
    // An answer without messages proves nothing about any stretch.
    if (earliest == null || latest == null) return;
    // A short page is only the last one if the server names nothing before
    // it, and hides nothing for the licence.
    final toStart =
        page.order.length < requested &&
        (page.prevPostId ?? '').isEmpty &&
        page.firstInaccessiblePostTime == null;
    // Both ends are left out: a post of the same millisecond may be on the
    // neighbouring page.
    final (DateTime? after, DateTime? before) = switch (kind) {
      PageKind.page => (toStart ? null : earliest, newestStored?.add(_tick)),
      PageKind.before => (toStart ? null : earliest, anchor),
      PageKind.after => (anchor, latest),
      PageKind.around => (earliest, latest),
      PageKind.since => (null, null),
    };
    if (before == null) return;
    // With collapsed threads a channel page lists first messages only.
    final crt = await db.collapsedThreads();
    await _dropAbsent(
      page,
      inConversation: (p) => p.channelId.equals(channelId),
      judged: (p) => crt ? p.rootId.equals('') : const Constant(true),
      after: after,
      before: before,
    );
  }

  Future<void> _dropAbsentFromThread(
    String rootId,
    api.PostList page, {
    required PageKind kind,
    required DateTime? earliest,
    required DateTime? anchor,
    required DateTime? newestStored,
  }) async {
    // Only an answer that holds the first message is this thread's.
    if (!(page.posts?.containsKey(rootId) ?? false)) return;
    final toStart =
        page.hasNext == false && page.firstInaccessiblePostTime == null;
    if (!toStart && earliest == null) return;
    final before = kind == PageKind.before ? anchor : newestStored?.add(_tick);
    if (before == null) return;
    await _dropAbsent(
      page,
      inConversation: (p) => p.rootId.equals(rootId) | p.id.equals(rootId),
      judged: (p) => p.rootId.equals(rootId),
      after: toStart ? null : earliest,
      before: before,
    );
    final replies = page.posts![rootId]!.replyCount;
    if (replies != null) {
      await (db.update(db.threads)..where((t) => t.rootId.equals(rootId)))
          .write(ThreadsCompanion(replyCount: Value(replies)));
    }
  }

  static const _tick = Duration(milliseconds: 1);

  /// A contiguous page is the truth for the stretch it covers: a message
  /// stored there that it leaves out was deleted while no event could say.
  Future<void> _dropAbsent(
    api.PostList page, {
    required Expression<bool> Function($PostsTable p) inConversation,
    required Expression<bool> Function($PostsTable p) judged,
    required DateTime? after,
    required DateTime before,
  }) async {
    final present = {...page.order, ...?page.posts?.keys};
    final gone =
        await (db.select(db.posts)..where(
              (p) =>
                  inConversation(p) &
                  judged(p) &
                  p.id.isNotIn(present) &
                  p.sendState.isNull() &
                  p.deleteAt.isNull() &
                  p.type.isNotIn(const [ephemeralType, burnOnReadType]) &
                  p.createAt.isSmallerThanValue(before.millisecondsSinceEpoch) &
                  (after == null
                      ? const Constant(true)
                      : p.createAt.isBiggerThanValue(
                          after.millisecondsSinceEpoch,
                        )),
            ))
            .get();
    if (gone.isEmpty) return;
    // When it was deleted is unknown. Later than every deletion stored, so
    // an open conversation keeps a placeholder for it.
    final last = db.posts.deleteAt.max();
    final lastDeleted =
        await (db.selectOnly(db.posts)
              ..addColumns([last])
              ..where(inConversation(db.posts)))
            .map((row) => row.read(last))
            .getSingle();
    var at = DateTime.fromMillisecondsSinceEpoch(
      lastDeleted ?? 0,
      isUtc: true,
    ).add(_tick);
    for (final p in page.posts?.values ?? const <api.Post>[]) {
      if (p.updateAt case final t? when t.isAfter(at)) at = t;
    }
    await _markGone(gone, at, concluded: true);
  }

  /// Keeps the rows as placeholders. A first message takes its replies and
  /// its thread along: the server deletes those without saying so. One only
  /// [concluded] from an answer comes back if the server sends it again (see
  /// [postIsCurrent]).
  Future<void> _markGone(
    List<PostRow> rows,
    DateTime at, {
    bool concluded = false,
  }) async {
    final gone = _emptied.copyWith(
      deleteAt: Value(at),
      updateAt: Value(concluded ? null : at),
    );
    await (db.update(
      db.posts,
    )..where((p) => p.id.isIn([for (final r in rows) r.id]))).write(gone);
    await _dropThreads([
      for (final r in rows)
        if (r.rootId.isEmpty) r.id,
    ], gone);
  }

  Future<void> _dropThreads(List<String> rootIds, PostsCompanion gone) async {
    if (rootIds.isEmpty) return;
    await (db.update(
      db.posts,
    )..where((p) => p.rootId.isIn(rootIds) & p.deleteAt.isNull())).write(gone);
    await (db.delete(db.threads)..where((t) => t.rootId.isIn(rootIds))).go();
    await (db.delete(
      db.threadTeams,
    )..where((t) => t.rootId.isIn(rootIds))).go();
  }

  static const _emptied = PostsCompanion(
    message: Value(''),
    propsJson: Value(null),
    metadataJson: Value(null),
    fileCount: Value(0),
    reactionCount: Value(0),
    replyCount: Value(0),
  );

  Future<void> applyChannelStats(String channelId, int memberCount) =>
      (db.update(db.channels)..where((c) => c.id.equals(channelId))).write(
        ChannelsCompanion(memberCount: Value(memberCount)),
      );

  /// Where the reader left a channel (`channel`) or thread (`thread`), with
  /// the server time of its newest message then.
  Future<void> saveViewState(
    String scope,
    String scopeId, {
    required String postId,
    required double offset,
    required DateTime newestAt,
  }) => db
      .into(db.viewStates)
      .insertOnConflictUpdate(
        ViewStatesCompanion.insert(
          scope: scope,
          scopeId: scopeId,
          anchorPostId: postId,
          anchorOffsetPx: Value(offset),
          savedAt: newestAt,
        ),
      );

  Future<void> clearViewState(String scope, String scopeId) => (db.delete(
    db.viewStates,
  )..where((v) => v.scope.equals(scope) & v.scopeId.equals(scopeId))).go();

  Future<void> _advanceWatermark(String channelId, List<api.Post> posts) async {
    DateTime? newest;
    for (final p in posts) {
      for (final t in [p.createAt, p.updateAt, p.deleteAt]) {
        if (t != null && (newest == null || t.isAfter(newest))) newest = t;
      }
    }
    if (newest == null) return;
    final current = await (db.select(
      db.myChannels,
    )..where((m) => m.channelId.equals(channelId))).getSingleOrNull();
    final before = current?.postsFetchedAt;
    if (before != null && !newest.isAfter(before)) return;
    await (db.update(db.myChannels)
          ..where((m) => m.channelId.equals(channelId)))
        .write(MyChannelsCompanion(postsFetchedAt: Value(newest)));
  }

  /// Edit history (a deleted copy of the old text, `original_id` set) is
  /// not a message: it is never stored, and a copy stored by an earlier
  /// version is removed when the server sends it again.
  Future<void> _upsertPosts(List<api.Post> all) async {
    final copies = [
      for (final p in all)
        if (p.id != null && (p.originalId?.isNotEmpty ?? false)) p.id!,
    ];
    if (copies.isNotEmpty) {
      await (db.delete(db.posts)..where((p) => p.id.isIn(copies))).go();
    }
    final posts = [
      for (final p in all)
        if (p.originalId?.isNotEmpty != true &&
            !_deletedUnseen.contains(p.id) &&
            !_deletedUnseen.contains(p.rootId))
          p,
    ];
    if (posts.isEmpty) return;
    await _upsertPostRows(posts);
    await _raiseLastPostTimes(posts);
  }

  /// Every stored post moves its channel's last-post times forward, however
  /// it arrived (live, a page, a search, a background check), so the
  /// channel list sorts by the newest message the app has seen. The times
  /// never go back: an older page leaves them be.
  Future<void> _raiseLastPostTimes(List<api.Post> posts) async {
    final latest = <String, ({int all, int? root})>{};
    for (final p in posts) {
      final channelId = p.channelId;
      final at = p.createAt?.millisecondsSinceEpoch;
      if (channelId == null || at == null) continue;
      if (p.type?.startsWith('system_ephemeral') ?? false) continue;
      final isRoot = p.rootId == null || p.rootId!.isEmpty;
      final was = latest[channelId];
      final root = isRoot ? at : null;
      latest[channelId] = (
        all: was == null || at > was.all ? at : was.all,
        root: switch ((was?.root, root)) {
          (final a?, final b?) => a > b ? a : b,
          (final a, final b) => a ?? b,
        },
      );
    }
    for (final MapEntry(key: channelId, value: at) in latest.entries) {
      await db.customUpdate(
        'UPDATE channels SET '
        'last_post_at = MAX(COALESCE(last_post_at, 0), ?1), '
        'last_root_post_at = CASE WHEN ?2 IS NULL THEN last_root_post_at '
        'ELSE MAX(COALESCE(last_root_post_at, 0), ?2) END '
        'WHERE id = ?3',
        variables: [
          Variable.withInt(at.all),
          Variable<int>(at.root),
          Variable.withString(channelId),
        ],
        updates: {db.channels},
      );
    }
  }

  /// [rows] with the link preview and attribute values each stored copy has kept,
  /// where the new copy came without them and its text and props are unchanged.
  Future<List<PostsCompanion>> _keepingExtras(
    List<api.Post> posts,
    List<PostsCompanion> rows,
  ) async {
    final withoutPreview = {
      for (final p in posts)
        if (p.metadata case final m?
            when m.embeds.every((e) => e.type?.json == 'link') ||
                m.propertyValues.isEmpty)
          p.id,
    };
    final bare = {
      for (final r in rows)
        if (withoutPreview.contains(r.id.value))
          if (r.metadataJson case Value(present: true, :final value?))
            r.id.value: value,
    };
    if (bare.isEmpty) return rows;
    final stored = {
      for (final p in await (db.select(
        db.posts,
      )..where((p) => p.id.isIn(bare.keys))).get())
        p.id: p,
    };
    return [
      for (final r in rows)
        switch ((stored[r.id.value], bare[r.id.value])) {
          (final was?, final incoming?)
              when was.message == r.message.value &&
                  was.propsJson == r.propsJson.value =>
            switch (metadataKeepingExtras(
              incoming: incoming,
              stored: was.metadataJson,
            )) {
              final kept? => r.copyWith(metadataJson: Value(kept)),
              null => r,
            },
          _ => r,
        },
    ];
  }

  Future<void> _upsertPostRows(List<api.Post> all) async {
    final stored = {
      for (final row in await (db.select(
        db.posts,
      )..where((p) => p.id.isIn([for (final p in all) p.id!]))).get())
        row.id: row,
    };
    final posts = [
      for (final p in all)
        if (postIsCurrent(
          storedUpdateAt: stored[p.id]?.updateAt,
          storedDeleteAt: stored[p.id]?.deleteAt,
          incomingUpdateAt: p.updateAt,
        ))
          p,
    ];
    if (posts.isEmpty) return;
    final pendingIds = posts
        .map((p) => p.pendingPostId)
        .where((id) => id != null && id.isNotEmpty)
        .cast<String>()
        .toList();
    final rows = await _keepingExtras(posts, [
      for (final p in posts) safePostCompanion(p),
    ]);
    await db.batch((b) {
      // Our own optimistic rows are keyed by pending id; the server's copy
      // replaces them under the server id.
      if (pendingIds.isNotEmpty) {
        b.deleteWhere(db.posts, (p) => p.id.isIn(pendingIds));
        b.deleteWhere(db.outbox, (o) => o.pendingPostId.isIn(pendingIds));
      }
      b.insertAllOnConflictUpdate(db.posts, rows);
      b.insertAllOnConflictUpdate(db.users, [
        for (final p in posts)
          for (final u in p.participants)
            if (u.id != null && (u.username?.isNotEmpty ?? false))
              userCompanion(u),
      ]);
      final withFiles = posts.where(
        (p) => p.metadata?.files.isNotEmpty ?? false,
      );
      b.insertAllOnConflictUpdate(db.files, [
        for (final p in withFiles)
          for (final f in p.metadata!.files)
            if (f.id != null) fileCompanion(f, p.id!),
      ]);
      _upsertEmoji(b, [for (final p in posts) ...?p.metadata?.emojis]);
      b.deleteWhere(
        db.reactions,
        (r) => r.postId.isIn([
          for (final p in posts)
            if (p.metadata != null) p.id!,
        ]),
      );
      b.insertAll(db.reactions, [
        for (final p in posts)
          for (final r in p.metadata?.reactions ?? const <api.Reaction>[])
            if (r.postId != null && r.userId != null && r.emojiName != null)
              reactionCompanion(r),
      ], mode: InsertMode.insertOrIgnore);
    });
    for (final p in posts) {
      if (p.deleteAt case final at?) {
        await (db.update(db.posts)..where((row) => row.id.equals(p.id!))).write(
          _emptied.copyWith(replyCount: const Value.absent()),
        );
        if (p.rootId?.isEmpty ?? true) {
          await _dropThreads([p.id!], _emptied.copyWith(deleteAt: Value(at)));
        }
      }
    }
  }

  /// A post arrived over the WebSocket (or our own send was confirmed).
  Future<void> applyLivePost(
    api.Post post, {
    required bool fromSelf,
    required bool mentionsMe,
  }) => db.transaction(() async {
    if (post.id == null || post.createAt == null || post.channelId == null) {
      return;
    }
    final channelId = post.channelId!;
    await _upsertPosts([post]);
    if (mentionsMe && !fromSelf) {
      await _prependToList(PostListNames.mentions, post.id!);
    }
    final isRoot = post.rootId == null || post.rootId!.isEmpty;
    await _extendRange('channel', channelId, post.createAt!);
    // A thread never loaded has no range to extend.
    if (!isRoot) {
      await _extendRange('thread', post.rootId!, post.createAt!, known: true);
    }
    final live = _livePosts.putIfAbsent(channelId, () => {});
    // A replayed event (after a resumed connection) is already counted.
    if (live.containsKey(post.id)) return;
    // A fetched answer may include it already: its newest post says so.
    bool includes(DateTime? newest) =>
        newest?.isBefore(post.createAt!) == false;
    final counted = includes(_messagesCounted[channelId]);
    final mention =
        mentionsMe && !fromSelf && !includes(_mentionsCounted[channelId]);
    final urgent =
        mention &&
        isRoot &&
        post.metadata?.priority?.priority == api.PostPriorityPriority.urgent;
    live[post.id!] = (
      generation: ++_generation,
      at: post.createAt!,
      root: isRoot,
      counts: !isJoinLeave(post.type),
      mention: mention,
      urgent: urgent,
    );
    if (live.length > _livePostsKept) live.remove(live.keys.first);
    final channel = await (db.select(
      db.channels,
    )..where((c) => c.id.equals(channelId))).getSingleOrNull();
    if (channel != null && !counted && !isJoinLeave(post.type)) {
      await (db.update(
        db.channels,
      )..where((c) => c.id.equals(channelId))).write(
        ChannelsCompanion(
          totalMsgCount: Value(channel.totalMsgCount + 1),
          totalMsgCountRoot: Value(
            channel.totalMsgCountRoot + (isRoot ? 1 : 0),
          ),
        ),
      );
    }
    final mine = await (db.select(
      db.myChannels,
    )..where((m) => m.channelId.equals(channelId))).getSingleOrNull();
    if (mine == null) return;
    // A channel marked unread stays unread until it is opened again, even
    // when the user posts in it.
    if (fromSelf && !mine.manuallyUnread) {
      await markViewed(channelId, at: post.createAt!);
    } else if (mention) {
      await (db.update(
        db.myChannels,
      )..where((m) => m.channelId.equals(channelId))).write(
        MyChannelsCompanion(
          mentionCount: Value(mine.mentionCount + 1),
          mentionCountRoot: Value(mine.mentionCountRoot + (isRoot ? 1 : 0)),
          urgentMentionCount: Value(mine.urgentMentionCount + (urgent ? 1 : 0)),
        ),
      );
    }
  });

  Future<void> _extendRange(
    String scope,
    String scopeId,
    DateTime at, {
    bool known = false,
  }) async {
    final ranges = await rangesFor(scope, scopeId);
    if (known && ranges.isEmpty) return;
    await _writeRanges(scope, scopeId, withLivePost(ranges, at));
  }

  /// Posts a search found, with the channels and people needed to show
  /// them. They stay outside any channel's loaded history.
  Future<void> applySearchResults(
    Iterable<api.Post> posts, {
    Iterable<api.Channel> channels = const [],
  }) => db.transaction(() async {
    await _upsertPosts([
      for (final p in posts)
        if (p.id != null && p.createAt != null && p.channelId != null) p,
    ]);
    await db.batch((b) {
      // Channels the user is not in are kept only as far as their names.
      b.insertAll(db.channels, [
        for (final c in channels)
          if (c.id != null) channelCompanion(c),
      ], mode: InsertMode.insertOrIgnore);
    });
  });

  /// Remembers a search in [teamId], newest first, keeping [keep] of them.
  Future<void> addRecentSearch(
    String teamId,
    String term, {
    required DateTime at,
    int keep = 20,
  }) => db.transaction(() async {
    await db
        .into(db.searchHistory)
        .insertOnConflictUpdate(
          SearchHistoryCompanion.insert(
            teamId: teamId,
            term: term,
            createdAt: at,
          ),
        );
    final old =
        await (db.select(db.searchHistory)
              ..where((s) => s.teamId.equals(teamId))
              ..orderBy([(s) => OrderingTerm.desc(s.createdAt)])
              ..limit(1000, offset: keep))
            .get();
    for (final row in old) {
      await removeRecentSearch(teamId, row.term);
    }
  });

  Future<void> removeRecentSearch(String teamId, String term) => (db.delete(
    db.searchHistory,
  )..where((s) => s.teamId.equals(teamId) & s.term.equals(term))).go();

  Future<void> applyEdit(api.Post post) async {
    if (post.id == null || post.createAt == null || post.channelId == null) {
      return;
    }
    await db.transaction(() async {
      await _upsertPosts([post]);
      await _keepPinnedList(post.id!, post.channelId!, pinned: post.isPinned);
    });
  }

  /// A channel's pinned list follows a post being pinned or unpinned, here
  /// or elsewhere, until the list is fetched again.
  Future<void> _keepPinnedList(
    String postId,
    String channelId, {
    required bool? pinned,
  }) async {
    final list = PostListNames.pinned(channelId);
    if (pinned ?? false) {
      await _prependToList(list, postId);
    } else if (pinned == false) {
      await (db.delete(
        db.postLists,
      )..where((l) => l.list.equals(list) & l.postId.equals(postId))).go();
    }
  }

  /// Keeps the row as a placeholder until the channel is reopened.
  Future<void> applyDelete(String postId, {required DateTime at}) =>
      db.transaction(() async {
        final row = await post(postId);
        if (row == null) return;
        if (row.deleteAt != null && row.updateAt != null) return;
        await _replyGone(row);
        await _markGone([row], at);
      });

  /// The server sends no thread update when a reply goes, so its root
  /// and thread count one reply less here, as the official app does.
  Future<void> _replyGone(PostRow reply) async {
    if (reply.rootId.isEmpty || reply.deleteAt != null) return;
    final less = const CustomExpression<int>('MAX(reply_count - 1, 0)');
    await (db.update(db.posts)..where((p) => p.id.equals(reply.rootId))).write(
      PostsCompanion.custom(replyCount: less),
    );
    await (db.update(db.threads)..where((t) => t.rootId.equals(reply.rootId)))
        .write(ThreadsCompanion.custom(replyCount: less));
  }

  Future<void> applyReaction(api.Reaction reaction, {required bool added}) =>
      db.transaction(() async {
        if (reaction.postId == null ||
            reaction.userId == null ||
            reaction.emojiName == null) {
          return;
        }
        if (added) {
          // The server's echo replaces the time we gave our own reaction.
          await db
              .into(db.reactions)
              .insert(
                reactionCompanion(reaction),
                mode: InsertMode.insertOrReplace,
              );
        } else {
          await (db.delete(db.reactions)..where(
                (r) =>
                    r.postId.equals(reaction.postId!) &
                    r.userId.equals(reaction.userId!) &
                    r.emojiName.equals(reaction.emojiName!),
              ))
              .go();
        }
        final count =
            await (db.selectOnly(db.reactions)
                  ..addColumns([db.reactions.postId.count()])
                  ..where(db.reactions.postId.equals(reaction.postId!)))
                .map((row) => row.read(db.reactions.postId.count())!)
                .getSingle();
        // The server moves the post's update_at with every reaction; taking
        // that time keeps an older answer from replacing the reactions. A
        // removal that carries no time is not covered.
        final changedAt = reaction.updateAt ?? reaction.createAt;
        await (db.update(
          db.posts,
        )..where((p) => p.id.equals(reaction.postId!))).write(
          PostsCompanion.custom(
            reactionCount: Constant(count),
            updateAt: changedAt == null
                ? null
                : CustomExpression<int>(
                    'MAX(COALESCE(update_at, 0), '
                    '${changedAt.millisecondsSinceEpoch})',
                  ),
          ),
        );
      });

  /// Someone acknowledged a message, or took the acknowledgement back.
  Future<void> applyAcknowledgement(
    api.PostAcknowledgement ack, {
    required bool added,
  }) => db.transaction(() async {
    final postId = ack.postId;
    if (postId == null || ack.userId == null) return;
    final row = await (db.select(
      db.posts,
    )..where((p) => p.id.equals(postId))).getSingleOrNull();
    if (row == null) return;
    await (db.update(db.posts)..where((p) => p.id.equals(postId))).write(
      PostsCompanion(
        metadataJson: Value(
          metadataWithAcknowledgement(row.metadataJson, ack, added: added),
        ),
      ),
    );
  });

  /// The server noted a visit at [at]; only a later time is taken, and the
  /// counters stay as they are.
  Future<void> raiseLastViewed(String channelId, DateTime at) {
    _changed(channelId);
    return (db.update(db.myChannels)..where(
          (m) =>
              m.channelId.equals(channelId) &
              (m.lastViewedAt.isNull() |
                  m.lastViewedAt.isSmallerThanValue(at.millisecondsSinceEpoch)),
        ))
        .write(MyChannelsCompanion(lastViewedAt: Value(at)));
  }

  /// The channel counts as read up to [at], by default up to its newest
  /// message: the member counters catch up with the channel's, which is
  /// what the server does on `view`. Messages known to be newer than [at]
  /// stay unread, and the last view only moves forward.
  Future<void> markViewed(String channelId, {DateTime? at}) =>
      db.transaction(() async {
        _changed(channelId);
        final channel = await (db.select(
          db.channels,
        )..where((c) => c.id.equals(channelId))).getSingleOrNull();
        final mine = await (db.select(
          db.myChannels,
        )..where((m) => m.channelId.equals(channelId))).getSingleOrNull();
        if (channel == null || mine == null) return;
        final viewedAt = at ?? await db.newestPostAt(channelId: channelId);
        final newer = at == null
            ? const <PostRow>[]
            : [
                for (final p
                    in await (db.select(db.posts)..where(
                          (p) =>
                              p.channelId.equals(channelId) &
                              p.createAt.isBiggerThanValue(
                                at.millisecondsSinceEpoch,
                              ) &
                              p.sendState.isNull() &
                              p.type.equals(ephemeralType).not(),
                        ))
                        .get())
                  if (!isJoinLeave(p.type)) p,
              ];
        // What is left unread of the [total], never more than before.
        int read(int total, int was, int left) =>
            left == 0 ? total : math.max(was, total - left);
        final roots = newer.where((p) => p.rootId.isEmpty).length;
        final mentions = [
          for (final p
              in (_livePosts[channelId] ?? const <String, _LivePost>{}).values)
            if (at != null && p.mention && p.at.isAfter(at)) p,
        ];
        final forward =
            viewedAt != null && mine.lastViewedAt?.isAfter(viewedAt) != true;
        await (db.update(
          db.myChannels,
        )..where((m) => m.channelId.equals(channelId))).write(
          MyChannelsCompanion(
            lastViewedAt: forward ? Value(viewedAt) : const Value.absent(),
            msgCount: Value(
              read(channel.totalMsgCount, mine.msgCount, newer.length),
            ),
            msgCountRoot: Value(
              read(channel.totalMsgCountRoot, mine.msgCountRoot, roots),
            ),
            mentionCount: Value(math.min(mine.mentionCount, mentions.length)),
            mentionCountRoot: Value(
              math.min(
                mine.mentionCountRoot,
                mentions.where((p) => p.root).length,
              ),
            ),
            urgentMentionCount: Value(
              math.min(
                mine.urgentMentionCount,
                mentions.where((p) => p.urgent).length,
              ),
            ),
            manuallyUnread: const Value(false),
          ),
        );
        if (newer.isEmpty) _markRead((channelId: channelId, rootId: null));
      });

  /// Our own new post: an ordinary post row keyed by its pending id, so the
  /// list shows it at once, plus its delivery state in `outbox`. The
  /// conversation's draft goes in the same transaction.
  Future<void> queuePost({
    required String pendingPostId,
    required String channelId,
    required String rootId,
    required String userId,
    required String message,
    required DateTime createAt,
    List<api.FileInfo> files = const [],
    api.PostPriority? priority,
    String type = '',
  }) => db.transaction(() async {
    final metadata = files.isEmpty && priority == null
        ? null
        : api.PostMetadata(files: files, priority: priority);
    await db
        .into(db.posts)
        .insert(
          PostsCompanion.insert(
            id: pendingPostId,
            channelId: channelId,
            rootId: Value(rootId),
            userId: userId,
            createAt: createAt,
            updateAt: Value(createAt),
            message: Value(message),
            type: Value(type),
            pendingPostId: Value(pendingPostId),
            sendState: const Value(SendStates.pending),
            metadataJson: Value(
              metadata == null ? null : jsonEncode(metadata.toJson()),
            ),
            fileCount: Value(files.length),
          ),
        );
    await db.batch((b) {
      b.insertAllOnConflictUpdate(db.files, [
        for (final f in files)
          if (f.id != null) fileCompanion(f, pendingPostId),
      ]);
    });
    await db
        .into(db.outbox)
        .insert(
          OutboxCompanion.insert(
            pendingPostId: pendingPostId,
            channelId: channelId,
            rootId: Value(rootId),
            // Local only: the order in which the device sends.
            queuedAt: _clock(),
          ),
        );
    await deleteDraft(channelId, rootId);
    await _showLocalPost(channelId, rootId, createAt);
  });

  /// Makes a post that only exists here (unsent or ephemeral) part of the
  /// loaded history, like a live post. The fetch watermark is pinned first:
  /// the next refresh must still ask from the newest post the server gave
  /// us, not from this one's time.
  Future<void> _showLocalPost(
    String channelId,
    String rootId,
    DateTime at,
  ) async {
    final ranges = await rangesFor('channel', channelId);
    final newest = newestRange(ranges);
    if (newest != null && newest.confirmedEnd.millisecondsSinceEpoch > 0) {
      await (db.update(db.myChannels)..where(
            (m) => m.channelId.equals(channelId) & m.postsFetchedAt.isNull(),
          ))
          .write(
            MyChannelsCompanion(postsFetchedAt: Value(newest.confirmedEnd)),
          );
    }
    await _writeRanges('channel', channelId, withLivePost(ranges, at));
    if (rootId.isEmpty) return;
    final threadRanges = await rangesFor('thread', rootId);
    if (threadRanges.isNotEmpty) {
      await _writeRanges('thread', rootId, withLivePost(threadRanges, at));
    }
  }

  Future<List<OutboxRow>> outboxRows() => db.select(db.outbox).get();

  /// Posts that were being sent when the app stopped go back in the line.
  Future<void> resetSending() =>
      (db.update(db.outbox)..where((o) => o.state.equals(OutboxStates.sending)))
          .write(const OutboxCompanion(state: Value(OutboxStates.queued)));

  /// The connection is back: waiting posts go now instead of after their
  /// backoff.
  Future<void> sendWaitingNow() =>
      (db.update(db.outbox)..where((o) => o.state.equals(OutboxStates.queued)))
          .write(const OutboxCompanion(nextAttemptAt: Value(null)));

  /// One waiting post goes now, its backoff and failures forgotten.
  Future<void> sendPostNow(String pendingPostId) =>
      (db.update(db.outbox)..where(
            (o) =>
                o.pendingPostId.equals(pendingPostId) &
                o.state.equals(OutboxStates.queued),
          ))
          .write(
            const OutboxCompanion(
              attempts: Value(0),
              nextAttemptAt: Value(null),
              lastError: Value(null),
            ),
          );

  Future<void> markSending(String pendingPostId) =>
      (db.update(db.outbox)
            ..where((o) => o.pendingPostId.equals(pendingPostId)))
          .write(const OutboxCompanion(state: Value(OutboxStates.sending)));

  Future<void> markSendRetry(
    String pendingPostId, {
    required int attempts,
    required DateTime nextAttemptAt,
    String? error,
  }) =>
      (db.update(
        db.outbox,
      )..where((o) => o.pendingPostId.equals(pendingPostId))).write(
        OutboxCompanion(
          state: const Value(OutboxStates.queued),
          attempts: Value(attempts),
          nextAttemptAt: Value(nextAttemptAt),
          lastError: Value(error),
        ),
      );

  /// The post stays, shown as not sent, until the user retries or deletes
  /// it.
  Future<void> markSendFailed(
    String pendingPostId, {
    required int attempts,
    String? error,
  }) => db.transaction(() async {
    await (db.update(
      db.outbox,
    )..where((o) => o.pendingPostId.equals(pendingPostId))).write(
      OutboxCompanion(
        state: const Value(OutboxStates.failed),
        attempts: Value(attempts),
        nextAttemptAt: const Value(null),
        lastError: Value(error),
      ),
    );
    await (db.update(db.posts)..where((p) => p.id.equals(pendingPostId))).write(
      const PostsCompanion(sendState: Value(SendStates.failed)),
    );
  });

  /// Puts a failed post back in the line; returns false when it is gone.
  Future<bool> requeuePost(String pendingPostId) => db.transaction(() async {
    final updated =
        await (db.update(
          db.outbox,
        )..where((o) => o.pendingPostId.equals(pendingPostId))).write(
          const OutboxCompanion(
            state: Value(OutboxStates.queued),
            attempts: Value(0),
            nextAttemptAt: Value(null),
            lastError: Value(null),
          ),
        );
    if (updated == 0) return false;
    await (db.update(db.posts)..where((p) => p.id.equals(pendingPostId))).write(
      const PostsCompanion(sendState: Value(SendStates.pending)),
    );
    return true;
  });

  /// Removes an unsent post and its delivery state.
  Future<void> discardPost(String pendingPostId) => db.transaction(() async {
    await (db.delete(
      db.outbox,
    )..where((o) => o.pendingPostId.equals(pendingPostId))).go();
    await (db.delete(
      db.posts,
    )..where((p) => p.id.equals(pendingPostId) & p.sendState.isNotNull())).go();
    await (db.delete(
      db.files,
    )..where((f) => f.postId.equals(pendingPostId))).go();
  });

  /// The server created our post: its row replaces the pending one under the
  /// same list key, whether or not the `posted` event got here first.
  Future<void> applySent(
    String pendingPostId,
    api.Post post,
  ) => db.transaction(() async {
    if (post.id == null) return;
    await (db.delete(
      db.outbox,
    )..where((o) => o.pendingPostId.equals(pendingPostId))).go();
    await (db.delete(db.posts)..where((p) => p.id.equals(pendingPostId))).go();
    await applyLivePost(post, fromSelf: true, mentionsMe: false);
    await (db.update(db.posts)
          ..where((p) => p.id.equals(post.id!) & p.pendingPostId.equals('')))
        .write(PostsCompanion(pendingPostId: Value(pendingPostId)));
  });

  /// A message only this user sees (a command's reply, a bot's hint). The
  /// server keeps no copy, so it is a local row of type `system_ephemeral`:
  /// no unread count, no fetch watermark, shown until dismissed or until
  /// the server is opened again (see [removeEphemeralPosts]).
  ///
  /// A command's reply arrives twice when the socket is up, from the
  /// command's answer (made here, id prefixed [localEphemeralPrefix]) and
  /// as `ephemeral_message`; the same text in the same place is one
  /// message, and the server's copy takes over the local one's list key.
  /// A local copy arriving second is matched within a minute of the
  /// server's copy, whose time it follows.
  Future<void> applyEphemeralPost(api.Post post) => db.transaction(() async {
    if (post.id == null || post.createAt == null || post.channelId == null) {
      return;
    }
    final rootId = post.rootId ?? '';
    final window = const Duration(minutes: 1).inMilliseconds;
    final at = post.createAt!.millisecondsSinceEpoch;
    final local = post.id!.startsWith(localEphemeralPrefix);
    final twin =
        await (db.select(db.posts)
              ..where(
                (p) =>
                    p.channelId.equals(post.channelId!) &
                    p.rootId.equals(rootId) &
                    p.type.equals(ephemeralType) &
                    p.message.equals(post.message ?? '') &
                    (local
                        ? p.createAt.isBetweenValues(at - window, at + window)
                        : p.id.like('$localEphemeralPrefix%')) &
                    p.id.equals(post.id!).not(),
              )
              ..limit(1))
            .getSingleOrNull();
    if (twin != null && local) return;
    if (twin != null && twin.id.startsWith(localEphemeralPrefix)) {
      await (db.delete(db.posts)..where((p) => p.id.equals(twin.id))).go();
    }
    await _upsertPosts([post]);
    await (db.update(db.posts)..where((p) => p.id.equals(post.id!))).write(
      PostsCompanion(
        type: const Value(ephemeralType),
        pendingPostId: twin != null && twin.id.startsWith(localEphemeralPrefix)
            ? Value(twin.pendingPostId.isEmpty ? twin.id : twin.pendingPostId)
            : const Value.absent(),
      ),
    );
    await _showLocalPost(post.channelId!, rootId, post.createAt!);
  });

  /// Ephemeral messages last one run of the app, as nothing can bring them
  /// back after a refresh either.
  Future<void> removeEphemeralPosts() =>
      (db.delete(db.posts)..where((p) => p.type.equals(ephemeralType))).go();

  Future<void> dismissEphemeral(String postId) => (db.delete(
    db.posts,
  )..where((p) => p.id.equals(postId) & p.type.equals(ephemeralType))).go();

  Future<PostRow?> post(String postId) => (db.select(
    db.posts,
  )..where((p) => p.id.equals(postId))).getSingleOrNull();

  /// The user's own edit, shown before the server confirms it; [editAt]
  /// null puts back the text from before an edit that failed.
  Future<void> setPostMessage(
    String postId,
    String message, {
    required DateTime? editAt,
  }) => (db.update(db.posts)..where((p) => p.id.equals(postId))).write(
    PostsCompanion(message: Value(message), editAt: Value(editAt)),
  );

  Future<void> setPinned(String postId, {required bool pinned}) =>
      db.transaction(() async {
        final row = await post(postId);
        if (row == null) return;
        await (db.update(db.posts)..where((p) => p.id.equals(postId))).write(
          PostsCompanion(isPinned: Value(pinned)),
        );
        await _keepPinnedList(postId, row.channelId, pinned: pinned);
      });

  /// The user deleted their post: it goes at once, without the placeholder
  /// others' deletions leave.
  Future<void> removePost(String postId) => db.transaction(() async {
    if (await post(postId) case final row?) await _replyGone(row);
    await (db.delete(db.posts)..where((p) => p.id.equals(postId))).go();
    await (db.delete(db.reactions)..where((r) => r.postId.equals(postId))).go();
    await (db.delete(db.files)..where((f) => f.postId.equals(postId))).go();
    await (db.delete(db.postLists)..where((l) => l.postId.equals(postId))).go();
  });

  /// Removes burn-on-read messages that burned by [now], for this reader or
  /// for everyone, so nothing of them stays cached.
  Future<void> removeBurnedPosts(DateTime now) async {
    final rows = await (db.select(
      db.posts,
    )..where((p) => p.type.equals(burnOnReadType))).get();
    for (final row in rows) {
      final ends = burnEnds(row.propsJson, row.metadataJson);
      final state = burnState(
        own: false,
        expireAt: ends.expireAt,
        maxExpireAt: ends.maxExpireAt,
        now: now,
      );
      if (state is BurnExpired) await removePost(row.id);
    }
  }

  /// Every recipient read the user's burn-on-read message: it burns for
  /// the sender too at [at].
  Future<void> setBurnExpiry(String postId, DateTime at) =>
      db.transaction(() async {
        final row = await post(postId);
        if (row == null || row.type != burnOnReadType) return;
        final metadata = jsonObjectOrEmpty(row.metadataJson);
        await (db.update(db.posts)..where((p) => p.id.equals(postId))).write(
          PostsCompanion(
            metadataJson: Value(
              jsonEncode({...metadata, 'expire_at': at.millisecondsSinceEpoch}),
            ),
          ),
        );
      });

  /// After "Mark as unread": the server's counts, and no automatic read
  /// until the channel is opened again.
  Future<void> applyMarkedUnread(api.ChannelMember member, {int? startedAt}) =>
      db.transaction(() async {
        final id = member.channelId;
        if (id == null) return;
        _changed(id);
        await dropChannelRead(id);
        final answer = startedAt == null
            ? myChannelCompanion(member)
            : _withMentions(
                myChannelCompanion(member),
                _missingFrom(id, startedAt, _messagesCounted[id]),
              );
        await db
            .into(db.myChannels)
            .insertOnConflictUpdate(
              answer.copyWith(manuallyUnread: const Value(true)),
            );
      });

  static const _recentEmojiKey = 'recent_emoji';

  /// Emoji the user picked lately, most recent first.
  Future<List<String>> recentEmoji() async {
    final stored = await db.syncText(_recentEmojiKey);
    return stored == null || stored.isEmpty ? const [] : stored.split(',');
  }

  Future<void> addRecentEmoji(Iterable<String> names) async {
    // Emoji names never contain commas.
    final updated = withRecentEmoji(await recentEmoji(), names);
    await db.setSyncText(_recentEmojiKey, updated.join(','));
  }

  Future<DraftRow?> draft(String channelId, String rootId) =>
      (db.select(db.drafts)..where(
            (d) => d.channelId.equals(channelId) & d.rootId.equals(rootId),
          ))
          .getSingleOrNull();

  Future<void> saveDraft(DraftsCompanion draft) =>
      db.into(db.drafts).insertOnConflictUpdate(draft);

  /// The user emptied or dropped a draft: the server's copy goes too,
  /// unless it changed elsewhere since this device last synced it.
  Future<void> deleteDraftHere(String channelId, String rootId) =>
      db.transaction(() async {
        final synced = (await draft(channelId, rootId))?.syncedAt;
        if (synced != null) {
          await db.setSyncInt(
            SyncKeys.draftDeleted(channelId, rootId),
            synced.millisecondsSinceEpoch,
          );
        }
        await deleteDraft(channelId, rootId);
      });

  Future<void> deleteDraft(String channelId, String rootId) =>
      (db.delete(db.drafts)..where(
            (d) => d.channelId.equals(channelId) & d.rootId.equals(rootId),
          ))
          .go();
}

const ephemeralType = 'system_ephemeral';

/// Ids of ephemeral messages made here from a command's answer.
const localEphemeralPrefix = 'local-ephemeral:';

/// `posts.send_state` of our own unsent posts.
abstract final class SendStates {
  static const pending = 'pending';
  static const failed = 'failed';
}

import 'package:drift/drift.dart';
import 'package:flutter/foundation.dart';
import 'package:matterleast/data/db/throttled_watch.dart';
import 'package:matterleast/data/server_db/server_database.dart';
import 'package:matterleast/data/views/channel_input.dart';
import 'package:matterleast/domain/channel_list.dart';
import 'package:matterleast/domain/preference_keys.dart';
import 'package:matterleast/domain/rail.dart';
import 'package:matterleast/domain/teams.dart';

/// The root screen's reads from one server database. Each is one batched
/// query, re-run at most every few hundred milliseconds while writes land,
/// and only passed on when its result changed.
class RootViews {
  RootViews(this.db);

  final ServerDatabase db;

  Stream<List<RailTeam>> railTeams() => throttledWatch(
    db.tableUpdates(
      TableUpdateQuery.onAllTables([
        db.teams,
        db.myTeams,
        db.channels,
        db.myChannels,
        db.threads,
        db.preferences,
        db.syncState,
        db.config,
      ]),
    ),
    _railTeams,
    interval: const Duration(milliseconds: 500),
  ).distinct(listEquals);

  Stream<ChannelList> channelList(String teamId) => throttledWatch(
    db.tableUpdates(
      TableUpdateQuery.onAllTables([
        db.teams,
        db.categories,
        db.categoryChannels,
        db.channels,
        db.myChannels,
        db.users,
        db.preferences,
        db.drafts,
        db.threads,
        db.threadTeams,
        db.syncState,
        db.config,
      ]),
    ),
    () => _channelList(teamId),
    interval: const Duration(milliseconds: 300),
    restWhenPaused: true,
  ).distinct();

  Future<List<RailTeam>> _railTeams() async {
    final teams = await db.select(db.teams).join([
      innerJoin(db.myTeams, db.myTeams.teamId.equalsExp(db.teams.id)),
    ]).get();
    final crt = await db.collapsedThreads();
    final postPriority = (await db.features()).postPriority;
    final channels = await _myChannels((c) => c.teamId.equals('').not());
    final synced = {
      for (final s in await (db.select(
        db.syncState,
      )..where((s) => s.key.like('${SyncKeys.channelsSince('')}%'))).get())
        s.key.substring(SyncKeys.channelsSince('').length),
    };
    final ordered = sortTeams([
      for (final row in teams)
        (
          id: row.readTable(db.teams).id,
          displayName: row.readTable(db.teams).displayName,
        ),
    ], await db.preference(Prefs.teamsOrder.$1, Prefs.teamsOrder.$2));
    final mine = {
      for (final row in teams)
        row.readTable(db.myTeams).teamId: row.readTable(db.myTeams),
    };
    final threads = crt
        ? await _followedThreadCounts()
        : const <String, ({int mentions, int unread})>{};
    final iconUpdates = {
      for (final row in teams)
        row.readTable(db.teams).id: row.readTable(db.teams).lastTeamIconUpdate,
    };
    return [
      for (final team in ordered)
        () {
          final own = channels.where(
            (c) => c.teamId == team.id && !c.input.archived,
          );
          final badge = teamBadge(
            channelsSynced: synced.contains(team.id),
            channelMentions: own
                .where((c) => !c.input.muted)
                .fold(
                  0,
                  (sum, c) =>
                      sum +
                      (crt ? c.input.mentionCountRoot : c.input.mentionCount),
                ),
            anyChannelUnread: own.any(
              (c) => !c.input.muted && unreadMessages(c.input, crt) > 0,
            ),
            teamMentions: crt
                ? mine[team.id]!.mentionCountRoot
                : mine[team.id]!.mentionCount,
            teamUnreadMessages: crt
                ? mine[team.id]!.msgCountRoot
                : mine[team.id]!.msgCount,
            threadMentions: threads[team.id]?.mentions ?? 0,
            anyThreadUnread: (threads[team.id]?.unread ?? 0) > 0,
            channelUrgent: own
                .where((c) => !c.input.muted)
                .fold(0, (sum, c) => sum + c.input.urgentMentionCount),
            postPriority: postPriority,
          );
          return RailTeam(
            id: team.id,
            displayName: team.displayName,
            unread: badge.unread,
            mentions: badge.mentions,
            urgent: badge.urgent,
            iconUpdate: iconUpdates[team.id],
          );
        }(),
    ];
  }

  /// What the server's unread counts should say per team, from the stored
  /// channels and followed threads.
  Future<Map<String, TeamCounts>> teamCounts() async {
    final crt = await db.collapsedThreads();
    final channels = await _myChannels((c) => c.teamId.equals('').not());
    final threads = crt
        ? await _followedThreadCounts()
        : const <String, ({int mentions, int unread})>{};
    final byTeam = <String, List<ChannelInput>>{};
    for (final c in channels) {
      (byTeam[c.teamId] ??= []).add(c.input);
    }
    final counts = <String, TeamCounts>{};
    for (final id in {...byTeam.keys, ...threads.keys}) {
      final own = channelCounts(byTeam[id] ?? const [], crt: crt);
      counts[id] = (
        messages: own.messages,
        mentions: own.mentions,
        threads: threads[id]?.unread ?? 0,
        threadMentions: threads[id]?.mentions ?? 0,
      );
    }
    return counts;
  }

  /// Per team, over the followed threads with replies in its live
  /// channels; mentions count only in unread threads, as the Threads entry
  /// does; direct and group messages belong to no team.
  Future<Map<String, ({int mentions, int unread})>>
  _followedThreadCounts() async {
    final rows =
        await (db.select(db.threads).join([
              innerJoin(
                db.channels,
                db.channels.id.equalsExp(db.threads.channelId),
              ),
            ])..where(
              db.threads.isFollowing.equals(true) &
                  db.threads.replyCount.isBiggerThanValue(0) &
                  db.channels.deleteAt.isNull() &
                  db.channels.teamId.equals('').not(),
            ))
            .get();
    final counts = <String, ({int mentions, int unread})>{};
    for (final row in rows) {
      final t = row.readTable(db.threads);
      final team = row.readTable(db.channels).teamId;
      final before = counts[team] ?? (mentions: 0, unread: 0);
      counts[team] = (
        mentions:
            before.mentions + (t.unreadReplies > 0 ? t.unreadMentions : 0),
        unread: before.unread + (t.unreadReplies > 0 ? 1 : 0),
      );
    }
    return counts;
  }

  Future<List<({String teamId, ChannelInput input})>> _myChannels(
    Expression<bool> Function($ChannelsTable c) filter,
  ) async {
    final rows = await (db.select(db.channels)..where(filter)).join([
      innerJoin(
        db.myChannels,
        db.myChannels.channelId.equalsExp(db.channels.id),
      ),
    ]).get();
    return [
      for (final row in rows)
        (
          teamId: row.readTable(db.channels).teamId,
          input: channelInputOf(
            row.readTable(db.channels),
            row.readTable(db.myChannels),
          ),
        ),
    ];
  }

  Future<ChannelList> _channelList(String teamId) async {
    final myId = await db.syncText(SyncKeys.currentUserId) ?? '';
    final team = await (db.select(
      db.teams,
    )..where((t) => t.id.equals(teamId))).getSingleOrNull();
    final categories =
        await (db.select(db.categories)
              ..where((c) => c.teamId.equals(teamId))
              ..orderBy([(c) => OrderingTerm.asc(c.sortOrder)]))
            .get();
    final links =
        await (db.select(db.categoryChannels)
              ..where(
                (cc) => cc.categoryId.isIn([for (final c in categories) c.id]),
              )
              ..orderBy([(cc) => OrderingTerm.asc(cc.sortOrder)]))
            .get();
    final channels = {
      for (final c in await _myChannels(
        (c) => c.teamId.equals(teamId) | c.teamId.equals(''),
      ))
        c.input.id: c.input,
    };
    final partnerIds = {
      myId,
      for (final c in channels.values)
        if (c.type == 'D') ?directPartnerId(c.name, myId),
    };
    final users = await db.usersById(partnerIds);
    final people = {for (final u in users) u.id: u.person};
    final pictureUpdates = {for (final u in users) u.id: ?u.lastPictureUpdate};
    final hidden =
        await (db.select(db.preferences)..where(
              (p) =>
                  p.category.isIn([
                    Prefs.directChannelShow,
                    Prefs.groupChannelShow,
                  ]) &
                  p.value.equals('false'),
            ))
            .get();
    final drafts =
        await (db.select(db.drafts)..where(
              (d) =>
                  d.channelId.isIn(channels.keys) &
                  d.rootId.equals('') &
                  (d.message.equals('').not() | d.files.equals('[]').not()),
            ))
            .get();
    final crt = await db.collapsedThreads();
    final unreadThreads = crt ? await _unreadThreads(teamId) : 0;
    final viewTimes = <String, DateTime>{};
    for (final p
        in await (db.select(db.preferences)..where(
              (p) => p.category.isIn([
                Prefs.channelOpenTime,
                Prefs.channelViewTime,
              ]),
            ))
            .get()) {
      final at = int.tryParse(p.value);
      if (at == null) continue;
      final time = DateTime.fromMillisecondsSinceEpoch(at, isUtc: true);
      final known = viewTimes[p.name];
      if (known == null || time.isAfter(known)) viewTimes[p.name] = time;
    }
    return buildChannelList(
      ChannelListSource(
        postPriority: (await db.features()).postPriority,
        myId: myId,
        teamName: team?.displayName ?? '',
        categories: [
          for (final c in categories)
            (
              id: c.id,
              type: c.type,
              displayName: c.displayName,
              sorting: c.sorting,
              muted: c.muted,
              collapsed: c.collapsed,
            ),
        ],
        channelIdsByCategory: {
          for (final c in categories)
            c.id: [
              for (final link in links)
                if (link.categoryId == c.id) link.channelId,
            ],
        },
        channels: channels,
        people: people,
        pictureUpdates: pictureUpdates,
        hiddenDirect: {
          for (final p in hidden)
            if (p.category == Prefs.directChannelShow) p.name,
        },
        hiddenGroups: {
          for (final p in hidden)
            if (p.category == Prefs.groupChannelShow) p.name,
        },
        draftChannels: {for (final d in drafts) d.channelId},
        collapsedThreads: crt,
        unreadThreads: unreadThreads,
        nameFormat: await db.nameFormat(),
        directLimit:
            int.tryParse(
              await db.preference(Prefs.directLimit.$1, Prefs.directLimit.$2) ??
                  '',
            ) ??
            defaultDirectLimit,
        viewTimes: viewTimes,
        synced: await db.syncInt(SyncKeys.channelsSince(teamId)) != null,
      ),
    );
  }

  Future<int> _unreadThreads(String teamId) async {
    final count = db.threads.rootId.count();
    final query =
        db.selectOnly(db.threads).join([
            innerJoin(
              db.threadTeams,
              db.threadTeams.rootId.equalsExp(db.threads.rootId),
              useColumns: false,
            ),
          ])
          ..addColumns([count])
          ..where(
            db.threadTeams.teamId.isIn([teamId, '']) &
                db.threads.isFollowing.equals(true) &
                db.threads.unreadReplies.isBiggerThanValue(0),
          );
    return (await query.getSingle()).read(count) ?? 0;
  }
}

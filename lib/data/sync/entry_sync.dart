import 'dart:async';

import 'package:drift/drift.dart';
import 'package:matterleast/api/api_error.dart';
import 'package:matterleast/api/generated/export.dart' as api;
import 'package:matterleast/api/server_api.dart';
import 'package:matterleast/data/server_db/server_database.dart';
import 'package:matterleast/data/store/server_store.dart';
import 'package:matterleast/data/sync/draft_sync.dart';
import 'package:matterleast/data/sync/read_reports.dart';
import 'package:matterleast/data/sync/scheduled_sync.dart';
import 'package:matterleast/data/sync/sync_runner.dart';
import 'package:matterleast/data/users/user_loader.dart';
import 'package:matterleast/data/views/root_views.dart';
import 'package:matterleast/domain/permissions.dart';
import 'package:matterleast/domain/preference_keys.dart';
import 'package:matterleast/domain/rail.dart';
import 'package:matterleast/domain/server_features.dart';
import 'package:matterleast/domain/teams.dart';
import 'package:matterleast/log.dart';

/// Brings a server's database up to date after sign-in, at launch and after
/// the WebSocket lost events: the entry data and the current team's
/// channels first, everything else behind it at lower priority.
class EntrySync {
  EntrySync({
    required this.server,
    required this.store,
    required this.runner,
    required this.users,
    this.drafts,
    this.scheduled,
    DateTime Function()? clock,
  }) : _clock = clock ?? (() => DateTime.now().toUtc());

  final ServerApi server;
  final ServerStore store;
  final SyncRunner runner;
  final UserLoader users;
  final DraftSync? drafts;
  final ScheduledSync? scheduled;
  final DateTime Function() _clock;

  ServerDatabase get _db => store.db;
  api.MattermostClient get _client => server.client;

  /// Resolves when the entry data and the current team are stored; the
  /// deferred work keeps running behind it. With [light], as after a short
  /// reconnect, other teams are fetched only when their unread counts
  /// changed. With [rerun], as after lost events, a run that already started
  /// is not enough.
  Future<void> run({
    bool quiet = false,
    bool light = false,
    bool rerun = false,
  }) => runner.enqueue(
    SyncJob(
      key: 'entry',
      priority: SyncPriority.p0,
      timeout: const Duration(seconds: 60),
      quiet: quiet,
      rerun: rerun,
      run: () => _entry(light: light, rerun: rerun),
    ),
  );

  /// The unread counts and threads the last [run] left loading behind it;
  /// fails when they didn't all arrive.
  Future<void> get behind => _behind;
  var _behind = Future<void>.value();

  /// Channels, memberships and categories of [teamId], e.g. when the user
  /// switches to it.
  Future<void> refreshTeam(
    String teamId, {
    SyncPriority priority = SyncPriority.p0,
  }) => runner.enqueue(
    SyncJob(key: 'team:$teamId', priority: priority, run: () => _team(teamId)),
  );

  /// The server's enabled webapp plugins, as far as it lets us see them.
  Future<void> refreshPlugins() => runner.enqueue(
    SyncJob(
      key: 'plugins',
      priority: SyncPriority.p2,
      visible: false,
      run: _plugins,
    ),
  );

  /// The channel's member count, e.g. after someone joined or left.
  Future<void> channelStats(String channelId, {Object? owner}) =>
      runner.enqueue(
        SyncJob(
          key: 'channel-stats:$channelId',
          owner: owner,
          visible: false,
          run: () async {
            final stats = await server.call(
              () => _client.channels.getChannelStats(channelId: channelId),
            );
            if (stats.memberCount case final count?) {
              await store.applyChannelStats(channelId, count);
            }
          },
        ),
      );

  /// Stores a team the user just joined (or that was restored while they
  /// are in it), then its channels and roles.
  Future<void> joinedTeam(String teamId) => runner.enqueue(
    SyncJob(
      key: 'join:$teamId',
      run: () async {
        final api.TeamMember member;
        try {
          member = await server.call(
            () => _client.teams.getTeamMember(teamId: teamId, userId: 'me'),
          );
        } on ServerError catch (e) {
          if (e.statusCode == 403 || e.statusCode == 404) return;
          rethrow;
        }
        if (member.deleteAt != null) return;
        final team = await server.call(
          () => _client.teams.getTeam(teamId: teamId),
        );
        await store.applyTeams([team], [member]);
        unawaited(ensureRoles([member.roles ?? '']).catchError((Object _) {}));
        unawaited(
          refreshTeam(
            teamId,
            priority: SyncPriority.p1,
          ).catchError((Object _) {}),
        );
      },
    ),
  );

  Future<void> _entry({required bool light, required bool rerun}) async {
    // First, so the answers below already have what was read.
    await ReadReports(server: server, store: store).flush();
    final started = _clock();
    final config = server.clientConfig();
    final license = server.clientLicense();
    final preferences = server.call(
      () => _client.preferences.getPreferences(userId: 'me'),
    );
    final me = server.call(() => _client.users.getUser(userId: 'me'));
    final teams = server.call(
      () => _client.teams.getTeamsForUser(userId: 'me'),
    );
    final members = server.call(
      () => _client.teams.getTeamMembersForUser(userId: 'me'),
    );
    await Future.wait<Object?>([
      config,
      license,
      preferences,
      me,
      teams,
      members,
    ]);
    await store.applyEntry(
      config: await config,
      license: await license,
      preferences: await preferences,
      me: await me,
      teams: await teams,
      members: await members,
    );

    final joined = await _joinedTeams();
    final teamId = pickCurrentTeam(
      joined,
      current: await _db.syncText(SyncKeys.currentTeamId),
      teamsOrder: await _db.preference(
        Prefs.teamsOrder.$1,
        Prefs.teamsOrder.$2,
      ),
    );
    if (teamId != null) {
      await store.setCurrentTeam(teamId);
      await _team(teamId);
    }
    await _db.setSyncInt(SyncKeys.lastFullSync, started.millisecondsSinceEpoch);
    _behind = _deferred(
      teamId,
      (await me).roles ?? '',
      light: light,
      rerun: rerun,
    )..ignore();
  }

  Future<List<TeamName>> _joinedTeams() async {
    final rows = await _db.select(_db.teams).join([
      innerJoin(_db.myTeams, _db.myTeams.teamId.equalsExp(_db.teams.id)),
    ]).get();
    return [
      for (final row in rows)
        (
          id: row.readTable(_db.teams).id,
          displayName: row.readTable(_db.teams).displayName,
        ),
    ];
  }

  Future<void> _team(String teamId) async {
    final started = store.generation;
    final since = await _db.syncInt(SyncKeys.channelsSince(teamId)) ?? 0;
    final channels = server.call(
      () => _client.channels.getChannelsForTeamForUser(
        userId: 'me',
        teamId: teamId,
        includeDeleted: true,
        lastDeleteAt: since,
      ),
    );
    final members = server.call(
      () => _client.channels.getChannelMembersForUser(
        userId: 'me',
        teamId: teamId,
      ),
    );
    final categories = server.call(
      () => _client.channels.getSidebarCategoriesForTeamForUser(
        userId: 'me',
        teamId: teamId,
      ),
    );
    await Future.wait<Object?>([channels, members, categories]);
    await store.applyTeamChannels(
      teamId: teamId,
      channels: await channels,
      members: await members,
      categories: await categories,
      startedAt: started,
    );
  }

  Future<void> _deferred(
    String? currentTeam,
    String myRoles, {
    required bool light,
    required bool rerun,
  }) {
    Future<void> later(
      String key,
      SyncPriority priority,
      Future<void> Function() run,
    ) => runner.enqueue(
      SyncJob(key: key, priority: priority, rerun: rerun, run: run),
    )..ignore();

    later('profiles', SyncPriority.p1, _directProfiles);
    final state = [
      later(
        'team_unreads',
        SyncPriority.p1,
        () => _unreadTeams(skip: currentTeam, all: !light),
      ),
      if (currentTeam != null)
        later(
          'threads:$currentTeam',
          SyncPriority.p1,
          () => _threads(currentTeam),
        ),
    ];
    if (currentTeam != null) {
      if (drafts case final drafts?) {
        later(
          'drafts:$currentTeam',
          SyncPriority.p2,
          () => drafts.pull(currentTeam),
        );
      }
      if (scheduled case final scheduled?) {
        later(
          'scheduled:$currentTeam',
          SyncPriority.p2,
          () => scheduled.fetch(currentTeam),
        );
      }
    }
    later('burned', SyncPriority.p3, () => store.removeBurnedPosts(_clock()));
    later('roles', SyncPriority.p3, () => _roles(myRoles));
    refreshPlugins().ignore();
    return Future.wait(state);
  }

  Future<void> _plugins() async {
    if (!(await _db.features()).pluginsAllowed) {
      await store.applyPlugins(const []);
      return;
    }
    final List<api.PluginManifestWebapp> plugins;
    try {
      plugins = await server.call(_client.plugins.getWebappPlugins);
    } on ApiError catch (e) {
      if (!endpointUnavailable(e, refusalMeansAbsent: true)) rethrow;
      await store.applyPlugins(const []);
      return;
    }
    await store.applyPlugins(plugins);
  }

  /// The server's unread counts, then the channels and followed threads of
  /// the teams where they differ from what is stored, plus [also]. At
  /// entry every team but the current one ([skip]) is fetched with [all].
  /// The foreground sync and the background check share it.
  Future<void> refreshUnreadTeams({String? also}) => runner.enqueue(
    SyncJob(
      key: 'team_unreads',
      priority: SyncPriority.p1,
      rerun: true,
      run: () async {
        await ReadReports(server: server, store: store).flush();
        await _unreadTeams(also: also);
      },
    ),
  );

  Future<void> _unreadTeams({
    String? skip,
    String? also,
    bool all = false,
  }) async {
    final unreads = await server.call(
      () => _client.teams.getTeamsUnreadForUser(
        userId: 'me',
        includeCollapsedThreads: true,
      ),
    );
    await store.applyTeamUnreads(unreads);
    final crt = await _db.collapsedThreads();
    final synced = {
      for (final s in await (_db.select(
        _db.syncState,
      )..where((s) => s.key.like('${SyncKeys.channelsSince('')}%'))).get())
        s.key.substring(SyncKeys.channelsSince('').length),
    };
    final stale = staleTeams(
      server: {
        for (final u in unreads)
          ?u.teamId: (
            messages: (crt ? u.msgCountRoot : u.msgCount) ?? 0,
            mentions: (crt ? u.mentionCountRoot : u.mentionCount) ?? 0,
            threads: crt ? u.threadCount ?? 0 : 0,
            threadMentions: crt ? u.threadMentionCount ?? 0 : 0,
          ),
      },
      local: await RootViews(_db).teamCounts(),
      unsynced: {
        for (final u in unreads)
          if (u.teamId case final id? when !synced.contains(id)) id,
      },
    );
    final every = all
        ? [for (final t in await _joinedTeams()) t.id]
        : <String>[];
    final channels = {...stale.channels, ...every, ?also}..remove(skip);
    final threads = {...stale.threads, ...every, ?also}..remove(skip);
    await Future.wait([
      for (final team in channels) _team(team),
      for (final team in threads) _threads(team),
    ]);
  }

  /// Profiles of direct message partners we don't have yet, so their rows
  /// show a name and presence.
  Future<void> _directProfiles() async {
    final myId = await _db.syncText(SyncKeys.currentUserId);
    if (myId == null) return;
    final direct = await (_db.select(
      _db.channels,
    )..where((c) => c.type.equals('D'))).get();
    await users.ensure([
      for (final c in direct) ?directPartnerId(c.name, myId),
    ]);
  }

  Future<void> _threads(String teamId) async {
    if (!await _db.collapsedThreads()) return;
    final started = store.generation;
    final threads = await server.call(
      () => _client.threads.getUserThreads(
        userId: 'me',
        teamId: teamId,
        unread: true,
        perPage: unreadThreadsPage,
      ),
    );
    await store.applyThreads(
      teamId,
      threads.threads,
      allUnread: true,
      startedAt: started,
    );
  }

  /// Every role the user holds, fetched again: permissions may have
  /// changed while events were missed.
  Future<void> _roles(String myRoles) async {
    final names = roleNames([
      myRoles,
      for (final t in await _db.select(_db.myTeams).get()) t.roles,
      for (final c in await _db.select(_db.myChannels).get()) c.roles,
    ]);
    await _fetchRoles(names);
  }

  /// Fetches the permissions of the roles in [roleStrings] that aren't
  /// stored yet, such as those of a membership that just changed.
  Future<void> ensureRoles(Iterable<String> roleStrings) async {
    final missing = roleNames(roleStrings).difference(await store.roleNames());
    if (missing.isEmpty) return;
    final key = (missing.toList()..sort()).join(' ');
    await runner.enqueue(
      SyncJob(
        key: 'roles:$key',
        priority: SyncPriority.p1,
        run: () => _fetchRoles(missing),
      ),
    );
  }

  Future<void> _fetchRoles(Set<String> names) async {
    if (names.isEmpty) return;
    try {
      await store.applyRoles(
        await server.call(
          () => _client.roles.getRolesByNames(body: names.toList()),
        ),
      );
    } on ApiError catch (e) {
      Log.warn('sync', 'Roles not loaded', e);
    }
  }
}

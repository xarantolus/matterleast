import 'package:drift/drift.dart';
import 'package:drift_flutter/drift_flutter.dart';
import 'package:matterleast/api/generated/export.dart'
    show ChannelBanner, ChannelNotifyProps, FileInfo, PostPriority, Timezone;
import 'package:matterleast/data/db/json_columns.dart';
import 'package:matterleast/data/db/millis.dart';
import 'package:matterleast/data/server_db/server_config.dart';
import 'package:matterleast/data/server_db/server_database.steps.dart';
import 'package:matterleast/data/server_db/tables.dart';
import 'package:matterleast/domain/people.dart';
import 'package:matterleast/domain/preference_keys.dart';
import 'package:matterleast/domain/server_features.dart';
import 'package:matterleast/domain/teams.dart';
import 'package:path/path.dart' as p;

part 'server_database.g.dart';

/// Keys of the `sync_state` table.
abstract final class SyncKeys {
  static const currentUserId = 'current_user_id';
  static const currentTeamId = 'current_team_id';
  static const lastFullSync = 'last_full_sync';
  static String channelsSince(String teamId) => 'channels_since:$teamId';

  /// Up to when a thread's edits and deletions were received.
  static String threadUpdatesSince(String rootId) =>
      'thread_updates_since:$rootId';

  /// The search terms that find the user's mentions, kept with the user.
  static const mentionTerms = 'mention_terms';

  /// When a post list (`mentions`, `saved`, `threads`) was last fetched.
  static String listFetchedAt(String list) => 'list_fetched_at:$list';

  /// The signed-in user's system roles, space-separated as the server sends
  /// them.
  static const currentUserRoles = 'current_user_roles';

  /// How the signed-in user signs in: empty for email or username and
  /// password, else `ldap`, `saml`, `gitlab`, `google`, `office365` or
  /// `openid`.
  static const currentUserAuthService = 'current_user_auth_service';

  /// The signed-in user's account notification settings, as JSON.
  static const accountNotifyProps = 'account_notify_props';

  /// Watermark for `bookmarks?bookmarks_since=`: the newest change received
  /// for a channel's bookmarks.
  static String bookmarksSince(String channelId) =>
      'bookmarks_since:$channelId';

  /// Reads the server hasn't confirmed, by channel and by thread root.
  static const channelRead = 'read_report:channel:';
  static const threadRead = 'read_report:thread:';

  /// The channel the user last opened in a team.
  static String lastChannel(String teamId) => 'last_channel:$teamId';

  /// A draft deleted here while the server may still have it, holding the
  /// server's `update_at` of the copy it last confirmed.
  static String draftDeleted(String channelId, String rootId) =>
      '$draftDeletedPrefix$channelId:$rootId';
  static const draftDeletedPrefix = 'draft_deleted:';
}

/// Everything cached for one server. One file per server, so logging out is
/// a file delete and one server's writes never wake another's watchers.
@DriftDatabase(
  tables: [
    Users,
    Teams,
    MyTeams,
    Channels,
    MyChannels,
    Categories,
    CategoryChannels,
    Posts,
    PostRanges,
    Reactions,
    Files,
    Threads,
    ThreadTeams,
    ThreadSync,
    CustomEmoji,
    Preferences,
    Roles,
    Drafts,
    ScheduledPosts,
    Outbox,
    PostLists,
    SearchHistory,
    ViewStates,
    SyncState,
    Config,
    ChannelBookmarks,
    ProfileFields,
    ProfileValues,
  ],
)
class ServerDatabase extends _$ServerDatabase {
  ServerDatabase(super.connection);

  /// Opens (or connects to) the shared isolate for the file at [path], named
  /// like `server-1a2b3c4d-chat_example_com.sqlite`. Short-lived background
  /// engines open a connection of their own ([shared] false): a shared
  /// database lives in the engine that opened it first and would go with it.
  factory ServerDatabase.open(String path, {bool shared = true}) =>
      ServerDatabase(
        driftDatabase(
          name: p.basename(path),
          native: DriftNativeOptions(
            databasePath: () async => path,
            shareAcrossIsolates: shared,
            setup: configureConnection,
          ),
        ),
      );

  @override
  int get schemaVersion => 9;

  @override
  MigrationStrategy get migration => MigrationStrategy(
    onUpgrade: stepByStep(
      from1To2: (m, schema) async {
        await m.addColumn(schema.channels, schema.channels.memberCount);
        await m.addColumn(schema.posts, schema.posts.participantIdsJson);
      },
      from2To3: (m, schema) async {
        await m.addColumn(schema.posts, schema.posts.decodeProblem);
      },
      from3To4: (m, schema) async {
        await m.addColumn(schema.users, schema.users.roles);
      },
      from4To5: (m, schema) async {
        await m.addColumn(schema.drafts, schema.drafts.syncedAt);
        await m.createTable(schema.scheduledPosts);
        await m.createIndex(schema.scheduledPostsByChannel);
      },
      from5To6: (m, schema) async {
        await m.createTable(schema.channelBookmarks);
        await m.createIndex(schema.bookmarksByChannel);
        await m.createTable(schema.profileFields);
        await m.createTable(schema.profileValues);
      },
      // Edit-history copies were stored as messages and are never re-sent.
      from6To7: (m, schema) async {
        await m.database.customStatement(
          "DELETE FROM posts WHERE original_id != ''",
        );
      },
      from7To8: (m, schema) async {
        await m.addColumn(schema.channels, schema.channels.bannerInfo);
      },
      from8To9: (m, schema) async {
        await m.addColumn(schema.postRanges, schema.postRanges.confirmed);
      },
    ),
  );

  /// The signed-in user, once [ServerStore.applyMe] has run.
  Stream<UserRow?> watchMe() {
    final query = select(users).join([
      innerJoin(
        syncState,
        syncState.valueText.equalsExp(users.id) &
            syncState.key.equals(SyncKeys.currentUserId),
      ),
    ]);
    return query.watchSingleOrNull().map((row) => row?.readTable(users));
  }

  Future<String?> preference(String category, String name) async =>
      (await (select(preferences)..where(
                (p) => p.category.equals(category) & p.name.equals(name),
              ))
              .getSingleOrNull())
          ?.value;

  /// What the server offers, from the stored config, licence and plugins.
  Future<ServerFeatures> features() async =>
      _features(await select(config).get());

  Stream<ServerFeatures> watchFeatures() =>
      select(config).watch().map(_features.call).distinct();

  final _features = _Features();

  /// Whether replies are counted per thread for this user on this server.
  Future<bool> collapsedThreads() async => collapsedThreadsOn(
    (await features()).collapsedThreads,
    await preference(Prefs.collapsedThreads.$1, Prefs.collapsedThreads.$2),
  );

  /// The server time of the newest message stored in the thread of
  /// [rootId], else in [channelId] (also as the channel reports it), else
  /// anywhere. Our own [unsent] messages count only when asked. Times
  /// written here are taken from this, never from the device clock, which
  /// can be off.
  Future<DateTime?> newestPostAt({
    String? channelId,
    String? rootId,
    bool unsent = false,
  }) async {
    final newest = posts.createAt.max();
    final query = selectOnly(posts)
      ..addColumns([newest])
      ..where(
        (unsent ? const Constant(true) : posts.sendState.isNull()) &
            (rootId != null
                ? posts.rootId.equals(rootId) | posts.id.equals(rootId)
                : channelId != null
                ? posts.channelId.equals(channelId)
                : const Constant(true)),
      );
    var at = await query.map((row) => row.read(newest)).getSingle();
    if (rootId != null) {
      final last = (await (select(
        threads,
      )..where((t) => t.rootId.equals(rootId))).getSingleOrNull())?.lastReplyAt;
      final lastMs = last?.millisecondsSinceEpoch;
      if (lastMs != null && (at == null || lastMs > at)) at = lastMs;
    } else if (channelId != null) {
      final last = (await (select(
        channels,
      )..where((c) => c.id.equals(channelId))).getSingleOrNull())?.lastPostAt;
      final lastMs = last?.millisecondsSinceEpoch;
      if (lastMs != null && (at == null || lastMs > at)) at = lastMs;
    }
    return at == null
        ? null
        : DateTime.fromMillisecondsSinceEpoch(at, isUtc: true);
  }

  /// How people are named: the server's setting when locked, else the
  /// user's preference.
  Future<NameFormat> nameFormat() async {
    final features = await this.features();
    if (features.nameDisplayLocked) return NameFormat.of(features.nameDisplay);
    return NameFormat.of(
      await preference(Prefs.nameFormat.$1, Prefs.nameFormat.$2) ??
          features.nameDisplay,
    );
  }

  /// One preference's value as it changes; null while it isn't set.
  Stream<String?> watchPreference((String, String) key) =>
      (select(preferences)
            ..where((p) => p.category.equals(key.$1) & p.name.equals(key.$2)))
          .watchSingleOrNull()
          .map((p) => p?.value)
          .distinct();

  /// One sync-state text as it changes.
  Stream<String?> watchSyncText(String key) =>
      (select(syncState)..where((s) => s.key.equals(key)))
          .watchSingleOrNull()
          .map((s) => s?.valueText)
          .distinct();

  Future<String?> syncText(String key) async => (await (select(
    syncState,
  )..where((s) => s.key.equals(key))).getSingleOrNull())?.valueText;

  Future<int?> syncInt(String key) async => (await (select(
    syncState,
  )..where((s) => s.key.equals(key))).getSingleOrNull())?.valueInt;

  Future<void> setSyncText(String key, String? value) => into(syncState)
      .insertOnConflictUpdate(
        SyncStateCompanion.insert(key: key, valueText: Value(value)),
      );

  Future<void> setSyncInt(String key, int? value) => into(syncState)
      .insertOnConflictUpdate(
        SyncStateCompanion.insert(key: key, valueInt: Value(value)),
      );
}

class _Features {
  final _decode = FeaturesDecoder();
  ServerFeatures call(List<ConfigRow> rows) =>
      _decode([for (final r in rows) (key: r.key, json: r.json)]);
}

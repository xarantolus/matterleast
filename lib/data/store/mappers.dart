import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:matterleast/api/generated/export.dart' as api;
import 'package:matterleast/api/json/broken_posts.dart';
import 'package:matterleast/data/db/json_columns.dart';
import 'package:matterleast/data/server_db/server_database.dart';
import 'package:matterleast/domain/server_link.dart';
import 'package:matterleast/log.dart';

/// Pure mappings from API models to table companions. Fields the server did
/// not send stay absent, so an upsert never erases a known value.

Value<T> _opt<T extends Object>(T? value) =>
    value == null ? const Value.absent() : Value(value);

/// Pure: whether a post as the server sent it may replace the stored copy.
/// A deleted post stays deleted, unless the deletion was only concluded from
/// an answer without it, which leaves no update time; and an answer made before a newer edit
/// (or reaction, which moves the server's `update_at` too) must not undo it.
/// Equal times pass: replies and previews change without moving it.
bool postIsCurrent({
  required DateTime? storedUpdateAt,
  required DateTime? storedDeleteAt,
  required DateTime? incomingUpdateAt,
}) {
  if (storedDeleteAt != null) return storedUpdateAt == null;
  if (storedUpdateAt == null || incomingUpdateAt == null) return true;
  return !incomingUpdateAt.isBefore(storedUpdateAt);
}

/// Pure: stored post metadata with [ack] added, or with its user's
/// acknowledgement taken out; everything else stays as it was.
String metadataWithAcknowledgement(
  String? metadataJson,
  api.PostAcknowledgement ack, {
  required bool added,
}) {
  Object? decoded;
  try {
    decoded = metadataJson == null ? null : jsonDecode(metadataJson);
  } on FormatException {
    decoded = null;
  }
  final metadata = decoded is Map<String, Object?>
      ? {...decoded}
      : <String, Object?>{};
  final others = [
    for (final a in api.PostMetadata.fromJson(metadata).acknowledgements)
      if (a.userId != ack.userId) a,
  ];
  metadata['acknowledgements'] = [...others, if (added) ack];
  return storedJson(metadata);
}

/// Whether [metadata] carries what the server fetched from a linked page:
/// its OpenGraph card or the image itself. Without it the server sends a
/// bare `link` embed, or none.
bool _hasPreview(Map<String, Object?> metadata) =>
    (metadata['embeds'] is List) &&
    (metadata['embeds']! as List).any(
      (e) => e is Map && (e['type'] == 'opengraph' || e['type'] == 'image'),
    );

bool _hasValues(Map<String, Object?> metadata) =>
    switch (metadata['property_values']) {
      final List<Object?> values => values.isNotEmpty,
      _ => false,
    };

Map<String, Object?>? _jsonObject(String? json) {
  if (json == null) return null;
  try {
    final decoded = jsonDecode(json);
    return decoded is Map<String, Object?> ? decoded : null;
  } on FormatException {
    return null;
  }
}

/// Pure: the metadata to store for a new copy of a post whose text is
/// unchanged. The server answers with no preview when fetching the linked
/// page timed out, and with it again on a later request; a preview already
/// stored stays meanwhile, with the image sizes it needs, so the card
/// doesn't vanish and come back under the reader. Attribute values stay
/// when the new copy carries none (live events don't hydrate them). Null
/// when [incoming] stays as it is.
String? metadataKeepingExtras({
  required String incoming,
  required String? stored,
}) {
  final now = _jsonObject(incoming);
  final was = _jsonObject(stored);
  if (now == null || was == null) return null;
  final keepPreview = !_hasPreview(now) && _hasPreview(was);
  final keepValues =
      !_hasValues(now) &&
      now['property_values_unavailable'] != true &&
      _hasValues(was);
  if (!keepPreview && !keepValues) return null;
  return storedJson({
    ...now,
    if (keepPreview) ...{
      'embeds': was['embeds'],
      'images': {
        if (was['images'] case final Map<String, Object?> images) ...images,
        if (now['images'] case final Map<String, Object?> images) ...images,
      },
    },
    if (keepValues) 'property_values': was['property_values'],
  });
}

UsersCompanion userCompanion(api.User u) => UsersCompanion(
  id: Value(u.id!),
  username: Value(u.username ?? ''),
  nickname: _opt(u.nickname),
  firstName: _opt(u.firstName),
  lastName: _opt(u.lastName),
  position: _opt(u.position),
  locale: _opt(u.locale),
  isBot: Value(u.isBot ?? false),
  roles: Value(u.roles ?? ''),
  updateAt: _opt(u.updateAt),
  deleteAt: Value(u.deleteAt),
  lastPictureUpdate: _opt(u.lastPictureUpdate?.millisecondsSinceEpoch),
  timezone: _opt(u.timezone),
  props: _opt(u.props),
);

TeamsCompanion teamCompanion(api.Team t) => TeamsCompanion(
  id: Value(t.id!),
  name: Value(t.name ?? ''),
  displayName: Value(t.displayName ?? t.name ?? ''),
  type: Value(t.type ?? 'O'),
  description: _opt(t.description),
  updateAt: _opt(t.updateAt),
  deleteAt: Value(t.deleteAt),
  lastTeamIconUpdate: _opt(t.lastTeamIconUpdate?.millisecondsSinceEpoch),
);

MyTeamsCompanion myTeamCompanion(api.TeamMember m) =>
    MyTeamsCompanion(teamId: Value(m.teamId!), roles: _opt(m.roles));

ChannelsCompanion channelCompanion(api.Channel c) => ChannelsCompanion(
  id: Value(c.id!),
  teamId: Value(c.teamId ?? ''),
  type: Value(c.type ?? 'O'),
  name: Value(c.name ?? ''),
  displayName: Value(c.displayName ?? ''),
  header: _opt(c.header),
  purpose: _opt(c.purpose),
  creatorId: _opt(c.creatorId),
  createAt: _opt(c.createAt),
  updateAt: _opt(c.updateAt),
  deleteAt: Value(c.deleteAt),
  lastPostAt: _opt(c.lastPostAt),
  lastRootPostAt: _opt(c.lastRootPostAt),
  totalMsgCount: _opt(c.totalMsgCount),
  totalMsgCountRoot: _opt(c.totalMsgCountRoot),
  shared: _opt(c.shared),
  groupConstrained: _opt(c.groupConstrained),
  bannerInfo: Value(c.bannerInfo),
);

/// [incoming] with the last-post times raised to what is stored, since any
/// stored post moves them; with [counts], for an answer that may be older
/// than the row, the message counts too.
ChannelsCompanion channelKeepingNewer(
  ChannelsCompanion incoming,
  ChannelRow? stored, {
  bool counts = true,
}) {
  if (stored == null) return incoming;
  Value<DateTime?> later(Value<DateTime?> value, DateTime? was) =>
      value.present &&
          was != null &&
          (value.value == null || was.isAfter(value.value!))
      ? Value(was)
      : value;
  Value<int> more(Value<int> value, int was) =>
      value.present && was > value.value ? Value(was) : value;
  return incoming.copyWith(
    lastPostAt: later(incoming.lastPostAt, stored.lastPostAt),
    lastRootPostAt: later(incoming.lastRootPostAt, stored.lastRootPostAt),
    totalMsgCount: counts
        ? more(incoming.totalMsgCount, stored.totalMsgCount)
        : incoming.totalMsgCount,
    totalMsgCountRoot: counts
        ? more(incoming.totalMsgCountRoot, stored.totalMsgCountRoot)
        : incoming.totalMsgCountRoot,
  );
}

/// [incoming] without the read state, for a channel read or changed here
/// after the answer was asked for.
MyChannelsCompanion myChannelKeepingReadState(MyChannelsCompanion incoming) =>
    incoming.copyWith(
      lastViewedAt: const Value.absent(),
      msgCount: const Value.absent(),
      msgCountRoot: const Value.absent(),
      mentionCount: const Value.absent(),
      mentionCountRoot: const Value.absent(),
      urgentMentionCount: const Value.absent(),
    );

MyChannelsCompanion myChannelCompanion(api.ChannelMember m) =>
    MyChannelsCompanion(
      channelId: Value(m.channelId!),
      roles: _opt(m.roles),
      lastViewedAt: _opt(m.lastViewedAt),
      msgCount: _opt(m.msgCount),
      msgCountRoot: _opt(m.msgCountRoot),
      mentionCount: _opt(m.mentionCount),
      mentionCountRoot: _opt(m.mentionCountRoot),
      urgentMentionCount: _opt(m.urgentMentionCount),
      notifyProps: _opt(m.notifyProps),
      lastUpdateAt: _opt(m.lastUpdateAt),
    );

CategoriesCompanion categoryCompanion(
  api.SidebarCategoryWithChannels c,
  int order,
) => CategoriesCompanion(
  id: Value(c.id!),
  teamId: Value(c.teamId ?? ''),
  type: Value(c.type?.toJson() ?? 'custom'),
  displayName: Value(c.displayName ?? ''),
  sorting: _opt(c.sorting),
  sortOrder: Value(order),
  muted: _opt(c.muted),
);

/// [postCompanion], or a stand-in without content when the post couldn't
/// be read or stored, so one odd post never fails the page it came in and
/// still shows where it belongs.
PostsCompanion safePostCompanion(api.Post p) {
  if (decodeProblemOf(p) case final problem?) {
    return brokenPostCompanion(p, problem);
  }
  try {
    return postCompanion(p);
  } on Object catch (e) {
    Log.warn(
      'store',
      'post ${p.id} of type "${p.type ?? ''}" not stored: ${e.runtimeType}',
    );
    return brokenPostCompanion(p, e.runtimeType.toString());
  }
}

/// Where a post stands and who wrote it, without its content.
PostsCompanion brokenPostCompanion(api.Post p, String problem) =>
    PostsCompanion(
      id: Value(p.id!),
      channelId: Value(p.channelId!),
      rootId: Value(p.rootId ?? ''),
      userId: Value(p.userId ?? ''),
      createAt: Value(p.createAt!),
      updateAt: _opt(p.updateAt),
      deleteAt: Value(p.deleteAt),
      type: Value(p.type ?? ''),
      message: const Value(''),
      propsJson: const Value(null),
      metadataJson: const Value(null),
      fileCount: const Value(0),
      decodeProblem: Value(problem),
    );

/// What a post says, as the app shows it.
String postText(api.Post p) {
  final message = p.message ?? '';
  return p.type == 'reminder' ? reminderText(message) : message;
}

PostsCompanion postCompanion(api.Post p) => PostsCompanion(
  id: Value(p.id!),
  channelId: Value(p.channelId!),
  rootId: Value(p.rootId ?? ''),
  userId: Value(p.userId ?? ''),
  createAt: Value(p.createAt!),
  updateAt: _opt(p.updateAt),
  editAt: Value(p.editAt),
  deleteAt: Value(p.deleteAt),
  type: Value(p.type ?? ''),
  message: Value(postText(p)),
  isPinned: Value(p.isPinned ?? false),
  replyCount: _opt(p.replyCount),
  lastReplyAt: _opt(p.lastReplyAt),
  originalId: _opt(p.originalId),
  // The server echoes it only right after creation; keeping it is what
  // keeps the row's list key once our own post is confirmed.
  pendingPostId: (p.pendingPostId?.isEmpty ?? true)
      ? const Value.absent()
      : Value(p.pendingPostId!),
  sendState: const Value(null),
  propsJson: Value(p.props == null ? null : storedJson(p.props)),
  // Some lists (followed threads) send posts without metadata; what is
  // stored stays then.
  metadataJson: p.metadata == null
      ? const Value.absent()
      : Value(storedJson(p.metadata)),
  fileCount: p.metadata == null
      ? const Value.absent()
      : Value(p.metadata!.files.length),
  reactionCount: p.metadata == null
      ? const Value.absent()
      : Value(p.metadata!.reactions.length),
  participantIds: p.participants.isEmpty
      ? const Value.absent()
      : Value([for (final u in p.participants) ?u.id]),
  decodeProblem: const Value(null),
);

FilesCompanion fileCompanion(api.FileInfo f, String postId) => FilesCompanion(
  id: Value(f.id!),
  postId: Value(f.postId ?? postId),
  name: Value(f.name ?? ''),
  extension: _opt(f.extensionValue),
  mimeType: _opt(f.mimeType),
  size: _opt(f.size),
  width: Value(f.width),
  height: Value(f.height),
  hasPreview: Value(f.hasPreviewImage ?? false),
  miniPreview: Value(_decodeBase64(f.miniPreview)),
  deleteAt: Value(f.deleteAt),
);

ReactionsCompanion reactionCompanion(api.Reaction r) => ReactionsCompanion(
  postId: Value(r.postId!),
  userId: Value(r.userId!),
  emojiName: Value(r.emojiName!),
  createAt: Value(r.createAt),
);

PreferencesCompanion preferenceCompanion(api.Preference p) =>
    PreferencesCompanion(
      category: Value(p.category!),
      name: Value(p.name ?? ''),
      value: Value(p.value ?? ''),
    );

RolesCompanion roleCompanion(api.Role r) =>
    RolesCompanion(name: Value(r.name!), permissions: Value(r.permissions));

ThreadsCompanion threadCompanion(api.UserThread t, String channelId) =>
    ThreadsCompanion(
      rootId: Value(t.id!),
      channelId: Value(channelId),
      lastReplyAt: _opt(t.lastReplyAt),
      lastViewedAt: _opt(t.lastViewedAt),
      replyCount: _opt(t.replyCount),
      unreadReplies: Value(t.unreadReplies ?? 0),
      unreadMentions: Value(t.unreadMentions ?? 0),
      isFollowing: const Value(true),
      participantIds: Value([for (final u in t.participants) ?u.id]),
    );

CustomEmojiCompanion emojiCompanion(api.Emoji e) => CustomEmojiCompanion(
  id: Value(e.id!),
  name: Value(e.name!),
  creatorId: _opt(e.creatorId),
  createAt: _opt(e.createAt),
  deleteAt: Value(e.deleteAt),
);

Uint8List? _decodeBase64(String? text) {
  if (text == null || text.isEmpty) return null;
  try {
    return base64Decode(text);
  } on FormatException {
    return null;
  }
}

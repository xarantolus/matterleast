import 'package:matterleast/domain/post_list.dart';

/// Where a conversation opens: which row is anchored and how far its bottom
/// edge sits above the list's bottom edge.
sealed class OpenAt {
  const OpenAt();
}

final class OpenAtBottom extends OpenAt {
  const OpenAtBottom();
}

final class OpenAtRow extends OpenAt {
  const OpenAtRow(this.key, this.offset);
  final Object key;
  final double offset;
}

/// Like [OpenAtRow], for a message whose row may not be loaded yet.
final class OpenAtPost extends OpenAt {
  const OpenAtPost(this.postId, this.offset);
  final String postId;
  final double offset;
}

/// Centred and highlighted for a moment.
final class OpenCentred extends OpenAt {
  const OpenCentred(this.key);
  final Object key;
}

/// How far above the bottom of a list [viewport] tall the bottom edge of a
/// row [rowHeight] tall sits so the row is centred, or, when it is taller
/// than the list, so its top (with the author's name) is at the top.
double centredOffset({required double viewport, required double rowHeight}) =>
    rowHeight >= viewport ? viewport - rowHeight : (viewport - rowHeight) / 2;

/// A saved reading position and the server time of the newest message
/// when it was saved.
typedef SavedPlace = ({String postId, double offset, DateTime newestAt});

/// The message asked for first; then the new-messages line about a quarter
/// from the top; then where the reader left off, unless newer messages came
/// since; else the bottom. [rows] are newest first.
OpenAt openPosition({
  required List<ListRow> rows,
  required double height,
  String? highlightPostId,
  SavedPlace? saved,
}) {
  final asked = highlightPostId == null
      ? null
      : rowKeyOf(rows, highlightPostId);
  if (asked != null) return OpenCentred(asked);
  final line = rows.indexWhere((r) => r is NewMessagesLine);
  if (line >= 0) {
    // The row above the line is anchored by its bottom edge, which is the
    // line's top.
    return line + 1 < rows.length
        ? OpenAtRow(rows[line + 1].key, height * 0.75)
        : OpenAtRow(rows[line].key, height * 0.75 - 32);
  }
  final left = saved == null ? null : rowKeyOf(rows, saved.postId);
  if (saved != null && left != null) {
    final newest = rows.whereType<MessageRow>().firstOrNull?.post.createAt;
    if (newest == null || !newest.isAfter(saved.newestAt)) {
      return OpenAtRow(left, saved.offset);
    }
  }
  return const OpenAtBottom();
}

/// How to bring a channel up to date when it opens.
sealed class RefreshPlan {
  const RefreshPlan();
}

/// Nothing stored yet: the newest page.
final class FetchNewestPage extends RefreshPlan {
  const FetchNewestPage();
}

/// Everything created, edited or deleted since [since].
final class FetchSince extends RefreshPlan {
  const FetchSince(this.since);
  final DateTime since;
}

/// Without a fetch time the stored range may end before posts that were
/// missed, since live posts extend it; the newest page shows the truth.
RefreshPlan refreshPlan({
  required bool hasRange,
  required DateTime? postsFetchedAt,
}) {
  if (!hasRange || postsFetchedAt == null) return const FetchNewestPage();
  return FetchSince(postsFetchedAt);
}

/// The team a thread's read mark goes to: its channel's, or for direct and
/// group messages (which belong to no team) the team in view. Null when
/// collapsed reply threads are off, which have no per-thread read state.
String? threadReadTeam({
  required bool collapsedThreads,
  required String channelTeamId,
  required String? currentTeamId,
}) {
  if (!collapsedThreads) return null;
  final team = channelTeamId.isNotEmpty ? channelTeamId : currentTeamId;
  return team == null || team.isEmpty ? null : team;
}

/// Whether the composer takes the keyboard as a conversation opens: when
/// [asked], and on desktop for direct and group messages, which are mostly
/// opened to write. Phones keep the keyboard down.
bool focusComposerOnOpen({
  required bool asked,
  required bool desktop,
  required String? channelType,
}) => asked || (desktop && (channelType == 'D' || channelType == 'G'));

import 'package:freezed_annotation/freezed_annotation.dart';

part 'post_ranges.freezed.dart';

/// A contiguous stretch of loaded posts in a channel or thread, by create
/// time. Everything between [earliest] and [confirmedEnd] came with fetches,
/// so a list anchored in a range never shows a hole as "no messages". Live
/// posts stretch [latest] further, past messages that may have been missed.
@freezed
abstract class PostRange with _$PostRange {
  const factory PostRange({
    required DateTime earliest,
    required DateTime latest,
    DateTime? confirmed,
    @Default(false) bool reachesStart,
  }) = _PostRange;

  const PostRange._();

  /// Marks a channel that has no posts at all, so it is not "never loaded".
  static final empty = PostRange(
    earliest: DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
    latest: DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
    reachesStart: true,
  );

  /// Unknown (a range stored before this was recorded) counts as nothing
  /// beyond the start.
  DateTime get confirmedEnd => confirmed ?? earliest;

  bool contains(DateTime time) =>
      !time.isBefore(earliest) && !time.isAfter(latest);

  bool overlaps(PostRange other) =>
      !other.latest.isBefore(earliest) && !other.earliest.isAfter(latest);
}

DateTime _later(DateTime a, DateTime b) => a.isAfter(b) ? a : b;

/// Sorted by [PostRange.earliest], with overlapping ranges fused. One that
/// only reaches into another's unconfirmed stretch stays apart: that other
/// one ends at its confirmed end, and its live posts go with the newer one.
List<PostRange> mergeRanges(Iterable<PostRange> ranges) {
  final sorted = ranges.toList()
    ..sort((a, b) => a.earliest.compareTo(b.earliest));
  final out = <PostRange>[];
  for (final range in sorted) {
    if (out.isEmpty || !out.last.overlaps(range)) {
      out.add(range);
      continue;
    }
    final last = out.removeLast();
    final latest = _later(last.latest, range.latest);
    if (range.earliest.isAfter(last.confirmedEnd)) {
      final trimmed = last.copyWith(latest: last.confirmedEnd);
      if (trimmed.copyWith(confirmed: null) != PostRange.empty) {
        out.add(trimmed);
      }
      out.add(range.copyWith(latest: latest));
    } else {
      out.add(
        PostRange(
          earliest: last.earliest,
          latest: latest,
          confirmed: _later(last.confirmedEnd, range.confirmedEnd),
          reachesStart: last.reachesStart || range.reachesStart,
        ),
      );
    }
  }
  return out;
}

PostRange? newestRange(List<PostRange> ranges) => ranges.isEmpty
    ? null
    : ranges.reduce((a, b) => a.latest.isAfter(b.latest) ? a : b);

PostRange? rangeContaining(List<PostRange> ranges, DateTime time) {
  for (final range in ranges) {
    if (range.contains(time)) return range;
  }
  return null;
}

/// A page of posts arrived that stands on its own (first page of a channel,
/// or the window around a permalink). An empty first page records that the
/// channel has no posts.
List<PostRange> withPage(
  List<PostRange> ranges, {
  required DateTime? earliest,
  required DateTime? latest,
  required bool reachesStart,
}) {
  if (earliest == null || latest == null) {
    return ranges.isEmpty ? [PostRange.empty] : ranges;
  }
  return mergeRanges([
    ...ranges.where((r) => r != PostRange.empty),
    PostRange(
      earliest: earliest,
      latest: latest,
      confirmed: latest,
      reachesStart: reachesStart,
    ),
  ]);
}

/// The newest page of a channel or thread arrived. Nothing newer than it
/// exists on the server, so a stored range entirely after it can only stand
/// on this device's clock (an own post's local time) and is dropped.
List<PostRange> withNewestPage(
  List<PostRange> ranges, {
  required DateTime? earliest,
  required DateTime? latest,
  required bool reachesStart,
}) => withPage(
  latest == null
      ? ranges
      : [
          for (final r in ranges)
            if (r == PostRange.empty || !r.earliest.isAfter(latest)) r,
        ],
  earliest: earliest,
  latest: latest,
  reachesStart: reachesStart,
);

/// Posts older than [anchor] (which is inside a range) arrived; the range
/// grows down to [earliest]. An empty answer means there is nothing older.
List<PostRange> withOlder(
  List<PostRange> ranges, {
  required DateTime anchor,
  required DateTime? earliest,
  required bool reachesStart,
}) {
  final range = rangeContaining(ranges, anchor);
  if (range == null) return ranges;
  final grown = range.copyWith(
    confirmed: range.confirmedEnd,
    earliest: earliest != null && earliest.isBefore(range.earliest)
        ? earliest
        : range.earliest,
    reachesStart: range.reachesStart || reachesStart,
  );
  return mergeRanges([...ranges.where((r) => r != range), grown]);
}

/// Posts newer than [anchor] (which is inside a range) were fetched; the
/// range grows up to [latest]. Used for `after` paging and for `since`
/// refreshes on the newest range. Only a fetch from the confirmed stretch
/// moves its end.
List<PostRange> withNewer(
  List<PostRange> ranges, {
  required DateTime anchor,
  required DateTime? latest,
}) {
  final range = rangeContaining(ranges, anchor);
  if (range == null || latest == null) return ranges;
  final grown = range.copyWith(
    latest: _later(range.latest, latest),
    confirmed: anchor.isAfter(range.confirmedEnd)
        ? range.confirmed
        : _later(range.confirmedEnd, latest),
  );
  if (grown == range) return ranges;
  return mergeRanges([...ranges.where((r) => r != range), grown]);
}

/// A post arrived live (WebSocket or our own send). It extends the newest
/// range; a channel known to be empty is loaded from the start up to that
/// post, so the server's time for our own post lands inside the range even
/// when this device's clock runs ahead. A channel never loaded stays so,
/// since older posts may exist; its first open fetches the newest page.
List<PostRange> withLivePost(List<PostRange> ranges, DateTime createAt) {
  final newest = newestRange(ranges);
  if (newest == null) return ranges;
  if (newest == PostRange.empty) {
    return [newest.copyWith(latest: createAt)];
  }
  if (!createAt.isAfter(newest.latest)) return ranges;
  return mergeRanges([
    ...ranges.where((r) => r != newest),
    newest.copyWith(latest: createAt),
  ]);
}

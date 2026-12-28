import 'package:json_annotation/json_annotation.dart';

part 'read_report.g.dart';

/// A channel or thread read here that the server hasn't confirmed. Times are
/// the server's, in milliseconds.
@JsonSerializable()
class ReadReport {
  const ReadReport({
    required this.upTo,
    required this.viewedBefore,
    this.teamId = '',
  });

  factory ReadReport.fromJson(Map<String, Object?> json) =>
      _$ReadReportFromJson(json);

  /// The newest message that was read.
  final int upTo;

  /// When the server last had it viewed, as known before the read.
  final int viewedBefore;

  /// A thread's team.
  final String teamId;

  Map<String, Object?> toJson() => _$ReadReportToJson(this);
}

/// Whether a channel read may still be sent. Viewing reads everything up to
/// now, so nothing may be newer than what was read, and a view or a mark as
/// unread elsewhere since wins.
bool channelReadStands(
  ReadReport report, {
  required int newestPostAt,
  required int lastViewedAt,
}) =>
    newestPostAt <= report.upTo &&
    lastViewedAt < report.upTo &&
    lastViewedAt == report.viewedBefore;

/// Whether a thread read may still be sent. It carries its own time, so only
/// a mark as unread elsewhere, which moves the view back, or a later read
/// overrules it.
bool threadReadStands(ReadReport report, {required int lastViewedAt}) =>
    lastViewedAt < report.upTo && lastViewedAt >= report.viewedBefore;

import 'package:flutter/foundation.dart';
import 'package:matterleast/domain/conversation_open.dart';
import 'package:matterleast/domain/open_history.dart';
import 'package:matterleast/ui/anchored_list.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

part 'reading_places.g.dart';

/// A channel, or the thread of [rootId] in it, on a server.
typedef ConversationKey = ({String url, String channelId, String? rootId});

/// Where each shown conversation is read; handed to its next view after a window change.
@Riverpod(keepAlive: true)
ReadingPlaces readingPlaces(Ref ref) => ReadingPlaces();

class ReadingPlaces {
  final _live = <ConversationKey, List<_Shown>>{};
  final _handed = <ConversationKey, ({OpenAt at, DateTime until})>{};
  final _left = <ConversationKey, ReadingAt?>{};

  /// A handed-on place is for the views built right after it.
  static const _lifetime = Duration(seconds: 2);

  /// A place from history waits for a conversation that still loads.
  static const _loadTime = Duration(seconds: 15);

  /// [postIdOf] names the message a row of [list] shows, null for others;
  /// [rowOf] is the row of a message, null when it is not loaded; [load]
  /// brings a message that isn't into the list, [toBottom] the newest.
  void attach(
    ConversationKey conversation,
    AnchoredListController list, {
    required String? Function(Object rowKey) postIdOf,
    required Object? Function(String postId) rowOf,
    required void Function(String postId) load,
    required VoidCallback toBottom,
  }) => (_live[conversation] ??= []).add((
    list: list,
    postIdOf: postIdOf,
    rowOf: rowOf,
    load: load,
    toBottom: toBottom,
  ));

  void detach(ConversationKey conversation, AnchoredListController list) {
    final lists = _live[conversation];
    if (lists == null) return;
    for (final shown in lists.where((s) => s.list == list)) {
      _left[conversation] = _readingAt(shown);
    }
    lists.removeWhere((s) => s.list == list);
    if (lists.isEmpty) _live.remove(conversation);
  }

  /// Opens the next view of [conversation] where its last one was closed,
  /// at the bottom when it was left there.
  void reopenWhereLeft(ConversationKey conversation) {
    if (_left[conversation] case final at?) restore(conversation, at);
  }

  /// Notes where every shown conversation is read, for the views that
  /// replace them.
  void captureAll() {
    _handed.clear();
    final until = DateTime.now().add(_lifetime);
    for (final MapEntry(:key, value: lists) in _live.entries) {
      // The one on top, when a link opened the conversation over itself.
      for (final shown in lists.reversed) {
        final list = shown.list;
        if (list.position case final p?) {
          _handed[key] = (
            at: list.pinned ? const OpenAtBottom() : OpenAtRow(p.key, p.offset),
            until: until,
          );
          break;
        }
      }
    }
  }

  /// Where a new view of [conversation] opens, once, after a capture or restore.
  OpenAt? take(ConversationKey conversation) {
    final handed = _handed.remove(conversation);
    return handed != null && DateTime.now().isBefore(handed.until)
        ? handed.at
        : null;
  }

  /// Null at the bottom, or when [conversation] is not shown.
  ReadingAt? placeOf(ConversationKey conversation) {
    final shown = _live[conversation]?.lastOrNull;
    return shown == null ? null : _readingAt(shown);
  }

  /// Whether the message [postId] is on screen in [conversation]; null while
  /// that isn't known.
  bool? shows(ConversationKey conversation, String postId) {
    final shown = _live[conversation]?.lastOrNull;
    final row = shown?.rowOf(postId);
    if (shown == null) return null;
    return row == null ? false : shown.list.shows(row);
  }

  /// Where [conversation] is read, at the bottom too, once the message
  /// [postId] it was opened at is off screen.
  ReadingAt? placePast(ConversationKey conversation, String postId) {
    final shown = _live[conversation]?.lastOrNull;
    final row = shown?.rowOf(postId);
    // A message that isn't loaded is still being fetched.
    if (shown == null || row == null || shown.list.shows(row) != false) {
      return null;
    }
    return _positionOf(shown);
  }

  static ReadingAt? _readingAt(_Shown shown) =>
      shown.list.pinned ? null : _positionOf(shown);

  static ReadingAt? _positionOf(_Shown shown) {
    final p = shown.list.position;
    if (p == null) return null;
    final postId = shown.postIdOf(p.key);
    return postId == null ? null : (postId: postId, offset: p.offset);
  }

  /// Jumps the shown views to [at], or sets where the next view opens.
  void restore(ConversationKey conversation, ReadingAt at) {
    final shown = _live[conversation];
    if (shown != null && shown.isNotEmpty) {
      for (final s in shown) {
        if (s.rowOf(at.postId) case final row?) {
          s.list.jumpTo(row, offset: at.offset);
        } else {
          _handOn(conversation, at);
          s.load(at.postId);
        }
      }
      return;
    }
    _handOn(conversation, at);
  }

  void _handOn(ConversationKey conversation, ReadingAt at) =>
      _handed[conversation] = (
        at: OpenAtPost(at.postId, at.offset),
        until: DateTime.now().add(_loadTime),
      );

  /// Moves the shown views of [conversation] to the newest message.
  void toBottom(ConversationKey conversation) {
    for (final shown in _live[conversation] ?? const <_Shown>[]) {
      shown.toBottom();
    }
  }
}

typedef _Shown = ({
  AnchoredListController list,
  String? Function(Object rowKey) postIdOf,
  Object? Function(String postId) rowOf,
  void Function(String postId) load,
  VoidCallback toBottom,
});

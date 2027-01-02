import 'dart:async';

import 'package:matterleast/api/api_error.dart';
import 'package:matterleast/app/composer_providers.dart';
import 'package:matterleast/app/desktop/desktop_shell.dart';
import 'package:matterleast/app/providers.dart';
import 'package:matterleast/data/actions/conversation_actions.dart';
import 'package:matterleast/data/servers/server_session.dart';
import 'package:matterleast/data/views/conversation_views.dart';
import 'package:matterleast/domain/conversation_read.dart';
import 'package:matterleast/domain/post_list.dart';
import 'package:matterleast/domain/post_ranges.dart';
import 'package:matterleast/log.dart';
import 'package:matterleast/screens/channel/conversation_state.dart';
import 'package:matterleast/screens/root/root_providers.dart';
import 'package:matterleast/ui/anchored_list.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

part 'conversation_controller.g.dart';

/// An open channel, or the thread of [rootId] in it: watches the stored
/// window, refreshes it once on open, loads older history as the reader
/// scrolls, and marks the conversation read.
@riverpod
class Conversation extends _$Conversation {
  static const _step = ConversationActions.pageSize;

  ServerSession? _session;
  ConversationActions? _actions;
  StreamSubscription<ConversationWindow>? _subscription;
  StreamSubscription<void>? _caughtUp;
  var _limit = _step;
  DateTime? _rangeAt;
  DateTime? _keepAt;
  DateTime? _lastViewedAt;
  String? _me;
  var _loadingNewer = false;

  /// The server's time of the newest deletion when the conversation opened:
  /// messages deleted since show as placeholders.
  var _deletedUpTo = DateTime.utc(0);

  /// Only messages created up to this start the new-messages line: what
  /// arrives while the reader watches is not unread. It follows the newest
  /// message stored by each refresh; lifted by Mark unread.
  DateTime? _unreadUntil = DateTime.utc(0);

  /// A bigger window is on its way; the reader's next moves don't ask again.
  var _growing = false;

  /// Messages in the first answer of a new watch, or stored by a fetch,
  /// are history, not live arrivals.
  var _historyOnly = true;

  /// The next window is of another stretch of history: the list opens anew.
  var _moved = false;
  DateTime _quietUntil = DateTime(0);

  /// How long the stored messages wait for newer ones before they show.
  static const _patience = Duration(milliseconds: 800);
  Timer? _waiting;

  bool get _isThread => rootId != null;
  String get _scope => _isThread ? 'thread' : 'channel';
  String get _scopeId => rootId ?? channelId;

  @override
  ConversationState build(
    String url,
    String channelId, {
    String? rootId,
    String? highlightPostId,
  }) {
    DesktopShell.focus.addListener(_focusChanged);
    ref.onDispose(() {
      DesktopShell.focus.removeListener(_focusChanged);
      _waiting?.cancel();
      unawaited(_subscription?.cancel());
      unawaited(_caughtUp?.cancel());
      _session?.runner.cancelOwner(this);
    });
    unawaited(_start());
    return ConversationState(highlightPostId: highlightPostId);
  }

  /// Messages from others arrived while the desktop window was in the
  /// background; they are read once it has the focus again.
  var _unseen = false;

  /// Whether the list is at its bottom; unknown until a list reports.
  bool? _pinned;

  /// Something new arrived since the last mark.
  var _pendingRead = true;
  var _markedOnce = false;

  var _covered = false;

  /// While a page covers the conversation, nobody sees what arrives.
  void cover({required bool covered}) {
    _covered = covered;
    _maybeMarkRead();
  }

  void _focusChanged() {
    if (_session == null || !appInFront()) return;
    if (_unseen) {
      _unseen = false;
      _pendingRead = true;
    }
    _maybeMarkRead();
  }

  /// Reads the conversation once the newest message can be seen; the first
  /// mark of a visit also clears a "marked unread".
  void _maybeMarkRead() {
    if (!shouldMarkRead(
      atNewest: (_pinned ?? false) && !(state.window?.newerApart ?? false),
      inFront: appInFront() && !_covered,
      pending: _pendingRead,
      ready: _session != null && !state.refreshing,
    )) {
      return;
    }
    _pendingRead = false;
    final first = !_markedOnce;
    _markedOnce = true;
    unawaited(_markRead(seen: !first));
  }

  Future<void> _start() async {
    final session = await ref.read(serverSessionProvider(url).future);
    if (!ref.mounted) return;
    _session = session;
    _actions = ConversationActions(session);
    final facts = await ConversationViews(session.db)
        .openFacts(channelId, rootId: rootId);
    _me = facts.me;
    if (!ref.mounted) return;
    state = state.copyWith(myUserId: _me);
    _lastViewedAt = facts.lastViewedAt;
    _deletedUpTo = facts.deletedUpTo;
    _unreadUntil = facts.newestAt ?? _unreadUntil;
    state = state.copyWith(lastViewedAt: _lastViewedAt);
    if (!_isThread) {
      // Stay in the stretch of history stored now, even if the refresh
      // finds a gap and stores the newest messages apart.
      final stored = newestRange(
        await session.store.rangesFor('channel', channelId),
      );
      _rangeAt = stored?.confirmed ?? stored?.latest;
    }
    final saved = facts.saved;
    if (!_isThread && saved != null) {
      // Keeps the place the reader left inside the first window.
      _keepAt = await ConversationViews(session.db).postCreatedAt(saved.postId);
    }
    if (!ref.mounted) return;
    final behind =
        state.highlightPostId == null &&
        (session.connection.mayLack ||
            await _views.misses(channelId, rootId: rootId));
    if (!ref.mounted) return;
    state = state.copyWith(saved: facts.saved, behind: behind);
    if (behind) _waiting = Timer(_patience, _showStored);
    _watch();
    _caughtUp = session.connection.caughtUp.listen(
      (_) => unawaited(_catchUp()),
    );
    unawaited(_refresh());
    if (!_isThread) {
      unawaited(
        _actions!.channelStats(channelId, owner: this).catchError((_) {}),
      );
    }
  }

  ConversationViews get _views => ConversationViews(_session!.db);

  void _showStored() {
    _waiting?.cancel();
    if (ref.mounted) state = state.copyWith(behind: false);
  }

  /// Shows the list once the window has what the refresh stored.
  Future<void> _showWhenCurrent() async {
    if (!state.behind || state.refreshing) return;
    final newest = await _views.newestShown(channelId, rootId: rootId);
    if (!ref.mounted) return;
    final window = state.window;
    final shown = window?.posts.firstOrNull?.createAt;
    if (newest == null ||
        (window?.newerApart ?? false) ||
        (shown != null && !shown.isBefore(newest))) {
      _showStored();
    }
  }

  void _watch() {
    if (!ref.mounted) return;
    final views = ConversationViews(
      _session!.db,
      server: _session!.url,
      missingPeople: _session!.users.fetchMissing,
      interval: _session!.watchInterval,
    );
    unawaited(_subscription?.cancel());
    _subscription =
        (_isThread
                ? views.thread(
                    rootId!,
                    limit: _limit,
                    deletedUpTo: _deletedUpTo,
                  )
                : views.channel(
                    channelId,
                    limit: _limit,
                    deletedUpTo: _deletedUpTo,
                    rangeAt: _rangeAt,
                    keepAt: _keepAt,
                    unreadAfter: _lastViewedAt,
                  ))
            .listen(_onWindow);
    _historyOnly = true;
  }

  /// A fetch is done; what it stored shows up within one watch interval.
  void _fetched() =>
      _quietUntil = DateTime.now().add(_session!.watchInterval * 3);

  void _onWindow(ConversationWindow window) {
    if (!ref.mounted) return;
    _growing = false;
    final before = state.window;
    final arrived = {...state.arrived};
    var fromOthers = false;
    final live =
        !_historyOnly &&
        !state.refreshing &&
        !state.loadingOlder &&
        DateTime.now().isAfter(_quietUntil);
    _historyOnly = false;
    if (live && before != null && before.posts.isNotEmpty) {
      final known = {for (final p in before.posts) p.key};
      final newest = before.posts.first.createAt;
      final now = DateTime.now();
      for (final post in window.posts) {
        if (!post.createAt.isAfter(newest)) break;
        if (known.contains(post.key)) continue;
        arrived[post.key] = now;
        if (post.userId != _me) fromOthers = true;
      }
    }
    final moved = _moved;
    _moved = false;
    state = state.copyWith(
      window: window,
      arrived: arrived,
      generation: moved ? state.generation + 1 : state.generation,
      rows: _rows(window),
    );
    if (fromOthers) {
      _pendingRead = true;
      if (!appInFront()) _unseen = true;
    }
    unawaited(_showWhenCurrent());
    _maybeMarkRead();
  }

  List<ListRow> _rows(ConversationWindow window) => reuseRows(
    state.rows,
    buildRows(
      [...window.posts, ?window.root],
      lastViewedAt: _lastViewedAt,
      myUserId: _me,
      unreadUntil: _unreadUntil,
    ),
  );

  /// The user marked [post] unread: the new-messages line moves above it.
  void markedUnread(PostItem post) =>
      _moveLine(post.createAt.subtract(const Duration(milliseconds: 1)));

  /// The reader marked the whole channel read: the line goes.
  Future<void> markRead() async {
    if (_session == null || _isThread) return;
    _moveLine(null);
    await _markRead();
  }

  void _moveLine(DateTime? viewedAt) {
    _lastViewedAt = viewedAt;
    _unreadUntil = null;
    state = state.copyWith(lastViewedAt: _lastViewedAt);
    final window = state.window;
    if (window == null) return;
    state = state.copyWith(rows: _rows(window));
  }

  /// Opening reads the conversation; new messages [seen] in it read a
  /// channel only if it wasn't marked unread (here or elsewhere). As in the
  /// official app, only a followed thread has a read mark to move.
  Future<void> _markRead({bool seen = false}) async {
    final views = ConversationViews(_session!.db);
    if (!_isThread) {
      if (seen && await views.markedUnread(channelId)) return;
      final actions = await ref.read(channelActionsProvider(url).future);
      await actions.view(channelId);
      return;
    }
    final team = await _threadTeam();
    if (team == null) return;
    if (await views.threadFollowing(rootId!).first != true) return;
    await _actions!.markThreadRead(team, rootId!).catchError((Object _) {});
  }

  /// The team a thread's read marks and following are kept in; null
  /// without collapsed threads.
  Future<String?> _threadTeam() =>
      ConversationViews(_session!.db)
          .threadTeam(channelId, channelTeamId: state.window?.teamId);

  /// Follows or stops following the open thread; shows at once and
  /// is undone when the server refuses, which throws [ApiError].
  Future<void> setFollowing({required bool following}) async {
    if (_actions == null || !_isThread) return;
    final team = await _threadTeam();
    if (team == null) return;
    final posts = await ref.read(postActionsProvider(url).future);
    await (following
        ? posts.followThread(team, rootId!, channelId: channelId)
        : posts.unfollowThread(team, rootId!));
  }

  /// A catch-up asked for while a refresh ran, whose answer may predate
  /// what was missed.
  var _refreshAgain = false;

  Future<void> _refresh({bool afterRunning = false}) async {
    if (!ref.mounted) return;
    state = state.copyWith(refreshing: true, refreshFailure: null);
    try {
      if (_isThread) {
        await _actions!.refreshThread(
          rootId!,
          owner: this,
          afterRunning: afterRunning,
        );
        await _showReplyAsked();
      } else {
        // Centre on the asked-for message before the catch-up, so the
        // slim bar covers the wait and nothing moves afterwards.
        await _openHighlight();
        await _actions!.refreshChannel(
          channelId,
          owner: this,
          afterRunning: afterRunning,
        );
      }
      _fetched();
      await _raiseUnreadUntil();
      if (ref.mounted) {
        state = state.copyWith(refreshing: false);
        unawaited(_showWhenCurrent());
        _pendingRead = true;
        _maybeMarkRead();
      }
    } on Object catch (e) {
      if (ref.mounted) {
        state = state.copyWith(
          refreshing: false,
          refreshFailure: ApiError.of(e),
          behind: false,
        );
      }
    }
    if (_refreshAgain) {
      _refreshAgain = false;
      await _catchUp();
    }
  }

  /// What a refresh fetched came before the reader saw it, so it can start
  /// the new-messages line.
  Future<void> _raiseUnreadUntil() async {
    final until = _unreadUntil;
    if (until == null || !ref.mounted) return;
    final newest = await _session!.db.newestPostAt(
      channelId: channelId,
      rootId: rootId,
    );
    if (newest == null || !newest.isAfter(until) || !ref.mounted) return;
    if (_unreadUntil == null) return;
    _unreadUntil = newest;
    final window = state.window;
    if (window != null) state = state.copyWith(rows: _rows(window));
  }

  /// Brings the message [postId] into view and highlights it, fetching the
  /// messages around it when they aren't loaded.
  void showPost(String postId) {
    state = state.copyWith(
      highlightPostId: postId,
      showCount: state.showCount + 1,
      intent: OpenIntent.usual,
    );
    if (_session == null) return;
    unawaited(_isThread ? _showReplyAsked() : _openHighlight());
  }

  /// A message outside the stored newest messages: fetch the messages
  /// around it and move there.
  Future<void> _openHighlight() async {
    if (state.highlightPostId case final postId?) await _openAround(postId);
  }

  /// Loads the messages around [postId] without highlighting it, for a
  /// reader going back to it.
  void loadPost(String postId) {
    state = state.copyWith(highlightPostId: null, intent: OpenIntent.usual);
    if (_session == null || _isThread) return;
    unawaited(_openAround(postId));
  }

  Future<void> _openAround(String postId) async {
    var at = await ConversationViews(_session!.db).postCreatedAt(postId);
    if (rowKeyOf(state.rows, postId) != null) {
      // Newer messages arriving must not push it out of the window.
      if (at != null && ref.mounted) {
        _keepAt = at;
        _watch();
      }
      return;
    }
    final ranges = await _session!.store.rangesFor('channel', channelId);
    if (at == null || rangeContaining(ranges, at) == null) {
      at = await _actions!.aroundInChannel(channelId, postId, owner: this);
    }
    if (at == null || !ref.mounted) return;
    _rangeAt = at;
    _keepAt = at;
    _limit = _step;
    _moved = true;
    _watch();
  }

  /// Moves to the reply asked for once the thread is fetched, widening the
  /// window when it is older than the replies shown.
  Future<void> _showReplyAsked() async {
    final postId = state.highlightPostId;
    if (postId == null || rowKeyOf(state.rows, postId) != null) return;
    final newer = await ConversationViews(_session!.db)
        .repliesAfter(rootId!, postId);
    if (newer == null || !ref.mounted) return;
    if (newer >= _limit) _limit = newer + _step;
    // Opens again at the reply, which arrived after the first rows did.
    _moved = true;
    _watch();
  }

  Future<void> retry() => _refresh();

  /// After a reconnect that may have missed events: fetch what came since
  /// the newest stored message, as on opening.
  Future<void> _catchUp() async {
    if (!ref.mounted) return;
    if (state.refreshing) {
      _refreshAgain = true;
      return;
    }
    await _refresh(afterRunning: true);
  }

  /// Follows the reader: more of the stored window, then older pages, near
  /// the top; newer pages near the bottom of an older stretch.
  void onView(AnchoredListView view) {
    final window = state.window;
    _pinned = view.pinned;
    if (window == null || _actions == null) return;
    _maybeMarkRead();
    if (view.nearOlderEnd) {
      if (window.moreStored) {
        if (!_growing && window.posts.length >= _limit) {
          _growing = true;
          _limit += _step;
          _watch();
        }
      } else if (!window.reachesStart &&
          !state.loadingOlder &&
          state.olderFailure == null) {
        unawaited(_loadOlder());
      }
    }
    final newestVisible = view.newestVisible;
    if (window.newerApart &&
        !_loadingNewer &&
        newestVisible != null &&
        newestVisible < 5 &&
        window.posts.isNotEmpty) {
      unawaited(_loadNewer(window.posts.first));
    }
  }

  Future<void> _loadOlder() async {
    // Before any history is loaded only our own unsent posts can show,
    // which the server doesn't know; the first page comes from a refresh.
    final window = state.window;
    final oldest = window != null && window.loaded
        ? window.posts.lastOrNull
        : null;
    state = state.copyWith(loadingOlder: true, olderFailure: null);
    try {
      if (oldest == null) {
        await (_isThread
            ? _actions!.refreshThread(rootId!, owner: this)
            : _actions!.refreshChannel(channelId, owner: this));
      } else if (_isThread) {
        await _actions!.olderInThread(
          rootId!,
          oldestId: oldest.id,
          oldestAt: oldest.createAt,
          owner: this,
        );
      } else {
        await _actions!.olderInChannel(
          channelId,
          oldestId: oldest.id,
          oldestAt: oldest.createAt,
          owner: this,
        );
      }
      if (!ref.mounted) return;
      _fetched();
      _limit += _step;
      _watch();
      state = state.copyWith(loadingOlder: false);
    } on Object catch (e) {
      Log.warn('conversation', 'older page failed: ${ApiError.of(e)}');
      if (ref.mounted) {
        state = state.copyWith(
          loadingOlder: false,
          olderFailure: ApiError.of(e),
        );
      }
    }
  }

  void retryOlder() {
    if (!state.loadingOlder) unawaited(_loadOlder());
  }

  Future<void> _loadNewer(PostItem newest) async {
    _loadingNewer = true;
    try {
      await _actions!.newerInChannel(
        channelId,
        newestId: newest.id,
        newestAt: newest.createAt,
        owner: this,
      );
      _fetched();
    } on ApiError {
      // Tried again when the reader comes back to the bottom.
    } finally {
      _loadingNewer = false;
    }
  }

  /// Moves to the newest messages and forgets the saved place.
  void showLatest() {
    final session = _session;
    if (session == null) return;
    unawaited(session.store.clearViewState(_scope, _scopeId));
    final apart = state.window?.newerApart ?? false;
    _keepAt = null;
    state = state.copyWith(
      saved: null,
      highlightPostId: null,
      intent: OpenIntent.bottom,
    );
    if (apart) {
      _rangeAt = null;
      _limit = _step;
      _moved = true;
      _watch();
    }
  }

  /// Null for a row that is not a message.
  String? postIdOfRow(Object key) {
    final window = state.window;
    if (window == null) return null;
    return [
      ...window.posts,
      ?window.root,
    ].where((p) => p.key == key).firstOrNull?.id;
  }

  Object? rowOfPost(String postId) => rowKeyOf(state.rows, postId);

  /// Remembers where the reader left off.
  void leave(AnchoredPosition? position) {
    if (!ref.mounted) return;
    final session = _session;
    final window = state.window;
    if (session == null || window == null || position == null) return;
    final postId = postIdOfRow(position.key);
    if (postId == null) return;
    unawaited(() async {
      final newestAt = await session.db.newestPostAt(
        channelId: channelId,
        rootId: rootId,
      );
      if (newestAt == null) return;
      await session.store.saveViewState(
        _scope,
        _scopeId,
        postId: postId,
        offset: position.offset,
        newestAt: newestAt,
      );
    }());
  }
}

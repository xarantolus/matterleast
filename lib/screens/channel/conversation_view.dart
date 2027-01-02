import 'dart:async';

import 'package:flutter/semantics.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:matterleast/api/api_error.dart';
import 'package:matterleast/app/composer_providers.dart';
import 'package:matterleast/app/platform.dart';
import 'package:matterleast/domain/conversation_open.dart';
import 'package:matterleast/domain/conversation_read.dart';
import 'package:matterleast/domain/post_list.dart';
import 'package:matterleast/domain/server_features.dart';
import 'package:matterleast/domain/sign_in_problems.dart';
import 'package:matterleast/markdown/task_list.dart';
import 'package:matterleast/screens/channel/composer_controller.dart';
import 'package:matterleast/screens/channel/conversation_controller.dart';
import 'package:matterleast/screens/channel/conversation_state.dart';
import 'package:matterleast/screens/channel/message_environment.dart';
import 'package:matterleast/screens/channel/message_hover.dart';
import 'package:matterleast/screens/channel/message_menu.dart';
import 'package:matterleast/screens/channel/reading_places.dart';
import 'package:matterleast/screens/channel/task_ticks.dart';
import 'package:matterleast/screens/channel/typing_line.dart';
import 'package:matterleast/ui/anchored_list.dart';
import 'package:matterleast/ui/clickable.dart';
import 'package:matterleast/ui/delayed_spinner.dart';
import 'package:matterleast/ui/empty_state.dart';
import 'package:matterleast/ui/markdown/show_more.dart';
import 'package:matterleast/ui/post_tile.dart';
import 'package:matterleast/ui/spinner.dart';
import 'package:matterleast/ui/swipe_to_open.dart';
import 'package:matterleast/ui/tokens.dart';

/// Opens the thread of [post]; for a [reply] with the keyboard up.
typedef OpenThread = void Function(PostItem post, {bool reply});

/// Brings the reader to the newest message, loading the newest page first
/// when the window is apart from it.
void showLatest(
  Conversation conversation,
  ConversationState state,
  AnchoredListController list,
) {
  conversation.showLatest();
  if (!(state.window?.newerApart ?? false)) {
    unawaited(list.animateToBottom());
  }
}

/// The message list of a channel or thread with its loading states and the
/// pills that move through it.
class ConversationView extends ConsumerStatefulWidget {
  const ConversationView({
    required this.url,
    required this.conversation,
    required this.startText,
    this.onOpenThread,
    this.composer,
    this.list,
    this.ready = true,
    super.key,
  });

  /// Whether what shows above the list is known, so it takes its room before
  /// the messages do.
  final bool ready;

  /// The list's controller, when keys outside the view scroll it.
  final AnchoredListController? list;

  final String url;
  final ConversationProvider conversation;

  /// Where Edit puts a message; null where nothing can be written.
  final ComposerDraftProvider? composer;

  /// Shown above the oldest message once nothing older exists.
  final String? startText;
  final OpenThread? onOpenThread;

  @override
  ConsumerState<ConversationView> createState() => _ConversationViewState();
}

class _ConversationViewState extends ConsumerState<ConversationView> {
  late final _list = widget.list ?? AnchoredListController();
  late final Conversation _controller;
  late final ReadingPlaces _places;
  late final ConversationKey _key;
  final _view = ValueNotifier<AnchoredListView?>(null);
  final _lineSeen = ValueNotifier(false);
  ({int generation, AnchoredPosition? anchor, bool centred})? _opened;
  Object? _highlighted;

  /// The message being edited in the composer.
  String? _editing;
  Timer? _highlightTimer;
  final _expanded = <String>{};
  late ConversationState _state;

  /// The built widget of each row, handed out again while the row is
  /// unchanged, so an update rebuilds only the rows that changed.
  final _built = <Object, _BuiltRow>{};
  var _builtGeneration = -1;

  /// When the reader scrolled away from the bottom; what arrives after
  /// counts as new below.
  DateTime? _leftBottomAt;

  static const _arrivalAnimation = Duration(milliseconds: 250);

  @override
  void initState() {
    super.initState();
    _controller = ref.read(widget.conversation.notifier);
    _key = (
      url: widget.url,
      channelId: _controller.channelId,
      rootId: _controller.rootId,
    );
    _places = ref.read(readingPlacesProvider)
      ..attach(
        _key,
        _list,
        postIdOf: _controller.postIdOfRow,
        rowOf: _controller.rowOfPost,
        load: _controller.loadPost,
        toBottom: () => _showLatest(_state),
      );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Off under a page that hides this one, not under a menu or a sheet.
    _controller.cover(covered: !TickerMode.valuesOf(context).enabled);
  }

  @override
  void dispose() {
    _places.detach(_key, _list);
    _controller.leave(_list.position);
    _highlightTimer?.cancel();
    _view.dispose();
    _lineSeen.dispose();
    super.dispose();
  }

  /// Where a list for this generation opens, decided once.
  ({AnchoredPosition? anchor, bool centred}) _openAt(
    ConversationState state,
    double height,
  ) {
    final opened = _opened;
    if (opened != null && opened.generation == state.generation) {
      return (anchor: opened.anchor, centred: opened.centred);
    }
    final handed = _places.take(_key);
    final at =
        handed ??
        (state.intent == OpenIntent.bottom
            ? const OpenAtBottom()
            : openPosition(
                rows: state.rows,
                height: height,
                highlightPostId: state.highlightPostId,
                saved: state.saved,
              ));
    final anchor = switch (at) {
      OpenAtBottom() => null,
      OpenAtRow(:final key, :final offset) => (key: key, offset: offset),
      OpenAtPost(:final postId, :final offset) => (
        key: rowKeyOf(state.rows, postId) ?? postId,
        offset: offset,
      ),
      OpenCentred(:final key) => (key: key, offset: height / 2),
    };
    if (at case OpenCentred(:final key)) _highlight(key);
    final centred = at is OpenCentred;
    _opened = (generation: state.generation, anchor: anchor, centred: centred);
    return (anchor: anchor, centred: centred);
  }

  bool _justArrived(DateTime? at, DateTime now) =>
      at != null && now.difference(at) < _arrivalAnimation;

  void _highlight(Object key) {
    _highlighted = key;
    _highlightTimer?.cancel();
    _highlightTimer = Timer(const Duration(seconds: 2), () {
      if (mounted) setState(() => _highlighted = null);
    });
  }

  void _onView(AnchoredListView view) {
    final rows = _state.rows;
    final line = rows.indexWhere((r) => r is NewMessagesLine);
    final newest = view.newestVisible;
    final oldest = view.oldestVisible;
    if (line >= 0 && newest != null && oldest != null) {
      if (line >= newest && line <= oldest) _lineSeen.value = true;
    }
    _leftBottomAt = view.pinned ? null : (_leftBottomAt ?? DateTime.now());
    _view.value = view;
    _controller.onView(view);
  }

  void _jumpToLine(List<ListRow> rows, double height) {
    final line = rows.indexWhere((r) => r is NewMessagesLine);
    if (line < 0) return;
    _lineSeen.value = true;
    if (line + 1 < rows.length) {
      _list.jumpTo(rows[line + 1].key, offset: height * 0.75);
    } else {
      _list.jumpTo(rows[line].key, offset: height * 0.75 - 32);
    }
  }

  void _changed(ConversationState? before, ConversationState after) {
    if (before == null) return;
    final asked = after.highlightPostId;
    if (asked != null &&
        after.showCount != before.showCount &&
        after.generation == before.generation) {
      if (rowKeyOf(after.rows, asked) case final row?) {
        _list.centre(row);
        setState(() => _highlight(row));
      }
    }
    // What the user sends shows where they can see it go out.
    if (sentJustNow(before, after) && !(_view.value?.pinned ?? true)) {
      _showLatest(after);
    }
    _announce(before, after);
  }

  /// Tells a screen reader what arrived or failed; nothing without one.
  void _announce(ConversationState before, ConversationState after) {
    if (!MediaQuery.accessibleNavigationOf(context)) return;
    // A conversation under a thread or sheet doesn't talk over it.
    if (!(ModalRoute.of(context)?.isCurrent ?? true)) return;
    final news = conversationNews(before, after);
    if (news.isEmpty) return;
    unawaited(
      SemanticsService.sendAnnouncement(
        View.of(context),
        news.join('. '),
        Directionality.of(context),
      ),
    );
  }

  void _showLatest(ConversationState state) =>
      showLatest(_controller, state, _list);

  @override
  Widget build(BuildContext context) {
    ref.listen(widget.conversation, _changed);
    final state = ref.watch(widget.conversation);
    _state = state;
    final composer = widget.composer;
    _editing = composer == null
        ? null
        : ref.watch(composer.select((v) => v.editing?.id));
    final host = hostOf(widget.url);
    if (!widget.ready) return const DelayedSpinner();
    return switch (conversationBody(state, host: host)) {
      BodyLoading() => const DelayedSpinner(),
      BodyFailed(:final text) => EmptyState(
        icon: Icons.cloud_off,
        title: "Couldn't load messages",
        body: text,
        action: FilledButton.tonal(
          onPressed: _controller.retry,
          child: const Text('Retry'),
        ),
      ),
      BodyEmpty() => const EmptyState(
        icon: Icons.chat_bubble_outline,
        title: 'No messages yet. Say hello.',
        body: 'Messages posted here show up in this space.',
      ),
      BodyReady() => LayoutBuilder(
        builder: (context, constraints) => _ready(state, constraints.maxHeight),
      ),
    };
  }

  static Object _keyOf(ListRow row) => row.key;

  Widget _row(BuildContext context, ListRow row) {
    final state = _state;
    if (_builtGeneration != state.generation) {
      _built.clear();
      _builtGeneration = state.generation;
    }
    final rows = state.rows;
    final newest = rows.isNotEmpty && identical(rows.first, row);
    final root = state.window?.root?.key;
    var dividerBelow = false;
    if (root != null && row.key == root && !newest) {
      final index = rows.indexOf(row);
      dividerBelow = index > 0 && rows[index - 1] is! DaySeparator;
    }
    final highlighted =
        _highlighted == row.key ||
        (row is MessageRow && row.post.id == _editing);
    final gap = conversationBottomGap(context);
    final cached = _built[row.key];
    if (cached != null &&
        cached.row == row &&
        cached.highlighted == highlighted &&
        cached.newest == newest &&
        cached.gap == gap &&
        cached.dividerBelow == dividerBelow) {
      return cached.widget;
    }
    // Rows growing around a message jumped to would push it away.
    final arriving =
        _highlighted == null &&
        _justArrived(state.arrived[row.key], DateTime.now());
    Widget built = switch (row) {
      MessageRow(:final post, :final compact, :final combined) => AppearOnce(
        animate: arriving,
        child: _message(post, compact, combined, highlighted: highlighted),
      ),
      DaySeparator(:final day) => DaySeparatorTile(day: day),
      NewMessagesLine() => const NewMessagesTile(),
    };
    if (dividerBelow) {
      built = Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          built,
          const Divider(height: Spacing.lg),
        ],
      );
    }
    if (newest) {
      built = Padding(
        padding: EdgeInsets.only(bottom: gap),
        child: built,
      );
    }
    // Kept, it would arrive again whenever it scrolls back into view.
    if (arriving) return built;
    _built[row.key] = (
      row: row,
      highlighted: highlighted,
      newest: newest,
      gap: gap,
      dividerBelow: dividerBelow,
      widget: built,
    );
    if (_built.length > rows.length * 2) {
      final keys = {for (final r in rows) r.key};
      _built.removeWhere((key, _) => !keys.contains(key));
    }
    return built;
  }

  Widget _ready(ConversationState state, double height) {
    final open = _openAt(state, height);
    return Stack(
      children: [
        ShowMoreMemory(
          expanded: _expanded,
          child: MessageEnvironment(
            url: widget.url,
            teamId: state.window?.teamId ?? '',
            channelId: _controller.channelId,
            // The hover toolbar floats over the rows, clipped to the list.
            child: Overlay.wrap(
              child: AnchoredList<ListRow>(
                key: ValueKey(state.generation),
                rows: state.rows,
                keyOf: _keyOf,
                controller: _list,
                initialAnchor: open.anchor,
                centreInitial: open.centred,
                onViewChanged: _onView,
                olderEdge: _OlderEdge(
                  state: state,
                  host: hostOf(widget.url),
                  startText: widget.startText,
                  onRetry: _controller.retryOlder,
                ),
                itemBuilder: _row,
              ),
            ),
          ),
        ),
        Positioned.fill(
          child: ListenableBuilder(
            listenable: Listenable.merge([_view, _lineSeen]),
            builder: (context, _) => _pills(state, height),
          ),
        ),
      ],
    );
  }

  /// The "N new" chip above and the way back down below, which follow the
  /// reader without rebuilding the list.
  Widget _pills(ConversationState state, double height) {
    final rows = state.rows;
    final view = _view.value;
    final now = DateTime.now();
    final newestVisible = view?.newestVisible ?? 0;
    final newBelow = [
      for (final row in rows.take(newestVisible))
        if (row is MessageRow &&
            (state.arrived[row.key]?.isAfter(_leftBottomAt ?? now) ?? false))
          row,
    ].length;
    final line = rows.indexWhere((r) => r is NewMessagesLine);
    final newCount = switch (line >= 0 ? rows[line] : null) {
      NewMessagesLine(:final count) => count,
      _ => 0,
    };
    final lineAbove =
        !_lineSeen.value &&
        line >= 0 &&
        view?.oldestVisible != null &&
        line > view!.oldestVisible!;
    final apart = state.window?.newerApart ?? false;
    final scrolledUp = view != null && !view.pinned;
    return Stack(
      children: [
        if (lineAbove)
          if (isDesktop)
            Positioned(
              top: 0,
              left: 0,
              right: 0,
              child: NewMessagesBar(
                text: newMessagesText(
                  newCount,
                  state.lastViewedAt,
                  DateTime.now(),
                  use24: MediaQuery.alwaysUse24HourFormatOf(context),
                ),
                onJump: () => _jumpToLine(rows, height),
                onMarkRead: () => unawaited(_controller.markRead()),
              ),
            )
          else
            Positioned(
              top: Spacing.sm,
              left: 0,
              right: 0,
              child: Center(
                child: ActionChip(
                  mouseCursor: clickCursor,
                  avatar: const Icon(Icons.arrow_upward, size: 18),
                  label: Text(switch (newCount) {
                    1 => '1 new message',
                    final n => '$n new messages',
                  }),
                  onPressed: () => _jumpToLine(rows, height),
                ),
              ),
            ),
        if (apart)
          Positioned(
            bottom: typingLineHeight(context) + Spacing.lg,
            left: 0,
            right: 0,
            child: Center(
              child: FilledButton.tonalIcon(
                onPressed: () => _showLatest(state),
                icon: const Icon(Icons.arrow_downward),
                label: const Text('Jump to latest'),
              ),
            ),
          )
        else if (scrolledUp)
          Positioned(
            // Above the typing line, which is drawn over the list.
            bottom: typingLineHeight(context) + Spacing.sm,
            right: Spacing.lg,
            child: Badge.count(
              count: newBelow,
              isLabelVisible: newBelow > 0,
              child: FloatingActionButton.small(
                heroTag: null,
                tooltip: newBelow > 0 ? '$newBelow new' : 'Jump to latest',
                onPressed: () => _showLatest(state),
                child: const Icon(Icons.arrow_downward),
              ),
            ),
          ),
      ],
    );
  }
}

const _replyAction = CustomSemanticsAction(label: 'Reply');
const _reactAction = CustomSemanticsAction(label: 'Add reaction');
const _menuAction = CustomSemanticsAction(label: 'Message options');

typedef _BuiltRow = ({
  ListRow row,
  bool highlighted,
  bool newest,
  double gap,
  bool dividerBelow,
  Widget widget,
});

extension on _ConversationViewState {
  Widget _message(
    PostItem post,
    bool compact,
    List<PostItem> combined, {
    required bool highlighted,
  }) {
    // A system message offers only what the menu allows it, such as Delete;
    // a line telling several of them has no single message to act on.
    final menu =
        !post.deleted &&
        !post.unreadable &&
        !(post.isSystem && combined.isNotEmpty);
    final usable = !post.isSystem && menu;
    final threads = widget.onOpenThread != null;
    // An archived channel is read-only, reactions included.
    final reacts =
        post.sendState == null && !(_state.window?.archived ?? false);
    void openThread() => widget.onOpenThread?.call(post);
    void reply() => widget.onOpenThread?.call(post, reply: true);
    final target = _target(post);
    void open() => unawaited(showMessageMenu(context, target));

    final failed = post.sendState == 'failed';
    final tappable = usable && threads && post.sendState == null;
    // With a mouse the toolbar and the right click take over what a long
    // press does on a phone; a click still opens the thread, a drag selects.
    final desktop = isDesktop;
    PostTile tileWith(Map<CustomSemanticsAction, VoidCallback> tasks) =>
        PostTile(
          post: post,
          compact: compact,
          combined: combined,
          highlighted: highlighted,
          onOpenThread: threads ? openThread : null,
          onDismiss: post.isEphemeral
              ? () async =>
                    (await ref.read(composerActionsProvider(widget.url).future))
                        .dismissEphemeral(post.id)
              : null,
          onToggleReaction: reacts
              ? (name) =>
                    unawaited(toggleReaction(context, widget.url, post, name))
              : null,
          onAddReaction: reacts
              ? (anchor) => unawaited(
                  pickReaction(context, widget.url, post, anchor: anchor),
                )
              : null,
          onAcknowledge: reacts ? () => _toggleAcknowledged(post) : null,
          onTap: failed
              ? () => showFailedPostSheet(context, url: widget.url, post: post)
              : tappable
              ? openThread
              : null,
          tapHint: failed ? 'try again or delete' : 'open thread',
          onLongPress: menu && !failed && !desktop ? open : null,
          onContextMenu: menu && !failed && desktop
              ? (position, selection) => unawaited(
                  showMessageContextMenu(
                    context,
                    target,
                    position,
                    selection: selection,
                  ),
                )
              : null,
          actions: usable && post.sendState == null
              ? {
                  if (threads) _replyAction: reply,
                  if (reacts)
                    _reactAction: () =>
                        unawaited(pickReaction(context, widget.url, post)),
                  _menuAction: open,
                  ...tasks,
                }
              : const {},
        );
    final tile = usable && post.sendState == null && mayHaveTasks(post.message)
        ? TaskTicks(target: target, builder: (_, tasks) => tileWith(tasks))
        : tileWith(const {});
    if (failed || !menu) return tile;
    if (desktop) return MessageHover(target: target, child: tile);
    return SwipeToOpen(onOpen: open, child: tile);
  }

  MessageTarget _target(PostItem post) => MessageTarget(
    url: widget.url,
    teamId: _state.window?.teamId ?? '',
    post: post,
    onReply: widget.onOpenThread == null
        ? null
        : () => widget.onOpenThread!(post, reply: true),
    onEdit: switch (widget.composer) {
      final composer? => () => ref.read(composer.notifier).startEditing(post),
      null => null,
    },
    onMarkedUnread: () => _controller.markedUnread(post),
    onQuote: switch (widget.composer) {
      final composer? =>
        (permalink) => ref
            .read(composer.notifier)
            .quote(post.message, permalink: permalink),
      null => null,
    },
  );

  Future<void> _toggleAcknowledged(PostItem post) async {
    final messenger = ScaffoldMessenger.of(context);
    final actions = await ref.read(postActionsProvider(widget.url).future);
    try {
      if (post.acknowledgedAt == null) {
        await actions.acknowledge(post.id);
      } else {
        await actions.unacknowledge(post.id);
      }
    } on ApiError catch (e) {
      // The button is gone then; the server has no acknowledgements.
      if (endpointUnavailable(e)) return;
      messenger.showSnackBar(
        SnackBar(
          content: Text(
            "Couldn't change the acknowledgement. "
            '${requestProblemText(e, hostOf(widget.url))}',
          ),
        ),
      );
    }
  }
}

/// Above the oldest message: a spinner while older ones load, a retry
/// after a failure, or where the conversation starts.
class _OlderEdge extends StatelessWidget {
  const _OlderEdge({
    required this.state,
    required this.host,
    required this.startText,
    required this.onRetry,
  });

  final ConversationState state;
  final String host;
  final String? startText;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    final window = state.window;
    if (window == null) return const SizedBox.shrink();
    if (state.olderFailure case final cause? when !window.reachesStart) {
      return Padding(
        padding: const EdgeInsets.all(Spacing.md),
        child: Column(
          children: [
            Text(
              "Couldn't load older messages. "
              '${requestProblemText(cause, host)}',
              textAlign: TextAlign.center,
              style: TextStyle(color: context.tokens.muted),
            ),
            TextButton(onPressed: onRetry, child: const Text('Retry')),
          ],
        ),
      );
    }
    final text = startText;
    // Both are laid out, so the start takes exactly the spinner's room and
    // a reader at the top stays there when it replaces the spinner.
    return IndexedStack(
      index: window.reachesStart ? 1 : 0,
      alignment: AlignmentDirectional.bottomStart,
      children: [
        // The edge is built even far off screen; it only spins, asking for
        // a frame each time, while a page is on its way.
        TickerMode(
          enabled: state.loadingOlder && !window.reachesStart,
          child: const Padding(
            padding: EdgeInsets.all(Spacing.md),
            child: Center(
              child: SizedBox.square(
                dimension: 20,
                child: Spinner(
                  strokeWidth: 2,
                  semanticsLabel: 'Loading older messages',
                ),
              ),
            ),
          ),
        ),
        if (text == null)
          const SizedBox(height: Spacing.sm)
        else
          Padding(
            padding: const EdgeInsets.fromLTRB(
              Spacing.lg,
              Spacing.xl,
              Spacing.lg,
              Spacing.lg,
            ),
            child: Text(text, style: Theme.of(context).textTheme.titleMedium),
          ),
      ],
    );
  }
}

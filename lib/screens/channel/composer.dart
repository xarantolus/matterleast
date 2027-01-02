import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:image_picker/image_picker.dart';
import 'package:image_picker_android/image_picker_android.dart';
import 'package:image_picker_platform_interface/image_picker_platform_interface.dart';
import 'package:material_ui/material_ui.dart';
import 'package:matterleast/api/generated/export.dart' as api;
import 'package:matterleast/app/desktop/desktop_shell.dart';
import 'package:matterleast/app/desktop/window_visibility.dart';
import 'package:matterleast/app/keyboard_shortcuts.dart';
import 'package:matterleast/app/live_providers.dart';
import 'package:matterleast/app/permission_providers.dart';
import 'package:matterleast/app/platform.dart';
import 'package:matterleast/app/providers.dart';
import 'package:matterleast/data/emoji/emoji.dart';
import 'package:matterleast/data/files/local_copies.dart';
import 'package:matterleast/data/server_db/server_database.dart' show SyncKeys;
import 'package:matterleast/domain/autocomplete.dart';
import 'package:matterleast/domain/permissions.dart';
import 'package:matterleast/domain/persistent_notifications.dart';
import 'package:matterleast/domain/post_files.dart';
import 'package:matterleast/domain/post_list.dart';
import 'package:matterleast/domain/server_features.dart';
import 'package:matterleast/domain/text_wrap.dart';
import 'package:matterleast/domain/time_labels.dart';
import 'package:matterleast/screens/channel/composer_controller.dart';
import 'package:matterleast/screens/channel/composer_desktop.dart';
import 'package:matterleast/screens/channel/composer_extras.dart';
import 'package:matterleast/screens/channel/composer_keys.dart';
import 'package:matterleast/screens/channel/composer_markdown.dart';
import 'package:matterleast/screens/channel/composer_preview.dart';
import 'package:matterleast/screens/channel/format_bar.dart';
import 'package:matterleast/screens/channel/link_opener.dart';
import 'package:matterleast/screens/channel/link_over_selection.dart';
import 'package:matterleast/screens/channel/message_menu.dart';
import 'package:matterleast/screens/channel/posting_rules.dart';
import 'package:matterleast/screens/drafts/drafts_providers.dart';
import 'package:matterleast/screens/drafts/schedule_picker.dart';
import 'package:matterleast/screens/gallery/gallery_screen.dart';
import 'package:matterleast/ui/app_sheet.dart';
import 'package:matterleast/ui/clickable.dart';
import 'package:matterleast/ui/confirm_dialog.dart';
import 'package:matterleast/ui/context_menu.dart';
import 'package:matterleast/ui/density.dart';
import 'package:matterleast/ui/emoji_glyph.dart';
import 'package:matterleast/ui/emoji_picker.dart';
import 'package:matterleast/ui/keep_in_view.dart';
import 'package:matterleast/ui/message_display.dart';
import 'package:matterleast/ui/person_tile.dart';
import 'package:matterleast/ui/picture_decoding.dart';
import 'package:matterleast/ui/post_files.dart';
import 'package:matterleast/ui/sheet_header.dart';
import 'package:matterleast/ui/spinner.dart';
import 'package:matterleast/ui/tokens.dart';
import 'package:pasteboard/pasteboard.dart';
import 'package:path/path.dart' as p;
import 'package:riverpod_annotation/riverpod_annotation.dart';

part 'composer.g.dart';

typedef PriorityOptions = ({
  bool priority,
  bool acknowledgements,
  PersistentNotifications? persistent,
});

/// Whether messages can be marked important or urgent, whether they can
/// ask for acknowledgement, and the persistent notifications this person
/// may use.
@riverpod
Stream<PriorityOptions> postPriorityOptions(Ref ref, String url) async* {
  final db = (await ref.watch(serverSessionProvider(url).future)).db;
  yield* db
      .watchFeatures()
      .asyncMap(
        (f) async => (
          priority: f.postPriority,
          acknowledgements: f.acknowledgements,
          persistent: persistentNotificationsFor(
            f.persistentNotifications,
            guest: isGuest(await db.syncText(SyncKeys.currentUserRoles)),
          ),
        ),
      )
      .distinct();
}

/// The longest message the server takes.
@riverpod
Stream<int> maxPostSize(Ref ref, String url) async* {
  final db = (await ref.watch(serverSessionProvider(url).future)).db;
  yield* db.watchFeatures().map((f) => f.maxPostSize).distinct();
}

/// The counter shows from this share of the limit on.
const _counterFrom = 0.9;

/// Where a message is written: suggestions above the field, then the field
/// and the send button. Where the user can't post, a notice says why.
class Composer extends ConsumerWidget {
  const Composer({
    required this.url,
    required this.channelId,
    required this.teamId,
    required this.hint,
    this.rootId = '',
    this.archived = false,
    this.autofocus = false,
    this.lastOwnPost,
    this.ownTexts,
    this.onReplyToNewest,
    this.focusNode,
    this.forward = '',
    this.onForwarded,
    this.unjoined = false,
    super.key,
  });

  final String url;
  final String channelId;
  final String rootId;
  final String teamId;
  final String hint;
  final bool archived;

  /// The newest message of the signed-in user here, for Up in an empty
  /// field.
  final PostItem? Function()? lastOwnPost;

  /// The user's own messages here, newest first, for Ctrl+Up.
  final List<String> Function()? ownTexts;

  /// Replies to the newest message, for Shift+Up in an empty field.
  final VoidCallback? onReplyToNewest;

  /// The field's focus, when the screen has to move it there.
  final FocusNode? focusNode;

  /// The field takes the keyboard when it first shows.
  final bool autofocus;

  /// The link of a message this composer forwards with its text; empty for
  /// an ordinary composer.
  final String forward;

  /// Called once the forward is queued.
  final VoidCallback? onForwarded;

  /// The channel is public and not joined yet; sending a forward joins it.
  final bool unjoined;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final rights = ref.watch(channelRightsProvider(url, channelId)).value;
    final block = archived ? PostingBlock.archived : rights?.block;
    if (block != null && !unjoined) return PostingNotice(block: block);
    final field = _ComposerField(
      url: url,
      channelId: channelId,
      rootId: rootId,
      teamId: teamId,
      hint: hint,
      autofocus: autofocus,
      lastOwnPost: lastOwnPost,
      ownTexts: ownTexts,
      onReplyToNewest: onReplyToNewest,
      focusNode: focusNode,
      forward: forward,
      onForwarded: onForwarded,
    );
    if (forward.isNotEmpty) return field;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ScheduledNotice(
          url: url,
          channelId: channelId,
          rootId: rootId,
          teamId: teamId,
        ),
        field,
      ],
    );
  }
}

class _ComposerField extends ConsumerStatefulWidget {
  const _ComposerField({
    required this.url,
    required this.channelId,
    required this.rootId,
    required this.teamId,
    required this.hint,
    required this.autofocus,
    required this.lastOwnPost,
    required this.ownTexts,
    required this.onReplyToNewest,
    required this.focusNode,
    required this.forward,
    required this.onForwarded,
  });

  final String forward;
  final VoidCallback? onForwarded;
  final PostItem? Function()? lastOwnPost;
  final List<String> Function()? ownTexts;
  final VoidCallback? onReplyToNewest;
  final FocusNode? focusNode;
  final String url;
  final String channelId;
  final String rootId;
  final String teamId;
  final String hint;
  final bool autofocus;

  @override
  ConsumerState<_ComposerField> createState() => _ComposerFieldState();
}

class _ComposerFieldState extends ConsumerState<_ComposerField> {
  final _text = TextEditingController();
  late final _focus = widget.focusNode ?? FocusNode();
  final _suggestionsShown = OverlayPortalController()..show();
  final _fieldLink = LayerLink();
  final _emojiButton = GlobalKey();
  final _blinking = ValueNotifier(true);
  static const _blinkFor = Duration(seconds: 10);
  Timer? _blinkStop;

  /// The draft is shown as it will look instead of the field.
  bool _preview = false;

  /// The field takes the cursor when it comes back from the preview.
  bool _refocus = false;

  /// The suggestion Enter and Tab take.
  int _highlight = 0;

  /// Which of the user's own messages Ctrl+Up put in the field, or -1, and
  /// what was typed before.
  int _historyAt = -1;
  String _historyDraft = '';
  String? _historyText;

  ComposerDraftProvider get _provider => composerDraftProvider(
    widget.url,
    widget.channelId,
    widget.rootId,
    forward: widget.forward,
  );

  @override
  void initState() {
    super.initState();
    _text.value = ref.read(_provider).text;
    _text.addListener(_typed);
    _wake();
    _focus.onKeyEvent = _onKey;
    _threadComposers.sync(this, widget.rootId.isNotEmpty);
    if (isDesktop) HardwareKeyboard.instance.addHandler(_typeToFocus);
    ref.read(_provider.notifier).inTeam(widget.teamId);
    // Taken once the field is in the tree, after anything that closed on
    // the way here gave the focus back.
    if (widget.autofocus) _focus.requestFocus();
  }

  @override
  void didUpdateWidget(_ComposerField old) {
    super.didUpdateWidget(old);
    _threadComposers.sync(this, widget.rootId.isNotEmpty);
    if (old.channelId != widget.channelId || old.rootId != widget.rootId) {
      _preview = false;
    }
    if (old.teamId != widget.teamId) {
      ref.read(_provider.notifier).inTeam(widget.teamId);
    }
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (event is KeyUpEvent) return KeyEventResult.ignored;
    final keys = HardwareKeyboard.instance;
    if (isDesktop &&
        event.logicalKey == LogicalKeyboardKey.keyV &&
        keys.isControlPressed &&
        !keys.isAltPressed) {
      // The text paste goes on as usual; an image alone is attached.
      unawaited(_pasteImage());
    }
    final value = ref.read(_provider);
    final suggestions = value.suggestions;
    final field = _text.value;
    final action = composerKey(
      key: event.logicalKey,
      shift: keys.isShiftPressed,
      control: keys.isControlPressed,
      alt: keys.isAltPressed,
      meta: keys.isMetaPressed,
      // A phone's soft keyboard sends no key events, so a key event here
      // is a hardware keyboard, which sends with Enter as the official app
      // does.
      enterSends:
          isDesktop ||
          (defaultTargetPlatform == TargetPlatform.android &&
              event.deviceType == ui.KeyEventDeviceType.keyboard),
      composing: field.composing.isValid && !field.composing.isCollapsed,
      suggestionsOpen: suggestions.isNotEmpty,
      editing: value.editing != null,
      empty: field.text.isEmpty,
      desktop: isDesktop,
    );
    if (action == null) return KeyEventResult.ignored;
    if (event is KeyRepeatEvent &&
        action != ComposerKey.nextSuggestion &&
        action != ComposerKey.previousSuggestion) {
      return KeyEventResult.handled;
    }
    final draft = ref.read(_provider.notifier);
    switch (action) {
      case ComposerKey.send:
        if (canSend(value, _limit, forwarding: widget.forward.isNotEmpty)) {
          unawaited(_send());
        }
      case ComposerKey.acceptSuggestion:
        draft.pick(suggestions[_highlight.clamp(0, suggestions.length - 1)]);
      case ComposerKey.nextSuggestion:
        setState(
          () => _highlight = movedHighlight(_highlight, 1, suggestions.length),
        );
      case ComposerKey.previousSuggestion:
        setState(
          () => _highlight = movedHighlight(_highlight, -1, suggestions.length),
        );
      case ComposerKey.closeSuggestions:
        draft.dismissSuggestions();
      case ComposerKey.editLast:
        unawaited(_editLast());
      case ComposerKey.stopEditing:
        draft.stopEditing();
      case ComposerKey.blur:
        node.unfocus();
      case ComposerKey.scrollUp:
        Actions.maybeInvoke(
          context,
          const ScrollMessagesIntent(MessageScroll.pageUp),
        );
      case ComposerKey.scrollDown:
        Actions.maybeInvoke(
          context,
          const ScrollMessagesIntent(MessageScroll.pageDown),
        );
    }
    return KeyEventResult.handled;
  }

  Future<void> _pasteImage() async {
    final bytes = await clipboardImage(
      () => Pasteboard.image,
      () => Pasteboard.text,
    );
    if (bytes == null || !mounted) return;
    final now = DateTime.now();
    final name = pastedImageName(now);
    // A loose file in the cache folder, which the sweep and the composer's
    // clean-up already handle for picker copies.
    final path = p.join(
      await LocalCopies.cacheDirectory(),
      '${now.microsecondsSinceEpoch}-$name',
    );
    await File(path).writeAsBytes(bytes);
    if (!mounted) {
      await _deletePicked(path);
      return;
    }
    _picked[path] = ref
        .read(_provider.notifier)
        .attach(
          open: () => Stream.value(bytes),
          name: name,
          size: bytes.length,
          path: path,
        );
  }

  static KeyEvent? _typedEvent;
  static final _threadComposers = ThreadComposers();

  /// Typing while no text field has the focus starts the message.
  bool _typeToFocus(KeyEvent event) {
    if (event is KeyUpEvent) return false;
    final keys = HardwareKeyboard.instance;
    final focus = FocusManager.instance.primaryFocus;
    final typed = typesIntoComposer(
      character: event.character,
      control: keys.isControlPressed,
      alt: keys.isAltPressed,
      meta: keys.isMetaPressed,
      textFocused: textHasFocus(),
      otherFocused: focus != null && focus is! FocusScopeNode,
      routeCurrent: ModalRoute.isCurrentOf(context) ?? true,
    );
    final yields = _threadComposers.isOutranked(this);
    if (!typed ||
        yields ||
        !_focus.canRequestFocus ||
        identical(event, _typedEvent)) {
      return false;
    }
    // Every composer on screen hears the key; a thread's composer outranks
    // the channel's, and among equals the first takes it.
    _typedEvent = event;
    _focus.requestFocus();
    _text.value = typedInto(_text.value, event.character!);
    return true;
  }

  int get _limit =>
      ref.read(maxPostSizeProvider(widget.url)).value ??
      ServerFeatures.defaultMaxPostSize;

  /// Edits the newest own message through the same checks as the message
  /// menu's Edit.
  Future<void> _editLast() async {
    final post = widget.lastOwnPost?.call();
    if (post == null) return;
    final facts = await ref.read(
      postMenuFactsProvider(widget.url, post, widget.teamId).future,
    );
    if (!mounted || !facts.rights.edit) return;
    ref.read(_provider.notifier).startEditing(post);
  }

  void _format(Format format) {
    _text.value = switch (format) {
      Format.bold => toggleWrap(_text.value, '**'),
      Format.italic => toggleWrap(_text.value, '_'),
      Format.strike => toggleWrap(_text.value, '~~'),
      Format.link => insertLink(_text.value),
      Format.code => toggleWrap(_text.value, '`'),
    };
  }

  void _stepHistory({required bool older}) {
    final texts = widget.ownTexts?.call() ?? const [];
    final at = steppedHistory(texts.length, _historyAt, older: older);
    if (at == _historyAt) return;
    if (_historyAt == -1) _historyDraft = _text.text;
    _historyAt = at;
    final text = at == -1 ? _historyDraft : texts[at];
    _historyText = text;
    _text.value = TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: text.length),
    );
  }

  void _typed() {
    _wake();
    if (_text.text != _historyText) _historyAt = -1;
    if (_text.value != ref.read(_provider).text) {
      ref.read(_provider.notifier).changed(_text.value);
    }
  }

  /// Like GTK, the caret blinks for 10 seconds after the last edit or move.
  void _wake() {
    if (!isDesktop) return;
    _blinkStop?.cancel();
    _blinkStop = Timer(_blinkFor, () => _blinking.value = false);
    _blinking.value = true;
  }

  @override
  void dispose() {
    _blinkStop?.cancel();
    _blinking.dispose();
    _threadComposers.sync(this, false);
    if (isDesktop) HardwareKeyboard.instance.removeHandler(_typeToFocus);
    _text.removeListener(_typed);
    _text.dispose();
    if (widget.focusNode == null) _focus.dispose();
    for (final MapEntry(key: path, value: upload) in _picked.entries) {
      unawaited(upload.whenComplete(() => _deletePicked(path)));
    }
    super.dispose();
  }

  /// Picker copies still shown as a preview, with their upload; deleted when
  /// the composer goes and the upload is over.
  final _picked = <String, Future<void>>{};

  static Future<void> _deletePicked(String path) async =>
      LocalCopies.deletePicked(await LocalCopies.cacheDirectory(), path);

  @override
  Widget build(BuildContext context) {
    ref.listen(_provider, (before, next) {
      if (_text.value != next.text) _text.value = next.text;
      if (before?.suggestions != next.suggestions) _highlight = 0;
      final startedEditing =
          next.editing != null && before?.editing != next.editing;
      if (startedEditing) {
        _text.selection = TextSelection.collapsed(offset: _text.text.length);
      }
      if (startedEditing || next.quotes > (before?.quotes ?? 0)) {
        _focus.requestFocus();
      }
    });
    final value = ref.watch(_provider);
    final suggestions = value.suggestions;
    final canUpload =
        value.editing == null &&
        widget.forward.isEmpty &&
        (ref.watch(featuresProvider(widget.url)).value?.fileUploads ?? true) &&
        value.attachments.length < maxAttachments;
    // Over the messages, so the list doesn't shrink and move under the
    // reader while they come and go.
    return OverlayPortal.overlayChildLayoutBuilder(
      controller: _suggestionsShown,
      overlayChildBuilder: (context, info) {
        if (suggestions.isEmpty) return const SizedBox.shrink();
        final field = MatrixUtils.transformRect(
          info.childPaintTransform,
          Offset.zero & info.childSize,
        );
        final width = suggestionWidth(
          _fieldLink.leaderSize?.width ?? field.width,
          info.overlaySize.width,
          desktop: isDesktop,
        );
        final list = ConstrainedBox(
          constraints: BoxConstraints(maxHeight: math.max(0, field.top)),
          child: TextFieldTapRegion(
            child: SuggestionList(
              url: widget.url,
              suggestions: suggestions,
              highlighted: _highlight,
              onPick: ref.read(_provider.notifier).pick,
            ),
          ),
        );
        // A desktop card hangs from the text field's own left edge.
        return isDesktop
            ? Positioned(
                left: 0,
                top: 0,
                width: width,
                child: CompositedTransformFollower(
                  link: _fieldLink,
                  showWhenUnlinked: false,
                  targetAnchor: Alignment.topLeft,
                  followerAnchor: Alignment.bottomLeft,
                  child: list,
                ),
              )
            : Positioned(
                left: field.left,
                width: width,
                bottom: info.overlaySize.height - field.top,
                child: list,
              );
      },
      child: Actions(
        actions: {
          ReplyToNewestIntent: EnabledAction<ReplyToNewestIntent>(
            enabled: () =>
                widget.onReplyToNewest != null &&
                _text.text.isEmpty &&
                value.editing == null &&
                suggestions.isEmpty,
            onInvoke: (_) => widget.onReplyToNewest!(),
          ),
          TogglePreviewIntent: EnabledAction<TogglePreviewIntent>(
            enabled: () => _preview || _focus.hasFocus,
            onInvoke: (_) => _showPreview(!_preview),
          ),
          FormatIntent: EnabledAction<FormatIntent>(
            enabled: () => _focus.hasFocus && !_preview,
            onInvoke: (intent) => _format(intent.format),
          ),
          IndentListIntent: EnabledAction<IndentListIntent>(
            enabled: () =>
                _focus.hasFocus &&
                !_preview &&
                suggestions.isEmpty &&
                onListItems(_text.value),
            onInvoke: (intent) {
              final indented = indentListItems(
                _text.value,
                outdent: intent.outdent,
              );
              if (indented != null) _text.value = indented;
            },
          ),
          // Typing keeps the page keys the field leaves unused to itself.
          ScrollMessagesIntent: EnabledAction<ScrollMessagesIntent>(
            enabled: () => _focus.hasFocus && _text.text.isNotEmpty,
            onInvoke: (_) {},
          ),
          StepHistoryIntent: EnabledAction<StepHistoryIntent>(
            enabled: () => _focus.hasFocus && value.editing == null,
            onInvoke: (intent) => _stepHistory(older: intent.older),
          ),
          UploadFileIntent: EnabledAction<UploadFileIntent>(
            enabled: () => canUpload,
            onInvoke: (_) => unawaited(_addFiles(PickSource.files)),
          ),
          EmojiPickerIntent: EnabledAction<EmojiPickerIntent>(
            enabled: () => true,
            onInvoke: (_) {
              final button = _emojiButton.currentContext;
              unawaited(
                _pickEmoji(button == null ? null : globalRectOf(button)),
              );
            },
          ),
        },
        child: _field(context, value),
      ),
    );
  }

  Widget _field(BuildContext context, ComposerValue value) {
    final tokens = context.tokens;
    final style = Theme.of(context).textTheme.bodyLarge
        ?.forMessages(context, fallbackSize: 16);
    final line =
        MediaQuery.textScalerOf(context).scale(style?.fontSize ?? 16) *
        (style?.height ?? 1);
    final density = Theme.of(context).visualDensity.baseSizeAdjustment.dy;
    // One line of the field is as high as the buttons, which are centred on it.
    final rowHeight = math.max(
      _composerRowHeight,
      line + 2 * Spacing.sm + density,
    );
    final padding = (rowHeight - line - density) / 2;
    final limit =
        ref.watch(maxPostSizeProvider(widget.url)).value ??
        ServerFeatures.defaultMaxPostSize;
    final length = value.text.text.length;
    final editing = value.editing;
    final files = value.attachments;
    final options = ref.watch(postPriorityOptionsProvider(widget.url)).value;
    final features = ref.watch(featuresProvider(widget.url)).value;
    final uploads = features?.fileUploads ?? true;
    final forwarding = widget.forward.isNotEmpty;
    final canPrioritize =
        !forwarding && widget.rootId.isEmpty && (options?.priority ?? false);
    final sendable = canSend(value, limit, forwarding: forwarding);
    final canBurn =
        !forwarding && widget.rootId.isEmpty && (features?.burnOnRead ?? false);
    // Kept current for the schedule picker.
    ref.watch(manualTimeZoneProvider(widget.url));
    final burning =
        canBurn &&
        ref.watch(burnOnReadChoiceProvider(widget.url, widget.channelId));
    final canSchedule =
        !forwarding &&
        editing == null &&
        !burning &&
        (features?.scheduledPosts ?? false) &&
        !value.text.text.trimLeft().startsWith('/');
    return RepaintBoundary(
      child: Material(
        color: Theme.of(context).colorScheme.surfaceContainer,
        child: SafeArea(
          top: false,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (editing != null)
                Padding(
                  padding: const EdgeInsets.only(left: Spacing.lg),
                  child: Row(
                    children: [
                      Icon(Icons.edit, size: 18, color: tokens.muted),
                      const SizedBox(width: Spacing.sm),
                      Expanded(
                        child: Text.rich(
                          TextSpan(
                            text: 'Editing message',
                            style: Theme.of(context).textTheme.labelLarge,
                            children: [
                              if (isDesktop)
                                TextSpan(
                                  text: '  Esc to cancel · Enter to save',
                                  style: Theme.of(context).textTheme.bodySmall
                                      ?.copyWith(color: tokens.muted),
                                ),
                            ],
                          ),
                        ),
                      ),
                      IconButton(
                        tooltip: 'Cancel editing',
                        onPressed: ref.read(_provider.notifier).stopEditing,
                        icon: const Icon(Icons.close),
                      ),
                    ],
                  ),
                ),
              if (files.isNotEmpty && editing == null)
                AttachmentStrip(
                  url: widget.url,
                  attachments: files,
                  onRemove: ref.read(_provider.notifier).detach,
                  stalled: !ref.watch(serverLiveProvider(widget.url)),
                ),
              if (value.priority case final priority?
                  when canPrioritize && editing == null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(
                    Spacing.md,
                    Spacing.sm,
                    Spacing.md,
                    0,
                  ),
                  child: Align(
                    alignment: AlignmentDirectional.centerStart,
                    child: PriorityChip(
                      priority: priority,
                      onPressed: () => _pickPriority(
                        options!.acknowledgements,
                        options.persistent,
                      ),
                      onDeleted: () =>
                          ref.read(_provider.notifier).setPriority(null),
                    ),
                  ),
                ),
              if (burning && editing == null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(
                    Spacing.md,
                    Spacing.sm,
                    Spacing.md,
                    0,
                  ),
                  child: Align(
                    alignment: AlignmentDirectional.centerStart,
                    child: BurnOnReadChip(
                      duration: features!.burnOnReadDuration,
                      onDeleted: () => ref
                          .read(
                            burnOnReadChoiceProvider(
                              widget.url,
                              widget.channelId,
                            ).notifier,
                          )
                          .set(on: false),
                    ),
                  ),
                ),
              if (length >= limit * _counterFrom)
                Padding(
                  padding: const EdgeInsets.fromLTRB(
                    Spacing.lg,
                    Spacing.xs,
                    Spacing.lg,
                    0,
                  ),
                  child: Text(
                    '$length / $limit',
                    textAlign: TextAlign.end,
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: length > limit
                          ? Theme.of(context).colorScheme.error
                          : tokens.muted,
                    ),
                  ),
                ),
              if (_preview) PreviewChip(onEdit: () => _showPreview(false)),
              Padding(
                // Keeps the field itself when bars appear above it.
                key: const ValueKey('composer-field'),
                padding: const EdgeInsets.fromLTRB(
                  Spacing.xs,
                  Spacing.sm,
                  Spacing.xs,
                  Spacing.sm,
                ),
                child: Column(
                  children: [
                    if (context.density.plainComposer)
                      FormatBar(
                        previewing: _preview,
                        onPreview: () => _showPreview(!_preview),
                        onFormat: _preview
                            ? null
                            : (format) {
                                _format(format);
                                _focus.requestFocus();
                              },
                      ),
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.end,
                      children: [
                        if (editing == null &&
                            !forwarding &&
                            (uploads ||
                                canPrioritize ||
                                canBurn ||
                                canSchedule ||
                                !context.density.plainComposer))
                          _rowCentred(
                            rowHeight,
                            Builder(
                              builder: (button) => IconButton(
                                tooltip: 'Attach',
                                onPressed:
                                    (!uploads ||
                                            files.length >= maxAttachments) &&
                                        !canPrioritize &&
                                        !canBurn &&
                                        !canSchedule &&
                                        context.density.plainComposer
                                    ? null
                                    : () => _attach(
                                        anchor: globalRectOf(button),
                                        uploads: uploads,
                                        priority: canPrioritize
                                            ? options
                                            : null,
                                        burnOnRead: canBurn,
                                        schedule: canSchedule ? sendable : null,
                                        preview: !context.density.plainComposer,
                                      ),
                                icon: const Icon(Icons.add_circle_outline),
                              ),
                            ),
                          )
                        else
                          const SizedBox(width: Spacing.md),
                        Expanded(
                          // On desktop the field grows up to a third of the
                          // window, then scrolls; a phone keeps six lines.
                          child: _preview
                              ? ComposerPreview(
                                  url: widget.url,
                                  teamId: widget.teamId,
                                  channelId: widget.channelId,
                                  text: value.text.text,
                                  style: style,
                                  padding: padding,
                                  maxHeight: isDesktop
                                      ? MediaQuery.sizeOf(context).height * 0.35
                                      : line * 6 + 2 * padding,
                                  onEdit: () => _showPreview(false),
                                )
                              : CompositedTransformTarget(
                                  link: _fieldLink,
                                  child: ConstrainedBox(
                                    constraints: BoxConstraints(
                                      maxHeight: isDesktop
                                          ? MediaQuery.sizeOf(context).height *
                                                0.35
                                          : double.infinity,
                                    ),
                                    child: Stack(
                                      children: [
                                        TickersWhile(
                                          active: DesktopShell.focus,
                                          child: TickersWhile(
                                            active: _blinking,
                                            child: TextField(
                                              controller: _text,
                                              onTap: _wake,
                                              inputFormatters: const [
                                                LinkOverSelection(),
                                                ComposerMarkdown(),
                                              ],
                                              focusNode: _focus,
                                              autofocus: _refocus,
                                              style: style,
                                              minLines: 1,
                                              maxLines: isDesktop ? null : 6,
                                              textAlignVertical:
                                                  TextAlignVertical.center,
                                              keyboardType:
                                                  TextInputType.multiline,
                                              textCapitalization:
                                                  TextCapitalization.sentences,
                                              decoration: InputDecoration(
                                                hintText: widget.hint,
                                                hintMaxLines: 1,
                                                filled: !context
                                                    .density
                                                    .plainComposer,
                                                isDense: true,
                                                border: OutlineInputBorder(
                                                  borderRadius:
                                                      BorderRadius.circular(
                                                        context
                                                            .density
                                                            .fieldRadius,
                                                      ),
                                                  borderSide:
                                                      context
                                                          .density
                                                          .plainComposer
                                                      ? BorderSide(
                                                          color: tokens.divider,
                                                        )
                                                      : BorderSide.none,
                                                ),
                                                contentPadding:
                                                    EdgeInsetsDirectional.fromSTEB(
                                                      Spacing.lg,
                                                      padding,
                                                      48,
                                                      padding,
                                                    ),
                                              ),
                                            ),
                                          ),
                                        ),
                                        // At the bottom like send, so a long message keeps
                                        // it next to the line being written.
                                        PositionedDirectional(
                                          end: 0,
                                          bottom: 0,
                                          child: Builder(
                                            builder: (button) => _rowCentred(
                                              rowHeight,
                                              IconButton(
                                                key: _emojiButton,
                                                tooltip: 'Emoji',
                                                onPressed: () => _pickEmoji(
                                                  globalRectOf(button),
                                                ),
                                                icon: const Icon(Icons.mood),
                                              ),
                                            ),
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                        ),
                        const SizedBox(width: Spacing.xs),
                        _rowCentred(
                          rowHeight,
                          SendButton(
                            editing: editing != null,
                            onSend: sendable ? _send : null,
                            onSchedule: sendable && canSchedule
                                ? _schedule
                                : null,
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _showPreview(bool on) {
    if (on == _preview) return;
    setState(() {
      _preview = on;
      _refocus = !on;
    });
  }

  Future<void> _pickEmoji(Rect? anchor) async {
    final draft = ref.read(_provider.notifier);
    // The keyboard comes back only if it was up: picking an emoji alone
    // shouldn't pull it over the messages.
    final typing = _focus.hasFocus || isDesktop;
    void insert(String name) =>
        draft.insert(unicodeForName(name) ?? ':$name: ');
    final name = await showEmojiPicker(
      context,
      widget.url,
      anchor: anchor,
      onKeepOpen: insert,
    );
    if (name == null) return;
    insert(name);
    if (typing) _focus.requestFocus();
  }

  Future<void> _pickPriority(
    bool acknowledgements,
    PersistentNotifications? persistent, {
    Rect? anchor,
  }) async {
    final draft = ref.read(_provider.notifier);
    final picked = await showAppSheet<api.PostPriority>(
      context: context,
      anchor: anchor,
      showDragHandle: true,
      builder: (_) => PriorityPicker(
        initial: ref.read(_provider).priority,
        acknowledgements: acknowledgements,
        persistent: persistent,
      ),
    );
    if (picked == null) return;
    draft.setPriority(
      picked.priority == api.PostPriorityPriority.empty ? null : picked,
    );
  }

  /// Files only with [uploads]; priority unless [priority] is null;
  /// the burn-on-read switch with [burnOnRead]; scheduling unless
  /// [schedule] is null, usable once it is true.
  Future<void> _attach({
    required Rect? anchor,
    required bool uploads,
    required PriorityOptions? priority,
    bool burnOnRead = false,
    bool? schedule,
    bool preview = false,
  }) async {
    final room = maxAttachments - ref.read(_provider).attachments.length;
    final source = await showAppSheet<PickSource>(
      context: context,
      anchor: anchor,
      showDragHandle: true,
      builder: (sheet) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (uploads)
              for (final (source, icon, label) in pickSources(
                desktop: isDesktop,
              ))
                ListTile(
                  leading: Icon(icon),
                  title: Text(label),
                  enabled: room > 0,
                  onTap: () => Navigator.of(sheet).pop(source),
                ),
            if (preview)
              ListTile(
                leading: const Icon(Icons.visibility_outlined),
                title: const Text('Preview'),
                onTap: () {
                  Navigator.of(sheet).pop();
                  _showPreview(true);
                },
              ),
            if (priority != null)
              ListTile(
                leading: const Icon(Icons.flag_outlined),
                title: const Text('Message priority'),
                onTap: () {
                  Navigator.of(sheet).pop();
                  unawaited(
                    _pickPriority(
                      priority.acknowledgements,
                      priority.persistent,
                      anchor: anchor,
                    ),
                  );
                },
              ),
            if (schedule != null)
              ListTile(
                leading: const Icon(Icons.schedule_send_outlined),
                title: const Text('Schedule message'),
                subtitle: schedule ? null : const Text('Write a message first'),
                enabled: schedule,
                onTap: () {
                  Navigator.of(sheet).pop();
                  unawaited(_schedule());
                },
              ),
            if (burnOnRead)
              Consumer(
                builder: (context, ref, _) {
                  final choice = burnOnReadChoiceProvider(
                    widget.url,
                    widget.channelId,
                  );
                  return SwitchListTile.adaptive(
                    secondary: const Icon(Icons.local_fire_department_outlined),
                    title: const Text('Burn on read'),
                    subtitle: const Text(
                      'Hidden until opened, then deleted after a while',
                    ),
                    value: ref.watch(choice),
                    onChanged: (on) {
                      ref.read(choice.notifier).set(on: on);
                      Navigator.of(sheet).pop();
                    },
                  );
                },
              ),
          ],
        ),
      ),
    );
    if (source != null) await _addFiles(source);
  }

  Future<void> _addFiles(PickSource source) async {
    final room = maxAttachments - ref.read(_provider).attachments.length;
    final picked = await pickFiles(source, room);
    if (!mounted) return;
    if (picked.length > room) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('A message can carry $maxAttachments files at most.'),
        ),
      );
    }
    final draft = ref.read(_provider.notifier);
    for (final f in picked.take(room)) {
      final copy = f.file.path;
      // A copy with a preview stays until the composer goes, so the
      // thumbnail can still be read.
      final upload = draft.attach(
        open: f.file.openRead,
        name: f.name,
        size: f.size,
        path: f.path,
      );
      if (f.path != null) {
        _picked[copy] = upload;
      } else {
        unawaited(upload.whenComplete(() => _deletePicked(copy)));
      }
    }
  }

  Future<void> _schedule() async {
    // Down for good: a day and a time picker may follow the sheet.
    FocusManager.instance.primaryFocus?.unfocus();
    final zone = ref.read(manualTimeZoneProvider(widget.url)).value;
    final at = await pickScheduleTime(context, zone: zone);
    if (at != null && mounted) await _send(at: at);
  }

  String _when(DateTime at) => untilLabel(
    at,
    DateTime.now(),
    use24: MediaQuery.alwaysUse24HourFormatOf(context),
  );

  /// Asks once before an urgent message goes out that notifies its
  /// recipients again and again; true to send.
  Future<bool> _confirmPersistent() async {
    final draft = ref.read(_provider);
    final interval = ref
        .read(featuresProvider(widget.url))
        .value
        ?.persistentNotifications
        ?.interval;
    if (interval == null ||
        widget.forward.isNotEmpty ||
        widget.rootId.isNotEmpty ||
        draft.priority?.persistentNotifications != true ||
        draft.priority?.priority != api.PostPriorityPriority.urgent) {
      return true;
    }
    if (!mounted) return false;
    return confirm(
      context,
      title: 'Send persistent notifications?',
      body: '${persistentNotificationsNote(interval)} Send?',
      action: 'Send',
    );
  }

  /// Sends now, or at [at] where the server schedules it.
  Future<void> _send({DateTime? at}) async {
    final messenger = ScaffoldMessenger.of(context);
    final navigator = Navigator.of(context);
    final outcome = await ref
        .read(_provider.notifier)
        .submit(
          teamId: widget.teamId,
          at: at,
          burnOnRead:
              widget.rootId.isEmpty &&
              ref.read(
                burnOnReadChoiceProvider(widget.url, widget.channelId),
              ) &&
              (ref.read(featuresProvider(widget.url)).value?.burnOnRead ??
                  false),
          confirmMention: (message) async =>
              mounted &&
              await confirmChannelMention(
                context,
                ref,
                widget.url,
                widget.channelId,
                message,
              ) &&
              await _confirmPersistent(),
        );
    if (_preview && mounted) {
      setState(() {
        _preview = false;
        _refocus = isDesktop;
      });
    }
    switch (outcome) {
      case SubmitOpenLink(:final uri):
        await openLinkFromMessage(navigator, uri);
      case SubmitFailed(:final text):
        messenger.showSnackBar(SnackBar(content: Text(text)));
      case SubmitScheduled(:final at):
        messenger.showSnackBar(
          SnackBar(content: Text('Scheduled for ${_when(at)}')),
        );
      case SubmitForwarded():
        widget.onForwarded?.call();
        return;
      case SubmitDone():
    }
    // Back from the send button, but not from a form the command opened.
    if (isDesktop && mounted && (_focus.enclosingScope?.hasFocus ?? false)) {
      _focus.requestFocus();
    }
  }
}

/// The priority the message will be sent with, above the field; a tap
/// changes it.
class PriorityChip extends StatelessWidget {
  const PriorityChip({
    required this.priority,
    required this.onPressed,
    required this.onDeleted,
    super.key,
  });

  final api.PostPriority priority;
  final VoidCallback onPressed;
  final VoidCallback onDeleted;

  @override
  Widget build(BuildContext context) {
    final urgent = priority.priority == api.PostPriorityPriority.urgent;
    final colors = Theme.of(context).colorScheme;
    return InputChip(
      mouseCursor: clickCursor,
      visualDensity: VisualDensity.compact,
      avatar: Icon(
        urgent ? Icons.error : Icons.info,
        color: urgent ? colors.error : colors.primary,
      ),
      label: Text(
        [
          if (urgent) 'Urgent' else 'Important',
          if (priority.requestedAck ?? false) 'acknowledgement requested',
          if (urgent && (priority.persistentNotifications ?? false))
            'persistent notifications',
        ].join(' · '),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
      tooltip: 'Message priority',
      onPressed: onPressed,
      onDeleted: onDeleted,
      deleteButtonTooltipMessage: 'Remove priority',
    );
  }
}

/// Standard, important or urgent, and whether to ask for acknowledgement.
class PriorityPicker extends StatefulWidget {
  const PriorityPicker({
    required this.initial,
    required this.acknowledgements,
    this.persistent,
    super.key,
  });

  final api.PostPriority? initial;
  final bool acknowledgements;

  /// What the server allows; null hides the option.
  final PersistentNotifications? persistent;

  @override
  State<PriorityPicker> createState() => _PriorityPickerState();
}

class _PriorityPickerState extends State<PriorityPicker> {
  late var _level = widget.initial?.priority ?? api.PostPriorityPriority.empty;
  late var _ack = widget.initial?.requestedAck ?? false;
  late var _repeat = widget.initial?.persistentNotifications ?? false;

  @override
  Widget build(BuildContext context) => SafeArea(
    child: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        const SheetHeader('Message priority'),
        RadioGroup<api.PostPriorityPriority>(
          groupValue: _level,
          onChanged: (v) => setState(() {
            _level = v ?? _level;
            if (_level != api.PostPriorityPriority.urgent) _repeat = false;
          }),
          child: Column(
            children: [
              for (final (level, icon, label) in const [
                (
                  api.PostPriorityPriority.empty,
                  Icons.flag_outlined,
                  'Standard',
                ),
                (api.PostPriorityPriority.important, Icons.info, 'Important'),
                (api.PostPriorityPriority.urgent, Icons.error, 'Urgent'),
              ])
                RadioListTile(
                  value: level,
                  secondary: Icon(icon),
                  title: Text(label),
                ),
            ],
          ),
        ),
        if (widget.acknowledgements)
          SwitchListTile.adaptive(
            value: _ack,
            onChanged: (v) => setState(() => _ack = v),
            title: const Text('Request acknowledgement'),
          ),
        if (widget.persistent case final persistent?
            when _level == api.PostPriorityPriority.urgent)
          SwitchListTile.adaptive(
            value: _repeat,
            onChanged: (v) => setState(() => _repeat = v),
            title: const Text('Send persistent notifications'),
            subtitle: Text(persistentNotificationsNote(persistent.interval)),
          ),
        Padding(
          padding: const EdgeInsets.all(Spacing.lg),
          child: Align(
            alignment: Alignment.centerRight,
            child: FilledButton(
              onPressed: () => Navigator.of(context).pop(
                api.PostPriority(
                  priority: _level,
                  requestedAck: widget.acknowledgements && _ack,
                  persistentNotifications:
                      widget.persistent != null &&
                          _level == api.PostPriorityPriority.urgent &&
                          _repeat
                      ? true
                      : null,
                ),
              ),
              child: const Text('Apply'),
            ),
          ),
        ),
      ],
    ),
  );
}

enum PickSource { camera, media, files }

typedef PickChoice = (PickSource, IconData, String);

/// What the + sheet offers; desktops have no camera to take a photo with.
List<PickChoice> pickSources({required bool desktop}) => [
  if (!desktop)
    (PickSource.camera, Icons.photo_camera_outlined, 'Take a photo'),
  (PickSource.media, Icons.photo_library_outlined, 'Photos and videos'),
  (PickSource.files, Icons.attach_file, 'Files'),
];

typedef PickedFile = ({XFile file, String? path, String name, int size});

/// Files the user picks from the camera, the photo picker or the
/// documents UI. The photo picker needs no media permission.
Future<List<PickedFile>> pickFiles(PickSource source, int room) async {
  final platform = ImagePickerPlatform.instance;
  if (platform is ImagePickerAndroid) platform.useAndroidPhotoPicker = true;
  Future<PickedFile> of(XFile f) async =>
      (file: f, path: f.path, name: f.name, size: await f.length());
  switch (source) {
    case PickSource.camera:
      final photo = await ImagePicker().pickImage(source: ImageSource.camera);
      return [if (photo != null) await of(photo)];
    case PickSource.media:
      final media = await ImagePicker().pickMultipleMedia(
        limit: room > 1 ? room : null,
      );
      return [for (final m in media) await of(m)];
    case PickSource.files:
      final result = await FilePicker.pickFiles();
      return [
        for (final f in result)
          (
            file: f.xFile,
            path: f.xFile.path,
            name: f.name,
            size: await f.xFile.length(),
          ),
      ];
  }
}

/// The files of the message being written, each with its progress and a
/// way to take it off.
class AttachmentStrip extends ConsumerWidget {
  const AttachmentStrip({
    required this.url,
    required this.attachments,
    required this.onRemove,
    this.stalled = false,
    super.key,
  });

  final String url;
  final List<Attachment> attachments;
  final ValueChanged<String> onRemove;

  /// The server isn't live, so the last progress may no longer hold; the
  /// bars wait without a value.
  final bool stalled;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final tokens = context.tokens;
    final text = Theme.of(context).textTheme;
    // The file cards hold two lines of text, which grow with the font.
    final scale = MediaQuery.textScalerOf(context).scale(1).clamp(1.0, 2.0);
    return SizedBox(
      height: 96 + 40 * (scale - 1),
      child: ListView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.fromLTRB(
          Spacing.lg,
          Spacing.sm,
          Spacing.lg,
          0,
        ),
        children: [
          for (final a in attachments)
            Padding(
              padding: const EdgeInsets.only(right: Spacing.sm),
              child: GestureDetector(
                onTap: a.canOpen ? () => _open(context, ref, a) : null,
                onSecondaryTapUp: isDesktop
                    ? (d) => _menu(context, a, d.globalPosition)
                    : null,
                child: Semantics(
                  container: true,
                  label: [
                    a.name,
                    a.error ?? (a.uploading ? 'uploading' : 'attached'),
                  ].join(', '),
                  child: SizedBox(
                    width: a.hasPicture ? 88 : 180,
                    child: _Openable(
                      name: a.canOpen ? a.name : null,
                      child: Card.outlined(
                        margin: EdgeInsets.zero,
                        clipBehavior: Clip.antiAlias,
                        child: Stack(
                          fit: StackFit.expand,
                          children: [
                            if (a.hasPicture)
                              ExcludeSemantics(
                                child: _Picture(url: url, attachment: a),
                              )
                            else
                              Padding(
                                padding: const EdgeInsets.fromLTRB(
                                  Spacing.sm,
                                  Spacing.sm,
                                  Spacing.xl,
                                  Spacing.sm,
                                ),
                                child: ExcludeSemantics(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Icon(
                                        Icons.insert_drive_file_outlined,
                                        color: tokens.muted,
                                      ),
                                      Text(
                                        a.name,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: text.labelMedium,
                                      ),
                                      Text(
                                        a.error ?? fileSizeText(a.size),
                                        maxLines: 2,
                                        overflow: TextOverflow.ellipsis,
                                        style: text.bodySmall?.copyWith(
                                          color: a.error != null
                                              ? Theme.of(context)
                                                    .colorScheme
                                                    .error
                                              : tokens.muted,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            if (a.error != null && a.hasPicture)
                              ColoredBox(
                                color: Theme.of(context)
                                    .colorScheme
                                    .errorContainer
                                    .withValues(alpha: 0.85),
                                child: Center(
                                  child: Icon(
                                    Icons.error_outline,
                                    color: Theme.of(context).colorScheme.error,
                                  ),
                                ),
                              ),
                            if (a.uploading)
                              Align(
                                alignment: Alignment.bottomCenter,
                                child: ProgressBar(
                                  value: a.progress > 0 && !stalled
                                      ? a.progress
                                      : null,
                                ),
                              ),
                            Align(
                              alignment: Alignment.topRight,
                              child: IconButton.filledTonal(
                                iconSize: 16,
                                tooltip: a.uploading
                                    ? 'Cancel upload'
                                    : 'Remove',
                                onPressed: () => onRemove(a.clientId),
                                icon: const Icon(Icons.close),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  /// Opens the pictures of the draft in the gallery, at [a]; any other file
  /// as it would from a message.
  void _open(BuildContext context, WidgetRef ref, Attachment a) {
    if (a case Attachment(hasPicture: false, :final info?)) {
      openFile(
        context,
        ref,
        url: url,
        file: PostFile.from(info),
        author: 'Draft',
        sentAt: DateTime.now(),
      );
      return;
    }
    final pictures = [
      for (final b in attachments)
        if (b.hasPicture) b,
    ];
    unawaited(
      Navigator.of(context, rootNavigator: true).push(
        galleryRoute(
          url: url,
          files: [
            for (final b in pictures)
              if (b case Attachment(path: null, :final info?))
                PostFile.from(info)
              else
                PostFile(
                  id: b.clientId,
                  name: b.name,
                  extension: b.name.split('.').last.toLowerCase(),
                  localPath: b.path,
                ),
          ],
          initialIndex: pictures.indexOf(a),
          heroPrefix: 'draft',
          author: 'Draft',
          sentAt: DateTime.now(),
        ),
      ),
    );
  }

  Future<void> _menu(BuildContext context, Attachment a, Offset at) async {
    final remove = await showMenuAt<bool>(context, at, [
      MenuItem(
        value: true,
        child: MenuEntry(
          icon: Icons.close,
          label: a.uploading ? 'Cancel upload' : 'Remove',
        ),
      ),
    ]);
    if (remove ?? false) onRemove(a.clientId);
  }
}

/// The picture of [attachment], from the device while its copy is there, then
/// from the server.
class _Picture extends StatelessWidget {
  const _Picture({required this.url, required this.attachment});

  final String url;
  final Attachment attachment;

  @override
  Widget build(BuildContext context) {
    final path = attachment.path;
    if (path == null) return _uploaded();
    return Image.file(
      File(path),
      fit: BoxFit.cover,
      cacheWidth: 264,
      errorBuilder: (_, _, _) => _uploaded(),
    );
  }

  Widget _uploaded() {
    final info = attachment.info;
    if (info == null || !(info.hasPreviewImage ?? false)) {
      return const Icon(Icons.image_outlined);
    }
    return LayoutBuilder(
      builder: (context, box) => MediaPicture(
        url: url,
        file: PostFile.from(info),
        size: box.biggest,
        decodeWidth: 264 / decodeRatio(context),
        loadNow: true,
      ),
    );
  }
}

/// A file of the draft: a hand and a tooltip on desktop, where [name] is
/// set when it opens.
class _Openable extends StatelessWidget {
  const _Openable({required this.name, required this.child});

  final String? name;
  final Widget child;

  @override
  Widget build(BuildContext context) => switch (name) {
    final name? when isDesktop => MouseRegion(
      cursor: SystemMouseCursors.click,
      child: Tooltip(message: 'Open $name', child: child),
    ),
    _ => child,
  };
}

/// Pure: a byte count in the units people read.
String fileSizeText(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(0)} KB';
  return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
}

/// What completes the word at the cursor, newest match closest to the
/// field.
class SuggestionList extends ConsumerWidget {
  const SuggestionList({
    required this.url,
    required this.suggestions,
    required this.onPick,
    this.highlighted,
    super.key,
  });

  final String url;
  final List<Suggestion> suggestions;
  final ValueChanged<Suggestion> onPick;

  /// The row the keyboard would pick, if it is in use.
  final int? highlighted;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final scheme = Theme.of(context).colorScheme;
    return ConstrainedBox(
      constraints: BoxConstraints(
        maxHeight: MediaQuery.sizeOf(context).height * 0.3,
      ),
      child: Material(
        color: Theme.of(context).colorScheme.surfaceContainerHigh,
        // An edge, so a single suggestion doesn't read as a message; on
        // desktop a floating card.
        elevation: isDesktop ? 3 : 0,
        clipBehavior: isDesktop ? Clip.antiAlias : Clip.none,
        shape: isDesktop
            ? RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(Spacing.sm),
                side: BorderSide(color: scheme.outlineVariant),
              )
            : Border(top: BorderSide(color: scheme.outlineVariant)),
        child: ListTileTheme(
          data: ListTileThemeData(
            selectedColor: scheme.onSecondaryContainer,
            selectedTileColor: scheme.secondaryContainer,
          ),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (var i = 0; i < suggestions.length; i++)
                  _Keep(
                    selected: i == highlighted,
                    child: _row(context, suggestions[i], i == highlighted),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _row(BuildContext context, Suggestion s, bool selected) {
    final tokens = context.tokens;
    Widget row(Widget leading, String title, String subtitle) => ListTile(
      dense: true,
      selected: selected,
      leading: SizedBox(width: 32, child: Center(child: leading)),
      title: Text(title, maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: subtitle.isEmpty
          ? null
          : Text(
              subtitle,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: selected ? null : TextStyle(color: tokens.muted),
            ),
      onTap: () => onPick(s),
    );
    return switch (s) {
      UserSuggestion() => PersonTile(
        dense: true,
        selected: selected,
        serverUrl: url,
        userId: s.id,
        name: [
          '${s.firstName} ${s.lastName}'.trim(),
          if (s.nickname.isNotEmpty) '(${s.nickname})',
        ].where((p) => p.isNotEmpty).join(' '),
        username: s.username,
        note: s.outOfChannel ? 'not in channel' : null,
        onTap: () => onPick(s),
      ),
      SpecialMention() => row(
        const Icon(Icons.campaign_outlined),
        '@${s.handle}',
        s.onlineOnly
            ? 'Notifies everyone online in this channel'
            : 'Notifies everyone in this channel',
      ),
      GroupSuggestion() => row(
        const Icon(Icons.groups_outlined),
        '@${s.name}',
        groupDetails(s),
      ),
      ChannelSuggestion() => row(
        Icon(s.type == 'P' ? Icons.lock_outline : Icons.tag),
        s.displayName,
        '~${s.name}',
      ),
      EmojiSuggestion() => row(
        EmojiGlyph(name: s.name, size: 24, serverUrl: url),
        ':${s.name}:',
        '',
      ),
      CommandSuggestion() => row(
        const Icon(Icons.terminal),
        '/${s.complete}${s.hint.isEmpty ? '' : ' ${s.hint}'}',
        s.description,
      ),
    };
  }
}

/// Keeps the row the keyboard moved to in view.
class _Keep extends StatefulWidget {
  const _Keep({required this.selected, required this.child});

  final bool selected;
  final Widget child;

  @override
  State<_Keep> createState() => _KeepState();
}

class _KeepState extends State<_Keep> {
  @override
  void initState() {
    super.initState();
    _show();
  }

  @override
  void didUpdateWidget(_Keep old) {
    super.didUpdateWidget(old);
    if (!old.selected) _show();
  }

  void _show() {
    if (!widget.selected) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) keepInView(context);
    });
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

/// The height of a one-line composer row: the buttons' touch target.
double get _composerRowHeight => isDesktop ? 40 : kMinInteractiveDimension;

/// [button] centred in a one-line row, so it lines up with a single line of
/// text and stays by the last line of a longer one.
Widget _rowCentred(double height, Widget button) => SizedBox(
  height: height,
  child: Center(child: button),
);

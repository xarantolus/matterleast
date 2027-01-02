import 'dart:async';
import 'dart:io';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:dio/dio.dart';
import 'package:extended_image/extended_image.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_cache_manager/flutter_cache_manager.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:matterleast/api/api_error.dart';
import 'package:matterleast/app/desktop/desktop_shell.dart';
import 'package:matterleast/app/desktop/window_visibility.dart';
import 'package:matterleast/app/file_providers.dart';
import 'package:matterleast/app/image_providers.dart';
import 'package:matterleast/app/keyboard_shortcuts.dart';
import 'package:matterleast/app/platform.dart';
import 'package:matterleast/app/providers.dart';
import 'package:matterleast/app/today_provider.dart';
import 'package:matterleast/data/files/file_downloads.dart';
import 'package:matterleast/data/images/image_rules.dart';
import 'package:matterleast/data/images/server_image_caches.dart';
import 'package:matterleast/domain/post_files.dart';
import 'package:matterleast/domain/sign_in_problems.dart';
import 'package:matterleast/domain/time_labels.dart';
import 'package:matterleast/domain/touchpad_swipe.dart';
import 'package:matterleast/screens/gallery/slide_to_close.dart';
import 'package:matterleast/screens/gallery/video_player_view.dart';
import 'package:matterleast/ui/motion.dart';
import 'package:matterleast/ui/post_files.dart';
import 'package:matterleast/ui/tokens.dart';
import 'package:video_player/video_player.dart';

/// Who sent a file and when, where the files of a gallery differ in it.
typedef Byline = ({String author, DateTime sentAt});

/// Runs a menu entry the opener added for [file], such as "Open in channel".
typedef GalleryExtra = void Function(MediaAction action, PostFile file);

/// The gallery over the page underneath, which shows through while the
/// picture is slid away.
Route<void> galleryRoute({
  required String url,
  required List<PostFile> files,
  required int initialIndex,
  required String heroPrefix,
  required String author,
  DateTime? sentAt,
  double? tileWidth,
  Map<String, Byline>? bylines,
  List<MediaAction> extras = const [],
  GalleryExtra? onExtra,
}) => PageRouteBuilder<void>(
  opaque: false,
  transitionDuration: const Duration(milliseconds: 250),
  reverseTransitionDuration: const Duration(milliseconds: 200),
  pageBuilder: (_, _, _) => GalleryScreen(
    url: url,
    files: files,
    initialIndex: initialIndex,
    heroPrefix: heroPrefix,
    author: author,
    sentAt: sentAt,
    tileWidth: tileWidth,
    bylines: bylines,
    extras: extras,
    onExtra: onExtra,
  ),
  transitionsBuilder: (_, animation, _, child) =>
      FadeTransition(opacity: animation, child: child),
);

/// A message's pictures and videos on black, one per page: pinch or
/// double-tap to zoom, swipe between them, slide up or down to close. A tap
/// shows or hides the bars.
class GalleryScreen extends ConsumerStatefulWidget {
  const GalleryScreen({
    required this.url,
    required this.files,
    required this.initialIndex,
    required this.heroPrefix,
    required this.author,
    this.sentAt,
    this.tileWidth,
    this.bylines,
    this.extras = const [],
    this.onExtra,
    super.key,
  });

  /// Menu entries above the file's own, run by [onExtra].
  final List<MediaAction> extras;
  final GalleryExtra? onExtra;

  /// Byline per file id, for those that differ from [author] and [sentAt].
  final Map<String, Byline>? bylines;

  /// The width of the tile that was tapped; its decoded picture is the first
  /// thing the gallery shows.
  final double? tileWidth;
  final String url;
  final List<PostFile> files;
  final int initialIndex;
  final String heroPrefix;
  final String author;

  /// Null where nobody sent it, as for a profile picture.
  final DateTime? sentAt;

  @override
  ConsumerState<GalleryScreen> createState() => _GalleryScreenState();
}

enum _Step { previous, next, first, last }

class _StepIntent extends Intent {
  const _StepIntent(this.step);

  final _Step step;
}

class _FileIntent extends Intent {
  const _FileIntent(this.action);

  final MediaAction action;
}

const _galleryKeys = <ShortcutActivator, Intent>{
  SingleActivator(LogicalKeyboardKey.arrowLeft): _StepIntent(_Step.previous),
  SingleActivator(LogicalKeyboardKey.arrowRight): _StepIntent(_Step.next),
  SingleActivator(LogicalKeyboardKey.home): _StepIntent(_Step.first),
  SingleActivator(LogicalKeyboardKey.end): _StepIntent(_Step.last),
  SingleActivator(LogicalKeyboardKey.keyC, control: true): _FileIntent(
    MediaAction.copyImage,
  ),
  SingleActivator(LogicalKeyboardKey.keyS, control: true): _FileIntent(
    MediaAction.saveAs,
  ),
};

/// A picture fills the page, but a tiny one is not blown up further than
/// this, where nothing but blur is left of it.
const _mostEnlarged = 4.0;

/// One wheel notch arrives as a burst of events; after a step the wheel
/// must rest this long before it steps again.
const _wheelRest = Duration(milliseconds: 150);

class _GalleryScreenState extends ConsumerState<GalleryScreen> {
  late var _index = widget.initialIndex;
  late final _pages = ExtendedPageController(initialPage: widget.initialIndex);
  final _focus = FocusNode(debugLabel: 'Gallery');
  var _bars = true;
  var _fullScreen = false;
  Timer? _barsRest;
  Timer? _wheelTimer;

  /// The picture under a plain wheel turn, which pans or steps instead of
  /// zooming.
  ExtendedImageGestureState? _wheelOver;
  var _zoomedIn = false;
  var _pointerDown = false;
  final _cursor = ValueNotifier<MouseCursor>(MouseCursor.defer);

  /// Files whose original replaced the preview after zooming in.
  final _originals = <String>{};

  // Kept in fields because dispose can't read providers.
  ServerImageCaches? _caches;
  FileDownloads? _downloads;
  bool? _proxy;

  @override
  void initState() {
    super.initState();
    ref
      ..listenManual(
        serverImageCachesProvider(widget.url),
        (_, next) => _caches = next.value,
        fireImmediately: true,
      )
      ..listenManual(
        fileDownloadsProvider(widget.url),
        (_, next) => _downloads = next.value,
        fireImmediately: true,
      )
      ..listenManual(
        imageProxyProvider(widget.url),
        (_, next) => _proxy = next.value,
        fireImmediately: true,
      );
    WidgetsBinding.instance.addPostFrameCallback((_) => _preloadAround(_index));
  }

  @override
  void dispose() {
    _barsRest?.cancel();
    _wheelTimer?.cancel();
    _cursor.dispose();
    _focus.dispose();
    _pages.dispose();
    // Evicting a picture that was never loaded does nothing.
    for (var i = 0; i < widget.files.length; i++) {
      if (_imageOf(i) case final image?) unawaited(image.evict());
    }
    super.dispose();
  }

  /// The picture of page [i], once the caches are open.
  ImageProvider? _imageOf(int i) {
    final caches = _caches;
    final downloads = _downloads;
    if (caches == null || downloads == null) return null;
    return _imageFor(widget.files[i], caches, downloads, _proxy);
  }

  ImageProvider? _imageFor(
    PostFile item,
    ServerImageCaches caches,
    FileDownloads downloads,
    bool? proxy,
  ) {
    if (item.kind == FileKind.video) return null;
    final original =
        item.kind == FileKind.gif ||
        !item.hasPreview ||
        _originals.contains(item.id);
    final source = switch (item.link) {
      final link? when proxy != null => imageRequestUri(
        link,
        Uri.parse(widget.url),
        proxy: proxy,
      ),
      _? => null,
      null =>
        original
            ? downloads.originalUri(item.id)
            : downloads.previewUri(item.id),
    };
    if (source == null) return null;
    return CachedNetworkImageProvider(
      source.toString(),
      cacheManager: caches.media,
      scale: 1 / _mostEnlarged,
    );
  }

  /// Loads the pictures beside page [i], so a swipe rarely waits.
  void _preloadAround(int i) {
    if (!mounted) return;
    for (final next in [i - 1, i + 1]) {
      if (next < 0 || next >= widget.files.length) continue;
      if (_imageOf(next) case final image?) {
        unawaited(precacheImage(image, context, onError: (_, _) {}));
      }
    }
  }

  void _pageChanged(int i) {
    _barsRest?.cancel();
    _zoomedIn = false;
    _updateCursor();
    setState(() {
      _index = i;
      _fullScreen = false;
    });
    // A video page takes the focus itself once it is the one shown.
    _focus.requestFocus();
    _preloadAround(i);
  }

  void _go(_Step step) {
    final last = widget.files.length - 1;
    final to = switch (step) {
      _Step.previous => _index - 1,
      _Step.next => _index + 1,
      _Step.first => 0,
      _Step.last => last,
    }.clamp(0, last);
    if (to == _index) return;
    if (step == _Step.first || step == _Step.last) {
      _pages.jumpToPage(to);
    } else {
      unawaited(
        _pages.animateToPage(
          to,
          duration: motion(context, const Duration(milliseconds: 200)),
          curve: Curves.easeOut,
        ),
      );
    }
  }

  /// A moving mouse shows the bars and buttons; they hide once it rests.
  void _hover(PointerHoverEvent event) {
    if (event.kind != PointerDeviceKind.mouse ||
        widget.files[_index].kind == FileKind.video) {
      return;
    }
    if (!_bars) setState(() => _bars = true);
    _barsRest?.cancel();
    _barsRest = Timer(controlsHideDelay, () {
      if (mounted) setState(() => _bars = false);
    });
  }

  /// A plain wheel turn steps to the next picture, or pans a zoomed one;
  /// with Ctrl it zooms at the pointer, which the picture does itself.
  void _wheel(PointerSignalEvent event) {
    final over = _wheelOver;
    _wheelOver = null;
    if (event is! PointerScrollEvent ||
        HardwareKeyboard.instance.isControlPressed) {
      return;
    }
    if (over != null &&
        over.mounted &&
        (over.gestureDetails?.totalScale ?? 1) > 1.05) {
      final delta = event.scrollDelta;
      over
        ..handleScaleStart(ScaleStartDetails(focalPoint: event.position))
        ..handleScaleUpdate(
          ScaleUpdateDetails(
            focalPoint: event.position - delta,
            focalPointDelta: -delta,
          ),
        );
      return;
    }
    final resting = !(_wheelTimer?.isActive ?? false);
    _wheelTimer?.cancel();
    _wheelTimer = Timer(_wheelRest, () {});
    final dy = event.scrollDelta.dy;
    final across = dy.abs() >= event.scrollDelta.dx.abs()
        ? dy
        : event.scrollDelta.dx;
    if (resting && across != 0) _go(across > 0 ? _Step.next : _Step.previous);
  }

  void _updateCursor() => _cursor.value = !_zoomedIn
      ? MouseCursor.defer
      : _pointerDown
      ? SystemMouseCursors.grabbing
      : SystemMouseCursors.grab;

  // Two fingers' sideways travel on a touchpad, for swiping out.
  var _swipe = 0.0;
  Drag? _drag;
  final _swipeSpeed = VelocityTracker.withKind(PointerDeviceKind.trackpad);

  /// The picture's own recogniser takes a touchpad pan before the page view
  /// can, so an unzoomed pan drags the pages from here instead.
  void _swipeStarted(PointerPanZoomStartEvent event) {
    _swipe = 0;
    if (_zoomedIn) return;
    _drag = _pages.position.drag(
      DragStartDetails(globalPosition: event.position),
      () => _drag = null,
    );
  }

  void _swipeMoved(PointerPanZoomUpdateEvent event) {
    _swipe = event.pan.dx;
    _swipeSpeed.addPosition(event.timeStamp, event.pan);
    _drag?.update(
      DragUpdateDetails(
        globalPosition: event.position + event.pan,
        delta: Offset(event.panDelta.dx, 0),
        primaryDelta: event.panDelta.dx,
      ),
    );
  }

  /// A back swipe on the first picture closes the gallery, as Back does;
  /// further on, the pages settle on a picture.
  void _swipeEnded() {
    final back = swipeStep(_swipe) == false;
    _swipe = 0;
    final velocity = _swipeSpeed.getVelocity().pixelsPerSecond.dx;
    _drag?.end(
      DragEndDetails(
        velocity: Velocity(pixelsPerSecond: Offset(velocity, 0)),
        primaryVelocity: velocity,
      ),
    );
    if (back && _index == 0) unawaited(Navigator.of(context).maybePop());
  }

  void _pointer({required bool down}) {
    _pointerDown = down;
    _updateCursor();
  }

  /// The picture's own gesture widget, which also lets a plain wheel turn
  /// over it be told from a Ctrl one: only Ctrl zooms with the wheel.
  Widget _desktopPicture(ExtendedImageState state) => ExtendedImageGesture(
    state,
    canScaleImage: (_) => _wheelOver == null,
    imageBuilder: (image, {imageGestureState}) => Listener(
      onPointerSignal: (event) {
        if (event is PointerScrollEvent &&
            !HardwareKeyboard.instance.isControlPressed) {
          _wheelOver = imageGestureState;
        }
      },
      child: image,
    ),
  );

  GalleryStandIn _standIn(PostFile item, int i, [ImageChunkEvent? progress]) =>
      GalleryStandIn(
        url: widget.url,
        file: item,
        progress: progress,
        tileWidth: i == widget.initialIndex ? widget.tileWidth : null,
      );

  /// While a picture loads, its stand-in; when it failed, why, and Retry.
  Widget? _loadState(ExtendedImageState state, PostFile item, int i) =>
      switch (state.extendedImageLoadState) {
        LoadState.completed => isDesktop ? _desktopPicture(state) : null,
        // The picture it replaces stays until this one is there.
        LoadState.loading when state.extendedImageInfo != null => null,
        LoadState.loading => _standIn(item, i, state.loadingProgress),
        LoadState.failed => _Message(
          text:
              "The picture didn't load. "
              '${imageProblemText(state.lastException, hostOf(widget.url))}',
          action: 'Retry',
          onPressed: state.reLoadImage,
        ),
      };

  @override
  Widget build(BuildContext context) {
    final file = widget.files[_index];
    final caches = ref.watch(serverImageCachesProvider(widget.url)).value;
    final downloads = ref.watch(fileDownloadsProvider(widget.url)).value;
    final proxy = ref.watch(imageProxyProvider(widget.url)).value;
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: SystemUiOverlayStyle.light,
      child: Theme(
        data: Theme.of(context)
            .copyWith(iconTheme: const IconThemeData(color: Colors.white)),
        // A Scaffold, so snack bars about saving show above the pictures.
        child: Shortcuts(
          shortcuts: isDesktop ? _galleryKeys : const {},
          child: Actions(
            actions: {
              DismissIntent: CallbackAction<DismissIntent>(
                onInvoke: (_) => Navigator.of(context).maybePop(),
              ),
              _StepIntent: CallbackAction<_StepIntent>(
                onInvoke: (intent) => _go(intent.step),
              ),
              _FileIntent: EnabledAction<_FileIntent>(
                enabled: () => _fileKeysApply(file),
                onInvoke: (intent) => unawaited(
                  runMediaAction(context, ref, widget.url, file, intent.action),
                ),
              ),
            },
            child: Focus(
              focusNode: _focus,
              autofocus: true,
              child: Scaffold(
                backgroundColor: Colors.transparent,
                body: ExtendedImageSlidePage(
                  slideAxis: SlideAxis.vertical,
                  slideType: SlideType.onlyImage,
                  resetPageDuration: motion(
                    context,
                    const Duration(milliseconds: 250),
                  ),
                  slideEndHandler: slideEndCloses,
                  slidePageBackgroundHandler: (offset, size) =>
                      Colors.black.withValues(
                        alpha: (1 - offset.dy.abs() / (size.height / 2)).clamp(
                          0,
                          1,
                        ),
                      ),
                  child: MouseRegion(
                    onHover: isDesktop ? _hover : null,
                    child: Stack(
                      children: [
                        _desktopPointer(
                          file,
                          GestureDetector(
                            onTap: () => setState(() => _bars = !_bars),
                            child: _pageView(caches, downloads, proxy),
                          ),
                        ),
                        _Bars(
                          visible: _bars && !_fullScreen,
                          title:
                              widget.bylines?[file.id]?.author ?? widget.author,
                          subtitle: switch (widget.bylines?[file.id]?.sentAt ??
                              widget.sentAt) {
                            final at? => whenLabel(
                              at,
                              ref.watch(todayProvider),
                              use24: MediaQuery.alwaysUse24HourFormatOf(
                                context,
                              ),
                            ),
                            null => null,
                          },
                          position: widget.files.length > 1
                              ? '${_index + 1} / ${widget.files.length}'
                              : null,
                          // An image from a message's text is no file to save.
                          menu: file.isUploaded
                              ? FileActionsMenu(
                                  url: widget.url,
                                  file: file,
                                  color: Colors.white,
                                  extras: widget.extras,
                                  onExtra: (action) =>
                                      widget.onExtra?.call(action, file),
                                )
                              : const SizedBox.shrink(),
                        ),
                        if (isDesktop &&
                            !_fullScreen &&
                            widget.files.length > 1) ...[
                          _StepButton(
                            visible: _bars && _index > 0,
                            left: true,
                            onPressed: () => _go(_Step.previous),
                          ),
                          _StepButton(
                            visible: _bars && _index < widget.files.length - 1,
                            left: false,
                            onPressed: () => _go(_Step.next),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// Ctrl+C and Ctrl+S work on a picture that is a file of the server.
  bool _fileKeysApply(PostFile file) =>
      file.kind == FileKind.image &&
      file.isUploaded &&
      (ref.read(featuresProvider(widget.url)).value?.fileDownloads ?? true);

  /// On desktop: a right click offers the file's menu, the wheel steps or
  /// pans, and the pointer is a hand over a zoomed picture.
  Widget _desktopPointer(PostFile file, Widget child) {
    if (!isDesktop) return child;
    return ValueListenableBuilder<MouseCursor>(
      valueListenable: _cursor,
      builder: (_, cursor, child) => MouseRegion(cursor: cursor, child: child),
      child: Listener(
        onPointerDown: (_) => _pointer(down: true),
        onPointerUp: (_) => _pointer(down: false),
        onPointerCancel: (_) => _pointer(down: false),
        onPointerSignal: _wheel,
        onPointerPanZoomStart: _swipeStarted,
        onPointerPanZoomUpdate: _swipeMoved,
        onPointerPanZoomEnd: (_) => _swipeEnded(),
        child: file.isUploaded
            ? FileRightClick(url: widget.url, file: file, child: child)
            : child,
      ),
    );
  }

  Widget _pageView(
    ServerImageCaches? caches,
    FileDownloads? downloads,
    bool? proxy,
  ) => ExtendedImageGesturePageView.builder(
    controller: _pages,
    itemCount: widget.files.length,
    onPageChanged: _pageChanged,
    itemBuilder: (context, i) {
      final item = widget.files[i];
      final heroTag = '${widget.heroPrefix}:${item.id}';
      if (item.kind == FileKind.video) {
        return Hero(
          tag: heroTag,
          child: _VideoPage(
            url: widget.url,
            file: item,
            autoplay: i == widget.initialIndex,
            current: i == _index,
            onFullScreenChanged: (full) => setState(() => _fullScreen = full),
            onControlsChanged: (visible) {
              if (i == _index) {
                setState(() => _bars = visible);
              }
            },
          ),
        );
      }
      final image = item.localPath != null
          ? FileImage(File(item.localPath!), scale: 1 / _mostEnlarged)
          : caches == null || downloads == null
          ? null
          : _imageFor(item, caches, downloads, proxy);
      if (image == null) {
        return _standIn(item, i);
      }
      final picture = ExtendedImage(
        image: image,
        fit: BoxFit.scaleDown,
        handleLoadingProgress: true,
        loadStateChanged: (state) => _loadState(state, item, i),
        semanticLabel: item.name,
        mode: ExtendedImageMode.gesture,
        // Sliding away is a touch gesture; a mouse drag pans instead.
        enableSlideOutPage: !isDesktop,
        gaplessPlayback: true,
        heroBuilderForSlidingPage: (child) =>
            i == _index ? Hero(tag: heroTag, child: child) : child,
        initGestureConfigHandler: (state) => GestureConfig(
          maxScale: 5,
          animationMaxScale: 6,
          // The wheel turned up zooms in, as everywhere on desktop.
          reverseMousePointerScrollDirection: true,
          inPageView: true,
          gestureDetailsIsChanged: (details) => _zoomed(item, details),
        ),
        onDoubleTap: (state) {
          final scale = state.gestureDetails?.totalScale ?? 1;
          state.handleDoubleTap(
            scale: scale > 1.05 ? 1 : 2.5,
            doubleTapPosition: state.pointerDownPosition,
          );
        },
      );
      return isDesktop && i == _index
          ? Hero(tag: heroTag, child: picture)
          : picture;
    },
  );

  void _zoomed(PostFile file, GestureDetails? details) {
    if (file.id == widget.files[_index].id) {
      _zoomedIn = (details?.totalScale ?? 1) > 1.05;
      _updateCursor();
    }
    if (_originals.contains(file.id) || details?.totalScale == null) return;
    final width = MediaQuery.sizeOf(context).width;
    if (needsOriginal(
      file: file,
      scale: details!.totalScale!,
      shownWidth: width,
      pixelRatio: MediaQuery.devicePixelRatioOf(context),
    )) {
      setState(() => _originals.add(file.id));
    }
  }
}

/// The author, time and menu on top, over a scrim only as dark as the white
/// text needs.
class _Bars extends StatelessWidget {
  const _Bars({
    required this.visible,
    required this.title,
    required this.subtitle,
    required this.position,
    required this.menu,
  });

  final bool visible;
  final String title;
  final String? subtitle;
  final String? position;
  final Widget menu;

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    const scrim = Color(0x99000000);
    return IgnorePointer(
      ignoring: !visible,
      child: AnimatedOpacity(
        opacity: visible ? 1 : 0,
        duration: motion(context, const Duration(milliseconds: 200)),
        child: Column(
          children: [
            ColoredBox(
              color: scrim,
              child: SafeArea(
                bottom: false,
                child: Row(
                  children: [
                    const BackButton(color: Colors.white),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: text.titleMedium?.copyWith(
                              color: Colors.white,
                            ),
                          ),
                          if (subtitle case final subtitle?)
                            Text(
                              subtitle,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: text.bodySmall?.copyWith(
                                color: Colors.white,
                              ),
                            ),
                        ],
                      ),
                    ),
                    if (position != null)
                      Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: Spacing.sm,
                        ),
                        child: Text(
                          position!,
                          style: text.labelLarge?.copyWith(color: Colors.white),
                        ),
                      ),
                    menu,
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// A round, translucent button at the left or right edge, in the middle.
class _StepButton extends StatelessWidget {
  const _StepButton({
    required this.visible,
    required this.left,
    required this.onPressed,
  });

  final bool visible;
  final bool left;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) => Positioned.fill(
    child: IgnorePointer(
      ignoring: !visible,
      child: AnimatedOpacity(
        opacity: visible ? 1 : 0,
        duration: motion(context, const Duration(milliseconds: 200)),
        child: Align(
          alignment: left ? Alignment.centerLeft : Alignment.centerRight,
          child: Padding(
            padding: const EdgeInsets.all(Spacing.md),
            child: IconButton.filled(
              iconSize: 28,
              style: IconButton.styleFrom(
                backgroundColor: const Color(0x99000000),
                foregroundColor: Colors.white,
                side: const BorderSide(color: Colors.white38),
              ),
              tooltip: left ? 'Previous' : 'Next',
              onPressed: onPressed,
              icon: Icon(left ? Icons.chevron_left : Icons.chevron_right),
            ),
          ),
        ),
      ),
    ),
  );
}

/// A video streamed from the server with the session's header; it plays
/// only when opened from its tile, never when swiped to.
class _VideoPage extends ConsumerStatefulWidget {
  const _VideoPage({
    required this.url,
    required this.file,
    required this.autoplay,
    required this.current,
    required this.onControlsChanged,
    required this.onFullScreenChanged,
  });

  final String url;
  final PostFile file;
  final bool autoplay;

  /// Whether this is the page shown; only that one takes keys.
  final bool current;
  final ValueChanged<bool> onControlsChanged;
  final ValueChanged<bool> onFullScreenChanged;

  @override
  ConsumerState<_VideoPage> createState() => _VideoPageState();
}

class _VideoPageState extends ConsumerState<_VideoPage> {
  VideoPlayerController? _video;
  var _ready = false;
  Object? _error;

  @override
  void initState() {
    super.initState();
    _open();
  }

  Future<void> _open() async {
    if (_error != null) setState(() => _error = null);
    try {
      final session = await ref.read(serverSessionProvider(widget.url).future);
      final downloads = session.files;
      // libmpv doesn't verify TLS unless told to and the Linux plugin can't
      // tell it; the Windows plugin sends the token to port 443 whatever the
      // server's port and again on redirects. Both play the file our own
      // client downloaded.
      final download =
          defaultTargetPlatform == TargetPlatform.linux ||
          defaultTargetPlatform == TargetPlatform.windows;
      final cached = download
          ? await ref
                .read(fileTransfersProvider(widget.url).notifier)
                .fetch(widget.file)
          : await downloads.cached(widget.file.id);
      if (download && cached == null) return;
      final VideoPlayerController video;
      if (cached != null) {
        video = VideoPlayerController.file(cached);
      } else {
        final source = await session.api.streamSource(
          downloads.originalUri(widget.file.id),
        );
        video = VideoPlayerController.networkUrl(
          source.uri,
          httpHeaders: source.headers,
        );
      }
      if (!mounted) {
        await video.dispose();
        return;
      }
      _video = video;
      // A stalled connection must not leave a spinner forever.
      await video.initialize().timeout(const Duration(seconds: 30));
      if (!mounted) return;
      if (widget.autoplay) unawaited(video.play());
      setState(() => _ready = true);
    } on Object catch (e) {
      final video = _video;
      _video = null;
      await video?.dispose();
      if (mounted) setState(() => _error = e);
    }
  }

  @override
  void dispose() {
    _video?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final video = _video;
    if (_error case final error?) {
      final cause = error is ApiError || error is TimeoutException
          ? requestProblemText(error, hostOf(widget.url))
          : 'Try again.';
      return _Message(
        text: "The video didn't load. $cause You can also use Open with.",
        action: 'Retry',
        onPressed: _open,
      );
    }
    if (!_ready || video == null) {
      final done = ref.watch(
        fileTransfersProvider(widget.url).select((m) => m[widget.file.id]),
      );
      return GalleryStandIn(
        url: widget.url,
        file: widget.file,
        progress: done == null
            ? null
            : ImageChunkEvent(
                cumulativeBytesLoaded: (done * 1000).round(),
                expectedTotalBytes: 1000,
              ),
      );
    }
    return VideoPlayerView(
      video: video,
      current: widget.current,
      onControlsChanged: widget.onControlsChanged,
      onFullScreenChanged: widget.onFullScreenChanged,
    );
  }
}

class _Message extends StatelessWidget {
  const _Message({
    required this.text,
    required this.action,
    required this.onPressed,
  });

  final String text;
  final String action;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(Spacing.xl),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              text,
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.bodyLarge
                  ?.copyWith(color: Colors.white),
            ),
            const SizedBox(height: Spacing.md),
            FilledButton(onPressed: onPressed, child: Text(action)),
          ],
        ),
      ),
    );
  }
}

/// Pure: [file]'s picture fitted whole into [page], or [page] if unknown.
Size galleryFit(PostFile file, Size page) {
  final width = file.width ?? 0;
  final height = file.height ?? 0;
  if (width <= 0 || height <= 0) return page;
  return applyBoxFit(
    BoxFit.scaleDown,
    Size(width.toDouble(), height.toDouble()) * _mostEnlarged,
    page,
  ).destination;
}

/// Pure: why a picture didn't load, in the words for any failed request.
String imageProblemText(Object? error, String host) => switch (error) {
  ImageTooLargeException() =>
    'It is too large to show here. Use Save as to keep it.',
  HttpExceptionWithStatus(:final statusCode) => requestProblemText(
    ServerError(statusCode: statusCode),
    host,
  ),
  DioException() => requestProblemText(ApiError.from(error), host),
  null => requestProblemText(const UnexpectedFailure('none'), host),
  _ => requestProblemText(error, host),
};

/// A loading picture's stand-in at its final size, with progress over it.
class GalleryStandIn extends StatelessWidget {
  const GalleryStandIn({
    required this.url,
    required this.file,
    this.progress,
    this.tileWidth,
    super.key,
  });

  final String url;
  final PostFile file;

  /// Decodes the picture like the tile it opened from, so that tile's cached
  /// picture is on screen at once.
  final double? tileWidth;
  final ImageChunkEvent? progress;

  @override
  Widget build(BuildContext context) {
    final total = progress?.expectedTotalBytes;
    final done = progress?.cumulativeBytesLoaded;
    final share = total == null || total <= 0 || done == null
        ? null
        : (done / total).clamp(0.0, 1.0);
    return LayoutBuilder(
      builder: (context, constraints) {
        final size = galleryFit(file, constraints.biggest);
        return Stack(
          alignment: Alignment.center,
          children: [
            SizedBox.fromSize(
              size: size,
              child: MediaPicture(
                url: url,
                file: file,
                size: size,
                fit: BoxFit.contain,
                decodeWidth: tileWidth,
              ),
            ),
            SizedBox.square(
              dimension: 36,
              child: TickersWhile(
                active: DesktopShell.focus,
                child: CircularProgressIndicator(
                  value: share,
                  strokeWidth: 3,
                  color: Colors.white,
                  backgroundColor: share == null ? null : Colors.white24,
                ),
              ),
            ),
          ],
        );
      },
    );
  }
}

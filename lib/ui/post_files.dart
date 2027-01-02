import 'dart:async';
import 'dart:io';
import 'dart:ui' show ImageFilter;

import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:matterleast/api/api_error.dart';
import 'package:matterleast/app/clipboard_providers.dart';
import 'package:matterleast/app/file_providers.dart';
import 'package:matterleast/app/image_providers.dart';
import 'package:matterleast/app/live_providers.dart';
import 'package:matterleast/app/platform.dart';
import 'package:matterleast/app/providers.dart';
import 'package:matterleast/data/files/file_downloads.dart';
import 'package:matterleast/data/files/file_handoff.dart';
import 'package:matterleast/data/images/image_rules.dart';
import 'package:matterleast/domain/post_files.dart';
import 'package:matterleast/domain/sign_in_problems.dart';
import 'package:matterleast/log.dart';
import 'package:matterleast/screens/gallery/gallery_screen.dart';
import 'package:matterleast/screens/gallery/pdf_screen.dart';
import 'package:matterleast/screens/open_page.dart';
import 'package:matterleast/ui/clickable.dart';
import 'package:matterleast/ui/context_menu.dart';
import 'package:matterleast/ui/density.dart';
import 'package:matterleast/ui/file_icon.dart';
import 'package:matterleast/ui/hover_tint.dart';
import 'package:matterleast/ui/markdown/code_block.dart';
import 'package:matterleast/ui/markdown/image_box.dart';
import 'package:matterleast/ui/markdown/post_environment.dart';
import 'package:matterleast/ui/server_image.dart';
import 'package:matterleast/ui/spinner.dart';
import 'package:matterleast/ui/tokens.dart';

const _gap = 4.0;
const _unknownBox = 48.0;

/// The files of one message: images and videos in a grid of up to four,
/// then a card per other file.
class PostFiles extends StatelessWidget {
  const PostFiles({
    required this.files,
    required this.heroPrefix,
    required this.author,
    required this.sentAt,
    this.leading,
    super.key,
  });

  final List<PostFile> files;

  /// Pictures from the message's text, which come first in the gallery.
  final List<PostFile> Function()? leading;

  /// Unique per message row, so a file shown twice gets two heroes.
  final String heroPrefix;
  final String author;
  final DateTime sentAt;

  @override
  Widget build(BuildContext context) {
    final env = PostEnvironment.maybeOf(context);
    if (env == null) return const SizedBox.shrink();
    final url = env.server.toString();
    final media = [
      for (final f in files)
        if (f.isMedia) f,
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (media.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: Spacing.xs),
            child: _MediaGrid(
              url: url,
              media: media,
              onOpen: (index, tileWidth) {
                final before = leading?.call() ?? const <PostFile>[];
                openGallery(
                  context,
                  url: url,
                  media: [...before, ...media],
                  index: before.length + index,
                  heroPrefix: heroPrefix,
                  author: author,
                  sentAt: sentAt,
                  tileWidth: tileWidth,
                );
              },
              heroPrefix: heroPrefix,
            ),
          ),
        for (final f in files)
          if (!f.isMedia) FileCard(url: url, file: f),
      ],
    );
  }
}

/// Opens [media] in the gallery at [index].
void openGallery(
  BuildContext context, {
  required String url,
  required List<PostFile> media,
  required int index,
  required String heroPrefix,
  required String author,
  DateTime? sentAt,
  double? tileWidth,
  Map<String, Byline>? bylines,
  List<MediaAction> extras = const [],
  GalleryExtra? onExtra,
}) {
  // Coming back must not bring the keyboard up for a field that kept its
  // focus behind the gallery.
  FocusManager.instance.primaryFocus?.unfocus();
  unawaited(
    Navigator.of(context, rootNavigator: true).push(
      galleryRoute(
        url: url,
        files: media,
        initialIndex: index,
        heroPrefix: heroPrefix,
        author: author,
        sentAt: sentAt,
        tileWidth: tileWidth,
        bylines: bylines,
        extras: extras,
        onExtra: onExtra,
      ),
    ),
  );
}

class _MediaGrid extends StatelessWidget {
  const _MediaGrid({
    required this.url,
    required this.media,
    required this.onOpen,
    required this.heroPrefix,
  });

  final String url;
  final List<PostFile> media;
  final void Function(int index, double tileWidth) onOpen;
  final String heroPrefix;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final screen = MediaQuery.sizeOf(context);
      final width = imageMaxWidth(constraints.maxWidth, desktop: isDesktop);
      final grid = mediaGridRows(media.length);
      Widget tile(int index, Size size) => _MediaTile(
        url: url,
        file: media[index],
        size: size,
        heroTag: '$heroPrefix:${media[index].id}',
        more: index == 3 ? grid.hidden : 0,
        onTap: () => onOpen(index, size.width),
      );
      if (media.length == 1) {
        final file = media.single;
        final box =
            imageBox(
              measuredWidth: file.width,
              measuredHeight: file.height,
              maxWidth: width,
              maxHeight: imageMaxHeight(screen, desktop: isDesktop),
            ) ??
            (file.kind == FileKind.video
                ? unmeasuredVideoBox(
                    width,
                    imageMaxHeight(screen, desktop: isDesktop),
                  )
                : const Size.square(_unknownBox));
        return Align(
          alignment: AlignmentDirectional.centerStart,
          child: tile(0, box),
        );
      }
      final rows = grid.rows;
      final rowHeight = [
        (width - _gap) / 2,
        (gridMaxHeight(screen, desktop: isDesktop) - _gap * (rows.length - 1)) /
            rows.length,
      ].reduce((a, b) => a < b ? a : b);
      return Column(
        children: [
          for (final (r, row) in rows.indexed) ...[
            if (r > 0) const SizedBox(height: _gap),
            Row(
              children: [
                for (final (i, index) in row.indexed) ...[
                  if (i > 0) const SizedBox(width: _gap),
                  tile(
                    index,
                    Size(
                      (width - _gap * (row.length - 1)) / row.length,
                      rowHeight,
                    ),
                  ),
                ],
              ],
            ),
          ],
        ],
      );
    },
  );
}

class _MediaTile extends ConsumerStatefulWidget {
  const _MediaTile({
    required this.url,
    required this.file,
    required this.size,
    required this.heroTag,
    required this.more,
    required this.onTap,
  });

  final String url;
  final PostFile file;
  final Size size;
  final String heroTag;

  /// Items beyond the grid, shown over this tile.
  final int more;
  final VoidCallback onTap;

  @override
  ConsumerState<_MediaTile> createState() => _MediaTileState();
}

class _MediaTileState extends ConsumerState<_MediaTile> {
  var _played = false;

  @override
  Widget build(BuildContext context) {
    final url = widget.url;
    final file = widget.file;
    final size = widget.size;
    final more = widget.more;
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    final held =
        file.kind == FileKind.gif &&
        !_played &&
        ref.watch(autoLoadProvider(DataKind.gif)) == false;
    final onTap = held ? () => setState(() => _played = true) : widget.onTap;
    return Semantics(
      button: true,
      label: [
        if (file.kind == FileKind.video) 'Video ${file.name}' else file.name,
        if (more > 0) '$more more',
      ].join(', '),
      excludeSemantics: true,
      onTap: onTap,
      child: FileRightClick(
        url: url,
        file: file,
        child: SizedBox.fromSize(
          size: size,
          child: ClipRRect(
            borderRadius: BorderRadius.circular(context.density.radius),
            child: Stack(
              fit: StackFit.expand,
              children: [
                Hero(
                  tag: widget.heroTag,
                  child: MediaPicture(
                    url: url,
                    file: file,
                    size: size,
                    still: held,
                    loadNow: _played,
                  ),
                ),
                if (file.kind == FileKind.video)
                  Center(
                    child: DecoratedBox(
                      decoration: const BoxDecoration(
                        color: Color(0x8A000000),
                        shape: BoxShape.circle,
                      ),
                      child: Padding(
                        padding: const EdgeInsets.all(Spacing.sm),
                        child: Icon(
                          Icons.play_arrow,
                          color: Colors.white,
                          size: size.shortestSide < 96 ? 20 : 36,
                        ),
                      ),
                    ),
                  ),
                if (more > 0)
                  ColoredBox(
                    color: const Color(0x99000000),
                    child: Center(
                      child: Text(
                        '+$more',
                        style: text.headlineSmall?.copyWith(
                          color: Colors.white,
                        ),
                      ),
                    ),
                  ),
                Material(
                  type: MaterialType.transparency,
                  child: InkWell(
                    mouseCursor: file.kind == FileKind.video
                        ? clickCursor
                        : SystemMouseCursors.zoomIn,
                    onTap: onTap,
                    splashColor: scheme.primary.withValues(alpha: 0.2),
                    hoverColor: pictureHoverTint,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// A picture of [file] filling [size]: its preview (or, for a GIF, the
/// animated original), over the blurred tiny preview while it loads. A
/// video shows a dark tile. A [still] GIF shows the server's preview with
/// a GIF tag instead of the animation.
class MediaPicture extends ConsumerWidget {
  const MediaPicture({
    required this.url,
    required this.file,
    required this.size,
    this.fit = BoxFit.cover,
    this.decodeWidth,
    this.still = false,
    this.loadNow = false,
    super.key,
  });

  final String url;
  final PostFile file;
  final Size size;
  final BoxFit fit;
  final bool still;

  /// Loads even where pictures wait for a tap.
  final bool loadNow;

  /// The width the picture is decoded at when that isn't [size]'s.
  final double? decodeWidth;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final scheme = Theme.of(context).colorScheme;
    final downloads = ref.watch(fileDownloadsProvider(url)).value;
    final mini = file.miniPreview;
    final placeholder = mini == null
        ? ColoredBox(color: scheme.surfaceContainerHighest)
        : ImageFiltered(
            imageFilter: ImageFilter.blur(sigmaX: 8, sigmaY: 8),
            child: Image.memory(
              mini,
              width: size.width,
              height: size.height,
              fit: fit,
              gaplessPlayback: true,
            ),
          );
    if (file.kind == FileKind.video) {
      return ColoredBox(
        color: Colors.black,
        child: Align(
          alignment: AlignmentDirectional.bottomStart,
          child: Padding(
            padding: const EdgeInsets.all(Spacing.sm),
            child: Text(
              [
                if (size.width >= 160) file.name,
                formatBytes(file.size),
              ].join(' · '),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.bodySmall
                  ?.copyWith(color: Colors.white),
            ),
          ),
        ),
      );
    }
    if (downloads == null) return placeholder;
    final preview = file.hasPreview && (file.kind == FileKind.image || still);
    final source = preview
        ? downloads.previewUri(file.id)
        : downloads.originalUri(file.id);
    final picture = ServerImage(
      serverUrl: url,
      url: source.toString(),
      width: size.width,
      height: size.height,
      fit: fit,
      decodeWidth: decodeWidth,
      semanticLabel: file.name,
      placeholder: SizedBox.fromSize(size: size, child: placeholder),
      loadNow: loadNow,
    );
    if (!still) return picture;
    return Stack(
      fit: StackFit.expand,
      children: [
        // Without a preview the original loads only when asked for.
        if (preview) picture else placeholder,
        const Align(
          alignment: AlignmentDirectional.bottomStart,
          child: Padding(
            padding: EdgeInsets.all(Spacing.sm),
            child: Chip(
              label: Text('GIF'),
              visualDensity: VisualDensity.compact,
            ),
          ),
        ),
      ],
    );
  }
}

/// Whether the file is being downloaded, and how far it is (null while
/// unknown). While the server isn't live the last progress may not hold.
({bool running, double? progress}) fileTransferOf(
  WidgetRef ref,
  String url,
  String fileId,
) {
  final transfers = ref.watch(fileTransfersProvider(url));
  final running = transfers.containsKey(fileId);
  final progress = running && ref.watch(serverLiveProvider(url))
      ? transfers[fileId]
      : null;
  return (running: running, progress: progress);
}

/// A file that isn't an image or video: its type, name and size. A tap
/// downloads it with progress and opens it.
class FileCard extends ConsumerWidget {
  const FileCard({required this.url, required this.file, super.key});

  final String url;
  final PostFile file;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final tokens = context.tokens;
    final (:running, :progress) = fileTransferOf(ref, url, file.id);
    return Padding(
      padding: const EdgeInsets.only(top: Spacing.xs),
      child: FileRightClick(
        url: url,
        file: file,
        child: Card.outlined(
          margin: EdgeInsets.zero,
          clipBehavior: Clip.antiAlias,
          child: ListTile(
            contentPadding: const EdgeInsetsDirectional.only(
              start: Spacing.md,
              end: Spacing.xs,
            ),
            leading: Icon(
              fileIcon(file.kind, file.extension),
              color: tokens.accent,
            ),
            title: Text(
              file.name,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
            subtitle: running
                ? Padding(
                    padding: const EdgeInsets.only(top: Spacing.xs),
                    child: ProgressBar(value: progress),
                  )
                : Text(
                    [
                      if (file.extension.isNotEmpty)
                        file.extension.toUpperCase(),
                      formatBytes(file.size),
                    ].join(' · '),
                  ),
            trailing: running
                ? IconButton(
                    tooltip: 'Cancel download',
                    icon: const Icon(Icons.close),
                    onPressed: () => ref
                        .read(fileTransfersProvider(url).notifier)
                        .cancel(file.id),
                  )
                : FileActionsMenu(url: url, file: file),
            onTap: running
                ? null
                : () =>
                      _runFileAction(context, ref, url, file, _FileAction.view),
          ),
        ),
      ),
    );
  }
}

/// Opens a file outside a message (such as a channel bookmark): pictures
/// and videos in the gallery, anything else as a tap on its card would.
void openFile(
  BuildContext context,
  WidgetRef ref, {
  required String url,
  required PostFile file,
  required String author,
  required DateTime sentAt,
}) {
  if (file.isMedia) {
    openGallery(
      context,
      url: url,
      media: [file],
      index: 0,
      heroPrefix: 'file-${file.id}',
      author: author,
      sentAt: sentAt,
    );
  } else {
    unawaited(_runFileAction(context, ref, url, file, _FileAction.view));
  }
}

enum _FileAction { view, save, saveAs, share, openWith, copyImage }

/// Downloads [file] when needed, then shows, saves, shares or hands it on.
/// Failures show as a snack bar.
Future<void> _runFileAction(
  BuildContext context,
  WidgetRef ref,
  String url,
  PostFile file,
  _FileAction action,
) async {
  final messenger = ScaffoldMessenger.of(context);
  final navigator = Navigator.of(context);
  // Viewers cover the window, not the pane or popout they open from.
  final viewers = Navigator.of(context, rootNavigator: true);
  void say(String message) =>
      messenger.showSnackBar(SnackBar(content: Text(message)));
  final features = await ref.read(featuresProvider(url).future);
  final inApp =
      action == _FileAction.view &&
      (file.kind == FileKind.pdf ||
          file.kind == FileKind.text && features.fileDownloads);
  if (isDesktop &&
      !inApp &&
      (action == _FileAction.view || action == _FileAction.openWith) &&
      isProgramFile(
        file.name,
        windows: defaultTargetPlatform == TargetPlatform.windows,
      )) {
    say(
      '${file.name} could run a program, so it is not opened. '
      'Use Save as instead.',
    );
    return;
  }
  if (!features.fileDownloads && !inApp) {
    say(
      file.kind == FileKind.pdf
          ? "This server doesn't allow taking files out of the app, so "
                '${file.name} can only be shown here.'
          : "This server doesn't allow taking files out of the app, so "
                '${file.name} can not be opened. Only PDF files can be '
                'previewed.',
    );
    return;
  }
  final downloads = ref.read(fileDownloadsProvider(url).future)..ignore();
  File? local;
  try {
    local = await ref.read(fileTransfersProvider(url).notifier).fetch(file);
  } on FileTooLargeException catch (e) {
    say(
      '${file.name} is larger than ${formatBytes(e.limit)}, the most this '
      'server allows.',
    );
    return;
  } on ApiError catch (e) {
    say(
      "Couldn't download ${file.name}. "
      '${requestProblemText(e, hostOf(url))}',
    );
    return;
  }
  if (local == null) return;
  final handoff = (await downloads).handoffDirectory;
  switch (action) {
    case _FileAction.view when file.kind == FileKind.pdf:
      unawaited(
        viewers.push(
          pdfRoute(
            local,
            url: url,
            file: file,
            canCopy: features.fileDownloads,
          ),
        ),
      );
    case _FileAction.view when file.kind == FileKind.text:
      final text = await local.readAsString().catchError((_) => '');
      final code = text.endsWith('\n')
          ? text.substring(0, text.length - 1)
          : text;
      unawaited(
        openPage(
          navigator,
          CodeScreen(
            code: code,
            language: languageOfExtension(file.extension),
            title: file.name,
            actions: [FileActionsMenu(url: url, file: file)],
          ),
        ),
      );
    case _FileAction.view || _FileAction.openWith:
      if (!await FileHandoff.open(
        local,
        file,
        handoff,
        chooseApp: action == _FileAction.openWith,
      )) {
        say(
          'No app on this $deviceWord opens '
          '${file.name}.',
        );
      }
    case _FileAction.saveAs:
      try {
        final saved = await FileHandoff.saveAs(local, file);
        if (saved != null) say('Saved ${file.name}.');
      } on Object catch (e) {
        // Not the error itself: a file error names the path.
        Log.warn(
          'files',
          'Save as failed: '
              '${e is FileSystemException ? e.osError : e.runtimeType}',
        );
        say("Couldn't save ${file.name}.");
      }
    case _FileAction.copyImage:
      try {
        await ref.read(imageClipboardProvider)(await local.readAsBytes());
        say('Copied the image.');
      } on Object catch (e) {
        Log.warn('files', 'Copying an image failed: ${e.runtimeType}');
        say("Couldn't copy the image.");
      }
    case _FileAction.share:
      await FileHandoff.share(local, file, handoff);
    case _FileAction.save:
      final saved = await FileHandoff.save(local, file, handoff);
      say(
        saved == null
            ? "Couldn't save ${file.name}."
            : 'Saved ${file.name} to ${_folderOf(file)}.',
      );
  }
}

/// Runs a gallery action on a media file.
Future<void> runMediaAction(
  BuildContext context,
  WidgetRef ref,
  String url,
  PostFile file,
  MediaAction action,
) => _runFileAction(context, ref, url, file, switch (action) {
  MediaAction.save => _FileAction.save,
  MediaAction.saveAs => _FileAction.saveAs,
  MediaAction.share => _FileAction.share,
  MediaAction.openWith => _FileAction.openWith,
  MediaAction.copyImage => _FileAction.copyImage,
  MediaAction.openInChannel ||
  MediaAction.copyLink => throw ArgumentError.value(action),
});

enum MediaAction {
  save,
  saveAs,
  share,
  openWith,
  copyImage,

  /// Not about the file's bytes: the caller of the menu runs these.
  openInChannel,
  copyLink,
}

/// The three-dot menu every file viewer and card carries.
class FileActionsMenu extends ConsumerWidget {
  const FileActionsMenu({
    required this.url,
    required this.file,
    this.color,
    this.extras = const [],
    this.onExtra,
    super.key,
  });

  final String url;
  final PostFile file;
  final Color? color;

  /// Entries above the file's own, run by [onExtra].
  final List<MediaAction> extras;
  final ValueChanged<MediaAction>? onExtra;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // Each action hands the file out of the app.
    final downloads =
        ref.watch(featuresProvider(url)).value?.fileDownloads ?? true;
    if (!downloads && extras.isEmpty) return const SizedBox.shrink();
    return PopupMenuButton<MediaAction>(
      tooltip: 'More',
      iconColor: color,
      onSelected: (action) => extras.contains(action)
          ? onExtra?.call(action)
          : unawaited(runMediaAction(context, ref, url, file, action)),
      itemBuilder: (_) => _fileMenuItems(file, downloads, extras),
    );
  }
}

List<PopupMenuEntry<MediaAction>> _fileMenuItems(
  PostFile file,
  bool downloads,
  List<MediaAction> extras,
) => [
  for (final extra in extras)
    MenuItem(
      value: extra,
      child: Text(switch (extra) {
        MediaAction.openInChannel => 'Open in channel',
        _ => 'Copy link',
      }),
    ),
  if (downloads && isDesktop) ...[
    if (file.kind == FileKind.image)
      const MenuItem(value: MediaAction.copyImage, child: Text('Copy image')),
    MenuItem(
      value: MediaAction.saveAs,
      child: Text(file.kind == FileKind.image ? 'Save image as…' : 'Save as…'),
    ),
  ] else if (downloads) ...[
    MenuItem(
      value: MediaAction.save,
      child: Text('Save to ${_folderOf(file)}'),
    ),
    const MenuItem(value: MediaAction.share, child: Text('Share')),
  ],
  if (downloads)
    const MenuItem(value: MediaAction.openWith, child: Text('Open with…')),
];

/// On desktop, a right click on [child] opens [file]'s menu at the pointer,
/// the one its three dots open.
class FileRightClick extends ConsumerWidget {
  const FileRightClick({
    required this.url,
    required this.file,
    required this.child,
    this.extras = const [],
    this.onExtra,
    this.longPress = false,
    super.key,
  });

  final String url;
  final PostFile file;
  final Widget child;
  final List<MediaAction> extras;
  final ValueChanged<MediaAction>? onExtra;

  /// Opens the menu on a long press too, where nothing else takes it.
  final bool longPress;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (!isDesktop && !longPress) return child;
    Future<void> open(Offset at) async {
      // Each action hands the file out of the app.
      final features = await ref.read(featuresProvider(url).future);
      final items = _fileMenuItems(file, features.fileDownloads, extras);
      if (items.isEmpty || !context.mounted) return;
      final action = await showMenuAt(context, at, items);
      if (action == null || !context.mounted) return;
      if (extras.contains(action)) {
        onExtra?.call(action);
      } else {
        await runMediaAction(context, ref, url, file, action);
      }
    }

    return GestureDetector(
      onSecondaryTapUp: isDesktop ? (d) => open(d.globalPosition) : null,
      onLongPressStart: longPress ? (d) => open(d.globalPosition) : null,
      child: child,
    );
  }
}

String _folderOf(PostFile file) => saveFolder(file.kind, defaultTargetPlatform);

/// Pure: where Save puts a file of [kind]. iOS has no shared folders:
/// pictures and videos go to Photos, the rest to the app's folder in Files.
String saveFolder(FileKind kind, TargetPlatform platform) =>
    switch ((kind, platform == TargetPlatform.iOS)) {
      (FileKind.image || FileKind.gif || FileKind.video, true) => 'Photos',
      (_, true) => 'Files',
      (FileKind.image || FileKind.gif, false) => 'Pictures',
      (FileKind.video, false) => 'Movies',
      _ => 'Downloads',
    };

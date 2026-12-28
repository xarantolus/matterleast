import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart' show Value;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:matterleast/api/generated/export.dart' as api;
import 'package:matterleast/app/file_providers.dart';
import 'package:matterleast/app/permission_providers.dart';
import 'package:matterleast/data/files/file_downloads.dart';
import 'package:matterleast/data/server_db/server_database.dart';
import 'package:matterleast/domain/post_files.dart';
import 'package:matterleast/screens/channel/composer.dart';
import 'package:matterleast/screens/gallery/gallery_screen.dart';

import '../support/fake_server.dart';
import '../support/pump_with_server.dart';
import '../support/test_session.dart';

class _Transfers extends FileTransfers {
  _Transfers(this.file);

  final File file;

  @override
  Map<String, double?> build(String url) => const {};

  @override
  Future<File?> fetch(PostFile file) async => this.file;
}

class _Downloads implements FileDownloads {
  @override
  String get handoffDirectory => '';

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final _png = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==',
);

final _thumbnail = find.descendant(
  of: find.byType(AttachmentStrip),
  matching: find.byType(Image),
);

// Deleted after the last test: an image still decoding from one test's
// folder must not fail the next one.
final _temps = <Directory>[];

Override _rights(String url) =>
    channelRightsProvider(url, channelId).overrideWith(
      (ref) => Stream.value((
        block: null,
        react: true,
        editOwn: true,
        editOthers: false,
        deleteOwn: true,
        deleteOthers: false,
        channelMentions: true,
        groupMentions: true,
      )),
    );

/// Whether the conversation is open.
final _here = ValueNotifier(true);

/// Pastes an image; its upload is answered once [uploaded] completes.
Future<ServerHarness> _pasteAnImage(
  WidgetTester tester, {
  Future<void>? uploaded,
}) async {
  final dir = Directory.systemTemp.createTempSync();
  _temps.add(dir);
  final temp = dir.path;
  final messenger = tester.binding.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(
    const MethodChannel('plugins.flutter.io/path_provider'),
    (call) async => temp,
  );
  messenger.setMockMethodCallHandler(
    const MethodChannel('pasteboard'),
    (call) async => call.method == 'image' ? _png : null,
  );
  addTearDown(() {
    messenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      null,
    );
    messenger.setMockMethodCallHandler(const MethodChannel('pasteboard'), null);
  });
  final h = await pumpWithServer(
    tester,
    size: const Size(900, 700),
    platform: TargetPlatform.linux,
    handle: (r) async {
      if (r.path == '/api/v4/uploads') {
        return ok({'id': 'u1', 'file_offset': 0, 'file_size': _png.length});
      }
      if (r.path.startsWith('/api/v4/uploads/') || r.path == '/api/v4/files') {
        await uploaded;
        final info = {
          'id': 'f1',
          'name': 'pasted.png',
          'extension': 'png',
          'mime_type': 'image/png',
          'size': _png.length,
          'width': 1,
          'height': 1,
          'has_preview_image': true,
        };
        return ok(
          r.path == '/api/v4/files'
              ? {
                  'file_infos': [info],
                  'client_ids': <String>[],
                }
              : info,
        );
      }
      return emptyAnswer(r);
    },
    overrides: (url) => [_rights(url)],
    home: (url) => Scaffold(
      body: Align(
        alignment: Alignment.bottomCenter,
        child: ValueListenableBuilder(
          valueListenable: _here,
          builder: (context, here, _) => here
              ? Composer(
                  url: url,
                  channelId: channelId,
                  teamId: teamId,
                  hint: 'Write',
                )
              : const Text('Another channel'),
        ),
      ),
    ),
  );
  await tester.tap(find.byType(TextField));
  await tester.pump();
  await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
  await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
  await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
  await _until(tester, h, () => _thumbnail.evaluate().isNotEmpty);
  return h;
}

/// Settles in short rounds until [done]; the paste writes a file and the
/// gallery reads it, which takes as long as the machine is busy.
Future<void> _until(
  WidgetTester tester,
  ServerHarness h,
  bool Function() done, {
  int rounds = 100,
}) async {
  for (var i = 0; i < rounds && !done(); i++) {
    await h.settle(tester);
  }
}

void main() {
  tearDownAll(() {
    for (final dir in _temps) {
      dir.deleteSync(recursive: true);
    }
  });

  testWidgets('a pasted image shows as a thumbnail', (tester) async {
    final h = await _pasteAnImage(tester);

    expect(_thumbnail, findsOneWidget);
    await h.close(tester);
  });

  testWidgets('the picture stays once its upload is saved with the draft', (
    tester,
  ) async {
    final h = await _pasteAnImage(tester);
    await _until(
      tester,
      h,
      () => find.byTooltip('Cancel upload').evaluate().isEmpty,
    );
    await _until(tester, h, () => false, rounds: 4);

    expect(find.byTooltip('Remove'), findsOneWidget);
    expect(find.byIcon(Icons.insert_drive_file_outlined), findsNothing);
    expect(_thumbnail, findsOneWidget);
    await h.close(tester);
  });

  testWidgets('an upload goes on while another channel is open', (
    tester,
  ) async {
    addTearDown(() => _here.value = true);
    final uploaded = Completer<void>();
    final h = await _pasteAnImage(tester, uploaded: uploaded.future);
    expect(find.byTooltip('Cancel upload'), findsOneWidget);

    _here.value = false;
    await _until(tester, h, () => false, rounds: 4);
    expect(find.text('Another channel'), findsOneWidget);
    uploaded.complete();
    await _until(tester, h, () => false, rounds: 4);

    _here.value = true;
    await _until(
      tester,
      h,
      () => find.byTooltip('Remove').evaluate().isNotEmpty,
    );
    expect(find.byTooltip('Remove'), findsOneWidget);
    await h.close(tester);
  });

  testWidgets('the picture is back after opening another channel', (
    tester,
  ) async {
    addTearDown(() => _here.value = true);
    final h = await _pasteAnImage(tester);
    await _until(
      tester,
      h,
      () => find.byTooltip('Cancel upload').evaluate().isEmpty,
    );
    _here.value = false;
    await h.settle(tester);
    expect(find.byType(AttachmentStrip), findsNothing);
    _here.value = true;
    await h.settle(tester);

    expect(find.byTooltip(RegExp('^Open ')), findsOneWidget);
    expect(find.byIcon(Icons.insert_drive_file_outlined), findsNothing);
    await h.close(tester);
  });

  testWidgets('tapping the thumbnail opens the picture in the gallery', (
    tester,
  ) async {
    final h = await _pasteAnImage(tester);

    await tester.tap(_thumbnail, warnIfMissed: false);
    final gallery = find.byType(GalleryScreen);
    final loading = find.descendant(
      of: gallery,
      matching: find.byType(CircularProgressIndicator),
    );
    // Closing the composer deletes its pasted copy, so the gallery must have
    // read it first.
    await _until(
      tester,
      h,
      () => gallery.evaluate().isNotEmpty && loading.evaluate().isEmpty,
    );

    expect(gallery, findsOneWidget);
    expect(loading, findsNothing);
    await h.close(tester);
  });

  testWidgets('a text file in the draft opens from its card', (tester) async {
    final dir = Directory.systemTemp.createTempSync();
    _temps.add(dir);
    final local = File('${dir.path}/notes.txt')
      ..writeAsStringSync('Bring the ladder');
    final h = await pumpWithServer(
      tester,
      size: const Size(900, 700),
      platform: TargetPlatform.linux,
      seed: (session) => session.store.saveDraft(
        DraftsCompanion.insert(
          channelId: channelId,
          files: const Value([
            api.FileInfo(
              id: 'f2',
              name: 'notes.txt',
              extensionValue: 'txt',
              mimeType: 'text/plain',
              size: 16,
            ),
          ]),
          updatedAt: DateTime.utc(2026, 11),
        ),
      ),
      downloads: _Downloads(),
      overrides: (url) => [
        _rights(url),
        fileTransfersProvider(url).overrideWith(() => _Transfers(local)),
      ],
      home: (url) => Scaffold(
        body: Composer(
          url: url,
          channelId: channelId,
          teamId: teamId,
          hint: 'Write',
        ),
      ),
    );

    final card = find.byTooltip('Open notes.txt');
    await _until(tester, h, () => card.evaluate().isNotEmpty);
    await tester.tap(card);
    await _until(
      tester,
      h,
      () => find.textContaining('Bring the ladder').evaluate().isNotEmpty,
    );

    expect(find.textContaining('Bring the ladder'), findsWidgets);
    await h.close(tester);
  });
}

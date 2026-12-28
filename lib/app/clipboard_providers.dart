import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:matterleast/app/platform.dart';
import 'package:pasteboard/pasteboard.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

part 'clipboard_providers.g.dart';

/// Puts an image on the system clipboard; tests swap it.
@Riverpod(keepAlive: true)
Future<void> Function(Uint8List image) imageClipboard(Ref ref) => copyImage;

const _linuxClipboard = MethodChannel('matterleast/clipboard');

/// Puts [image] on the clipboard, in whatever format it is encoded.
Future<void> copyImage(Uint8List image) async {
  // The desktops' own decoders don't know every format, such as WebP.
  final portable = isDesktop ? await _asPng(image) : image;
  if (defaultTargetPlatform == TargetPlatform.linux) {
    await _linuxClipboard.invokeMethod<void>('writeImage', portable);
  } else {
    await Pasteboard.writeImage(portable);
  }
}

Future<Uint8List> _asPng(Uint8List image) async {
  final codec = await ui.instantiateImageCodec(image);
  final frame = await codec.getNextFrame();
  try {
    final png = await frame.image.toByteData(format: ui.ImageByteFormat.png);
    return Uint8List.sublistView(png!);
  } finally {
    frame.image.dispose();
    codec.dispose();
  }
}

import 'dart:math' as math;

import 'package:flutter/widgets.dart';

/// How many pixels to decode a picture with for each logical one it is shown
/// at. Decoding shrinks in one coarse step that skips pixels, which shows as
/// jagged edges on a screen without scaling; from twice the size, drawing
/// shrinks the rest smoothly.
double decodeRatio(BuildContext context) =>
    math.max(MediaQuery.devicePixelRatioOf(context), 2);

/// Room for what servers store: profile pictures, team icons and custom emoji
/// are 128 pixels wide at most.
const _wholeSize = 256;

/// A profile picture, icon or emoji shown at [size]: decoded whole, so only
/// drawing shrinks it, except for a large one a webhook links to.
ImageProvider smallPicture(
  BuildContext context,
  ImageProvider picture,
  double size,
) {
  final pixels = math.max(_wholeSize, (size * decodeRatio(context)).ceil());
  return ResizeImage(
    picture,
    width: pixels,
    height: pixels,
    policy: ResizeImagePolicy.fit,
  );
}

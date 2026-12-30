import 'package:flutter/widgets.dart';

/// How long another place's list takes to fade in.
const paneFade = Duration(milliseconds: 100);

/// [duration], or none when the system asks for reduced motion.
Duration motion(BuildContext context, Duration duration) =>
    MediaQuery.disableAnimationsOf(context) ? Duration.zero : duration;

import 'package:material_ui/material_ui.dart';
import 'package:matterleast/domain/integration_blocks.dart';
import 'package:matterleast/markdown/links.dart';
import 'package:matterleast/markdown/post_doc.dart';

/// What message bodies in a conversation need from around them: the server,
/// the parse options, and what taps on mentions, channels and links do.
class PostEnvironment extends InheritedWidget {
  const PostEnvironment({
    required this.server,
    required this.options,
    required this.myUsername,
    required this.onMention,
    required this.onChannel,
    required this.onLink,
    required super.child,
    this.customEmoji,
    this.image,
    this.linkPreviews = true,
    this.usernameOverride = false,
    this.iconOverride = false,
    this.mmBlocks = false,
    this.onAction,
    this.onHashtag,
    this.onMarkedWord,
    this.onEditHistory,
    this.acknowledgements = false,
    this.broadcastHighlight = false,
    super.key,
  });

  final Uri server;
  final ParseOptions options;
  final String myUsername;

  /// Opens the person; [at] is where it was tapped, when it was.
  final void Function(String name, Rect? at) onMention;
  final ValueChanged<String> onChannel;
  final ValueChanged<LinkTarget> onLink;

  /// Shows the earlier versions of the user's own message with that id;
  /// false when the server has none to show.
  final Future<bool> Function(String postId)? onEditHistory;

  /// Searches for a hashtag; null leaves hashtags as plain text.
  final ValueChanged<String>? onHashtag;

  /// Opens where the words marked for the reader are chosen.
  final VoidCallback? onMarkedWord;

  /// The image of a custom emoji in a square of [size], or null when the
  /// name is not a known custom emoji.
  final Widget? Function(String name, double size)? customEmoji;

  /// An image from a message, fitted into [size].
  final Widget Function(String url, Size size, BoxFit fit)? image;

  /// Link preview cards show.
  final bool linkPreviews;

  /// Integration posts may show another name or picture than their
  /// creator's; otherwise they could pass for someone else.
  final bool usernameOverride;
  final bool iconOverride;

  /// The server renders Mattermost's own interactive blocks
  /// (`FeatureFlagMmBlocksEnabled`).
  final bool mmBlocks;

  /// Runs an integration's action; completes when the server answered, with
  /// the words for its failure, if it failed.
  final Future<String?> Function(PostActionRequest request)? onAction;

  /// `@channel`, `@all` and `@here` are marked as mentions of the reader:
  /// they asked for it and the channel doesn't ignore them.
  final bool broadcastHighlight;

  /// Messages can ask readers to acknowledge them.
  final bool acknowledgements;

  static PostEnvironment? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<PostEnvironment>();

  @override
  bool updateShouldNotify(PostEnvironment old) =>
      server != old.server ||
      options != old.options ||
      myUsername != old.myUsername ||
      customEmoji != old.customEmoji ||
      image != old.image ||
      linkPreviews != old.linkPreviews ||
      usernameOverride != old.usernameOverride ||
      iconOverride != old.iconOverride ||
      mmBlocks != old.mmBlocks ||
      onAction != old.onAction ||
      onHashtag != old.onHashtag ||
      onMarkedWord != old.onMarkedWord ||
      onEditHistory != old.onEditHistory ||
      acknowledgements != old.acknowledgements ||
      broadcastHighlight != old.broadcastHighlight;
}

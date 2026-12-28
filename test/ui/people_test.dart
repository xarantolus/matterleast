import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter_riverpod/misc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:matterleast/api/api_error.dart';
import 'package:matterleast/app/image_providers.dart';
import 'package:matterleast/data/images/server_image_caches.dart';
import 'package:matterleast/domain/post_list.dart';
import 'package:matterleast/domain/user_profile.dart';
import 'package:matterleast/markdown/post_doc.dart';
import 'package:matterleast/screens/gallery/gallery_screen.dart';
import 'package:matterleast/screens/you/profile_providers.dart';
import 'package:matterleast/screens/you/user_profile_sheet.dart';
import 'package:matterleast/ui/initials_badge.dart';
import 'package:matterleast/ui/markdown/post_environment.dart';
import 'package:matterleast/ui/person_tile.dart';
import 'package:matterleast/ui/post_tile.dart';
import 'package:matterleast/ui/user_avatar.dart';

import '../support/pump_app.dart';

const _url = 'https://chat.example.test';

const _pat = UserProfile(
  id: 'u-pat',
  name: 'Pat Doe',
  username: 'pat',
  nickname: '',
  firstName: 'Pat',
  lastName: 'Doe',
  position: 'Harbour master',
  status: 'online',
  isBot: false,
  isMe: false,
);

const PostPerson _patPerson = (
  id: 'u-pat',
  name: 'Pat Doe',
  username: 'pat',
  pictureAt: 7,
);
const PostPerson _samPerson = (
  id: 'u-sam',
  name: 'Sam Roe',
  username: 'sam',
  pictureAt: null,
);

List<Override> _overrides({
  bool profileFails = false,
  UserProfile profile = _pat,
}) => [
  serverImageCachesProvider(_url)
      .overrideWith((ref) => Completer<ServerImageCaches>().future),
  userProfileProvider(
    _url,
    'u-pat',
  ).overrideWith((ref) => Stream.value(profileFails ? null : profile)),
  profileRefreshProvider(_url, 'u-pat').overrideWith((ref) async {
    if (profileFails) throw const ServerError(statusCode: 500);
  }),
];

Future<void> _show(
  WidgetTester tester,
  Widget child, {
  bool profileFails = false,
  UserProfile profile = _pat,
}) async {
  await pumpApp(
    tester,
    Scaffold(
      body: PostEnvironment(
        server: Uri.parse(_url),
        options: const ParseOptions(),
        myUsername: 'me',
        onMention: (_, _) {},
        onChannel: (_) {},
        onLink: (_) {},
        child: ListView(children: [child]),
      ),
    ),
    overrides: _overrides(profileFails: profileFails, profile: profile),
  );
  await tester.pumpAndSettle();
}

PostItem _post({
  List<ReactionGroup> reactions = const [],
  List<PostPerson> participants = const [],
  int replyCount = 0,
  String? propsJson,
  bool authorIsBot = false,
}) => PostItem(
  id: 'p1',
  key: 'p1',
  userId: 'u-pat',
  authorName: 'Pat Doe',
  createAt: DateTime.utc(2026, 10, 20, 9),
  message: 'Tide is high',
  reactions: reactions,
  participants: participants,
  replyCount: replyCount,
  propsJson: propsJson,
  authorIsBot: authorIsBot,
);

/// Lets a route finish opening; a loading picture's spinner never settles.
Future<void> _pumps(WidgetTester tester) async {
  for (var i = 0; i < 6; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}

void main() {
  testWidgets("tapping the author's name opens their profile", (tester) async {
    await _show(tester, PostTile(post: _post()));
    await tester.tap(find.text('Pat Doe'));
    await tester.pumpAndSettle();
    expect(find.byType(UserProfileSheet), findsOneWidget);
    expect(find.text('Harbour master'), findsOneWidget);
    expect(find.widgetWithText(FilledButton, 'Message'), findsOneWidget);
  });

  testWidgets('the picture on a profile opens large, and Back returns to the '
      'profile', (tester) async {
    await _show(tester, PostTile(post: _post()));
    await tester.tap(find.text('Pat Doe'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('View picture'));
    await _pumps(tester);
    final gallery = find.byType(GalleryScreen);
    expect(gallery, findsOneWidget);
    expect(
      find.descendant(of: gallery, matching: find.text('Pat Doe')),
      findsOneWidget,
    );
    await tester.pageBack();
    await _pumps(tester);
    expect(gallery, findsNothing);
    expect(find.byType(UserProfileSheet), findsOneWidget);
  });

  testWidgets('your own profile offers Message too, for notes to yourself', (
    tester,
  ) async {
    await _show(
      tester,
      PostTile(post: _post()),
      profile: const UserProfile(
        id: 'u-pat',
        name: 'Pat Doe',
        username: 'pat',
        nickname: '',
        firstName: 'Pat',
        lastName: 'Doe',
        position: 'Harbour master',
        status: 'online',
        isBot: false,
        isMe: true,
      ),
    );
    await tester.tap(find.text('Pat Doe'));
    await tester.pumpAndSettle();
    expect(find.widgetWithText(FilledButton, 'Message'), findsOneWidget);
  });

  testWidgets('tapping the name inside a tappable row opens the profile only', (
    tester,
  ) async {
    var threadOpened = false;
    await _show(
      tester,
      InkWell(
        onTap: () => threadOpened = true,
        child: PostTile(post: _post()),
      ),
    );
    await tester.tap(find.text('Pat Doe'));
    await tester.pumpAndSettle();
    expect(find.byType(UserProfileSheet), findsOneWidget);
    expect(threadOpened, isFalse);
  });

  testWidgets('tapping between the name and the time opens the profile only', (
    tester,
  ) async {
    var threadOpened = false;
    await _show(
      tester,
      InkWell(
        onTap: () => threadOpened = true,
        child: PostTile(post: _post()),
      ),
    );
    final name = tester.getTopRight(find.text('Pat Doe'));
    await tester.tapAt(name + const Offset(3, 6));
    await tester.pumpAndSettle();
    expect(find.byType(UserProfileSheet), findsOneWidget);
    expect(threadOpened, isFalse);
  });

  testWidgets("tapping the author's picture opens their profile", (
    tester,
  ) async {
    await _show(tester, PostTile(post: _post()));
    await tester.tap(find.byType(UserAvatar));
    await tester.pumpAndSettle();
    expect(find.byType(UserProfileSheet), findsOneWidget);
  });

  testWidgets("a webhook post's name opens the profile, its picture not", (
    tester,
  ) async {
    await _show(
      tester,
      PostTile(post: _post(propsJson: '{"from_webhook":"true"}')),
    );
    await tester.tap(find.byType(InitialsBadge));
    await tester.pumpAndSettle();
    expect(find.byType(UserProfileSheet), findsNothing);
    await tester.tap(find.text('Pat Doe'));
    await tester.pumpAndSettle();
    expect(find.byType(UserProfileSheet), findsOneWidget);
  });

  testWidgets("a right click on a bot's name offers to message it", (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    try {
      await _show(tester, PostTile(post: _post(authorIsBot: true)));
      final mouse = await tester.createGesture(
        kind: PointerDeviceKind.mouse,
        buttons: kSecondaryMouseButton,
      );
      await mouse.addPointer(location: tester.getCenter(find.text('Pat Doe')));
      addTearDown(mouse.removePointer);
      await mouse.down(tester.getCenter(find.text('Pat Doe')));
      await mouse.up();
      await tester.pumpAndSettle();
      expect(find.text('View profile'), findsOneWidget);
      expect(find.text('Message'), findsOneWidget);
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets('who reacted lists people with picture and @username', (
    tester,
  ) async {
    final group = ReactionGroup(
      emojiName: 'tada',
      people: const [_patPerson, _samPerson],
      mine: false,
    );
    await _show(tester, PostTile(post: _post(reactions: [group])));
    await tester.longPress(find.text('2'));
    await tester.pumpAndSettle();
    expect(find.byType(PersonTile), findsNWidgets(2));
    expect(find.text('@sam'), findsOneWidget);
    await tester.tap(find.text('@pat'));
    await tester.pumpAndSettle();
    expect(find.byType(UserProfileSheet), findsOneWidget);
  });

  testWidgets("the thread bar shows the repliers' pictures", (tester) async {
    await _show(
      tester,
      PostTile(
        post: _post(
          participants: const [_patPerson, _samPerson],
          replyCount: 3,
        ),
        onOpenThread: () {},
      ),
    );
    final avatars = tester
        .widgetList<UserAvatar>(find.byType(UserAvatar))
        .map((a) => (a.userId, a.lastPictureUpdate));
    expect(avatars, containsAll([('u-pat', 7), ('u-sam', null)]));
  });

  testWidgets("a profile that can't load says why and offers Retry", (
    tester,
  ) async {
    await _show(
      tester,
      Builder(
        builder: (context) => TextButton(
          onPressed: () => showUserProfile(context, url: _url, userId: 'u-pat'),
          child: const Text('open'),
        ),
      ),
      profileFails: true,
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    expect(find.text("Couldn't load the profile"), findsOneWidget);
    expect(find.text('Retry'), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(find.byType(InitialsBadge), findsNothing);
  });

  testWidgets("a bot's profile offers to message it", (tester) async {
    await _show(
      tester,
      Builder(
        builder: (context) => TextButton(
          onPressed: () => showUserProfile(context, url: _url, userId: 'u-pat'),
          child: const Text('open'),
        ),
      ),
      profile: const UserProfile(
        id: 'u-pat',
        name: 'Tide Bot',
        username: 'tidebot',
        nickname: '',
        firstName: '',
        lastName: '',
        position: '',
        status: 'online',
        isBot: true,
        isMe: false,
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    expect(find.text('Message'), findsOneWidget);
  });
}

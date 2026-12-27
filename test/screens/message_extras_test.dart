import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:matterleast/app/permission_providers.dart';
import 'package:matterleast/domain/post_list.dart';
import 'package:matterleast/screens/channel/edit_history_sheet.dart';
import 'package:matterleast/screens/channel/message_menu.dart';
import 'package:matterleast/ui/markdown/post_body.dart';

import '../support/builders.dart';
import '../support/fake_server.dart';
import '../support/pump_app.dart';
import '../support/pump_with_server.dart';
import '../support/test_session.dart';

PostItem _post(String userId) =>
    postItem(id: 'old1', userId: userId, authorName: 'Sam');

Map<String, Object?> _version(String id, String message, int at) => {
  'id': id,
  'channel_id': channelId,
  'user_id': meId,
  'create_at': 1,
  'edit_at': at,
  'message': message,
};

void main() {
  late ServerHarness h;
  bool? shown;

  Future<void> openMenu(
    WidgetTester tester,
    PostItem post, {
    required Reply? Function(SeenRequest r) handle,
  }) async {
    h = await pumpWithServer(
      tester,
      size: const Size(800, 1600),
      handle: handle,
      seed: (session) => session.outbox.start(),
      overrides: (url) => [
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
        ),
      ],
      home: (url) => Scaffold(
        body: Builder(
          builder: (context) => Column(
            children: [
              TextButton(
                onPressed: () => showMessageMenu(
                  context,
                  MessageTarget(url: url, teamId: teamId, post: post),
                ),
                child: const Text('menu'),
              ),
              TextButton(
                onPressed: () async =>
                    shown = await showEditHistory(context, url, 'old1'),
                child: const Text('history'),
              ),
            ],
          ),
        ),
      ),
    );
    await tester.tap(find.text('menu'));
    await h.settle(tester);
  }

  Reply? flaggingOn(SeenRequest r) => switch (r.path) {
    '/api/v4/content_flagging/team/$teamId/status' => ok({'enabled': true}),
    '/api/v4/content_flagging/flag/config' => ok({
      'reasons': ['Spam', 'Harassment'],
      'reporter_comment_required': false,
    }),
    '/api/v4/content_flagging/post/old1/flag' => ok({'status': 'OK'}),
    '/api/v4/posts' when r.method == 'POST' => ok({
      'id': 'new1',
      'channel_id': channelId,
      'user_id': meId,
      'create_at': DateTime.now().millisecondsSinceEpoch,
      'message': r.body['message'],
    }),
    _ => emptyAnswer(r),
  };

  testWidgets(
    'forwarding posts the comment and the link to the channel '
    'picked',
    (tester) async {
      await openMenu(
        tester,
        _post('someone'),
        // Nobody and nothing more on the server than what is stored.
        handle: (r) =>
            r.path.endsWith('/channels/autocomplete') ||
                r.path == '/api/v4/users/search' ||
                r.path == '/api/v4/channels/group/search'
            ? ok(const <Object?>[])
            : flaggingOn(r),
      );
      await tester.tap(find.text('Forward'));
      await h.settle(tester);
      // Typed without touching a field: the search has the keyboard, then the
      // comment.
      expect(tester.testTextInput.isVisible, isTrue);
      tester.testTextInput.enterText('zzz');
      await h.settle(tester);
      expect(find.text('Nothing matches "zzz".'), findsOneWidget);
      tester.testTextInput.enterText('Boa');
      await h.settle(tester);
      await tester.tap(find.text('Boats'));
      await h.settle(tester);
      tester.testTextInput.enterText('Look at this');
      await tester.pump();
      await tester.tap(find.byTooltip('Send'));
      await h.settle(tester);
      final created = h.server.seen.where(
        (r) => r.method == 'POST' && r.path == '/api/v4/posts',
      );
      expect(created.length, 1);
      expect(created.single.body['channel_id'], channelId);
      expect(
        created.single.body['message'],
        'Look at this\n${h.url}/harbour/pl/old1',
      );
      expect(find.text('Forwarded to Boats'), findsOneWidget);
      await h.close(tester);
    },
    variant: const TargetPlatformVariant({
      TargetPlatform.android,
      TargetPlatform.linux,
    }),
  );

  const reefId = 'ch000000000000000000000c09';
  Map<String, Object?> reef() => {
    'id': reefId,
    'team_id': teamId,
    'type': 'O',
    'name': 'reef',
    'display_name': 'Reef',
  };

  Reply? reefHandler(SeenRequest r, {bool canJoin = true}) => switch (r.path) {
    '/api/v4/teams/$teamId/channels/autocomplete' => ok([reef()]),
    '/api/v4/channels/group/search' => ok(const <Object?>[]),
    '/api/v4/users/search' => ok(const <Object?>[]),
    '/api/v4/channels/$reefId/members' when r.method == 'POST' =>
      canJoin
          ? ok({'channel_id': reefId, 'user_id': meId})
          : (
              status: 403,
              json: {
                'id': 'no',
                'message': 'No joining here',
                'status_code': 403,
              },
              headers: const <String, String>{},
            ),
    '/api/v4/channels/$reefId' => ok(reef()),
    _ => flaggingOn(r),
  };

  testWidgets('forwarding to a public channel not joined joins it first', (
    tester,
  ) async {
    await openMenu(tester, _post('someone'), handle: reefHandler);
    await tester.tap(find.text('Forward'));
    await h.settle(tester);
    await tester.enterText(find.byType(TextField), 'reef');
    await h.settle(
      tester,
      until: () => find.text('Reef').evaluate().isNotEmpty,
    );
    await tester.tap(find.text('Reef'));
    await h.settle(tester);
    await tester.tap(find.byTooltip('Send'));
    await h.settle(tester);
    final paths = [
      for (final r in h.server.seen)
        if (r.method == 'POST') r.path,
    ];
    expect(
      paths.where(
        (p) => p == '/api/v4/channels/$reefId/members' || p == '/api/v4/posts',
      ),
      ['/api/v4/channels/$reefId/members', '/api/v4/posts'],
    );
    await h.close(tester);
  });

  testWidgets('a refused join forwards nothing and shows the server message', (
    tester,
  ) async {
    await openMenu(
      tester,
      _post('someone'),
      handle: (r) => reefHandler(r, canJoin: false),
    );
    await tester.tap(find.text('Forward'));
    await h.settle(tester);
    await tester.enterText(find.byType(TextField), 'reef');
    await h.settle(
      tester,
      until: () => find.text('Reef').evaluate().isNotEmpty,
    );
    await tester.tap(find.text('Reef'));
    await h.settle(tester);
    await tester.tap(find.byTooltip('Send'));
    await h.settle(tester);
    expect(
      h.server.seen.where(
        (r) => r.method == 'POST' && r.path == '/api/v4/posts',
      ),
      isEmpty,
    );
    expect(find.text('No joining here'), findsOneWidget);
    await h.close(tester);
  });

  testWidgets('forwarding without a comment posts only the link', (
    tester,
  ) async {
    await openMenu(tester, _post('someone'), handle: flaggingOn);
    await tester.tap(find.text('Forward'));
    await h.settle(tester);
    await tester.tap(find.text('Boats'));
    await h.settle(tester);
    await tester.tap(find.byTooltip('Send'));
    await h.settle(tester);
    final created = h.server.seen.where(
      (r) => r.method == 'POST' && r.path == '/api/v4/posts',
    );
    expect(created.single.body['message'], '${h.url}/harbour/pl/old1');
    await h.close(tester);
  });

  testWidgets('a message that was not sent cannot be forwarded', (
    tester,
  ) async {
    await openMenu(
      tester,
      _post('someone').copyWith(sendState: 'failed'),
      handle: flaggingOn,
    );
    expect(find.text('Forward'), findsNothing);
    await h.close(tester);
  });

  testWidgets('Report sends the reason picked and the comment', (tester) async {
    await openMenu(tester, _post('someone'), handle: flaggingOn);
    await tester.tap(find.text('Report'));
    await h.settle(tester);
    await tester.tap(find.text('Harassment'));
    await tester.pump();
    await tester.enterText(find.byType(TextField), 'Rude to a colleague');
    await tester.pump();
    await tester.tap(find.widgetWithText(FilledButton, 'Report'));
    await h.settle(tester);
    final flag = h.server.seen.singleWhere(
      (r) => r.path == '/api/v4/content_flagging/post/old1/flag',
    );
    expect(flag.body, {
      'reason': 'Harassment',
      'comment': 'Rude to a colleague',
    });
    expect(find.text('Message reported'), findsOneWidget);
    await h.close(tester);
  });

  testWidgets('Report is hidden where the server has no content flagging', (
    tester,
  ) async {
    await openMenu(
      tester,
      _post('someone'),
      handle: (r) => r.path.startsWith('/api/v4/content_flagging')
          ? error(501, 'api.content_flagging.disabled')
          : emptyAnswer(r),
    );
    expect(find.text('Copy text'), findsOneWidget);
    expect(find.text('Report'), findsNothing);
    await h.close(tester);
  });

  testWidgets('Report is not offered on the user\'s own messages', (
    tester,
  ) async {
    await openMenu(tester, _post(meId), handle: flaggingOn);
    expect(find.text('Copy text'), findsOneWidget);
    expect(find.text('Report'), findsNothing);
    await h.close(tester);
  });

  testWidgets('the edit history lists earlier versions and restores one', (
    tester,
  ) async {
    await openMenu(
      tester,
      _post(meId),
      handle: (r) => switch (r.path) {
        '/api/v4/posts/old1/edit_history' => ok([
          _version('v2', 'second try', 1761400000000),
          _version('v1', 'first try', 1761300000000),
        ]),
        '/api/v4/posts/old1/restore/v1' => ok({
          'id': 'old1',
          'channel_id': channelId,
          'user_id': meId,
          'create_at': 1761200000000,
          'edit_at': 1761500000000,
          'message': 'first try',
        }),
        _ => emptyAnswer(r),
      },
    );
    await tester.tapAt(const Offset(5, 5));
    await h.settle(tester);
    await tester.tap(find.text('history'));
    await h.settle(tester);
    expect(find.text('second try'), findsOneWidget);
    expect(find.text('first try'), findsOneWidget);
    await tester.tap(find.text('Restore').last);
    await h.settle(tester);
    await tester.tap(
      find.descendant(of: find.byType(Dialog), matching: find.text('Restore')),
    );
    await h.settle(tester);
    expect(
      h.server.seen.where(
        (r) => r.method == 'POST' && r.path == '/api/v4/posts/old1/restore/v1',
      ),
      hasLength(1),
    );
    expect(find.text('Version restored'), findsOneWidget);
    await h.close(tester);
  });

  testWidgets('without edit history on the server "(edited)" has nothing '
      'more to show', (tester) async {
    await openMenu(
      tester,
      _post(meId),
      handle: (r) => r.path.endsWith('/edit_history')
          ? error(404, 'app.post.get.app_error')
          : emptyAnswer(r),
    );
    await tester.tapAt(const Offset(5, 5));
    await h.settle(tester);
    await tester.tap(find.text('history'));
    await h.settle(tester);
    expect(shown, isFalse);
    expect(find.text('Edit history'), findsNothing);
    await h.close(tester);
  });

  testWidgets('tapping (edited) tells when when there is no history to open', (
    tester,
  ) async {
    var asked = 0;
    await pumpApp(
      tester,
      Scaffold(
        body: EditedMark(
          editAt: DateTime.now(),
          style: null,
          onHistory: () async {
            asked++;
            return false;
          },
        ),
      ),
    );
    await tester.tap(find.text(' (edited)'));
    await tester.pump();
    expect(asked, 1);
    expect(find.textContaining('Edited'), findsOneWidget);
  });

  Future<void> queueWaitingPost() => h.session.store.queuePost(
    pendingPostId: 'me:1',
    channelId: channelId,
    rootId: '',
    userId: meId,
    message: 'waiting boats',
    createAt: DateTime.utc(2026, 10, 25, 11),
  );

  Iterable<SeenRequest> created() => h.server.seen.where(
    (r) => r.method == 'POST' && r.path == '/api/v4/posts',
  );

  testWidgets('a message waiting to be sent offers Send now, which sends it', (
    tester,
  ) async {
    await openMenu(
      tester,
      postItem(
        id: 'me:1',
        userId: meId,
        authorName: 'River',
      ).copyWith(sendState: 'pending'),
      handle: flaggingOn,
    );
    await queueWaitingPost();
    expect(find.text('Copy text'), findsOneWidget);
    await tester.tap(find.text('Send now'));
    await h.settle(tester);
    expect(created().single.body['pending_post_id'], 'me:1');
    expect(await h.session.store.outboxRows(), isEmpty);
    await h.close(tester);
  });

  testWidgets('a message waiting to be sent can be deleted instead', (
    tester,
  ) async {
    await openMenu(
      tester,
      postItem(
        id: 'me:1',
        userId: meId,
        authorName: 'River',
      ).copyWith(sendState: 'pending'),
      handle: flaggingOn,
    );
    await queueWaitingPost();
    await tester.tap(find.text('Delete'));
    await h.settle(tester);
    expect(created(), isEmpty);
    expect(await h.session.store.outboxRows(), isEmpty);
    await h.close(tester);
  });
}

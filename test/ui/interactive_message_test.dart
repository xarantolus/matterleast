import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:matterleast/domain/integration_blocks.dart';
import 'package:matterleast/domain/post_details.dart';
import 'package:matterleast/domain/post_list.dart';
import 'package:matterleast/markdown/links.dart';
import 'package:matterleast/markdown/post_doc.dart';
import 'package:matterleast/ui/interactive_message.dart';
import 'package:matterleast/ui/markdown/post_body.dart';
import 'package:matterleast/ui/markdown/post_environment.dart';

import '../support/pump_app.dart';

PostItem _post(Map<String, Object?> props, {String id = 'p1'}) => PostItem(
  id: id,
  key: id,
  userId: 'u1',
  authorName: 'helper',
  createAt: DateTime.utc(2026, 10, 26, 9),
  message: '',
  propsJson: jsonEncode(props),
);

void main() {
  late List<PostActionRequest> sent;
  late List<LinkTarget> opened;
  // A pending answer, or null for one that comes at once.
  Completer<String?>? answer;

  setUp(() {
    sent = [];
    opened = [];
    answer = null;
  });

  Future<void> pump(WidgetTester tester, Widget child) => pumpApp(
    tester,
    Scaffold(
      body: PostEnvironment(
        server: Uri.parse('https://chat.example.test'),
        options: const ParseOptions(),
        myUsername: 'river',
        onMention: (_, _) {},
        onChannel: (_) {},
        onLink: opened.add,
        mmBlocks: true,
        onAction: (r) {
          sent.add(r);
          return answer?.future ?? Future.value();
        },
        child: SingleChildScrollView(child: child),
      ),
    ),
  );

  Widget integration(PostItem post) => PostIntegration(
    post: post,
    details: PostDetails.decode(post.propsJson, null),
  );

  testWidgets('Show more renders what the limits cut', (tester) async {
    final post = _post({
      'mm_blocks': [
        for (var i = 0; i < maxBlocks + 1; i++)
          {'type': 'text', 'text': 'line $i'},
      ],
    });
    await pump(tester, integration(post));
    expect(find.text('line $maxBlocks', skipOffstage: false), findsNothing);
    await tester.ensureVisible(find.text('Show more'));
    await tester.tap(find.text('Show more'));
    await tester.pumpAndSettle();
    expect(find.text('line $maxBlocks', skipOffstage: false), findsOneWidget);
    expect(find.text('Show more'), findsNothing);
  });

  testWidgets('a button runs its action once until the answer comes', (
    tester,
  ) async {
    final post = _post({
      'attachments': [
        {
          'text': 'Deploy?',
          'actions': [
            {'id': 'ship', 'name': 'Ship it', 'cookie': 'sealed'},
          ],
        },
      ],
    });
    final pending = answer = Completer<String?>();
    await pump(tester, integration(post));
    await tester.tap(find.text('Ship it'));
    await tester.pump();
    await tester.tap(find.text('Ship it'));
    await tester.pump();
    expect(sent, hasLength(1));
    expect(sent.single.postId, 'p1');
    expect(sent.single.actionId, 'ship');
    expect(sent.single.cookie, 'sealed');
    expect(sent.single.format, IntegrationFormat.attachment);
    pending.complete();
    await tester.pumpAndSettle();
    await tester.tap(find.text('Ship it'));
    await tester.pump();
    expect(sent, hasLength(2), reason: 'it can run again once answered');
  });

  testWidgets('a disabled button does nothing', (tester) async {
    await pump(
      tester,
      integration(
        _post({
          'mm_blocks': [
            {
              'type': 'button',
              'text': 'Closed',
              'action_id': 'x',
              'disabled': true,
            },
          ],
        }),
      ),
    );
    await tester.tap(find.text('Closed'));
    await tester.pump();
    expect(sent, isEmpty);
  });

  testWidgets('a menu sends the chosen value and shows the choice', (
    tester,
  ) async {
    await pump(
      tester,
      integration(
        _post({
          'blocks': [
            {
              'type': 'actions',
              'elements': [
                {
                  'type': 'static_select',
                  'action_id': 'slot',
                  'placeholder': {'type': 'plain_text', 'text': 'Pick a slot'},
                  'options': [
                    {
                      'text': {'type': 'plain_text', 'text': 'Friday'},
                      'value': 'fri',
                    },
                    {
                      'text': {'type': 'plain_text', 'text': 'Monday'},
                      'value': 'mon',
                    },
                  ],
                },
              ],
            },
          ],
          'mm_blocks_actions': 'post-cookie',
        }),
      ),
    );
    await tester.tap(find.text('Pick a slot'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Monday'));
    await tester.pumpAndSettle();
    expect(sent.single.actionId, 'slot');
    expect(sent.single.selectedOption, 'mon');
    expect(sent.single.cookie, 'post-cookie');
    expect(sent.single.format, IntegrationFormat.block);
    expect(find.text('Monday'), findsOneWidget);
    expect(find.text('Pick a slot'), findsNothing);
  });

  testWidgets('a failed action shows what the server said under the button', (
    tester,
  ) async {
    answer = Completer<String?>()..complete('Not allowed here.');
    await pump(
      tester,
      integration(
        _post({
          'mm_blocks': [
            {'type': 'button', 'text': 'Go', 'action_id': 'go'},
          ],
        }),
      ),
    );
    await tester.tap(find.text('Go'));
    await tester.pumpAndSettle();
    expect(find.text('Not allowed here.'), findsOneWidget);
  });

  testWidgets('a URL button opens its link and runs no action', (tester) async {
    await pump(
      tester,
      integration(
        _post({
          'blocks': [
            {
              'type': 'actions',
              'elements': [
                {
                  'type': 'button',
                  'text': {'type': 'plain_text', 'text': 'Docs'},
                  'url': 'https://example.test/docs',
                },
              ],
            },
          ],
        }),
      ),
    );
    await tester.tap(find.text('Docs'));
    await tester.pump();
    expect(sent, isEmpty);
    expect(opened.single, isA<UriLink>());
  });

  testWidgets('a long menu can be searched', (tester) async {
    await pump(
      tester,
      integration(
        _post({
          'blocks': [
            {
              'type': 'actions',
              'elements': [
                {
                  'type': 'static_select',
                  'action_id': 'pick',
                  'placeholder': {'type': 'plain_text', 'text': 'Fruit'},
                  'options': [
                    for (final n in [
                      'apple',
                      'banana',
                      'cherry',
                      'date',
                      'elder',
                      'fig',
                      'grape',
                      'honeydew',
                      'kiwi',
                      'lemon',
                    ])
                      {
                        'text': {'type': 'plain_text', 'text': n},
                        'value': n,
                      },
                  ],
                },
              ],
            },
          ],
        }),
      ),
    );
    await tester.tap(find.text('Fruit'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'kiw');
    await tester.pump();
    expect(find.text('apple'), findsNothing);
    await tester.tap(find.text('kiwi'));
    await tester.pumpAndSettle();
    expect(sent.single.selectedOption, 'kiwi');
  });

  testWidgets('a long menu shows its options above the keyboard', (
    tester,
  ) async {
    final post = _post({
      'attachments': [
        {
          'actions': [
            {
              'id': 'part',
              'name': 'Choose a part',
              'type': 'select',
              'options': [
                for (var i = 1; i <= 20; i++)
                  {'text': 'Part $i', 'value': '$i'},
              ],
            },
          ],
        },
      ],
    });
    tester.view.physicalSize = const Size(1080, 2400);
    tester.view.devicePixelRatio = 2.625;
    addTearDown(tester.view.reset);
    await pump(tester, integration(post));
    await tester.tap(find.text('Choose a part'));
    tester.view.viewInsets = const FakeViewPadding(bottom: 900);
    await tester.pumpAndSettle();
    final keyboardTop = (2400 - 900) / 2.625;
    for (final option in ['Part 1', 'Part 3']) {
      expect(tester.getRect(find.text(option)).bottom, lessThan(keyboardTop));
    }
  });

  testWidgets('a collapsible section opens on tap', (tester) async {
    await pump(
      tester,
      integration(
        _post({
          'mm_blocks': [
            {
              'type': 'collapsible',
              'header': [
                {'type': 'text', 'text': 'Details'},
              ],
              'content': [
                {'type': 'text', 'text': 'Hidden part'},
              ],
            },
          ],
        }),
      ),
    );
    expect(find.text('Hidden part'), findsNothing);
    await tester.tap(find.text('Details'));
    await tester.pumpAndSettle();
    expect(find.text('Hidden part'), findsOneWidget);
  });

  group('inline actions in a message', () {
    Widget text(PostItem post) => PostTextActions(
      post: post,
      details: PostDetails.decode(post.propsJson, null),
      child: PostBody(
        postId: post.id,
        message: 'Please [confirm](mmaction://confirm?step=2) now.',
      ),
    );

    Future<void> tapLink(WidgetTester tester) async {
      final rich = find.byWidgetPredicate(
        (w) => w is RichText && w.text.toPlainText().contains('confirm'),
      );
      await tester.tapOnText(find.textRange.ofSubstring('confirm'));
      expect(rich, findsOneWidget);
      await tester.pump();
    }

    testWidgets('run in a bot post', (tester) async {
      await pump(tester, text(_post({'from_bot': 'true'})));
      await tapLink(tester);
      expect(sent.single.actionId, 'confirm');
      expect(sent.single.query, {'step': '2'});
      expect(sent.single.postId, 'p1');
    });

    testWidgets("do nothing in a person's post", (tester) async {
      await pump(tester, text(_post({})));
      await tapLink(tester);
      expect(sent, isEmpty);
    });
  });
}

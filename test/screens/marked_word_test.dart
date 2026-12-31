import 'dart:convert';

import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:matterleast/app/providers.dart';
import 'package:matterleast/data/server_db/server_database.dart';
import 'package:matterleast/screens/channel/message_environment.dart';
import 'package:matterleast/ui/markdown/post_body.dart';

import '../support/fake_server.dart';
import '../support/pump_with_server.dart';
import '../support/servers.dart';
import '../support/test_session.dart';

void main() {
  const props = {
    'mention_keys': 'deploy',
    'highlight_keys': 'fika',
    'first_name': 'false',
    'push': 'mention',
  };

  void tapWord(String word) {
    for (final e in find.byType(RichText).evaluate()) {
      (e.widget as RichText).text.visitChildren((span) {
        if (span is TextSpan && span.text == word) {
          (span.recognizer! as TapGestureRecognizer).onTap!();
          return false;
        }
        return true;
      });
    }
  }

  for (final word in ['deploy', 'fika']) {
    testWidgets('clicking the marked word "$word" opens the settings that '
        'hold it, and a change there is saved', (tester) async {
      Map<String, Object?>? saved;
      final h = await pumpWithServer(
        tester,
        size: const Size(1200, 800),
        platform: TargetPlatform.linux,
        seed: (s) =>
            s.db.setSyncText(SyncKeys.accountNotifyProps, jsonEncode(props)),
        handle: (r) {
          if (r.path.endsWith('/patch')) {
            saved = (r.body as Map)['notify_props'] as Map<String, Object?>;
            return ok({'id': meId, 'username': 'me', 'notify_props': saved});
          }
          if (r.path == '/api/v4/users/me') {
            return ok({'id': meId, 'username': 'me', 'notify_props': props});
          }
          return emptyAnswer(r);
        },
        overrides: (url) => [
          serversProvider.overrideWith(
            (ref) => Stream.value([testServerEntry(url)]),
          ),
        ],
        home: (url) => Scaffold(
          body: MessageEnvironment(
            url: url,
            teamId: 't1',
            child: const PostBody(
              postId: 'p1',
              message: 'the deploy is done, fika at three',
            ),
          ),
        ),
      );
      tapWord(word);
      await h.settle(tester);
      expect(find.text('MENTIONS').hitTestable(), findsOneWidget);

      await tester.tap(find.text(word));
      await h.settle(tester);
      await tester.enterText(find.byType(TextField), '$word, tide');
      await tester.tap(find.text('Save'));
      await h.settle(tester);
      expect(saved, {
        ...props,
        word == 'fika' ? 'highlight_keys' : 'mention_keys': word == 'fika'
            ? 'fika,tide'
            : contains('tide'),
      });
      await h.close(tester);
    });
  }
}

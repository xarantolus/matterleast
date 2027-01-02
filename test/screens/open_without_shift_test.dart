import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:matterleast/api/generated/export.dart' as api;
import 'package:matterleast/data/store/server_store.dart' show PageKind;
import 'package:matterleast/screens/channel/channel_screen.dart';
import 'package:matterleast/screens/channel/header_strip.dart';

import '../support/fake_server.dart';
import '../support/pump_with_server.dart';
import '../support/test_session.dart';

final _start = DateTime.utc(2026, 12, 1, 8);

int _at(int minute) =>
    _start.add(Duration(minutes: minute)).millisecondsSinceEpoch;

Map<String, Object?> _page(List<int> newestFirst) => {
  'order': [for (final i in newestFirst) 'n$i'],
  'posts': {
    for (final i in newestFirst)
      'n$i': {
        'id': 'n$i',
        'channel_id': channelId,
        'user_id': 'someone',
        'create_at': _at(i),
        'message': 'message $i',
      },
  },
};

/// Where the top edge of [finder] is in each frame that shows it, and how
/// high the strip with the channel's header is then.
class _Tops {
  _Tops(this.tester, this.finder) {
    _next();
  }

  final WidgetTester tester;
  final Finder finder;
  final seen = <double>{};
  final strips = <double>{};
  var _done = false;

  void _next() => tester.binding.addPostFrameCallback((_) {
    if (_done) return;
    if (finder.evaluate().isNotEmpty) {
      seen.add(tester.getTopLeft(finder).dy);
      strips.add(tester.getSize(find.byType(HeaderStrip)).height);
    }
    _next();
  });

  void stop() => _done = true;
}

/// Opens a channel holding messages 0 to [stored] whose newest on the server is
/// message [newest]; [refresh] answers the fetch after opening. Opened [at]
/// a message it shows what is stored without waiting for that.
Future<ServerHarness> _open(
  WidgetTester tester, {
  String header = '',
  int stored = 2,
  int? newest,
  String? at,
  Future<Reply> Function()? refresh,
}) => pumpWithServer(
  tester,
  settle: false,
  seed: (session) async {
    await session.store.applyChannels(
      channels: [
        api.Channel.fromJson({
          'id': channelId,
          'team_id': teamId,
          'type': 'O',
          'name': 'boats',
          'display_name': 'Boats',
          'header': header,
          'last_post_at': _at(newest ?? stored),
          'last_root_post_at': _at(newest ?? stored),
        }),
      ],
      members: const [],
    );
    await session.store.applyChannelPage(
      channelId: channelId,
      page: api.PostList.fromJson(_page([for (var i = stored; i >= 0; i--) i])),
      kind: PageKind.page,
      requested: 60,
    );
  },
  handle: (r) => r.path == '/api/v4/channels/$channelId/posts'
      ? refresh?.call() ?? ok(_page([]))
      : emptyAnswer(r),
  home: (url) => ChannelScreen(
    url: url,
    channelId: channelId,
    title: 'Boats',
    highlightPostId: at,
  ),
);

void main() {
  testWidgets("a channel's header is there before its messages, which then "
      'stay in place', (tester) async {
    final h = await _open(
      tester,
      header: 'Every Tuesday at the pier',
      stored: 40,
      at: 'n20',
    );
    final tops = _Tops(tester, find.text('message 20'));
    final title = _Tops(tester, find.text('Boats').first);
    await h.settle(
      tester,
      until: () => find.text('message 20').evaluate().isNotEmpty,
    );

    expect(find.text('Every Tuesday at the pier'), findsOneWidget);
    expect(tops.seen, hasLength(1));
    expect(tops.strips, hasLength(1));
    expect(title.seen, hasLength(1));
    tops.stop();
    title.stop();
    await h.close(tester);
  });

  testWidgets('messages missed while away come with the stored ones, not '
      'after them', (tester) async {
    final asked = Completer<void>();
    final answer = Completer<void>();
    final h = await _open(
      tester,
      newest: 4,
      refresh: () async {
        if (!asked.isCompleted) asked.complete();
        await answer.future;
        return ok(_page([4, 3]));
      },
    );
    final tops = _Tops(tester, find.text('message 2'));
    for (var i = 0; !asked.isCompleted && i < 200; i++) {
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump(const Duration(milliseconds: 1));
    }
    expect(asked.isCompleted, isTrue);
    expect(find.text('message 2'), findsNothing);

    answer.complete();
    await h.settle(
      tester,
      until: () => find.text('message 4').evaluate().isNotEmpty,
    );
    expect(find.text('message 2'), findsOneWidget);
    expect(tops.seen, hasLength(1));
    tops.stop();
    await h.close(tester);
  });

  testWidgets('stored messages show when the server takes long to send the '
      'missed ones', (tester) async {
    final answer = Completer<void>();
    final h = await _open(
      tester,
      newest: 4,
      refresh: () async {
        await answer.future;
        return ok(_page([4, 3]));
      },
    );
    for (var i = 0; find.text('message 2').evaluate().isEmpty && i < 200; i++) {
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump(const Duration(milliseconds: 10));
    }
    expect(find.text('message 2'), findsOneWidget);

    answer.complete();
    await h.settle(
      tester,
      until: () => find.text('message 4').evaluate().isNotEmpty,
    );
    await h.close(tester);
  });
}

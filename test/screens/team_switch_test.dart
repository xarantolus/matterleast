import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:matterleast/api/generated/export.dart' as api;
import 'package:matterleast/data/servers/server_session.dart';
import 'package:matterleast/domain/rail.dart';
import 'package:matterleast/domain/server_entry.dart';
import 'package:matterleast/screens/root/rail_selection.dart';
import 'package:matterleast/screens/root/root_providers.dart';
import 'package:matterleast/screens/root/root_screen.dart';

import '../support/pump_with_server.dart';
import '../support/rail.dart';
import '../support/servers.dart';
import '../support/test_session.dart';

const _crew = 'crew0000000000000000000000';
const _dock = 'dock0000000000000000000000';

Future<void> _channels(ServerSession session, String team, List<String> names) {
  final channels = [
    for (final (i, name) in names.indexed)
      api.Channel.fromJson({
        'id': '$team$i',
        'team_id': team,
        'type': 'O',
        'name': '$team$i',
        'display_name': name,
        'total_msg_count': 1,
      }),
  ];
  return session.store.applyChannels(
    channels: channels,
    members: [
      for (final c in channels)
        api.ChannelMember.fromJson({
          'channel_id': c.id,
          'user_id': meId,
          'msg_count': 1,
        }),
    ],
    categories: api.OrderedSidebarCategories.fromJson({
      'order': ['channels$team'],
      'categories': [
        {
          'id': 'channels$team',
          'team_id': team,
          'user_id': meId,
          'type': 'channels',
          'display_name': 'Channels',
          'channel_ids': [for (final c in channels) c.id],
        },
      ],
    }),
  );
}

RailTeam _team(String id, String name) =>
    RailTeam(id: id, displayName: name, unread: false, mentions: 0);

void main() {
  Future<ServerHarness> start(WidgetTester tester) async {
    final h = await pumpWithServer(
      tester,
      size: const Size(1400, 700),
      platform: TargetPlatform.linux,
      seed: (s) async {
        await _channels(s, _crew, [
          for (var i = 10; i < 60; i++) 'Crew channel $i',
        ]);
        await _channels(s, _dock, ['Dock channel']);
      },
      overrides: (url) => [
        railSelectionProvider.overrideWith(
          () => MemoryRailSelection(RailTarget(url: url, teamId: _crew)),
        ),
        railTeamsProvider(url).overrideWith(
          (ref) => Stream.value([_team(_crew, 'Crew'), _team(_dock, 'Dock')]),
        ),
      ],
      home: (url) => RootScreen(servers: [testServerEntry(url)]),
    );
    await h.settle(
      tester,
      until: () => find.text('Crew channel 10').tryEvaluate(),
    );
    return h;
  }

  final crewRow = find.textContaining('Crew channel');

  Future<void> go(WidgetTester tester, String team) async {
    await tester.tap(find.text(initialsOf(team)));
    await tester.pump();
  }

  Future<void> toDock(WidgetTester tester, ServerHarness h) async {
    await go(tester, 'Dock');
    await h.settle(
      tester,
      until: () =>
          find.text('Dock channel').tryEvaluate() && !crewRow.tryEvaluate(),
    );
  }

  testWidgets('a team shows its list at once when it is opened again, '
      'scrolled to where it was', (tester) async {
    final h = await start(tester);
    await tester.drag(crewRow.first, const Offset(0, -500));
    await h.settle(tester);
    expect(find.text('Crew channel 10'), findsNothing);
    final row = tester.getTopLeft(find.text('Crew channel 30'));

    for (var i = 0; i < 2; i++) {
      await toDock(tester, h);
      await go(tester, 'Crew');
      expect(tester.getTopLeft(find.text('Crew channel 30')), row);
      await h.settle(tester);
      expect(tester.getTopLeft(find.text('Crew channel 30')), row);
    }
    await h.close(tester);
  });

  testWidgets('the unread filter of a team is kept', (tester) async {
    final h = await start(tester);
    await tester.tap(find.byTooltip('Show unread channels only'));
    await h.settle(tester);
    expect(find.text('All caught up'), findsOneWidget);

    await toDock(tester, h);
    expect(find.byTooltip('Show unread channels only'), findsOneWidget);
    await go(tester, 'Crew');
    expect(find.text('All caught up'), findsOneWidget);
    await h.close(tester);
  });

  testWidgets('what changed in a team meanwhile shows when it is opened '
      'again', (tester) async {
    final h = await start(tester);
    await toDock(tester, h);
    await tester.runAsync(() => _channels(h.session, _crew, ['Crew renamed']));
    await go(tester, 'Crew');
    await h.settle(
      tester,
      until: () => find.text('Crew renamed').tryEvaluate(),
    );
    expect(find.text('Crew renamed'), findsOneWidget);
    await h.close(tester);
  });
}

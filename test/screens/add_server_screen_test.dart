import 'dart:async';

import 'package:drift/drift.dart' show DatabaseConnection;
import 'package:drift/native.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:matterleast/app/app.dart';
import 'package:matterleast/app/providers.dart';
import 'package:matterleast/data/app_db/app_database.dart';
import 'package:matterleast/screens/add_server/add_server_screen.dart';
import 'package:matterleast/ui/slide_route.dart';

import '../support/settle.dart';

void main() {
  testWidgets('Esc still closes the page after an address was refused', (
    tester,
  ) async {
    final db = AppDatabase(DatabaseConnection(NativeDatabase.memory()));
    addTearDown(() => tester.runAsync(db.close));
    await tester.pumpWidget(
      ProviderScope(
        overrides: [appDatabaseProvider.overrideWithValue(db)],
        child: MaterialApp(
          theme: MatterleastApp.lightTheme,
          home: const Scaffold(body: Text('Channels')),
        ),
      ),
    );
    unawaited(
      tester
          .state<NavigatorState>(find.byType(Navigator))
          .push(SlideRoute<void>.page(builder: (_) => const AddServerScreen())),
    );
    await settleApp(tester);
    await tester.enterText(find.byType(TextField).first, 'not an address');
    await tester.tap(find.text('Connect'));
    await settleApp(tester);
    expect(find.text('Connect to your server'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await settleApp(tester);
    expect(find.text('Connect to your server'), findsNothing);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(Duration.zero);
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));
}

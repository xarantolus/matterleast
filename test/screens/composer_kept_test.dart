import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:matterleast/app/providers.dart';
import 'package:matterleast/screens/channel/composer_controller.dart';

import '../support/fake_server.dart';
import '../support/test_session.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('a file that failed waits in its channel, but not for the next '
      'account', () async {
    final server = await FakeServer.start();
    addTearDown(server.close);
    server.handle = emptyAnswer;
    var session = await testSession(server);
    final url = server.url.toString();
    final container = ProviderContainer(
      overrides: [
        serverSessionProvider(url).overrideWith((ref) async => session),
      ],
    );
    addTearDown(container.dispose);
    final draft = composerDraftProvider(url, channelId, '');

    final first = container.listen(draft, (_, _) {});
    await container
        .read(draft.notifier)
        .attach(open: () => Stream.value([1, 2]), name: 'mooring.txt', size: 2);
    first.close();
    await container.pump();
    final again = container.listen(draft, (_, _) {});
    expect(again.read().attachments.single.name, 'mooring.txt');
    again.close();
    await container.pump();

    session = await testSession(server);
    container.invalidate(serverSessionProvider(url));
    await container.read(serverSessionProvider(url).future);
    final next = container.listen(draft, (_, _) {});
    await container.pump();
    expect(next.read().attachments, isEmpty);
  });
}

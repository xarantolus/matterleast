import 'package:flutter_test/flutter_test.dart';
import 'package:matterleast/domain/conversation_open.dart';
import 'package:matterleast/domain/post_list.dart';

void main() {
  final base = DateTime.utc(2026, 10, 20, 9);

  PostItem post(String id, int minute, {String user = 'bob'}) => PostItem(
    id: id,
    key: id,
    userId: user,
    authorName: user,
    createAt: base.add(Duration(minutes: minute)),
    message: id,
  );

  final posts = [for (var i = 9; i >= 0; i--) post('p$i', i * 10)];

  List<ListRow> rows({DateTime? lastViewedAt}) =>
      buildRows(posts, lastViewedAt: lastViewedAt, myUserId: 'alice');

  group('open position', () {
    test('a requested message wins and is centred', () {
      final at = openPosition(
        rows: rows(lastViewedAt: base),
        height: 800,
        highlightPostId: 'p3',
      );
      expect(at, isA<OpenCentred>().having((o) => o.key, 'key', 'p3'));
    });

    test('unread messages open with the line a quarter from the top, '
        'anchoring the message above it', () {
      final at = openPosition(
        rows: rows(lastViewedAt: base.add(const Duration(minutes: 45))),
        height: 800,
      );
      expect(
        at,
        isA<OpenAtRow>()
            .having((o) => o.key, 'key', 'p4')
            .having((o) => o.offset, 'offset', 600),
      );
    });

    test('a recent saved place opens when nothing newer arrived', () {
      final saved = (
        postId: 'p5',
        offset: 120.0,
        newestAt: base.add(const Duration(minutes: 90)),
      );
      final at = openPosition(rows: rows(), height: 800, saved: saved);
      expect(
        at,
        isA<OpenAtRow>()
            .having((o) => o.key, 'key', 'p5')
            .having((o) => o.offset, 'offset', 120),
      );
    });

    test('finds a message whose row goes by the id it was sent with', () {
      final sent = buildRows(
        [posts.first, posts[1].copyWith(key: 'alice:1'), ...posts.skip(2)],
        lastViewedAt: null,
        myUserId: 'alice',
      );
      expect(
        openPosition(rows: sent, height: 800, highlightPostId: 'p8'),
        isA<OpenCentred>().having((o) => o.key, 'key', 'alice:1'),
      );
      expect(
        openPosition(
          rows: sent,
          height: 800,
          saved: (
            postId: 'p8',
            offset: 120.0,
            newestAt: base.add(const Duration(minutes: 90)),
          ),
        ),
        isA<OpenAtRow>().having((o) => o.key, 'key', 'alice:1'),
      );
    });

    test('a saved place is dropped once newer messages arrived', () {
      // The newest message is at minute 90; the place was saved at 80.
      final before = (
        postId: 'p5',
        offset: 120.0,
        newestAt: base.add(const Duration(minutes: 80)),
      );
      expect(
        openPosition(rows: rows(), height: 800, saved: before),
        isA<OpenAtBottom>(),
      );
    });

    test('otherwise the bottom', () {
      expect(openPosition(rows: rows(), height: 800), isA<OpenAtBottom>());
    });
  });

  group('refresh plan', () {
    test('nothing stored: the newest page', () {
      expect(
        refreshPlan(hasRange: false, postsFetchedAt: base),
        isA<FetchNewestPage>(),
      );
    });

    test('stored: changes since the last fetch', () {
      final fetched = base.add(const Duration(minutes: 5));
      expect(
        refreshPlan(hasRange: true, postsFetchedAt: fetched),
        isA<FetchSince>().having((p) => p.since, 'since', fetched),
      );
    });

    test('stored but never fetched since: the newest page', () {
      expect(
        refreshPlan(hasRange: true, postsFetchedAt: null),
        isA<FetchNewestPage>(),
      );
    });
  });

  group('thread read mark', () {
    test('goes to the channel team with collapsed reply threads', () {
      expect(
        threadReadTeam(
          collapsedThreads: true,
          channelTeamId: 'team-a',
          currentTeamId: 'team-b',
        ),
        'team-a',
      );
    });

    test('direct messages use the team in view', () {
      expect(
        threadReadTeam(
          collapsedThreads: true,
          channelTeamId: '',
          currentTeamId: 'team-b',
        ),
        'team-b',
      );
    });

    test('nothing without collapsed reply threads or a team', () {
      expect(
        threadReadTeam(
          collapsedThreads: false,
          channelTeamId: 'team-a',
          currentTeamId: 'team-b',
        ),
        isNull,
      );
      expect(
        threadReadTeam(
          collapsedThreads: true,
          channelTeamId: '',
          currentTeamId: null,
        ),
        isNull,
      );
    });
  });

  group('centredOffset', () {
    test('a row shorter than the list sits in the middle', () {
      expect(centredOffset(viewport: 600, rowHeight: 100), 250);
    });

    test('a row taller than the list shows its top at the top', () {
      expect(centredOffset(viewport: 600, rowHeight: 900), -300);
      expect(centredOffset(viewport: 600, rowHeight: 600), 0);
    });
  });
}

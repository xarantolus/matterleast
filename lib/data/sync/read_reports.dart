import 'package:matterleast/api/api_error.dart';
import 'package:matterleast/api/generated/export.dart' as api;
import 'package:matterleast/api/server_api.dart';
import 'package:matterleast/data/store/server_store.dart';
import 'package:matterleast/domain/read_report.dart';
import 'package:matterleast/log.dart';

/// Tells the server what was read, and again later for what it didn't hear.
class ReadReports {
  ReadReports({required this.server, required this.store});

  final ServerApi server;
  final ServerStore store;

  api.MattermostClient get _client => server.client;

  Future<void> viewChannel(String channelId) async {
    final report = (await store.channelReads())[channelId];
    final answer = await server.call(
      () => _client.channels.viewChannel(
        userId: 'me',
        // Without the flag the server treats the client as not knowing
        // threads and marks the channel's threads read.
        body: api.ApiV4ChannelsMembersUserIdViewRequestBody(
          channelId: channelId,
          collapsedThreadsSupported: true,
        ),
      ),
    );
    if (report != null) {
      await store.dropChannelRead(channelId, upTo: report.upTo);
    }
    // The server's own time of the visit, which orders recent channels.
    if (answer.lastViewedAtTimes?[channelId] case final int ms) {
      await store.raiseLastViewed(
        channelId,
        DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true),
      );
    }
  }

  Future<void> readThread(String teamId, String rootId, int upTo) async {
    await server.call(
      () => _client.threads.updateThreadReadForUser(
        userId: 'me',
        teamId: teamId,
        threadId: rootId,
        timestamp: '$upTo',
      ),
    );
    await store.dropThreadRead(rootId, upTo: upTo);
  }

  /// Reports the reads still owed, unless the server has moved on, whose
  /// state is then taken. What fails stays for the next time, and a server
  /// that doesn't answer is not asked about the rest.
  Future<void> flush() async {
    for (final MapEntry(key: channelId, value: report)
        in (await store.channelReads()).entries) {
      final answered = await _attempt(
        () => _flushChannel(channelId, report),
        refused: () => store.dropChannelRead(channelId, upTo: report.upTo),
      );
      if (!answered) return;
    }
    for (final MapEntry(key: rootId, value: report)
        in (await store.threadReads()).entries) {
      final answered = await _attempt(
        () => _flushThread(rootId, report),
        refused: () => store.dropThreadRead(rootId, upTo: report.upTo),
      );
      if (!answered) return;
    }
  }

  Future<void> _flushChannel(String channelId, ReadReport report) async {
    final channel = await server.call(
      () => _client.channels.getChannel(channelId: channelId),
    );
    final member = await server.call(
      () =>
          _client.channels.getChannelMember(channelId: channelId, userId: 'me'),
    );
    final newest = await store.db.collapsedThreads()
        ? channel.lastRootPostAt
        : channel.lastPostAt;
    if (channelReadStands(
      report,
      newestPostAt: newest?.millisecondsSinceEpoch ?? 0,
      lastViewedAt: member.lastViewedAt?.millisecondsSinceEpoch ?? 0,
    )) {
      return viewChannel(channelId);
    }
    await store.dropChannelRead(channelId, upTo: report.upTo);
    await store.applyChannels(channels: [channel], members: [member]);
  }

  Future<void> _flushThread(String rootId, ReadReport report) async {
    // Not in the generated client: its answer is typed as empty.
    final json = await server.getJsonObject(
      '/api/v4/users/me/teams/${report.teamId}/threads/$rootId',
    );
    if (json == null) return;
    final thread = api.UserThread.fromJson(json);
    if (threadReadStands(
      report,
      lastViewedAt: thread.lastViewedAt?.millisecondsSinceEpoch ?? 0,
    )) {
      return readThread(report.teamId, rootId, report.upTo);
    }
    await store.dropThreadRead(rootId, upTo: report.upTo);
    await store.applyThreads(report.teamId, [thread]);
  }

  Future<bool> _attempt(
    Future<void> Function() report, {
    required Future<void> Function() refused,
  }) async {
    try {
      await report();
    } on Object catch (e) {
      if (mayPass(e)) return false;
      // Such as a channel or thread that is gone.
      if (e is ServerError) {
        await refused();
      } else {
        Log.warn('sync', 'A read mark was not reported', e.runtimeType);
      }
    }
    return true;
  }
}

import 'package:flutter_test/flutter_test.dart';
import 'package:matterleast/data/actions/message_links.dart';
import 'package:matterleast/domain/server_link.dart';

void main() {
  final chat = Uri.parse('https://chat.example.test');
  final sub = Uri.parse('https://tools.example.test/mm');
  final known = [chat, sub];
  const id = 'abcdefghijklmnopqrstuvwxyz';

  ServerLink? parse(String url) => parseServerLink(Uri.parse(url), known);

  test('a permalink opens the message on its server', () {
    expect(
      parse('https://chat.example.test/crew/pl/$id'),
      ServerLink.post(server: chat, team: 'crew', postId: id),
    );
    expect(
      parse('https://chat.example.test/crew/threads/$id?x=1#top'),
      ServerLink.post(server: chat, team: 'crew', postId: id),
    );
  });

  test('an agent citation link opens the message in its own team', () {
    final link = ServerLink.post(server: chat, postId: id);
    expect(parse('https://chat.example.test/_redirect/pl/$id'), link);
    expect(
      parse('https://chat.example.test/_redirect/pl/$id?view=citation'),
      link,
    );
    expect(parse('https://chat.example.test/_redirect/pl/nope'), isNull);
  });

  test('a reminder about a direct message links to it without a team', () {
    final link = ServerLink.post(server: chat, postId: id);
    expect(parse('https://chat.example.test//pl/$id'), link);
    expect(parse('https://tools.example.test/mm//pl/$id')?.server, sub);

    final text = reminderText("Here's it: https://chat.example.test//pl/$id");
    expect(text, "Here's it: https://chat.example.test/_redirect/pl/$id");
    expect(firstPostLink(text, chat), link);
    const usual = 'https://chat.example.test/crew/pl/$id';
    expect(reminderText(usual), usual);
  });

  test('channel and direct message links name what they open', () {
    expect(
      parse('https://chat.example.test/crew/channels/Town-Square'),
      ServerLink.channel(server: chat, team: 'crew', name: 'town-square'),
    );
    expect(
      parse('https://chat.example.test/crew/messages/@Bob'),
      ServerLink.directMessage(server: chat, team: 'crew', username: 'bob'),
    );
  });

  test('a team invite link names the invite', () {
    expect(
      parse('https://chat.example.test/signup_user_complete/?id=inv123'),
      ServerLink.teamInvite(server: chat, inviteId: 'inv123'),
    );
    expect(
      parse('https://tools.example.test/mm/signup_user_complete?id=x'),
      ServerLink.teamInvite(server: sub, inviteId: 'x'),
    );
    expect(parse('https://chat.example.test/signup_user_complete/'), isNull);
    expect(
      parse('https://chat.example.test/signup_user_complete/?id='),
      isNull,
    );
  });

  test('the bare server and a team open the server', () {
    expect(parse('https://chat.example.test/'), ServerLink.home(server: chat));
    expect(
      parse('https://chat.example.test/crew'),
      ServerLink.home(server: chat, team: 'crew'),
    );
  });

  test('a server below a sub-path matches only below it', () {
    expect(
      parse('https://tools.example.test/mm/ops/pl/$id'),
      ServerLink.post(server: sub, team: 'ops', postId: id),
    );
    expect(parse('https://tools.example.test/wiki/page'), isNull);
  });

  test('other hosts, ports, paths and schemes stay outside', () {
    expect(parse('https://other.example.test/crew/pl/$id'), isNull);
    expect(parse('https://chat.example.test:8443/crew/pl/$id'), isNull);
    expect(parse('https://chat.example.test/crew/pl/not-an-id'), isNull);
    expect(parse('https://chat.example.test/crew/settings/x/y'), isNull);
    expect(parse('mailto:crew@chat.example.test'), isNull);
  });

  test('an app link opens the same path on a known server', () {
    final local = Uri.parse('http://10.0.2.2:8065');
    ServerLink? incoming(String url) =>
        parseIncomingLink(Uri.parse(url), [...known, local]);
    expect(
      incoming('matterleast://chat.example.test/crew/pl/$id'),
      ServerLink.post(server: chat, team: 'crew', postId: id),
    );
    expect(
      incoming('matterleast://10.0.2.2:8065/crew/channels/boats'),
      ServerLink.channel(server: local, team: 'crew', name: 'boats'),
    );
    expect(
      incoming('https://chat.example.test/crew/pl/$id'),
      ServerLink.post(server: chat, team: 'crew', postId: id),
    );
    expect(incoming('matterleast://other.example.test/crew/pl/$id'), isNull);
    expect(incoming('matterleast://callback?MMAUTHTOKEN=x'), isNull);
    expect(incoming('mmauth://callback?MMAUTHTOKEN=x'), isNull);
  });

  test('a reply opens its thread only under collapsed threads', () {
    expect(threadToOpen(rootId: 'r', collapsedThreads: true), 'r');
    expect(threadToOpen(rootId: 'r', collapsedThreads: false), isNull);
    expect(threadToOpen(rootId: '', collapsedThreads: true), isNull);
  });

  test('the first link in a message to a message on this server', () {
    const id = 'abcdefghijklmnopqrstuvwxyz';
    expect(
      firstPostLink(
        'see https://elsewhere.example.test/t/pl/$id and '
        '<https://chat.example.test/harbor/pl/$id>.',
        chat,
      )?.postId,
      id,
    );
    expect(
      firstPostLink('https://chat.example.test/harbor/channels/x', chat),
      isNull,
    );
    expect(firstPostLink('no links here', chat), isNull);
  });
}

import 'package:matterleast/domain/message_search.dart';
import 'package:matterleast/domain/open_history.dart';
import 'package:matterleast/domain/panes.dart';
import 'package:matterleast/domain/rail.dart';

/// One search as the reader left it: the page writes to it while open and
/// opens from it again on the way back.
class SearchVisit {
  SearchVisit({
    required this.url,
    required String teamId,
    this.query = '',
    SearchScope? scope,
    bool files = false,
  }) : text = query,
       server = url,
       scope = scope ?? SearchScope(teamId: teamId, allTeams: true),
       tab = files ? SearchTab.files : null,
       channelFiles = files && scope?.channelId != null,
       searched = query.isNotEmpty || files;

  /// The server it was started on; null from Home, where one can be picked.
  final String? url;

  /// A channel's files, which are only searched and narrowed by type.
  final bool channelFiles;

  /// What the field says, which may not be searched for yet.
  String text;
  String query;

  /// The one server searched; null for all of them.
  String? server;
  SearchScope scope;

  /// Null until one is picked or searched, while the last one used counts.
  SearchTab? tab;

  /// Searching is an act: submitting, picking a tab or a filter, or opening
  /// Files. Before it the start page shows; after it the server answers for
  /// whatever the query is, empty included.
  bool searched;

  /// How far the results are scrolled.
  double offset = 0;

  /// The servers in the order their results showed, see [arrivalGroups].
  List<List<String>> arrivals = const [];

  /// Where it was opened from: the rail's place, and on a wide window the
  /// panes under it with the reading position.
  RailTarget? place;
  Panes under = Panes.none;
  ReadingAt? underAt;

  /// Other results take the place of those shown.
  void startOver() {
    searched = true;
    offset = 0;
    arrivals = const [];
  }
}

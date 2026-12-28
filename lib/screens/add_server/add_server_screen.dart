import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:matterleast/app/platform.dart';
import 'package:matterleast/app/providers.dart';
import 'package:matterleast/domain/server_entry.dart';
import 'package:matterleast/domain/server_url.dart';
import 'package:matterleast/screens/add_server/add_server_controller.dart';
import 'package:matterleast/screens/login/login_screen.dart';
import 'package:matterleast/screens/settings/settings_file_tiles.dart';
import 'package:matterleast/ui/confirm_dialog.dart';
import 'package:matterleast/ui/initials_badge.dart';
import 'package:matterleast/ui/narrow_page.dart';
import 'package:matterleast/ui/progress_slot.dart';
import 'package:matterleast/ui/slide_route.dart';
import 'package:matterleast/ui/tokens.dart';
import 'package:matterleast/ui/trust_authority.dart';

/// Asks for a server address, checks it and goes on to its login. As the
/// first screen it also lists signed-out servers for a quick sign-in.
class AddServerScreen extends ConsumerStatefulWidget {
  const AddServerScreen({
    this.initialUrl,
    this.initialName,
    this.isRoot = false,
    super.key,
  });

  /// Pre-fills the form and connects at once.
  final String? initialUrl;
  final String? initialName;
  final bool isRoot;

  @override
  ConsumerState<AddServerScreen> createState() => _AddServerScreenState();
}

class _AddServerScreenState extends ConsumerState<AddServerScreen> {
  late final _url = TextEditingController(text: widget.initialUrl);
  late final _name = TextEditingController(text: widget.initialName);

  @override
  void initState() {
    super.initState();
    if (widget.initialUrl != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _connect());
    }
  }

  @override
  void dispose() {
    _url.dispose();
    _name.dispose();
    super.dispose();
  }

  Future<void> _trust() async {
    final url = normalizeServerUrl(_url.text);
    if (url == null) return;
    if (await trustAuthority(context, url) && mounted) await _connect();
  }

  Future<void> _connect() async {
    // Only a field: the page itself keeps the keys.
    final focused = FocusManager.instance.primaryFocus;
    if (focused is! FocusScopeNode) focused?.unfocus();
    final navigator = Navigator.of(context);
    final target = await ref
        .read(addServerControllerProvider.notifier)
        .connect(url: _url.text, name: _name.text);
    if (target == null || !mounted) return;
    if (target.replaces case final old? when target.confirmReplace) {
      if (!await _confirmReplace(old, target) || !mounted) return;
    }
    await navigator.push(
      SlideRoute<void>.page(builder: (_) => LoginScreen(target: target)),
    );
  }

  Future<bool> _confirmReplace(ServerEntry old, LoginTarget target) async {
    return confirm(
      context,
      title: 'Replace “${old.displayName}”?',
      body:
          '${target.server.url.authority} says it is the same server as '
          '${Uri.parse(old.url).authority}, but that address does not lead '
          'here. Only continue if the server really moved. Signing in '
          'removes “${old.displayName}” from the app.',
      action: 'Replace',
    );
  }

  void _signInAgain(ServerEntry server) {
    _url.text = server.url;
    _name.text = server.displayName;
    _connect();
  }

  @override
  Widget build(BuildContext context) {
    final state = ref.watch(addServerControllerProvider);
    final signedOut = widget.isRoot
        ? [
            for (final s in ref.watch(serversProvider).value ?? <ServerEntry>[])
              if (!s.signedIn) s,
          ]
        : <ServerEntry>[];
    final text = Theme.of(context).textTheme;
    return Scaffold(
      appBar: AppBar(
        title: Text(widget.isRoot ? 'Matterleast' : 'Add a server'),
        bottom: ProgressSlot(active: state.checking),
      ),
      body: NarrowPage(
        children: [
          Text('Connect to your server', style: text.headlineSmall),
          const SizedBox(height: Spacing.sm),
          Text(
            'Enter the address you open Mattermost at in a browser.',
            style: text.bodyMedium?.copyWith(color: context.tokens.muted),
          ),
          const SizedBox(height: Spacing.xl),
          TextField(
            controller: _url,
            autofocus: isDesktop,
            enabled: !state.checking,
            keyboardType: TextInputType.url,
            autocorrect: false,
            enableSuggestions: false,
            textInputAction: TextInputAction.next,
            autofillHints: const [AutofillHints.url],
            decoration: InputDecoration(
              labelText: 'Server address',
              hintText: 'chat.example.com',
              border: const OutlineInputBorder(),
              errorText: state.urlError,
              errorMaxLines: 4,
            ),
          ),
          if (state.untrustedCertificate && !state.checking)
            Align(
              alignment: AlignmentDirectional.centerStart,
              child: TextButton.icon(
                onPressed: _trust,
                icon: const Icon(Icons.verified_user_outlined),
                label: const Text('Trust a certificate authority…'),
              ),
            ),
          const SizedBox(height: Spacing.lg),
          TextField(
            controller: _name,
            enabled: !state.checking,
            textCapitalization: TextCapitalization.words,
            textInputAction: TextInputAction.go,
            onSubmitted: (_) => _connect(),
            decoration: InputDecoration(
              labelText: 'Display name (optional)',
              helperText: "Leave empty to use the server's own name",
              helperMaxLines: 3,
              border: const OutlineInputBorder(),
              errorText: state.nameError,
              errorMaxLines: 3,
            ),
          ),
          const SizedBox(height: Spacing.xl),
          FilledButton(
            onPressed: state.checking ? null : _connect,
            style: FilledButton.styleFrom(minimumSize: const Size(0, 48)),
            child: Text(state.checking ? 'Checking server…' : 'Connect'),
          ),
          if (widget.isRoot) ...[
            const SizedBox(height: Spacing.sm),
            TextButton.icon(
              onPressed: state.checking
                  ? null
                  : () => importSettings(context, ref),
              icon: const Icon(Icons.download),
              label: const Text('Import settings'),
            ),
          ],
          if (signedOut.isNotEmpty) ...[
            const SizedBox(height: Spacing.xxl),
            Text('SIGNED OUT', style: context.tokens.smallCaps),
            const SizedBox(height: Spacing.sm),
            for (final server in signedOut)
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: InitialsBadge(name: server.displayName, faded: true),
                title: Text(server.displayName),
                subtitle: Text(server.address),
                trailing: const Text('Sign in'),
                enabled: !state.checking,
                onTap: () => _signInAgain(server),
              ),
          ],
        ],
      ),
    );
  }
}

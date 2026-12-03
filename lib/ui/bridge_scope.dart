import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/extension/bridge_protocol.dart';
import '../core/extension/bridge_server.dart';
import '../core/totp/totp.dart';
import '../core/vault/entry.dart';
import '../platform/window.dart';
import 'providers.dart';
import 'session.dart';
import 'theme.dart';
import 'vault_entries.dart';

/// Browser extension bridge: whether this build answers the extension at
/// all. Windows only. Mobile browsers cannot load extensions, and on macOS
/// the app sandbox blocks the bridge three separate ways — no
/// `network.server` entitlement, a container-relative handshake path the
/// browser-spawned host cannot reach, and no way to write the browser's
/// NativeMessagingHosts manifest. Keeping the sandbox and gating here is the
/// decision; see EXTENSION-SECURITY.md section 9. Tests override it.
final bridgeEnabledProvider = Provider<bool>((ref) => Platform.isWindows);

/// Browser extension bridge: where the handshake file goes. A provider so
/// tests can point it at a temp folder instead of the real app data folder.
final bridgeFileProvider = Provider<File>((ref) => bridgeFile());

/// Browser extension bridge: one request waiting for the user's answer.
/// [domain] is shown exactly as it arrived, punycode and all, so a
/// homograph cannot hide in the prompt (EXTENSION-SECURITY.md section 3).
class BridgePrompt {
  const BridgePrompt({
    required this.op,
    required this.domain,
    required this.entryName,
  });

  final String op;
  final String domain;
  final String entryName;

  /// True when the request is about the two-factor code rather than the
  /// login, whether it is sent to the browser or copied here.
  bool get isCode => op == opTotp || op == opCopyCode;

  /// True when the app does the clipboard copy itself and sends nothing.
  bool get isCopy => op == opCopyPassword || op == opCopyCode;
}

/// Browser extension bridge: the approval gate. Holds the one request
/// awaiting an answer; [BridgeScope] shows it and calls [answer]. There is
/// no "remember this choice" and no allowlist, on purpose: a silent path
/// would turn a compromised extension back into a vault dump.
final bridgeApprovalProvider =
    NotifierProvider<BridgeApproval, BridgePrompt?>(BridgeApproval.new);

class BridgeApproval extends Notifier<BridgePrompt?> {
  Completer<bool>? _waiting;

  @override
  BridgePrompt? build() => null;

  /// Raises the prompt and waits. A second request while one is on screen
  /// is declined rather than queued.
  Future<bool> ask(BridgePrompt prompt) {
    if (_waiting != null) return Future.value(false);
    final completer = Completer<bool>();
    _waiting = completer;
    state = prompt;
    return completer.future;
  }

  /// The user's answer, or false when the prompt was closed by locking.
  void answer(bool approved) {
    final waiting = _waiting;
    _waiting = null;
    state = null;
    if (waiting != null && !waiting.isCompleted) waiting.complete(approved);
  }
}

/// Browser extension bridge: answers one validated request — match an
/// entry by name, ask the user, and release at most that one entry's login
/// or its current code. A declined request and an unmatched one give the
/// same answer, so the extension cannot map the vault by asking.
Future<BridgeResponse> answerBridgeRequest(
  WidgetRef ref,
  BridgeRequest request,
) async {
  if (ref.read(sessionProvider).value?.phase != Phase.unlocked) {
    return const BridgeResponse.failed(BridgeError.locked);
  }
  Entry? match;
  for (final entry in ref.read(vaultEntriesProvider)) {
    if (bridgeNameMatches(entry.name, request.domain)) {
      match = entry;
      break;
    }
  }
  if (match == null) return const BridgeResponse.failed(BridgeError.noMatch);
  final wantsCode = request.op == opTotp || request.op == opCopyCode;
  if (wantsCode && match.totp == null) {
    return const BridgeResponse.failed(BridgeError.noMatch);
  }

  final approved = await ref.read(bridgeApprovalProvider.notifier).ask(
        BridgePrompt(
          op: request.op,
          domain: request.domain,
          entryName: match.name,
        ),
      );
  if (!approved) return const BridgeResponse.failed(BridgeError.noMatch);
  // The vault can lock while the prompt is on screen (idle auto-lock, or
  // the user locking it), so the phase is checked again before releasing.
  if (ref.read(sessionProvider).value?.phase != Phase.unlocked) {
    return const BridgeResponse.failed(BridgeError.locked);
  }

  final String? liveCode = wantsCode
      ? await totpCode(match.totp!, ref.read(clockProvider)())
      : null;

  // Clipboard copy from the extension: the app copies, so the value goes
  // through ClipboardGuard and clears on the Options timer exactly like an
  // in-app copy. The reply carries nothing but "done".
  if (request.op == opCopyPassword || request.op == opCopyCode) {
    await ref.read(clipboardGuardProvider).copyPassword(
          liveCode ?? match.password,
          ref.read(sessionProvider).requireValue.settings
              .clipboardClearSeconds,
        );
    return const BridgeResponse.copied();
  }

  if (request.op == opTotp) {
    // Only the digits of the current window, never the secret itself.
    return BridgeResponse.code(
      code: liveCode!,
      secondsLeft: totpSecondsLeft(match.totp!, ref.read(clockProvider)()),
    );
  }
  return BridgeResponse.login(
    username: match.username,
    password: match.password,
  );
}

/// Browser extension bridge: runs the loopback listener for as long as the
/// vault is unlocked — this widget sits inside the unlocked part of the
/// tree, so it starts on unlock and stops on lock without watching for it —
/// and shows the approval prompt over the app.
class BridgeScope extends ConsumerStatefulWidget {
  const BridgeScope({super.key, required this.child});

  final Widget child;

  @override
  ConsumerState<BridgeScope> createState() => _BridgeScopeState();
}

class _BridgeScopeState extends ConsumerState<BridgeScope> {
  BridgeServer? _server;

  @override
  void initState() {
    super.initState();
    if (ref.read(bridgeEnabledProvider)) _start();
  }

  Future<void> _start() async {
    final server = BridgeServer(
      (request) => answerBridgeRequest(ref, request),
      handshakeFile: ref.read(bridgeFileProvider),
      clock: ref.read(clockProvider),
    );
    _server = server;
    try {
      await server.start();
    } on Object {
      // No listener and no handshake file means the host answers
      // "unavailable"; the app itself carries on working.
      _server = null;
    }
  }

  @override
  void dispose() {
    // Lock: the listener and the handshake file go away, and anything
    // waiting on the prompt is declined.
    _server?.stop();
    _server = null;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(bridgeApprovalProvider, (_, prompt) {
      if (prompt != null) _show(prompt);
    });
    return widget.child;
  }

  Future<void> _show(BridgePrompt prompt) async {
    // The browser has focus when the extension asks, so the window has to
    // come forward or the prompt would wait behind it unseen. Not awaited:
    // the prompt must appear even if the window manager never answers.
    unawaited(raiseDesktopWindow());
    final approved = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (context) => _BridgeApprovalDialog(prompt: prompt),
    );
    // A null answer means the dialog was popped without a choice, which is
    // what locking does, and counts as "no".
    ref.read(bridgeApprovalProvider.notifier).answer(approved ?? false);
  }
}

/// Browser extension bridge: the approval prompt. Names the asking domain
/// in full and the entry it would release, so a look-alike domain is
/// visible at the moment of approval.
class _BridgeApprovalDialog extends StatelessWidget {
  const _BridgeApprovalDialog({required this.prompt});

  final BridgePrompt prompt;

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    final title = prompt.isCopy
        ? (prompt.isCode ? 'Copy a code?' : 'Copy this password?')
        : (prompt.isCode ? 'Send a code?' : 'Fill this login?');
    final String what;
    if (prompt.isCopy) {
      what = prompt.isCode
          ? 'Vaultify would copy the current two-factor code from '
                '"${prompt.entryName}" to your clipboard.'
          : 'Vaultify would copy the password saved as '
                '"${prompt.entryName}" to your clipboard.';
    } else {
      what = prompt.isCode
          ? 'Vaultify would send the current two-factor code from '
                '"${prompt.entryName}".'
          : 'Vaultify would send the username and password saved as '
                '"${prompt.entryName}".';
    }
    final confirm = prompt.isCopy
        ? (prompt.isCode ? 'Copy code' : 'Copy')
        : (prompt.isCode ? 'Send code' : 'Fill');
    return AlertDialog(
      title: Text(title),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('Your browser is asking for:', style: text.bodyMedium),
          const SizedBox(height: Space.x1),
          Text(prompt.domain, style: text.titleMedium),
          const SizedBox(height: Space.x2),
          Text(what, style: text.bodyMedium),
          const SizedBox(height: Space.x2),
          Text(
            prompt.isCopy
                ? 'Check the site name matches. The browser is sent '
                      'nothing; it is copied here, and clears on the usual '
                      'timer.'
                : 'Check the site name matches. Nothing else is sent.',
            style: text.bodySmall,
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(false),
          child: const Text('Not now'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(true),
          child: Text(confirm),
        ),
      ],
    );
  }
}

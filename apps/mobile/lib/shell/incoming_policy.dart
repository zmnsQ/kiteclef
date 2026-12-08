import '../core/protocol/wire.dart';

const screenScopes = ['view', 'audio', 'input'];
const fileScopes = ['file.read', 'file.write'];
const clipboardScopes = ['clipboard.read', 'clipboard.write'];
const _mobileHostScopes = {'view', ...fileScopes, ...clipboardScopes};

List<String> ordinaryViewerScopes(Object? platform) =>
    const {'macos', 'windows', 'linux'}.contains(platform)
    ? screenScopes
    : const ['view'];

enum IncomingMode { auto, disabled }

enum IncomingDecision { allow, ask, reject }

typedef IncomingAccess = ({
  IncomingDecision decision,
  List<String> scopes,
  bool captureScreen,
});

IncomingAccess incomingAccess({
  required IncomingMode mode,
  required bool sameAccount,
  required bool hasGrant,
  required List<String> requested,
  required List<String>? aclScopes,
}) {
  const denied = (
    decision: IncomingDecision.reject,
    scopes: <String>[],
    captureScreen: false,
  );
  if (mode == IncomingMode.disabled || (!sameAccount && !hasGrant)) {
    return denied;
  }

  final supported = requested
      .where(
        (s) =>
            _mobileHostScopes.contains(s) &&
            (aclScopes == null || aclScopes.contains(s)),
      )
      .toList();
  if (!supported.contains('view')) return denied;

  if (!sameAccount || hasGrant) {
    // An assistance code always requires host consent. It never opts into the
    // same-account tool-only compatibility path.
    return (
      decision: IncomingDecision.ask,
      scopes: supported,
      captureScreen: true,
    );
  }

  // Existing mobile senders include 'view' in file/clipboard-only invitations
  // for the v1 RTC handshake. An exact tool request must not capture the screen.
  const toolSets = [fileScopes, clipboardScopes];
  final dataOnly = toolSets.any(
    (tool) =>
        requested.length > 1 &&
        requested.every((scope) => scope == 'view' || tool.contains(scope)),
  );
  if (dataOnly && supported.length == 1) return denied;
  return (
    decision: IncomingDecision.allow,
    scopes: supported,
    captureScreen: !dataOnly,
  );
}

IncomingMode savedIncomingMode(Json? saved) {
  if (saved == null) return IncomingMode.auto;
  return switch (saved['mode']) {
    'auto' || 'ask' => IncomingMode.auto,
    _ => IncomingMode.disabled,
  };
}

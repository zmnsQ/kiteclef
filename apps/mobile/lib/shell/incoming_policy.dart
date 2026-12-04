import '../core/protocol/wire.dart';

const screenScopes = ['view', 'audio', 'input'];
const fileScopes = ['file.read', 'file.write'];
const clipboardScopes = ['clipboard.read', 'clipboard.write'];
const _mobileHostScopes = {'view', ...fileScopes, ...clipboardScopes};

List<String> ordinaryViewerScopes(Object? platform) =>
    const {'macos', 'windows', 'linux'}.contains(platform)
    ? screenScopes
    : const ['view'];

enum IncomingMode { auto, ask, disabled }

enum IncomingDecision { allow, ask, reject }

typedef IncomingAccess = ({IncomingDecision decision, List<String> scopes});

IncomingAccess incomingAccess({
  required IncomingMode mode,
  required bool sameAccount,
  required bool hasGrant,
  required List<String> requested,
  required List<String>? aclScopes,
}) {
  const denied = (decision: IncomingDecision.reject, scopes: <String>[]);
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
  // Older screen viewers requested files and clipboard together with input and audio.
  final legacyScreen =
      requested.length == 7 &&
      requested.toSet().containsAll([
        ...screenScopes,
        ...fileScopes,
        ...clipboardScopes,
      ]);
  if (sameAccount &&
      !hasGrant &&
      mode == IncomingMode.auto &&
      (legacyScreen || requested.every(screenScopes.contains))) {
    return (decision: IncomingDecision.allow, scopes: const ['view']);
  }
  return (decision: IncomingDecision.ask, scopes: supported);
}

IncomingMode savedIncomingMode(Json? saved) {
  if (saved == null) return IncomingMode.auto;
  return IncomingMode.values
          .where((mode) => mode.name == saved['mode'])
          .firstOrNull ??
      IncomingMode.disabled;
}

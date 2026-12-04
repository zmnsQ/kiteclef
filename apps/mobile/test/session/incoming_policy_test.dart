import 'package:flutter_test/flutter_test.dart';
import 'package:remote_mobile/shell/incoming_policy.dart';

void main() {
  test(
    'viewer requests desktop controls only for a known desktop platform',
    () {
      for (final platform in ['ios', 'android', 'unrecognized', null]) {
        expect(ordinaryViewerScopes(platform), ['view']);
      }
      for (final platform in ['macos', 'windows', 'linux']) {
        expect(ordinaryViewerScopes(platform), ['view', 'audio', 'input']);
      }
    },
  );
  IncomingAccess decide({
    IncomingMode mode = IncomingMode.auto,
    bool same = true,
    bool grant = false,
    List<String> scopes = screenScopes,
    List<String>? acl,
  }) => incomingAccess(
    mode: mode,
    sameAccount: same,
    hasGrant: grant,
    requested: scopes,
    aclScopes: acl,
  );

  test('ordinary and legacy screen invites allow only mobile viewing', () {
    for (final requested in [
      screenScopes,
      [...clipboardScopes, ...screenScopes, ...fileScopes],
    ]) {
      final a = decide(scopes: requested);
      expect(a.decision, IncomingDecision.allow);
      expect(a.scopes, ['view']);
    }
    expect(decide(acl: ['audio']).decision, IncomingDecision.reject);
  });
  test(
    'assistance grants always ask and ACL visibility alone cannot authorize a visitor',
    () {
      for (final same in [true, false]) {
        final a = decide(
          same: same,
          grant: true,
          scopes: ['view', 'input', ...fileScopes, 'terminal'],
          acl: ['view', 'file.read'],
        );
        expect(a.decision, IncomingDecision.ask);
        expect(a.scopes, ['view', 'file.read']);
      }
      expect(
        decide(same: false, acl: ['view']).decision,
        IncomingDecision.reject,
      );
    },
  );
  test(
    'disabled, ask-every-time and explicitly requested clipboard/file access',
    () {
      expect(decide(mode: IncomingMode.ask).decision, IncomingDecision.ask);
      for (final grant in [false, true]) {
        expect(
          decide(mode: IncomingMode.disabled, grant: grant).decision,
          IncomingDecision.reject,
        );
      }
      for (final extra in [fileScopes, clipboardScopes]) {
        final a = decide(scopes: ['view', ...extra]);
        expect(a.decision, IncomingDecision.ask);
        expect(a.scopes, ['view', ...extra]);
      }
      expect(savedIncomingMode(null), IncomingMode.auto);
      expect(savedIncomingMode({'mode': 'ask'}), IncomingMode.ask);
      expect(savedIncomingMode({'mode': 'disabled'}), IncomingMode.disabled);
      expect(savedIncomingMode({'mode': 'unknown'}), IncomingMode.disabled);
    },
  );
}

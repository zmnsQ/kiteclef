import 'package:flutter_test/flutter_test.dart';
import 'package:remote_mobile/shell/incoming_policy.dart';

void main() {
  IncomingAccess access(
    List<String> scopes, {
    bool sameAccount = true,
    bool grant = false,
    IncomingMode mode = IncomingMode.auto,
    List<String>? acl,
  }) => incomingAccess(
    mode: mode,
    sameAccount: sameAccount,
    hasGrant: grant,
    requested: scopes,
    aclScopes: acl,
  );

  test('saved same-account Ask becomes automatic; disabled is preserved', () {
    expect(savedIncomingMode(null), IncomingMode.auto);
    expect(savedIncomingMode({'mode': 'ask'}), IncomingMode.auto);
    expect(savedIncomingMode({'mode': 'disabled'}), IncomingMode.disabled);
    expect(savedIncomingMode({'mode': 'unexpected'}), IncomingMode.disabled);
    expect(savedIncomingMode({}), IncomingMode.disabled);
  });

  test('screen shares still require system capture and remain view-only', () {
    final ordinary = access(screenScopes);
    expect(ordinary.decision, IncomingDecision.allow);
    expect(ordinary.scopes, ['view']);
    expect(ordinary.captureScreen, isTrue);
    final legacy = access([...screenScopes, ...fileScopes, ...clipboardScopes]);
    expect(legacy.decision, IncomingDecision.allow);
    expect(legacy.captureScreen, isTrue);
    expect(legacy.scopes, ['view', ...fileScopes, ...clipboardScopes]);
  });

  test(
    'file and clipboard tool-only invitations do not capture the screen',
    () {
      for (final tool in [fileScopes, clipboardScopes]) {
        final a = access(['view', ...tool]);
        expect(a.decision, IncomingDecision.allow);
        expect(a.scopes, ['view', ...tool]);
        expect(a.captureScreen, isFalse);
      }
      final restricted = access(
        ['view', ...fileScopes],
        acl: ['view', 'file.read'],
      );
      expect(restricted.scopes, ['view', 'file.read']);
      expect(restricted.captureScreen, isFalse);
      expect(
        access(['view', ...fileScopes], acl: ['view']).decision,
        IncomingDecision.reject,
      );
    },
  );

  test('disabled receiving/scope and cross-account still fail closed', () {
    expect(
      access(['view'], mode: IncomingMode.disabled).decision,
      IncomingDecision.reject,
    );
    expect(access(['view'], acl: []).decision, IncomingDecision.reject);
    expect(
      access(['view'], sameAccount: false).decision,
      IncomingDecision.reject,
    );
    for (final sameAccount in [false, true]) {
      final assist = access(
        ['view', ...fileScopes],
        sameAccount: sameAccount,
        grant: true,
      );
      expect(assist.decision, IncomingDecision.ask);
      expect(assist.captureScreen, isTrue);
    }
  });
}

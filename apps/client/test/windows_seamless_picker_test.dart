import 'package:flutter_test/flutter_test.dart';
import 'package:remote_desktop/ui/windows_seamless_picker.dart';

void main() {
  const notepad = {
    'window_id': 'authorized-notepad',
    'title': '无标题',
    'app_name': '记事本',
  };
  const calculator = {
    'window_id': 'authorized-calculator',
    'title': '标准',
    'app_name': '计算器',
  };

  test('a rendered index is scoped to exactly one current revision', () {
    final rows = WindowsSeamlessRows();
    rows.replace({
      'enabled': true,
      'windows': [notepad, calculator, notepad],
    });
    final old = rows.revision;
    expect(rows.labels, ['记事本 · 无标题', '计算器 · 标准']);
    expect(rows.resolve(old, 0), 'authorized-notepad');
    expect(rows.resolve(old, 1), 'authorized-calculator');
    expect(rows.resolve(old, -1), isNull);
    expect(rows.resolve(old, 3), isNull);
    expect(rows.resolve(old, false), isNull);
    expect(rows.resolve(old.toDouble(), 0), isNull);
    rows.replace({
      'enabled': true,
      'windows': [notepad, calculator],
    });
    expect(rows.revision, old);
    rows.replace({
      'enabled': true,
      'windows': [calculator, notepad],
    });
    expect(rows.resolve(old, 0), isNull);
    expect(rows.resolve(rows.revision, 0), 'authorized-calculator');
  });

  test('revoked and already opened rows are not eligible for attach', () {
    final rows = WindowsSeamlessRows();
    rows.replace({
      'enabled': true,
      'windows': [notepad, calculator],
      'attached': [
        {'window_id': 'authorized-calculator', 'lease': 9},
      ],
    });
    expect(rows.labels, ['记事本 · 无标题']);
    final old = rows.revision;
    rows.replace({
      'enabled': false,
      'windows': [notepad, calculator],
    });
    expect(rows.labels, isEmpty);
    expect(rows.resolve(old, 0), isNull);
  });

  test(
    'the picker explains view-only or failed native clicks on attached windows',
    () {
      const attached = {
        'enabled': true,
        'attached': [notepad],
      };
      expect(
        windowsSeamlessInputHint({'enabled': true, 'direct_input': false}),
        isNull,
      );
      expect(
        windowsSeamlessInputHint({
          ...attached,
          'input_permission': false,
          'control': false,
        }),
        contains('系统'),
      );
      expect(
        windowsSeamlessInputHint({...attached, 'direct_input': false}),
        contains('窗口的操作权限'),
      );
      expect(
        windowsSeamlessInputHint({...attached, 'direct_input': true}),
        isNull,
      );
      final blocked = windowsSeamlessInputHint({
        ...attached,
        'direct_input': true,
        'reason': '/private/path',
      });
      expect(blocked, contains('未执行刚才'));
      expect(blocked, isNot(contains('/private/path')));
    },
  );
}

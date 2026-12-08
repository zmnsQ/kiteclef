import 'package:flutter/semantics.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_desktop/main.dart';

void main() {
  testWidgets('QA scope holds one semantics handle and releases it', (
    tester,
  ) async {
    final binding = SemanticsBinding.instance;
    final initialHandles = binding.debugOutstandingSemanticsHandles;
    const child = Text('QA control', textDirection: TextDirection.ltr);
    await tester.pumpWidget(const WindowsUiaTestScope(child: child));
    expect(binding.debugOutstandingSemanticsHandles, initialHandles + 1);
    expect(find.bySemanticsLabel('QA control'), findsOneWidget);
    await tester.pumpWidget(child);
    expect(binding.debugOutstandingSemanticsHandles, initialHandles);
  }, semanticsEnabled: false);
}

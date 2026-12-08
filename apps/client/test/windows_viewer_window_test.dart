import 'package:flutter_test/flutter_test.dart';
import 'package:remote_desktop/ui/windows_viewer_window.dart';

void main() {
  Map<String, dynamic> event(
    Map<String, dynamic> data, {
    String sid = 'current-sid',
    int lease = 1,
  }) => {'window_id': sid, 'lease': lease, 'event': data};

  List<List<Object>> wire(List<ViewerInput> actions) => [
    for (final (method, data) in actions) [method, data],
  ];

  test('one local pointer targets only the signed viewer binding', () {
    final click = {
      'kind': 'mouse_down',
      'nx': .25,
      'ny': .75,
      'button': 'left',
    };
    expect(
      windowsViewerInput(event(click, sid: 'old-sid'), 'current-sid'),
      isEmpty,
    );
    expect(windowsViewerInput(event(click, lease: 2), 'current-sid'), isEmpty);
    expect(wire(windowsViewerInput(event(click), 'current-sid')), [
      [
        'input.absolute',
        {'x': .25, 'y': .75},
      ],
      [
        'input.button',
        {'button': 'left', 'down': true},
      ],
    ]);
    expect(
      windowsViewerInput(event({...click, 'nx': 1.01}), 'current-sid'),
      isEmpty,
    );
    expect(
      windowsViewerInput(event({...click, 'ny': double.nan}), 'current-sid'),
      isEmpty,
    );
  });

  test('only recognized HID commands are translated, never paths, SIDs or tool RPCs', () {
    expect(
      windowsViewerInput(
        event({'kind': 'file.send', 'path': 'C:/secret.txt'}),
        'current-sid',
      ),
      isEmpty,
    );
    expect(
      windowsViewerInput(
        event({'kind': 'text', 'text': 'paste me'}),
        'current-sid',
      ),
      isEmpty,
    );
    expect(
      windowsViewerInput(
        event({'kind': 'key', 'hid': 255, 'down': true}),
        'current-sid',
      ),
      isEmpty,
    );
    expect(
      wire(
        windowsViewerInput(
          event({'kind': 'key', 'hid': 4, 'down': true, 'sid': 'forged'}),
          'current-sid',
        ),
      ),
      [
        [
          'input.key',
          {'usage': 4, 'down': true},
        ],
      ],
    );
    expect(
      wire(windowsViewerInput(event({'kind': 'release'}), 'current-sid')),
      [
        [
          'input.state',
          {'keys': <int>[], 'buttons': <String>[]},
        ],
      ],
    );
  });
}

// The one IPC channel: two named isolate ports in the same process, each end
// registering its name and sending maps to the other.
import 'package:flutter_test/flutter_test.dart';
import 'package:asuna/features/call/overlay/call_overlay_channel.dart';

void main() {
  test('messages travel both ways between the host and the view', () async {
    final host = IsolateOverlayChannel.openHost();
    final view = IsolateOverlayChannel.openView();
    addTearDown(host.close);
    addTearDown(view.close);

    final toView = view.messages.first;
    host.send({'type': 'state', 'seq': 1});
    expect(await toView, {'type': 'state', 'seq': 1});

    final toHost = host.messages.first;
    view.send({'type': 'command', 'command': 'toggleMute'});
    expect(await toHost, {'type': 'command', 'command': 'toggleMute'});
  });

  test('a closed end stops sending and receiving', () async {
    final host = IsolateOverlayChannel.openHost();
    final view = IsolateOverlayChannel.openView();
    host.close();

    // The view's mapping still exists, but the host port is gone: sending
    // must not throw, it just goes nowhere.
    view.send({'type': 'hello'});
    await Future<void>.delayed(const Duration(milliseconds: 10));
    view.close();
  });
}

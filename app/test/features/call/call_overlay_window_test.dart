// The window seam: on Linux neither implementation may touch a plugin
// channel, and the provider must hand out the no-op window.
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:asuna/features/call/overlay/call_overlay_window.dart';

void main() {
  test('the provider has no window on Linux', () {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final window = container.read(callOverlayWindowProvider);
    expect(window.isSupported, isFalse);
    expect(window, isA<UnavailableCallOverlayWindow>());
  });

  test('the unavailable window is a safe no-op', () async {
    const window = UnavailableCallOverlayWindow();
    expect(window.isSupported, isFalse);
    expect(await window.hasPermission(), isFalse);
    expect(await window.requestPermission(), isFalse);
    await window.show();
    await window.close();
    await window.bringAppToFront();
  });

  test('the Android window refuses to act off Android instead of throwing', () async {
    final window = AndroidCallOverlayWindow();
    // The tests run on Linux: every method must short-circuit before the
    // plugin channel, so no MissingPluginException can escape.
    expect(window.isSupported, isFalse);
    expect(await window.hasPermission(), isFalse);
    expect(await window.requestPermission(), isFalse);
    await window.show();
    await window.close();
    await window.bringAppToFront();
  });
}

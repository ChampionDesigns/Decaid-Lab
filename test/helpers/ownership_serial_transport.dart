import 'dart:async';

import 'fake_serial_transport.dart';

/// [FakeSerialTransport] that models the firmware's one-owner serial
/// conversation (bengle_hw_v1.yml `serial_verbs.keepalive`).
///
/// [stealConversation] hands the conversation to another wire: every app
/// subscription is dropped and the app's stream goes silent. The next complete
/// line from the app takes the conversation back, clears the subscriptions and
/// starts the app's stream with a newline. `<+N>` forces an immediate `[N]`.
class OwnershipSerialTransport extends FakeSerialTransport {
  bool appOwnsConversation = true;
  bool ignoreAppLines = false;
  final Set<String> subscriptions = {};
  Timer? _streaming;

  static const stateFrame = '[N]0200\n';
  static final shotSampleFrame = '[M]${List.filled(19, '00').join()}\n';
  static final bengleShotSampleFrame = '[S]${List.filled(28, '00').join()}\n';

  @override
  Future<void> writeCommand(String command) async {
    await super.writeCommand(command);
    if (ignoreAppLines) return;
    if (!appOwnsConversation) {
      appOwnsConversation = true;
      subscriptions.clear();
      injectSerial('\n');
    }
    final change = RegExp(r'^<([+-])([A-Z])>$').firstMatch(command);
    if (change == null) return;
    final letter = change.group(2)!;
    if (change.group(1) == '+') {
      subscriptions.add(letter);
      if (letter == 'N') injectSerial(stateFrame);
    } else {
      subscriptions.remove(letter);
    }
  }

  void stealConversation() {
    appOwnsConversation = false;
    subscriptions.clear();
  }

  void startStreaming(Duration period) {
    _streaming?.cancel();
    _streaming = Timer.periodic(period, (_) {
      if (!appOwnsConversation) return;
      if (subscriptions.contains('M')) injectSerial(shotSampleFrame);
      if (subscriptions.contains('S')) injectSerial(bengleShotSampleFrame);
    });
  }

  void stopStreaming() {
    _streaming?.cancel();
    _streaming = null;
  }

  @override
  Future<void> dispose() async {
    stopStreaming();
    await super.dispose();
  }
}

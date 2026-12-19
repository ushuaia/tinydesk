import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tinydesk/platform/web_data.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('clearSessionCookie removes only that port cookie', () async {
    const channel = MethodChannel('opencode/webdata');
    final calls = <MethodCall>[];
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return true;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    await const WebData().clearSessionCookie(49375);

    expect(calls, hasLength(1));
    expect(calls.single.method, 'clearSessionCookie');
    expect(calls.single.arguments, {'name': 'opencode_session_49375'});
  });
}

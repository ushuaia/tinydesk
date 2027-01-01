import 'package:flutter_test/flutter_test.dart';
import 'package:tinydesk/core/app_language.dart';
import 'package:tinydesk/features/workspace/workspace_screen.dart';
import 'package:tinydesk/opencode/opencode_errors.dart';

import '../support/fake_tunnel_session.dart';

class _PairFailingSession extends FakeTunnelSession {
  _PairFailingSession(this.error);

  final Object error;

  @override
  Future<String> createPairLink(String localBaseUrl) async {
    throw error;
  }
}

void main() {
  test('surfaces the opencode reason when pairing fails', () async {
    final result = await requestPairLink(
      _PairFailingSession(const OpencodeNotInstalled('本机未安装 opencode，请先安装后重试')),
      'http://127.0.0.1:49377',
    );

    expect(result.link, isNull);
    expect(result.error, '本机未安装 opencode，请先安装后重试');
  });

  test('falls back to connection not ready without a session', () async {
    final result = await requestPairLink(null, 'http://127.0.0.1:49377');

    expect(result.link, isNull);
    expect(result.error, AppL10n.t.connectionNotReady);
  });

  test('falls back to connection not ready for unexpected errors', () async {
    final result = await requestPairLink(
      _PairFailingSession(StateError('boom')),
      'http://127.0.0.1:49377',
    );

    expect(result.link, isNull);
    expect(result.error, AppL10n.t.connectionNotReady);
  });

  test('returns the link when pairing succeeds', () async {
    final result = await requestPairLink(
      FakeTunnelSession(),
      'http://127.0.0.1:49377',
    );

    expect(result.error, isNull);
    expect(result.link, 'http://127.0.0.1:49374/auth/connect/test');
  });
}

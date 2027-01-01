import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tinydesk/agent/agent_backend.dart';
import 'package:tinydesk/agent/agent_cookie_tracker.dart';
import 'package:tinydesk/data/workspace_session.dart';
import 'package:tinydesk/data/workspace_state_store.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    AgentCookieTracker.clearForTests();
  });

  group('dsh restore rules', () {
    test('accepts tokenless pages of the host origin', () {
      expect(
        isRestorableDshUrl('http://127.0.0.1:50375/session/abc', 50375),
        isTrue,
      );
      expect(isRestorableDshUrl('http://127.0.0.1:50375/', 50375), isTrue);
    });

    test('rejects token URLs and other origins', () {
      expect(
        isRestorableDshUrl('http://127.0.0.1:50375/?token=secret', 50375),
        isFalse,
      );
      expect(isRestorableDshUrl('http://127.0.0.1:49375/', 50375), isFalse);
      expect(isRestorableDshUrl(null, 50375), isFalse);
    });
  });

  group('dsh cookies', () {
    test('filters out opencode session cookies', () {
      final cookies = dshCookiesFrom({
        'opencode_session_49375': 'oc',
        'dsh_auth': 'dsh-value',
      });
      expect(cookies, {'dsh_auth': 'dsh-value'});
    });

    test('detects added and changed cookies', () {
      final changed = changedDshCookies(
        {'dsh_auth': 'old', 'other': 'same'},
        {'dsh_auth': 'new', 'other': 'same', 'dsh_extra': 'x'},
      );
      expect(changed, {'dsh_auth': 'new', 'dsh_extra': 'x'});
    });
  });

  group('WorkspaceStateStore backend isolation', () {
    test('keeps the legacy opencode key and a separate dsh key', () async {
      final store = WorkspaceStateStore();
      await store.saveUrl('h1', 'http://127.0.0.1:49375/session/a');
      await store.saveUrl(
        'h1',
        'http://127.0.0.1:50375/session/b',
        backend: AgentBackendId.dsh,
      );
      expect(await store.loadUrl('h1'), 'http://127.0.0.1:49375/session/a');
      expect(
        await store.loadUrl('h1', backend: AgentBackendId.dsh),
        'http://127.0.0.1:50375/session/b',
      );
      final prefs = await SharedPreferences.getInstance();
      expect(
        prefs.getString('workspace.url.v1.h1'),
        'http://127.0.0.1:49375/session/a',
      );
    });

    test('persists dsh cookie names', () async {
      final store = WorkspaceStateStore();
      expect(await store.loadDshCookieNames('h1'), isEmpty);
      await store.saveDshCookieNames('h1', ['dsh_auth', 'dsh_csrf']);
      expect(await store.loadDshCookieNames('h1'), ['dsh_auth', 'dsh_csrf']);
    });
  });

  group('AgentCookieTracker', () {
    test('matches only while every remembered cookie keeps its value', () {
      AgentCookieTracker.remember('h1', {'dsh_auth': 'a'});
      expect(
        AgentCookieTracker.matches('h1', {'dsh_auth': 'a', 'other': 'b'}),
        isTrue,
      );
      expect(
        AgentCookieTracker.matches('h1', {'dsh_auth': 'overwritten'}),
        isFalse,
      );
      AgentCookieTracker.forget('h1');
      expect(AgentCookieTracker.matches('h1', {'dsh_auth': 'a'}), isFalse);
    });
  });
}

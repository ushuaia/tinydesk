import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:tinydesk/opencode/opencode_client.dart';

void main() {
  late HttpServer server;
  late OpencodeClient client;

  setUp(() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    client = OpencodeClient();
  });

  tearDown(() => server.close(force: true));

  test('probe treats 200 as online', () async {
    server.listen((req) {
      req.response.statusCode = 200;
      req.response.write('{"version":"2.2.5"}');
      req.response.close();
    });
    final status = await client.probe('http://127.0.0.1:${server.port}');
    expect(status, ServerStatus.online);
  });

  test('probe treats 401 as online', () async {
    server.listen((req) {
      req.response.statusCode = 401;
      req.response.close();
    });
    final status = await client.probe('http://127.0.0.1:${server.port}');
    expect(status, ServerStatus.online);
  });

  test('probe treats connection refused as offline', () async {
    final port = server.port;
    await server.close(force: true);
    final status = await client.probe('http://127.0.0.1:$port');
    expect(status, ServerStatus.offline);
  });


  test('listProjects authenticates with the opencode 2.7 token', () async {
    server.listen((req) {
      final expected =
          'Basic ${base64Encode(utf8.encode('opencode:tok_123'))}';
      if (req.headers.value(HttpHeaders.authorizationHeader) != expected) {
        req.response.statusCode = 401;
        req.response.close();
        return;
      }
      req.response.statusCode = 200;
      req.response.headers.contentType = ContentType.json;
      req.response.write(
        '[{"name":"proj","canonical":"/work/proj"}]',
      );
      req.response.close();
    });
    final projects = await client.listProjects(
      'http://127.0.0.1:${server.port}',
      authToken: 'tok_123',
    );
    expect(projects, hasLength(1));
    expect(projects.single.directory, '/work/proj');
  });
}

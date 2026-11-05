// Real TCP integration with GoTrue-shaped endpoints, not MockClient.
import 'dart:convert';
import 'dart:io';
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:sonus_auris_console/src/config/console_config.dart';
import 'package:sonus_auris_console/src/services/auth_client.dart';

const verifier = 'dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk';

String session({String aal = 'aal1'}) {
  String b64(Map<String, Object?> obj) =>
      base64Url.encode(utf8.encode(jsonEncode(obj))).replaceAll('=', '');
  final jwt = [
    b64({'alg': 'HS256'}),
    b64({
      'sub': 'socket-user',
      'email': 'socket@example.test',
      'aal': aal,
      'exp':
          DateTime.now().toUtc().add(const Duration(hours: 1))
              .millisecondsSinceEpoch ~/
          1000,
      'amr': [
        {'method': 'otp'},
        if (aal == 'aal2') {'method': 'totp'},
      ],
    }),
    'signature',
  ].join('.');
  return jsonEncode({
    'access_token': jwt,
    'refresh_token': 'socket-refresh',
    'expires_in': 3600,
    'user': {'id': 'socket-user', 'email': 'socket@example.test'},
  });
}

void main() {
  late HttpServer server;
  late ConsoleConfig config;
  late List<Map<String, Object?>> seen;
  late int Function(HttpRequest) status;

  setUp(() async {
    seen = [];
    status = (_) => 200;
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    config = ConsoleConfig(
      supabaseUrl: 'http://127.0.0.1:' + server.port.toString(),
      supabaseAnonKey: 'sb_publishable_socket_test',
      authRedirectUrl: 'http://127.0.0.1/auth/callback',
    );
    server.listen((request) async {
      final body = await utf8.decoder.bind(request).join();
      seen.add({
        'method': request.method,
        'path': request.uri.path,
        'query': request.uri.queryParameters,
        'apikey': request.headers.value('apikey'),
        'authorization': request.headers.value('authorization'),
        'accept': request.headers.value('accept'),
        'body': body.isEmpty ? null : jsonDecode(body),
      });
      request.response.headers.contentType = ContentType.json;
      request.response.statusCode = status(request);
      request.response.write(
        request.uri.path.endsWith('/verify')
            ? session()
            : request.uri.path.endsWith('/token')
            ? session(aal: 'aal2')
            : '{}',
      );
      await request.response.close();
    });
  });
  tearDown(() async => server.close(force: true));

  test('real OTP -> verify -> refresh preserves headers and session lifecycle', () async {
    final client = AuthClient(config: config);
    addTearDown(client.close);
    await client.sendEmailOtp('socket@example.test', codeVerifier: verifier);
    final result = await client.verifyEmailOtp(
      email: 'socket@example.test',
      code: '123456',
    );
    expect(result.userId, 'socket-user');
    expect(result.refreshToken, 'socket-refresh');
    final renewed = await client.refreshSession(result.refreshToken);
    expect(renewed.aal, 'aal2');
    expect(seen.map((entry) => entry['path']).toList(), [
      '/auth/v1/otp',
      '/auth/v1/verify',
      '/auth/v1/token',
    ]);
    expect(seen.every((entry) => entry['method'] == 'POST'), isTrue);
    expect(
      seen.every((entry) => entry['apikey'] == 'sb_publishable_socket_test'),
      isTrue,
    );
    expect(seen.every((entry) => entry['accept'] == 'application/json'), isTrue);
    expect(seen.every((entry) => entry['authorization'] == null), isTrue);
    expect((seen[0]['body'] as Map)['create_user'], true);
    expect((seen[0]['body'] as Map)['code_challenge_method'], 's256');
    expect((seen[1]['body'] as Map)['token'], '123456');
    expect((seen[2]['query'] as Map)['grant_type'], 'refresh_token');
    expect((seen[2]['body'] as Map)['refresh_token'], 'socket-refresh');
  });

  test('provider refuses OTP over HTTP and no session is adopted', () async {
    status = (request) => request.uri.path.endsWith('/verify') ? 403 : 200;
    final client = AuthClient(config: config);
    addTearDown(client.close);
    await expectLater(
      client.verifyEmailOtp(email: 'socket@example.test', code: '123456'),
      throwsA(isA<StateError>()),
    );
    expect(seen, hasLength(1));
    expect(seen.single['authorization'], isNull);
  });

  test('invalid OTP never traverses the TCP connection', () async {
    final client = AuthClient(config: config);
    addTearDown(client.close);
    await expectLater(
      client.verifyEmailOtp(email: 'socket@example.test', code: '12x456'),
      throwsA(isA<FormatException>()),
    );
    expect(seen, isEmpty);
  });
}

import 'package:audio_dashcam/src/models/app_config.dart';
import 'package:audio_dashcam/src/services/backend_version_contract.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

const _compatibleHeaders = <String, String>{
  BackendVersionContract.serverServiceHeader:
      BackendVersionContract.expectedService,
  BackendVersionContract.serverSemverHeader: '0.1.0',
  BackendVersionContract.serverCalverHeader: '2026.08.14',
  BackendVersionContract.serverGitShaHeader: '0123456789abcdef',
  BackendVersionContract.serverProtocolMinHeader: '1',
  BackendVersionContract.serverProtocolMaxHeader: '1',
};

void main() {
  test('new installs use the remote HTTPS API', () {
    expect(
      const AppConfig(deviceId: 'device-a').backendBaseUrl,
      'https://api.sonusauris.app',
    );
  });

  test('accepts an attributable server with an overlapping protocol', () {
    final version = BackendVersionContract.validateHeaders(_compatibleHeaders);
    expect(version.service, BackendVersionContract.expectedService);
    expect(version.protocolMin, 1);
    expect(version.protocolMax, 1);
  });

  test('shows the exact missing server header', () {
    final headers = Map<String, String>.from(_compatibleHeaders)
      ..remove(BackendVersionContract.serverGitShaHeader);
    expect(
      () => BackendVersionContract.validateHeaders(headers),
      throwsA(
        isA<BackendCompatibilityException>().having(
          (error) => error.message,
          'message',
          contains(BackendVersionContract.serverGitShaHeader),
        ),
      ),
    );
  });

  test('rejects a disjoint server protocol range with build context', () {
    final headers = Map<String, String>.from(_compatibleHeaders)
      ..[BackendVersionContract.serverProtocolMinHeader] = '2'
      ..[BackendVersionContract.serverProtocolMaxHeader] = '3';
    expect(
      () => BackendVersionContract.validateHeaders(headers),
      throwsA(
        isA<BackendCompatibilityException>().having(
          (error) => error.message,
          'message',
          allOf(contains('does not overlap'), contains('0123456789')),
        ),
      ),
    );
  });

  test(
    'resolver probes the remote endpoint with complete client identity',
    () async {
      late http.Request captured;
      final resolver = BackendEndpointResolver(
        MockClient((request) async {
          captured = request;
          return http.Response('{}', 200, headers: _compatibleHeaders);
        }),
      );

      final base = await resolver.resolve(
        const AppConfig(
          deviceId: 'device-a',
          backendBaseUrl: 'https://backend.example/root',
        ),
      );

      expect(base.toString(), 'https://backend.example/root');
      expect(captured.url.path, '/root/api/v1/version');
      expect(captured.headers, containsPair('x-sonus-client-semver', '1.0.0'));
      expect(
        captured.headers,
        containsPair('x-sonus-client-protocol-min', '1'),
      );
      expect(
        captured.headers,
        containsPair('x-sonus-client-protocol-max', '1'),
      );
    },
  );

  test(
    'HTTP wrapper rejects an old endpoint before returning its body',
    () async {
      final client = BackendContractHttpClient(
        MockClient((_) async => http.Response('{"ok":true}', 200)),
        enforce: true,
      );

      expect(
        () => client.get(Uri.parse('https://backend.example/healthz')),
        throwsA(
          isA<BackendCompatibilityException>().having(
            (error) => error.message,
            'message',
            contains(BackendVersionContract.serverServiceHeader),
          ),
        ),
      );
    },
  );
}

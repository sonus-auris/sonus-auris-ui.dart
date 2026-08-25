import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import '../models/app_config.dart';

/// Build identity and wire-protocol range sent with every Sonus API request.
///
/// Release automation supplies all three values with `--dart-define`. Local
/// development keeps explicit non-empty values so diagnostics never have an
/// ambiguous blank field.
abstract final class SonusClientBuild {
  static const semver = String.fromEnvironment(
    'SONUS_APP_SEMVER',
    defaultValue: '1.0.0',
  );
  static const calver = String.fromEnvironment(
    'SONUS_BUILD_CALVER',
    defaultValue: 'development',
  );
  static const gitSha = String.fromEnvironment(
    'SONUS_GIT_SHA',
    defaultValue: 'development',
  );
  static const protocolMin = 1;
  static const protocolMax = 1;
}

class BackendCompatibilityException implements Exception {
  const BackendCompatibilityException(this.message);

  final String message;

  @override
  String toString() => 'Backend compatibility error: $message';
}

class BackendConnectionException implements Exception {
  const BackendConnectionException(this.message);

  final String message;

  @override
  String toString() => message;
}

class BackendVersion {
  const BackendVersion({
    required this.service,
    required this.semver,
    required this.calver,
    required this.gitSha,
    required this.protocolMin,
    required this.protocolMax,
  });

  final String service;
  final String semver;
  final String calver;
  final String gitSha;
  final int protocolMin;
  final int protocolMax;

  String get diagnosticLabel =>
      '$service $semver ($calver, ${gitSha.length > 12 ? gitSha.substring(0, 12) : gitSha}) protocol $protocolMin..=$protocolMax';
}

abstract final class BackendVersionContract {
  static const expectedService = 'sonus-auris-api-server';

  static const clientSemverHeader = 'x-sonus-client-semver';
  static const clientCalverHeader = 'x-sonus-client-calver';
  static const clientGitShaHeader = 'x-sonus-client-git-sha';
  static const clientProtocolMinHeader = 'x-sonus-client-protocol-min';
  static const clientProtocolMaxHeader = 'x-sonus-client-protocol-max';

  static const serverServiceHeader = 'x-sonus-server-service';
  static const serverSemverHeader = 'x-sonus-server-semver';
  static const serverCalverHeader = 'x-sonus-server-calver';
  static const serverGitShaHeader = 'x-sonus-server-git-sha';
  static const serverProtocolMinHeader = 'x-sonus-server-protocol-min';
  static const serverProtocolMaxHeader = 'x-sonus-server-protocol-max';

  static const clientHeaders = <String, String>{
    clientSemverHeader: SonusClientBuild.semver,
    clientCalverHeader: SonusClientBuild.calver,
    clientGitShaHeader: SonusClientBuild.gitSha,
    clientProtocolMinHeader: '${SonusClientBuild.protocolMin}',
    clientProtocolMaxHeader: '${SonusClientBuild.protocolMax}',
  };

  static BackendVersion validateHeaders(Map<String, String> headers) {
    String required(String name) {
      final value = headers[name]?.trim() ?? '';
      if (value.isEmpty) {
        throw BackendCompatibilityException(
          'The server response is missing required $name metadata.',
        );
      }
      return value;
    }

    int protocol(String name) {
      final value = int.tryParse(required(name));
      if (value == null || value <= 0) {
        throw BackendCompatibilityException(
          'The server response has an invalid $name value.',
        );
      }
      return value;
    }

    final service = required(serverServiceHeader);
    if (service != expectedService) {
      throw BackendCompatibilityException(
        'Expected $expectedService, but the endpoint identified itself as $service.',
      );
    }
    final version = BackendVersion(
      service: service,
      semver: required(serverSemverHeader),
      calver: required(serverCalverHeader),
      gitSha: required(serverGitShaHeader),
      protocolMin: protocol(serverProtocolMinHeader),
      protocolMax: protocol(serverProtocolMaxHeader),
    );
    if (version.protocolMin > version.protocolMax) {
      throw BackendCompatibilityException(
        'The server protocol range ${version.protocolMin}..=${version.protocolMax} is reversed.',
      );
    }
    if (version.protocolMax < SonusClientBuild.protocolMin ||
        version.protocolMin > SonusClientBuild.protocolMax) {
      throw BackendCompatibilityException(
        'The server protocol range ${version.protocolMin}..=${version.protocolMax} does not overlap this app\'s range ${SonusClientBuild.protocolMin}..=${SonusClientBuild.protocolMax}. Server build: ${version.diagnosticLabel}.',
      );
    }
    return version;
  }
}

/// Release builds always use the HTTPS endpoint. A loopback fallback is
/// available only in a non-release build with an explicit dart-define.
abstract final class BackendEndpointPolicy {
  static const remoteBaseUrl = String.fromEnvironment(
    'SONUS_BACKEND_REMOTE_URL',
    defaultValue: 'https://api.sonusauris.app',
  );
  static const fallbackBaseUrl = String.fromEnvironment(
    'SONUS_BACKEND_FALLBACK_URL',
    defaultValue: 'http://127.0.0.1:8126',
  );
  static const allowLoopbackFallback = bool.fromEnvironment(
    'SONUS_ALLOW_LOOPBACK_FALLBACK',
  );

  static Uri configuredBase(AppConfig config) {
    final configured = config.backendBaseUrl.trim();
    final candidate = configured.isEmpty ? remoteBaseUrl : configured;
    return _validatedBase(candidate, allowLoopback: true);
  }

  static Uri remoteBase(AppConfig config) {
    final configured = configuredBase(config);
    if (configured.scheme == 'https') {
      return configured;
    }
    return _validatedBase(remoteBaseUrl, allowLoopback: false);
  }

  static Uri? debugFallbackBase(AppConfig config) {
    if (kReleaseMode || !allowLoopbackFallback) {
      return null;
    }
    final configured = configuredBase(config);
    final candidate = configured.scheme == 'http'
        ? configured
        : _validatedBase(fallbackBaseUrl, allowLoopback: true);
    return _isLoopback(candidate.host) ? candidate : null;
  }

  static Uri appendPath(Uri base, String path) {
    return base.replace(
      pathSegments: [
        ...base.pathSegments.where((part) => part.isNotEmpty),
        ...path.split('/').where((part) => part.isNotEmpty),
      ],
      query: '',
      fragment: '',
    );
  }

  static Uri _validatedBase(String value, {required bool allowLoopback}) {
    final uri = Uri.parse(value.trim());
    if (uri.host.trim().isEmpty) {
      throw const FormatException('Backend URL must include a host.');
    }
    if (uri.scheme != 'https' &&
        !(allowLoopback && uri.scheme == 'http' && _isLoopback(uri.host))) {
      throw const FormatException(
        'Backend URL must use HTTPS except an explicitly enabled loopback development fallback.',
      );
    }
    return uri;
  }

  static bool _isLoopback(String host) {
    final normalized = host.toLowerCase();
    return normalized == 'localhost' ||
        normalized == '127.0.0.1' ||
        normalized == '::1' ||
        normalized == '10.0.2.2';
  }
}

class BackendEndpointResolver {
  BackendEndpointResolver(
    this._http, {
    this.probeTimeout = const Duration(seconds: 4),
  });

  final http.Client _http;
  final Duration probeTimeout;

  Future<Uri> resolve(AppConfig config) async {
    final remote = BackendEndpointPolicy.remoteBase(config);
    try {
      await _probe(remote);
      return remote;
    } catch (remoteError) {
      final fallback = BackendEndpointPolicy.debugFallbackBase(config);
      if (fallback == null) {
        throw BackendConnectionException(
          'The remote Sonus Auris API at $remote is unavailable or incompatible: $remoteError. Loopback fallback is disabled for this build.',
        );
      }
      try {
        await _probe(fallback);
        return fallback;
      } catch (fallbackError) {
        throw BackendConnectionException(
          'Neither Sonus Auris API endpoint passed its version health check. Remote $remote: $remoteError. Debug fallback $fallback: $fallbackError.',
        );
      }
    }
  }

  Future<BackendVersion> _probe(Uri base) async {
    final uri = BackendEndpointPolicy.appendPath(base, '/api/v1/version');
    final response = await _http
        .get(uri, headers: BackendVersionContract.clientHeaders)
        .timeout(probeTimeout);
    final version = BackendVersionContract.validateHeaders(response.headers);
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw BackendConnectionException(
        '$uri returned HTTP ${response.statusCode}: ${_shortBody(response.body)}',
      );
    }
    return version;
  }

  String _shortBody(String body) {
    final normalized = body.trim().replaceAll(RegExp(r'\s+'), ' ');
    return normalized.length <= 240
        ? normalized
        : '${normalized.substring(0, 240)}…';
  }
}

/// Adds client identity and validates server identity on every API response,
/// including error responses. The signed object-storage PUT bypasses this
/// wrapper because it is intentionally sent to S3/R2 rather than Sonus.
class BackendContractHttpClient extends http.BaseClient {
  BackendContractHttpClient(this._inner, {required this.enforce});

  final http.Client _inner;
  final bool enforce;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (enforce) {
      request.headers.addAll(BackendVersionContract.clientHeaders);
    }
    final response = await _inner.send(request);
    if (enforce) {
      BackendVersionContract.validateHeaders(response.headers);
    }
    return response;
  }

  @override
  void close() => _inner.close();
}

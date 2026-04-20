// Ejecutar desde la raíz del proyecto:
//   dart run tool/sync_firebase_from_json.dart
//
// Lee android/app/google-services.json y actualiza lib/firebase_options.dart.

import 'dart:convert';
import 'dart:io';

String _dartSingleQuoted(String s) {
  return "'${s.replaceAll(r'\', r'\\').replaceAll("'", r"\'").replaceAll(r'$', r'\$')}'";
}

/// client_type 3 = cliente OAuth Web (para Google Sign-In + Firebase).
String? _webClientIdFromOAuth(List<dynamic>? oauthClients) {
  if (oauthClients == null) return null;
  for (final o in oauthClients) {
    final m = o as Map<String, dynamic>;
    if (m['client_type'] == 3 && m['client_id'] is String) {
      return m['client_id'] as String;
    }
  }
  return null;
}

void main() {
  final f = File('android/app/google-services.json');
  if (!f.existsSync()) {
    stderr.writeln('No existe android/app/google-services.json');
    exit(1);
  }

  final map = json.decode(f.readAsStringSync()) as Map<String, dynamic>;
  final project = map['project_info'] as Map<String, dynamic>?;
  final clients = map['client'] as List<dynamic>?;

  if (project == null || clients == null) {
    stderr.writeln('google-services.json inválido o vacío.');
    exit(1);
  }

  Map<String, dynamic>? androidBlock;
  for (final c in clients) {
    final m = c as Map<String, dynamic>;
    final ci = m['client_info'] as Map<String, dynamic>?;
    if (ci != null && ci['android_client_info'] != null) {
      androidBlock = m;
      break;
    }
  }

  if (androidBlock == null) {
    stderr.writeln('No hay cliente Android en google-services.json.');
    exit(1);
  }

  final projectId = project['project_id'] as String;
  final senderId = project['project_number']?.toString() ?? '';
  final bucket = project['storage_bucket'] as String? ?? '$projectId.appspot.com';

  final clientInfo = androidBlock['client_info'] as Map<String, dynamic>;
  final appId = clientInfo['mobilesdk_app_id'] as String;
  final apiKeys = androidBlock['api_key'] as List<dynamic>;
  final apiKey = (apiKeys.first as Map<String, dynamic>)['current_key'] as String;

  final oauthClients = androidBlock['oauth_client'] as List<dynamic>?;
  final webClientId = _webClientIdFromOAuth(oauthClients);

  if (projectId.contains('REEMPLAZA') ||
      apiKey.contains('REEMPLAZA') ||
      appId.contains('000000000000')) {
    stderr.writeln('');
    stderr.writeln('Este google-services.json es la PLANTILLA de ejemplo, no el de Firebase.');
    stderr.writeln('Descárgalo desde Firebase Console y vuelve a ejecutar este script.');
    stderr.writeln('');
    exit(1);
  }

  final webIdLiteral = webClientId == null || webClientId.isEmpty
      ? "''"
      : _dartSingleQuoted(webClientId);

  if (webClientId == null || webClientId.isEmpty) {
    stderr.writeln('');
    stderr.writeln('Aviso: oauth_client vacío. Para "Continuar con Google":');
    stderr.writeln('  1) Añade app Web + SHA-1 debug en Firebase, descarga de nuevo google-services.json');
    stderr.writeln('  2) Vuelve a ejecutar: dart run tool/sync_firebase_from_json.dart');
    stderr.writeln('  O pega manualmente kGoogleWebClientId en lib/firebase_options.dart');
    stderr.writeln('');
  }

  final content = '''
// Generado por: dart run tool/sync_firebase_from_json.dart

import 'package:firebase_core/firebase_core.dart' show FirebaseOptions;
import 'package:flutter/foundation.dart' show defaultTargetPlatform, kIsWeb, TargetPlatform;

class DefaultFirebaseOptions {
  static FirebaseOptions get currentPlatform {
    if (kIsWeb) {
      throw UnsupportedError('Configura firebase_options para web en Firebase Console.');
    }
    switch (defaultTargetPlatform) {
      case TargetPlatform.android:
        return android;
      case TargetPlatform.iOS:
        throw UnsupportedError(
          'Añade app iOS en Firebase Console y configura DefaultFirebaseOptions.ios.',
        );
      default:
        throw UnsupportedError('Plataforma no configurada para Firebase.');
    }
  }

  static const FirebaseOptions android = FirebaseOptions(
    apiKey: ${_dartSingleQuoted(apiKey)},
    appId: ${_dartSingleQuoted(appId)},
    messagingSenderId: ${_dartSingleQuoted(senderId)},
    projectId: ${_dartSingleQuoted(projectId)},
    storageBucket: ${_dartSingleQuoted(bucket)},
  );
}

bool get firebaseOptionsConfigured {
  const android = DefaultFirebaseOptions.android;
  return android.projectId.startsWith('REEMPLAZA_') == false &&
      android.apiKey.startsWith('REEMPLAZA_') == false;
}

/// ID cliente OAuth Web (Google Sign-In). Se rellena desde google-services.json si existe client_type 3.
const String kGoogleWebClientId = $webIdLiteral;
''';

  File('lib/firebase_options.dart').writeAsStringSync(content);
  stdout.writeln('OK: lib/firebase_options.dart (proyecto $projectId).');
  if (webClientId != null && webClientId.isNotEmpty) {
    stdout.writeln('OK: kGoogleWebClientId detectado en google-services.json.');
  }
}

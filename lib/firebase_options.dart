// Generado / alineado con android/app/google-services.json
// Regenerar: dart run tool/sync_firebase_from_json.dart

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
      // Mismo proyecto Firebase (útil si corres la app en Windows/macOS/Linux).
      case TargetPlatform.windows:
      case TargetPlatform.linux:
      case TargetPlatform.macOS:
        return android;
      default:
        throw UnsupportedError('Plataforma no configurada para Firebase.');
    }
  }

  static const FirebaseOptions android = FirebaseOptions(
    apiKey: 'AIzaSyCV8BKYAcYI7F2wDo_8m54HA_oDiE40z30',
    appId: '1:585007402653:android:c0069a0aed351bb45ece74',
    messagingSenderId: '585007402653',
    projectId: 'nucetos-app',
    storageBucket: 'nucetos-app.firebasestorage.app',
  );
}

bool get firebaseOptionsConfigured {
  const android = DefaultFirebaseOptions.android;
  return android.projectId.startsWith('REEMPLAZA_') == false &&
      android.apiKey.startsWith('REEMPLAZA_') == false;
}

/// ID cliente OAuth Web (Google). Si está vacío, tras añadir app Web + SHA-1 en Firebase,
/// descarga de nuevo google-services.json y ejecuta: dart run tool/sync_firebase_from_json.dart
const String kGoogleWebClientId =
    '585007402653-au7n79i47g887qghric1c0l2li4i2nib.apps.googleusercontent.com';

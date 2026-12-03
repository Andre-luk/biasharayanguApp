// lib/services/image_service.dart
//
// 🌐 PHASE F (web) — plus d'import `dart:io` : le service renvoie des
// chemins gérés par `image_picker` (fichier natif ou blob navigateur).

import 'package:image_picker/image_picker.dart';
import 'package:permission_handler/permission_handler.dart';

class ImageService {
  static final ImagePicker _picker = ImagePicker();

  /// 💾 BUDGET 100 Ko — la photo est réduite DÉJÀ à la sélection (natif :
  /// rapide, sans isolate) puis affinée par `PhotoService` au téléversement.
  /// Sans ce plafond, une photo de téléphone de 4 000 px pesait 1,5 à 4 Mo.
  static const double _coteMaxSelection = 1200;
  static const int _qualiteSelection = 80;

  /// Demande les permissions (camera + storage/photos) et renvoie true si ok.
  static Future<bool> _ensurePermissions() async {
    // Demander CAMERA et stockage/PHOTOS
    final statuses = await [
      Permission.camera,
      Permission.photos, // iOS & Android 13+
      Permission.storage, // Android legacy
    ].request();

    final cameraOk = statuses[Permission.camera]?.isGranted ?? false;
    final photosOk = (statuses[Permission.photos]?.isGranted ?? false) || (statuses[Permission.storage]?.isGranted ?? false);

    return cameraOk && photosOk;
  }

  /// Ouvre la galerie, renvoie le path local ou null si annulation / erreur.
  static Future<String?> pickFromGallery() async {
    final ok = await _ensurePermissions();
    if (!ok) {
      // permission non accordée
      return null;
    }
    final XFile? file = await _picker.pickImage(
      source: ImageSource.gallery,
      maxWidth: _coteMaxSelection,
      maxHeight: _coteMaxSelection,
      imageQuality: _qualiteSelection,
    );
    if (file == null) return null;
    return file.path;
  }

  /// Ouvre la caméra, renvoie le path local ou null si annulation / erreur.
  static Future<String?> pickFromCamera() async {
    final ok = await _ensurePermissions();
    if (!ok) {
      return null;
    }
    final XFile? file = await _picker.pickImage(
      source: ImageSource.camera,
      maxWidth: _coteMaxSelection,
      maxHeight: _coteMaxSelection,
      imageQuality: _qualiteSelection,
    );
    if (file == null) return null;
    return file.path;
  }
}

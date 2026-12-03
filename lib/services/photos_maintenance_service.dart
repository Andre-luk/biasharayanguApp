// lib/services/photos_maintenance_service.dart
//
// 💾 LIBÉRER L'ESPACE DES PHOTOS DÉJÀ EN LIGNE (plan gratuit Supabase).
//
// Constat mesuré sur le compte de production :
//   97 photos de produits = 23,4 Mo (moyenne 247 Ko, max 1 631 Ko).
//
// Deux causes :
//   1. les images étaient envoyées SANS compression (photo de téléphone) ;
//   2. chaque modification créait un NOUVEAU fichier
//      `<utilisateur>/<horodatage>.jpg` : les anciennes versions restaient
//      dans le bucket pour toujours.
//
// Cette maintenance, déclenchée par le patron depuis la liste des articles :
//   • télécharge chaque photo existante ;
//   • la recompresse à ≤ 100 Ko (PhotoService) ;
//   • la réenregistre sous un nom STABLE `article-<id>.jpg` (upsert) ;
//   • met à jour l'URL dans `produits.photo` ;
//   • supprime l'ancien fichier devenu inutile.
//
// Elle est idempotente : relancée, elle ne retélécharge pas les photos déjà
// conformes (elles ne dépassent plus le budget et portent déjà le bon nom).

import 'package:flutter/foundation.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'package:biashara_yangu/services/photo_service.dart';
import 'package:biashara_yangu/services/supabase_service.dart';

/// Erreur de la maintenance (message déjà rédigé pour l'utilisateur).
class PhotosMaintenanceException implements Exception {
  const PhotosMaintenanceException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// Ce que la maintenance a réellement fait (affiché à l'utilisateur).
class RapportPhotos {
  const RapportPhotos({
    required this.examinees,
    required this.optimisees,
    required this.dejaOk,
    required this.echecs,
    required this.octetsAvant,
    required this.octetsApres,
  });

  final int examinees;
  final int optimisees;
  final int dejaOk;
  final int echecs;
  final int octetsAvant;
  final int octetsApres;

  /// Octets libérés sur Supabase (jamais négatif).
  int get octetsGagnes {
    final int gain = octetsAvant - octetsApres;
    return gain > 0 ? gain : 0;
  }

  double get megaGagnes => octetsGagnes / (1024 * 1024);

  /// « 15,3 Mo libérés · 92 photos optimisées ».
  String get resume {
    final String mo = megaGagnes.toStringAsFixed(1).replaceAll('.', ',');
    final StringBuffer sb = StringBuffer();
    if (optimisees == 0 && echecs == 0) {
      sb.write('Toutes vos photos respectent déjà le budget de 100 Ko.');
    } else {
      sb.write('$mo Mo libérés · $optimisees photo(s) optimisée(s)');
      if (dejaOk > 0) sb.write(' · $dejaOk déjà conforme(s)');
      if (echecs > 0) sb.write(' · $echecs échec(s)');
    }
    return sb.toString();
  }
}

class PhotosMaintenanceService {
  PhotosMaintenanceService._();

  static final PhotosMaintenanceService instance = PhotosMaintenanceService._();

  SupabaseClient get _client => SupabaseService.instance.client;

  /// Bucket public des photos d'articles (`produits.photo`).
  static const String bucket = 'articles';

  static const String _marqueur = '/object/public/$bucket/';

  /// Recompresse toutes les photos d'articles de l'espace courant.
  ///
  /// [avancement] est appelé après chaque photo (`fait`, `total`) pour
  /// alimenter la barre de progression de l'écran.
  Future<RapportPhotos> optimiserPhotosArticles({
    void Function(int fait, int total)? avancement,
  }) async {
    final List<Map<String, dynamic>> lignes = await _client
        .from('produits')
        .select('id, photo')
        .like('photo', '%$_marqueur%')
        .order('id');

    // Certaines photos peuvent être partagées par plusieurs articles : on ne
    // supprime un ancien fichier que s'il n'est référencé qu'une seule fois
    // (sinon l'autre article perdrait son image).
    final Map<String, int> references = <String, int>{};
    for (final Map<String, dynamic> ligne in lignes) {
      final String url = (ligne['photo'] as String?) ?? '';
      if (url.isEmpty) continue;
      references[url] = (references[url] ?? 0) + 1;
    }

    int optimisees = 0;
    int dejaOk = 0;
    int echecs = 0;
    int octetsAvant = 0;
    int octetsApres = 0;
    int fait = 0;

    // 🔐 Les policies Storage n'autorisent l'écriture QUE dans le dossier
    //  `auth.uid()` : on range donc les nouvelles photos dans MON dossier, et
    //  on ne supprime que les fichiers qui m'appartiennent (une photo envoyée
    //  par un collaborateur vit dans le sien).
    final String? monDossier = _client.auth.currentUser?.id;
    if (monDossier == null || monDossier.isEmpty) {
      throw const PhotosMaintenanceException(
        'Session introuvable : connectez-vous puis réessayez.',
      );
    }

    for (final Map<String, dynamic> ligne in lignes) {
      fait++;
      final int id = (ligne['id'] as num).toInt();
      final String url = (ligne['photo'] as String?) ?? '';
      final String? ancienChemin = cheminDepuisUrl(url);
      if (ancienChemin == null) {
        avancement?.call(fait, lignes.length);
        continue;
      }

      final String nouveauChemin = '$monDossier/article-$id.jpg';

      try {
        final Uint8List octets =
            await _client.storage.from(bucket).download(ancienChemin);
        octetsAvant += octets.lengthInBytes;

        if (PhotoService.dejaConforme(octets) &&
            ancienChemin == nouveauChemin) {
          // Déjà ≤ 100 Ko et déjà au bon nom : rien à faire.
          dejaOk++;
          octetsApres += octets.lengthInBytes;
          avancement?.call(fait, lignes.length);
          continue;
        }

        final PhotoOptimisee? optimisee =
            await PhotoService.instance.optimiser(octets);
        if (optimisee == null) {
          echecs++;
          octetsApres += octets.lengthInBytes;
          avancement?.call(fait, lignes.length);
          continue;
        }

        await _client.storage.from(bucket).uploadBinary(
              nouveauChemin,
              optimisee.octets,
              fileOptions: FileOptions(
                contentType: 'image/jpeg',
                upsert: true,
              ),
            );

        final String nouvelleUrl =
            _client.storage.from(bucket).getPublicUrl(nouveauChemin);

        // La base doit pointer vers le NOUVEAU fichier avant que l'ancien ne
        // disparaisse — jamais l'inverse.
        await _client
            .from('produits')
            .update(<String, dynamic>{'photo': nouvelleUrl}).eq('id', id);

        octetsApres += optimisee.octets.lengthInBytes;
        optimisees++;

        // 🗑️ L'ancien fichier n'occupe plus le bucket (sauf s'il est partagé
        //  ou s'il appartient à un autre utilisateur : la policy refuserait).
        if (ancienChemin != nouveauChemin &&
            ancienChemin.startsWith('$monDossier/') &&
            (references[url] ?? 0) <= 1) {
          try {
            await _client
                .storage
                .from(bucket)
                .remove(<String>[ancienChemin]);
          } catch (e) {
            debugPrint('PhotosMaintenance : suppression $ancienChemin : $e');
          }
        }
      } catch (e) {
        echecs++;
        debugPrint('PhotosMaintenance : article $id : $e');
      }

      avancement?.call(fait, lignes.length);
    }

    return RapportPhotos(
      examinees: lignes.length,
      optimisees: optimisees,
      dejaOk: dejaOk,
      echecs: echecs,
      octetsAvant: octetsAvant,
      octetsApres: octetsApres,
    );
  }

  /// `<dossier>/` d'un chemin Storage (`<utilisateur>/<fichier>`).
  static String dossierDe(String chemin) {
    final int index = chemin.lastIndexOf('/');
    return index < 0 ? '' : chemin.substring(0, index + 1);
  }

  /// Extrait `<dossier>/<fichier>` d'une URL publique du bucket « articles ».
  static String? cheminDepuisUrl(String url) {
    final int index = url.indexOf(_marqueur);
    if (index < 0) return null;
    final String chemin = url.substring(index + _marqueur.length);
    return chemin.isEmpty ? null : chemin;
  }
}

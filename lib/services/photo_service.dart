// lib/services/photo_service.dart
//
// 💾 BUDGET DE 100 Ko PAR PHOTO — PLAN GRATUIT SUPABASE.
//
// Constat mesuré en production : 97 photos de produits occupaient 23,4 Mo
// dans le bucket Storage « articles » (moyenne 247 Ko, maximum 1 631 Ko).
// Avec 1 Go de stockage gratuit, cela représente ~250 photos seulement…
// et chaque modification de produit créait un NOUVEAU fichier
// `<utilisateur>/<horodatage>.jpg` sans jamais supprimer l'ancien.
//
// Ce service garantit qu'une photo envoyée ne dépasse jamais
// [poidsMaxOctets] (100 Ko) :
//   • redimensionnement à [coteMax] pixels sur le grand côté (900 px) ;
//   • ré-encodage JPEG à qualité décroissante jusqu'à tenir dans le budget ;
//   • en dernier recours, réduction progressive des dimensions.
//
// Le travail se fait dans un ISOLATE (`compute`) : sur un téléphone modeste,
// compresser une photo de 4 Mo sur le thread d'affichage figerait l'écran.
//
// Tests : test/photo_service_test.dart (aucun réseau requis).

import 'package:flutter/foundation.dart';
import 'package:image/image.dart' as img;

/// Résultat d'une optimisation : les octets à envoyer + ce qu'on a gagné.
class PhotoOptimisee {
  const PhotoOptimisee({
    required this.octets,
    required this.largeur,
    required this.hauteur,
    required this.octetsOrigine,
  });

  final Uint8List octets;
  final int largeur;
  final int hauteur;

  /// Poids du fichier d'origine (pour expliquer l'économie à l'utilisateur).
  final int octetsOrigine;

  int get kiloOctets => (octets.lengthInBytes / 1024).ceil();

  int get kiloOctetsOrigine => (octetsOrigine / 1024).ceil();

  /// Pourcentage d'espace économisé (0–100).
  int get economiePourcent {
    if (octetsOrigine <= 0) return 0;
    final int gain = octetsOrigine - octets.lengthInBytes;
    if (gain <= 0) return 0;
    return ((gain / octetsOrigine) * 100).round();
  }

  /// « 1 631 Ko → 84 Ko (−95 %) » — messages d'interface.
  String get libelleEconomie =>
      '$kiloOctetsOrigine Ko → $kiloOctets Ko (−$economiePourcent %)';
}

/// Demande sérialisable envoyée à l'isolate.
class _RequetePhoto {
  const _RequetePhoto({
    required this.octets,
    required this.poidsMax,
    required this.coteMax,
    required this.garderPng,
  });

  final Uint8List octets;
  final int poidsMax;
  final int coteMax;
  final bool garderPng;
}

class PhotoService {
  PhotoService._();

  static final PhotoService instance = PhotoService._();

  /// 🎯 BUDGET : 100 Ko par photo (plan gratuit Supabase).
  static const int poidsMaxOctets = 100 * 1024;

  /// Grand côté maximum : 900 px suffit très largement pour une vignette de
  /// caisse, une fiche produit ou une carte de marketplace, même sur écran
  /// haute densité.
  static const int coteMax = 900;

  /// Qualités JPEG essayées, de la meilleure à la plus économique.
  static const List<int> _qualites = <int>[82, 72, 62, 52, 44, 36, 28, 20];

  /// Optimise une image pour qu'elle tienne dans [poidsMax] octets.
  ///
  /// Renvoie `null` si les octets ne sont pas une image décodable.
  Future<PhotoOptimisee?> optimiser(
    Uint8List source, {
    int poidsMax = PhotoService.poidsMaxOctets,
    int coteMax = PhotoService.coteMax,
    bool garderPng = false,
  }) {
    return compute(
      _optimiserDansIsolate,
      _RequetePhoto(
        octets: source,
        poidsMax: poidsMax,
        coteMax: coteMax,
        garderPng: garderPng,
      ),
    );
  }

  /// Version SYNCHRONE (tests, ou appelant déjà dans un isolate).
  ///
  /// `PhotoService.optimiser` l'exécute dans un isolate via `compute`.
  static PhotoOptimisee? optimiserSync(
    Uint8List source, {
    int poidsMax = PhotoService.poidsMaxOctets,
    int coteMax = PhotoService.coteMax,
    bool garderPng = false,
  }) {
    return _traiter(
      _RequetePhoto(
        octets: source,
        poidsMax: poidsMax,
        coteMax: coteMax,
        garderPng: garderPng,
      ),
    );
  }

  /// Vrai si ces octets respectent déjà le budget (aucun traitement utile).
  static bool dejaConforme(Uint8List octets,
          {int poidsMax = PhotoService.poidsMaxOctets}) =>
      octets.lengthInBytes <= poidsMax;
}

/// Point d'entrée de l'isolate (doit être une fonction de haut niveau).
PhotoOptimisee? _optimiserDansIsolate(_RequetePhoto requete) =>
    _traiter(requete);

PhotoOptimisee? _traiter(_RequetePhoto requete) {
  img.Image? decodee;
  try {
    decodee = img.decodeImage(requete.octets);
  } catch (e) {
    debugPrint('PhotoService : image illisible ($e)');
    return null;
  }
  if (decodee == null) return null;

  // 📱 ORIENTATION — une photo prise en portrait arrive souvent « couchée »
  // (EXIF) : sans `bakeOrientation`, le produit s'affiche sur le côté.
  img.Image image = img.bakeOrientation(decodee);

  final int grandCote = image.width > image.height ? image.width : image.height;
  if (grandCote > requete.coteMax) {
    image = _redimensionner(image, requete.coteMax);
  }

  // 🖼️ Logo / devanture : on garde le PNG (transparence) s'il tient déjà.
  if (requete.garderPng) {
    final Uint8List png = Uint8List.fromList(img.encodePng(image));
    if (png.lengthInBytes <= requete.poidsMax) {
      return PhotoOptimisee(
        octets: png,
        largeur: image.width,
        hauteur: image.height,
        octetsOrigine: requete.octets.lengthInBytes,
      );
    }
  }

  // 1️⃣ On baisse la QUALITÉ JPEG tant que le budget n'est pas tenu.
  for (final int qualite in PhotoService._qualites) {
    final Uint8List sortie =
        Uint8List.fromList(img.encodeJpg(image, quality: qualite));
    if (sortie.lengthInBytes <= requete.poidsMax) {
      return PhotoOptimisee(
        octets: sortie,
        largeur: image.width,
        hauteur: image.height,
        octetsOrigine: requete.octets.lengthInBytes,
      );
    }
  }

  // 2️⃣ Dernier recours : on réduit les DIMENSIONS par paliers de 12 %.
  int cote = requete.coteMax;
  while (cote > 160) {
    cote = (cote * 0.88).round();
    final img.Image reduite = _redimensionner(image, cote);
    final Uint8List sortie =
        Uint8List.fromList(img.encodeJpg(reduite, quality: 45));
    if (sortie.lengthInBytes <= requete.poidsMax) {
      return PhotoOptimisee(
        octets: sortie,
        largeur: reduite.width,
        hauteur: reduite.height,
        octetsOrigine: requete.octets.lengthInBytes,
      );
    }
  }

  // 3️⃣ Repli : la plus petite version produite (mieux qu'un refus).
  final img.Image mini = _redimensionner(image, 160);
  final Uint8List sortie =
      Uint8List.fromList(img.encodeJpg(mini, quality: 35));
  return PhotoOptimisee(
    octets: sortie,
    largeur: mini.width,
    hauteur: mini.height,
    octetsOrigine: requete.octets.lengthInBytes,
  );
}

/// Redimensionne en conservant les proportions (grand côté = [cote]).
img.Image _redimensionner(img.Image image, int cote) {
  final bool large = image.width >= image.height;
  return img.copyResize(
    image,
    width: large ? cote : null,
    height: large ? null : cote,
    interpolation: img.Interpolation.average,
  );
}

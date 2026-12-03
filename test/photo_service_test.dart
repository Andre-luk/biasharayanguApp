// test/photo_service_test.dart
//
// 💾 BUDGET 100 Ko PAR PHOTO (plan gratuit Supabase).
//
// Ces tests verrouillent la promesse commerciale : une photo envoyée en
// ligne ne dépasse JAMAIS 100 Ko, quelle que soit la photo d'origine — et
// une petite image n'est pas dégradée inutilement.
//
//     flutter test test/photo_service_test.dart

import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;

import 'package:biashara_yangu/services/photo_service.dart';

/// Fabrique une image « photo » bruyante : un dégradé simple se compresserait
/// trop bien et ne représenterait pas une vraie photo de téléphone.
Uint8List _photoBruyante({
  required int largeur,
  required int hauteur,
  int qualite = 95,
}) {
  final img.Image image = img.Image(width: largeur, height: hauteur);
  int graine = 12345;
  int suivant() {
    graine = (graine * 1103515245 + 12345) & 0x7FFFFFFF;
    return graine;
  }

  for (int y = 0; y < hauteur; y++) {
    for (int x = 0; x < largeur; x++) {
      final int bruit = suivant() % 64;
      image.setPixelRgba(
        x,
        y,
        (x * 255 ~/ largeur + bruit) % 256,
        (y * 255 ~/ hauteur + bruit) % 256,
        ((x + y) * 255 ~/ (largeur + hauteur) + bruit) % 256,
        255,
      );
    }
  }
  return Uint8List.fromList(img.encodeJpg(image, quality: qualite));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('le budget annoncé est bien de 100 Ko', () {
    expect(PhotoService.poidsMaxOctets, 100 * 1024);
    expect(PhotoService.coteMax, 900);
  });

  test('une photo de téléphone (1 600 px) est ramenée sous 100 Ko', () {
    final Uint8List source =
        _photoBruyante(largeur: 1600, hauteur: 1200, qualite: 95);
    expect(source.lengthInBytes, greaterThan(100 * 1024),
        reason: 'la source doit être plus lourde que le budget');

    final PhotoOptimisee? resultat = PhotoService.optimiserSync(source);

    expect(resultat, isNotNull);
    expect(
      resultat!.octets.lengthInBytes,
      lessThanOrEqualTo(PhotoService.poidsMaxOctets),
      reason: 'jamais plus de ${PhotoService.poidsMaxOctets} octets',
    );
    expect(resultat.largeur, lessThanOrEqualTo(PhotoService.coteMax));
    expect(resultat.hauteur, lessThanOrEqualTo(PhotoService.coteMax));
    expect(resultat.economiePourcent, greaterThan(50));

    // Le résultat doit rester une image valide et affichable.
    expect(img.decodeImage(resultat.octets), isNotNull);
  });

  test('une image paysage est plafonnée sur son grand côté', () {
    final Uint8List source =
        _photoBruyante(largeur: 1400, hauteur: 400, qualite: 95);

    final PhotoOptimisee? resultat = PhotoService.optimiserSync(source);

    expect(resultat, isNotNull);
    expect(resultat!.largeur, PhotoService.coteMax);
    expect(resultat.hauteur, lessThan(resultat.largeur));
    expect(resultat.octets.lengthInBytes,
        lessThanOrEqualTo(PhotoService.poidsMaxOctets));
  });

  test('une petite image déjà légère n\'est pas agrandie', () {
    final Uint8List source =
        _photoBruyante(largeur: 320, hauteur: 240, qualite: 70);

    final PhotoOptimisee? resultat = PhotoService.optimiserSync(source);

    expect(resultat, isNotNull);
    expect(resultat!.largeur, 320);
    expect(resultat.hauteur, 240);
    expect(PhotoService.dejaConforme(resultat.octets), isTrue);
  });

  test('des octets illisibles renvoient null (jamais une exception)', () {
    expect(
      PhotoService.optimiserSync(Uint8List.fromList(<int>[1, 2, 3, 4])),
      isNull,
    );
  });

  test('le libellé d\'économie est lisible (« Ko → Ko (−%) »)', () {
    final PhotoOptimisee exemple = PhotoOptimisee(
      octets: Uint8List(0),
      largeur: 900,
      hauteur: 600,
      octetsOrigine: 1631 * 1024,
    );
    expect(exemple.libelleEconomie, contains('Ko →'));
    expect(exemple.libelleEconomie, contains('−'));
    expect(exemple.kiloOctetsOrigine, 1631);
  });
}

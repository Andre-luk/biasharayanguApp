// lib/models/etablissement.dart
//
// MODULE 27 — L'IDENTITÉ DE L'ÉTABLISSEMENT, TELLE QU'ELLE APPARAÎT SUR LES
// DOCUMENTS COMMERCIAUX.
//
// ⚠️ RÈGLE ABSOLUE : rien n'est inventé. Un champ absent vaut `null` et la
//    facture MASQUE la ligne (pas de « RCCM : — », pas d'adresse fabriquée).

import 'package:biashara_yangu/utils/json_parsing.dart';

/// Fiche de l'établissement vendeur (source : `etablissement_fiche()`).
class Etablissement {
  const Etablissement({
    this.ownerId,
    this.espaceId,
    this.nom = '',
    this.adresse,
    this.adresseLigne,
    this.quartier,
    this.avenue,
    this.numero,
    this.repere,
    this.ville,
    this.telephone,
    this.whatsapp,
    this.email,
    this.logoUrl,
    this.rccm,
    this.idNational,
    this.devise = 'CDF',
  });

  /// Pays affiché après la ville sur les documents (« Lubumbashi-R.D.Congo »).
  static const String pays = 'R.D.Congo';

  final String? ownerId;
  final String? espaceId;
  final String nom;

  /// Complément d'adresse SAISI PAR LE COMMERÇANT (texte libre, pour le
  /// formulaire). Ne PAS y recomposer le n°, l'avenue… : c'est ce qui
  /// produisait les adresses en double sur la facture.
  final String? adresse;

  /// Ligne « rue » composée par le serveur (`etablissement_fiche`), sans
  /// numéro en double : « 57, Av. MWEPU, Bâtiment MULONGO ».
  final String? adresseLigne;
  final String? quartier;
  final String? avenue;
  final String? numero;
  final String? repere;
  final String? ville;
  final String? telephone;
  final String? whatsapp;
  final String? email;
  final String? logoUrl;

  /// Numéro RCCM — FACULTATIF.
  final String? rccm;

  /// Identifiant national / fiscal — FACULTATIF.
  final String? idNational;

  final String devise;

  /// Nom affichable (jamais vide).
  String get nomAffiche => nom.trim().isEmpty ? 'Établissement' : nom.trim();

  /// Adresse sur deux lignes maximum : rue, puis ville.
  ///
  /// La rue vient de [adresseLigne] (composée proprement par le serveur) et,
  /// à défaut, du texte libre [adresse]. Les morceaux répétés sont retirés —
  /// « 57, Mwepu, 57, Mwepu… » ne s'affiche jamais.
  List<String> get lignesAdresse {
    final List<String> lignes = <String>[];

    final String rue = _sansDoublons((adresseLigne ?? adresse ?? '').trim());
    if (rue.isNotEmpty) lignes.add(rue);

    final String cite = (ville ?? '').trim();
    if (cite.isNotEmpty && !rue.toLowerCase().contains(cite.toLowerCase())) {
      lignes.add(cite.toLowerCase().contains('congo')
          ? cite
          : '$cite-$pays');
    } else if (cite.isEmpty) {
      final String quartierTexte = (quartier ?? '').trim();
      if (quartierTexte.isNotEmpty &&
          !rue.toLowerCase().contains(quartierTexte.toLowerCase())) {
        lignes.add(quartierTexte);
      }
    }
    return lignes;
  }

  /// Numéros de téléphone, séparés par `,`, `/`, `;` ou `|`.
  ///
  /// « 243978461459, 243992321607 » → `['+243 978461459', '+243 992321607']`.
  List<String> get telephones {
    final String brut = (telephone ?? '').trim();
    if (brut.isEmpty) return const <String>[];
    final List<String> liste = <String>[];
    for (final String morceau
        in brut.split(RegExp(r'[,;/|]|\bet\b', caseSensitive: false))) {
      final String numero = _formaterTelephone(morceau);
      if (numero.isNotEmpty && !liste.contains(numero)) liste.add(numero);
    }
    return liste;
  }

  /// Ligne prête à imprimer : « Tél : +243 978461459 / +243 992321607 ».
  String? get ligneTelephone {
    final List<String> liste = telephones;
    if (liste.isEmpty) return null;
    return 'Tél : ${liste.join(' / ')}';
  }

  /// Retire les morceaux d'adresse répétés (comparaison sans casse).
  static String _sansDoublons(String texte) {
    if (texte.isEmpty) return '';
    final List<String> morceaux = <String>[];
    final Set<String> vus = <String>{};
    for (final String brut in texte.split(',')) {
      final String morceau = brut.trim();
      if (morceau.isEmpty) continue;
      if (vus.add(morceau.toLowerCase())) morceaux.add(morceau);
    }
    return morceaux.join(', ');
  }

  /// « 243978461459 » → « +243 978461459 » ; un numéro déjà préfixé `+`
  /// est laissé tel quel (espaces compris).
  static String _formaterTelephone(String brut) {
    final String propre = brut.trim();
    if (propre.isEmpty) return '';
    if (propre.startsWith('+')) return propre;
    final String chiffres = propre.replaceAll(RegExp(r'[^0-9]'), '');
    if (chiffres.isEmpty) return '';
    if (chiffres.startsWith('243')) {
      return '+243 ${chiffres.substring(3)}';
    }
    if (chiffres.startsWith('0') && chiffres.length >= 10) {
      return '+243 ${chiffres.substring(1)}';
    }
    return propre;
  }

  bool get aMentionsLegales =>
      (rccm != null && rccm!.trim().isNotEmpty) ||
      (idNational != null && idNational!.trim().isNotEmpty);

  factory Etablissement.fromMap(Map<String, dynamic> map) {
    return Etablissement(
      ownerId: parseStringOrNull(map['owner_id']),
      espaceId: parseStringOrNull(map['espace_id']),
      nom: parseString(map['nom']),
      adresse: parseStringOrNull(map['adresse']),
      adresseLigne: parseStringOrNull(map['adresse_ligne']),
      quartier: parseStringOrNull(map['quartier']),
      avenue: parseStringOrNull(map['avenue']),
      numero: parseStringOrNull(map['numero']),
      repere: parseStringOrNull(map['repere']),
      ville: parseStringOrNull(map['ville']),
      telephone: parseStringOrNull(map['telephone']),
      whatsapp: parseStringOrNull(map['whatsapp']),
      email: parseStringOrNull(map['email']),
      logoUrl: parseStringOrNull(map['logo_url']),
      rccm: parseStringOrNull(map['rccm']),
      idNational: parseStringOrNull(map['id_national']),
      devise: parseString(map['devise'], fallback: 'CDF'),
    );
  }

  Etablissement copyWith({
    String? nom,
    String? adresse,
    String? adresseLigne,
    String? quartier,
    String? avenue,
    String? numero,
    String? repere,
    String? telephone,
    String? email,
    String? rccm,
    String? idNational,
    String? logoUrl,
  }) {
    return Etablissement(
      ownerId: ownerId,
      espaceId: espaceId,
      nom: nom ?? this.nom,
      adresse: adresse ?? this.adresse,
      adresseLigne: adresseLigne ?? this.adresseLigne,
      quartier: quartier ?? this.quartier,
      avenue: avenue ?? this.avenue,
      numero: numero ?? this.numero,
      repere: repere ?? this.repere,
      ville: ville,
      telephone: telephone ?? this.telephone,
      whatsapp: whatsapp,
      email: email ?? this.email,
      logoUrl: logoUrl ?? this.logoUrl,
      rccm: rccm ?? this.rccm,
      idNational: idNational ?? this.idNational,
      devise: devise,
    );
  }
}

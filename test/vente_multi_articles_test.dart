// test/vente_multi_articles_test.dart
//
// 🔴 CORRECTIF 181 — UNE VENTE DE N ARTICLES RESTE UNE VENTE DE N ARTICLES.
//
// Défaut constaté en boutique : « je sélectionne 3 articles pour 2 500 FC,
// même en plusieurs articles, seule une vente de 500 FC est enregistrée et
// les quantités des autres articles restent intactes ».
//
// Cause : l'écran « Nouvelle Vente » écrivait UNE ligne locale par article et
// la synchronisation envoyait chaque ligne séparément au serveur. Ce panier
// doit donc conserver TOUTES ses lignes, chacune avec son article, son
// format et ses unités de base, jusqu'à l'appel `rpc_vente_valider`.
//
//     flutter test test/vente_multi_articles_test.dart

import 'package:flutter_test/flutter_test.dart';

import 'package:biashara_yangu/models/article.dart';
import 'package:biashara_yangu/models/article_scanne.dart';
import 'package:biashara_yangu/models/conditionnement.dart';
import 'package:biashara_yangu/models/ligne_panier.dart';
import 'package:biashara_yangu/services/panier_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const Conditionnement carton = Conditionnement(
    id: 'c0000000-0000-0000-0000-00000000000a',
    produitId: 502,
    libelle: 'Carton de 12',
    quantiteUnitesBase: 12,
    prixVente: 5000,
    qrCodeId: 'c0000000-0000-0000-0000-0000000000ff',
  );

  const Article savon = Article(
    id: 501,
    nom: 'Savon',
    prixVente: 500,
    quantite: 100,
    uniteMesure: 'pièce',
  );
  const Article eau = Article(
    id: 502,
    nom: 'Eau cheers 600 ml',
    prixVente: 500,
    quantite: 200,
    uniteMesure: 'bouteille',
  );
  const Article sucre = Article(
    id: 503,
    nom: 'Sucre 1 kg',
    prixVente: 2500,
    quantite: 40,
    uniteMesure: 'paquet',
  );

  final PanierService panier = PanierService.instance;

  setUp(panier.vider);
  tearDown(panier.vider);

  test('3 articles distincts = 3 lignes de panier distinctes', () {
    panier.ajouterArticle(const ArticleScanne(article: savon), quantite: 2);
    panier.ajouterArticle(const ArticleScanne(article: eau), quantite: 3);
    panier.ajouterArticle(const ArticleScanne(article: sucre), quantite: 1);

    final List<LignePanier> lignes = panier.lignes;
    expect(lignes.length, 3, reason: 'aucune ligne ne doit être écrasée');
    expect(
      lignes.map((LignePanier l) => l.produitId).toSet(),
      <int>{501, 502, 503},
    );
    expect(lignes.map((LignePanier l) => l.cle).toSet().length, 3);
  });

  test('le total du panier additionne bien les trois articles', () {
    panier.ajouterArticle(const ArticleScanne(article: savon), quantite: 2);
    panier.ajouterArticle(const ArticleScanne(article: eau), quantite: 3);
    panier.ajouterArticle(const ArticleScanne(article: sucre), quantite: 1);

    // 2 × 500 + 3 × 500 + 1 × 2 500 = 5 000
    expect(panier.total(), 5000);
  });

  test('un article en deux formats garde deux lignes', () {
    panier.ajouterArticle(
      const ArticleScanne(article: eau, conditionnement: carton),
      quantite: 1,
    );
    panier.ajouterArticle(const ArticleScanne(article: eau), quantite: 2);
    panier.ajouterArticle(const ArticleScanne(article: savon), quantite: 1);

    final List<LignePanier> lignes = panier.lignes;
    expect(lignes.length, 3);
    expect(panier.lignesProduit(502).length, 2,
        reason: 'carton + bouteilles = deux lignes du même article');
    expect(panier.unitesBaseProduit(502), 14,
        reason: '1 carton de 12 + 2 bouteilles = 14 unités de base');
  });

  test('chaque ligne transporte ses unités de base et son format', () {
    panier.ajouterArticle(
      const ArticleScanne(article: eau, conditionnement: carton),
      quantite: 2,
    );
    panier.ajouterArticle(const ArticleScanne(article: savon), quantite: 3);

    final LignePanier cartonLigne =
        panier.lignes.firstWhere((LignePanier l) => l.produitId == 502);
    final LignePanier savonLigne =
        panier.lignes.firstWhere((LignePanier l) => l.produitId == 501);

    expect(cartonLigne.unitesBase, 24, reason: '2 cartons de 12');
    expect(cartonLigne.quantite, 2, reason: '2 unités vendues');
    expect(cartonLigne.conditionnementId, carton.id);
    expect(cartonLigne.total, 10000, reason: '2 × 5 000');

    expect(savonLigne.unitesBase, 3);
    expect(savonLigne.conditionnementId, isNull);
    expect(savonLigne.total, 1500);
  });
}

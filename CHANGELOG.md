# Changelog

Les changements visibles de Lucarne, version par version. La version et le numéro de build s'affichent dans
Lucarne › À propos de Lucarne, par exemple « Version 0.2.0 (202612021337) » : le build est la date et l'heure
UTC de sa fabrication.

## [0.3.2] – 2026-12-04

### Modifié

- **SSH** : la passphrase de la clé n’est plus enregistrée dans le trousseau ; elle est demandée à chaque connexion
  (seulement si la clé en a une). Celle qu’une 0.3.1 avait enregistrée est supprimée.

## [0.3.1] – 2026-12-02

Correctifs après une revue complète par de nouveaux relecteurs (utilisateur Studio 3T, designer, testeur, audit App Store).

### Corrigé – données

- **Éditeur JSON (⌘J), Dupliquer, Nouveau document** : le document s’affiche en syntaxe mongosh avec ses types
  (`NumberLong("5")`, `3.0`, `ISODate(…)`, `ObjectId(…)`) et l’ordre de ses champs ; « Mettre à jour » sans rien
  changer réécrit exactement le même document (avant : les Long devenaient des Int32, les 3.0 des 3, l’ordre changeait).
- **Modifier une cellule** garde le type numérique du champ (un NumberLong reste un NumberLong).
- **`_id` qui est un sous-document** : modification, suppression, copie et export fonctionnent (avant : rien n’était
  écrit, alors que l’app affichait un succès).
- **Filtre d’égalité sur un sous-document** (`{mid: {z: 1, a: 2}}`) : trouve les documents (avant : aucun).
- **Import CSV** : fonctionne de nouveau (chaque valeur devenait `{}`).
- **Gros documents** : import, collage et copie découpent les lots sous la limite de 16 Mo (avant : échec, ou plantage).
- **Index** : modifier un index pour le rendre unique sur des données en doublon rétablit l’index d’origine au lieu de
  le perdre ; le nom de l’index est conservé (plus de suffixe `_new`).
- **Copie de collection** : la cible est créée avec les options de la source (capped, validateur, collation…).
- **Export** : « toute la collection » n’applique plus la projection et le tri de la barre de requête ; une clé
  contenant un point s’exporte en CSV ; JSON Lines reste sur une ligne par document.
- **Collage en mode « garder »** : un `_id` 1 en Int32 et en Int64 sont bien reconnus comme le même document.
- **Cellules modifiées en attente** : elles ne disparaissent plus quand une autre écriture recharge la page.
- **Console** : ⌘↩ n’exécute plus les instructions suivantes quand un commentaire contient une apostrophe ; `$out` /
  `$merge` demandent confirmation et visent la bonne base ; `distinct` sur un tableau ; `updateOne` /
  `replaceOne` avec `upsert` et l’opérateur positionnel `$` ; « Ouvrir dans la table » garde la base et le `skip`.
- **Requêtes** : `ISODate()` sans argument, dates avec espace, dates impossibles refusées, options de regex de
  MongoDB, `Infinity`/`NaN`, `Timestamp`, `BinData`, `MinKey`/`MaxKey`, commentaires `//`. Explain applique le `skip`.

### Modifié

- **SSH** : la passphrase de la clé n’est demandée que si la clé en a une, et peut être gardée dans le trousseau.
- **Trousseau** : sur les builds App Store et TestFlight, les mots de passe passent au trousseau moderne de macOS :
  plus de demande « Autoriser l’accès au trousseau » à chaque connexion (une dernière fois par connexion pour migrer).
- **Tri** : un clic sur un en-tête trie toute la collection ; ⌥-clic trie seulement les documents affichés.
- **Menus** : nouveau menu Fichier (Nouvelle connexion ⌘N, Ouvrir ⌘O, Importer ⌘I, Exporter ⇧⌘E, Fermer ⌘W) et
  menu Aide ; ⌘← / ⌘→ pour changer de page.
- Les actions destructives restent visibles, grisées, quand elles sont désactivées dans les Réglages.
- Un bouton « Annuler l’écriture… » apparaît dans la barre d’état après chaque écriture.
- Boutons d’écriture avec libellés ; en-tête connexion › base › collection et badge PROD dans les éditeurs JSON ;
  un seul style de badge PROD ; couleurs de connexion plus lisibles ; Explain moins alarmiste ; état vide de
  l’historique ; tableaux Index et Schéma alignés ; la barre « Récents » laisse la largeur au filtre.
- Constructeur : un champ absent de l’échantillon est signalé, avec suggestion (`city` → `address.city`) ; les
  jetons `$in` gardent leur type ; le pied ne se chevauche plus.
- Carte : objets `{type, lat, lng}`, GeoJSON Feature/FeatureCollection, paires `[lng, lat]`, coordonnées en texte,
  WKT sur plusieurs lignes ; les coordonnées invalides sont comptées au lieu d’être ignorées en silence.
- App Store : manifeste de confidentialité et copyright « © 2026 ALLOHOUSTON ».

## [0.3.0] – 2026-12-02

### Ajouté

- **Progression de la connexion** : un panneau au centre de la fenêtre montre la connexion en cours (nom, chemin
  par le tunnel SSH, temps écoulé) avec **Annuler**. Si l'hôte ne répond pas au bout de 6 s, il rappelle de
  vérifier le réseau ou le VPN.
- **Hôte SSH injoignable** : l'échec arrive au bout du délai de connexion (10 s par défaut, ou celui de la
  connexion) avec un message clair : « Hôte SSH « … » injoignable (port 22) : vérifiez le réseau ou le VPN. »,
  ou « … refuse la connexion SSH » quand le port est fermé.
- **Modifications de cellules en attente** : une cellule modifiée et pas encore enregistrée est surlignée en
  jaune ; ⌘S enregistre tous les documents modifiés ; changer de page, d'onglet, de requête ou trier demande
  d'abord s'il faut les abandonner.
- **Réglages d'une connexion ouverte** : après un changement de lecture seule, d'URI, d'utilisateur, de tunnel ou
  de délais, Lucarne propose de reconnecter (une PROD passée en lecture seule n'est protégée qu'après).
- Retirer le mot de passe enregistré d'une connexion.
- Onglets : ⇧⌘] et ⇧⌘[ pour passer de l'un à l'autre ; un onglet d'aperçu (pas encore épinglé) a son titre en
  italique ; une collection déjà épinglée revient au premier plan au lieu d'ouvrir un second onglet.
- ⌫ supprime les documents sélectionnés (avec la confirmation habituelle).
- États vides : « Aucun document ne correspond à cette requête. », un indicateur pendant la lecture,
  historique des écritures vide, filtre de la barre latérale sans résultat.
- Écran d'accueil : les connexions récentes s'ouvrent au clavier (Tab, Entrée).

### Modifié

- **Journal** : une copie ou un import n'écrit plus qu'une seule opération de journal (restaurable d'un coup), au
  lieu d'une par lot. Une copie vers la production qui remplacerait plus de documents que le plafond du journal
  demande d'abord confirmation.
- Changer d'onglet ou lancer une autre requête arrête sur le serveur celle qui tournait encore.
- Compter compte la requête affichée (la dernière exécutée), avec un délai maximal de 30 s.
- Un champ de requête invalide est entouré de rouge, avec l'erreur en infobulle (ligne et colonne).
- La Limite refuse une valeur qui n'est pas un nombre ≥ 1 ; une agrégation coupée par la Limite le dit.
- L'éditeur de requête multi-ligne (⌥⌘E) ne vide plus Projection et Tri quand l'un est invalide.
- Une requête récente remplace les champs de façon annulable (⌘Z).
- « Ouvrir dans la table » depuis la console ouvre un nouvel onglet.
- Un clic simple sur une collection l'ouvre tout de suite ; rafraîchir une base garde la sélection.
- Nouvelle connexion depuis l'accueil : rangée hors dossier, pas dans celui de la dernière utilisée.
- Réglages : activer les opérations destructives demande confirmation ; changer de langue propose de
  relancer ; les délais affichent leur vraie valeur par défaut. Fenêtres Schéma et Licences : position retenue.
- « Step Into » devient « Entrer dans … ». VoiceOver annonce PROD, lecture seule et le nombre de documents.

### Corrigé

- Explain ne se lance plus deux fois sur un double clic.
- Coller des documents en remplacement au-delà du plafond du journal propose de continuer au lieu d'une erreur.

## [0.2.0] – 2026-12-02

### Ajouté

- **Copier-coller de collections** : sélectionner plusieurs collections dans la barre latérale (⌘-clic), ⌘C,
  puis ⌘V sur une autre base, de la même connexion ou d'une autre.
  - En cas de nom déjà pris, une fenêtre demande quoi faire : ajouter à la collection existante (en gardant ou
    en remplaçant les documents au même `_id`), remplacer la collection, copier sous un autre nom, ou ne pas la
    copier, avec l'option « Appliquer aux collisions suivantes ».
  - Les copies, index compris, se suivent dans un panneau « Opérations » sous l'arbre : progression, temps
    écoulé, résultat et Annuler. Menu Fenêtre › Afficher les opérations pour le rouvrir.
  - Vers une base de production : bandeau rouge, avertissements, puis le nom de la base à taper avant la copie.
  - Copie rapide des grosses collections : lots de 1 000 documents ou 8 Mo, lecture du lot suivant pendant
    l'écriture.
- **Import de connexions** : une connexion dont le nom ou le dossier contient `prod` ou `production` est
  importée avec le marqueur Production.
- **Fenêtre de connexion** : toute modification affiche « Modifications non enregistrées » et fait
  d'Enregistrer le bouton bleu (Entrée enregistre) ; changer de connexion, fermer ou quitter demande d'abord
  s'il faut enregistrer.
- **Menu Fenêtre** : Réduire (⌘M), Zoom, Plein écran (⌃⌘F), Afficher les opérations. « Gérer les
  connexions… » a le raccourci ⇧⌘K. ⌘W ferme l'onglet dans la fenêtre principale, sinon la fenêtre devant.

### Modifié

- « Dupliquer la collection » copie aussi les index, avec sa progression dans le panneau Opérations.
- Explain tient compte du tri et de la projection, comme Exécuter.
- La molette de la souris charge aussi la suite des résultats, pas seulement le trackpad.
- Le filtre de la barre latérale cherche dans toutes les bases, même jamais dépliées.
- L'historique de la console est propre à chaque connexion, et ⌥↑ / ⌥↓ ne remplace plus le texte en cours de
  façon irréversible.
- Les textes de l'app vouvoient partout ; une seule formule pour confirmer en production : « Production : tapez
  « base » pour confirmer. »

### Corrigé

- **Données**
  - « Dupliquer la collection » remplaçait sans prévenir une collection du même nom : c'est maintenant refusé.
  - Une agrégation avec `$out` ou `$merge` écrivait sans confirmation, même en production ou en lecture seule.
  - Deux éditeurs JSON ouverts en même temps s'écrasaient : « Mettre à jour » pouvait écrire le texte de
    l'autre fenêtre.
  - Un JSON invalide fermait l'éditeur et perdait le texte tapé.
  - Renommer ou dupliquer une collection en production demande le nom de la base.
  - Supprimer un document nomme le document et sa collection ; Entrée répond Annuler. Modifier une cellule
    avec plusieurs lignes sélectionnées n'applique plus à toutes sur Entrée.
  - Une connexion en lecture seule ne propose plus de modification (menus, boutons, cellules).
  - Restaurer depuis l'historique un lot au-delà du plafond du journal est de nouveau possible.
- **Fenêtres et clavier**
  - Entrée valide de nouveau les fenêtres Export, Import, Coller, Index, l'éditeur JSON et la fenêtre de
    collision ; dans Filtre, Projection, Tri et Limite, Entrée lance la requête, Échap l'arrête.
  - Les boutons de la fenêtre de collision et de la fenêtre « Tester » ne répondaient plus (bip).
  - La confirmation « Quitter » pouvait s'ouvrir derrière la fenêtre et bloquer l'app.
  - Les menus sont désactivés quand ils ne peuvent rien faire, ou quand une fenêtre est ouverte par-dessus.
- **Connexions**
  - Une nouvelle connexion connectée sans « Enregistrer » est gardée ; si la connexion échoue, la fiche revient
    avec ce qui avait été tapé.
  - Supprimer une connexion ou un dossier demande confirmation.
  - Déconnecter demande confirmation quand des onglets vont se fermer.
- **Requêtes et console**
  - Une règle incomplète du constructeur est signalée et n'est plus ignorée en silence ; ⌘Z annule les
    changements de règles.
  - La confirmation d'écriture de la console nomme la base réellement écrite.
  - Les compteurs de la barre latérale et du pied de tableau se mettent à jour après une écriture.

## [0.1.0] – 2026-12-01

Premier build distribué par TestFlight.

- Connexions : dossiers, couleurs, marqueurs Production et Lecture seule, tunnels SSH par clé, TLS et Atlas,
  test pas à pas, import depuis Studio 3T et Compass, mots de passe dans le trousseau.
- Résultats en table, en arbre et sur une carte (données GeoJSON, WKT ou paires de coordonnées) ; sous-documents
  dépliés en colonnes ; tri par colonne ou sur toute la collection ; chargement de la suite en tirant en bas.
- Requêtes : filtre, projection, tri et limite, constructeur visuel synchronisé avec le texte, requêtes
  récentes et enregistrées, éditeur d'agrégation, Explain lisible, analyse de schéma.
- Console JavaScript façon mongosh, résultats en table.
- Écritures journalisées et restaurables depuis l'historique ; confirmation par le nom de la base en
  production ; opérations destructives désactivées par défaut.
- Export CSV, Excel, JSON, JSON Lines et BSON ; import JSON, JSON Lines, CSV et BSON ; copie vers une autre
  collection ; index (création, modification, masquage).

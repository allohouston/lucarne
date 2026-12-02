# Changelog

Les changements visibles de Lucarne, version par version. La version et le numéro de build s'affichent dans
Lucarne › À propos de Lucarne, par exemple « Version 0.2.0 (202612021337) » : le build est la date et l'heure
UTC de sa fabrication.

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

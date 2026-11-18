# Fiche App Store : brouillons à relire

Brouillon P5-07, à valider par Victor. Les limites de longueur sont celles d'App Store Connect et chaque texte les respecte. Le mot « MongoDB » reste un usage descriptif, jamais le nom de l'app ; la mention de marque figure en fin de description.

## Nom et sous-titre (30 caractères max chacun)

| | Français | English |
| --- | --- | --- |
| Nom | Lucarne | Lucarne |
| Sous-titre | Client MongoDB natif et sûr | Native, safe MongoDB client |

## Texte promotionnel (170 caractères max)

- **FR :** Parcourez et modifiez vos bases MongoDB dans une vraie app Mac. Chaque écriture est enregistrée avant d'être envoyée : une erreur sur la prod se rattrape en un clic.
- **EN :** Browse and edit your MongoDB databases in a real Mac app. Every write is recorded before it is sent, so a mistake on production can be undone in one click.

## Mots-clés (100 caractères max, séparés par des virgules)

- **FR :** mongodb,mongo,base de données,nosql,json,ssh,tunnel,requête,agrégation,index,export,csv,développeur
- **EN :** mongodb,mongo,database,nosql,json,bson,ssh,tunnel,query,aggregation,index,export,csv,developer

## Description

### Français

Lucarne est un client MongoDB natif pour Mac, pensé pour les développeurs qui travaillent sur de vraies bases, prod comprise.

**Lire vite**
- Les documents s'affichent en table ou en arbre. Les sous-documents se déplient en colonnes, et un tableau s'ouvre comme une table.
- Le filtre, la projection et le tri s'écrivent en syntaxe shell : ObjectId("…"), ISODate("…"), /regex/i.
- Un éditeur d'agrégation multiligne propose des modèles d'étapes.
- Explain lisible : l'index utilisé ou le parcours complet de la collection, les documents examinés et renvoyés, le temps.

**Écrire sans peur**
- Chaque mise à jour, remplacement ou suppression est enregistré dans un journal local avant d'être envoyé. Un document ou un lot entier se restaure depuis l'historique.
- Une connexion marquée Production demande de taper le nom de la base avant toute écriture en masse.
- Une connexion peut être ouverte en lecture seule.
- Les cellules s'éditent avec le bon type : date, Int32, Int64, Double, ObjectId.

**Se connecter partout**
- Tunnels SSH par clé RSA ou ed25519, avec vérification de la clé d'hôte et lecture de ~/.ssh/config.
- mongodb+srv, TLS avec certificat CA, URI collée.
- Test de connexion pas à pas : DNS, TCP, SSH, authentification, ping.
- Import de vos connexions existantes : export Studio 3T ou MongoDB Compass, liste d’URI.

**Et aussi**
- Export JSON (Extended JSON relaxed ou canonique) et CSV, en flux, sans tout charger en mémoire.
- Copier-coller de documents entre connexions, types conservés.
- Gestion des index : créer, masquer, supprimer.
- En français et en anglais.

Lucarne ne collecte aucune donnée. Elle ne parle qu'aux serveurs que vous configurez.

MongoDB est une marque déposée de MongoDB, Inc. Lucarne n'est ni affiliée à MongoDB, Inc., ni approuvée par elle.

### English

Lucarne is a native MongoDB client for the Mac, made for developers who work on real databases, production included.

**Read fast**
- Documents show as a table or a tree. Subdocuments expand into columns, and an array opens as a table.
- Filter, projection and sort are written in shell syntax: ObjectId("…"), ISODate("…"), /regex/i.
- A multi-line aggregation editor with stage templates.
- Readable explain: the index used or the full collection scan, documents examined and returned, time.

**Write without fear**
- Every update, replace or delete is recorded in a local journal before it is sent. Restore one document or a whole batch from the history.
- A connection marked Production asks you to type the database name before any bulk write.
- Open any connection read-only.
- Cells are edited with their type: date, Int32, Int64, Double, ObjectId.

**Connect anywhere**
- SSH tunnels with RSA or ed25519 keys, host key verification, and ~/.ssh/config.
- mongodb+srv, TLS with a CA certificate, pasted URIs.
- Step-by-step connection test: DNS, TCP, SSH, authentication, ping.
- Import your existing connections: Studio 3T or MongoDB Compass exports, URI lists.

**And more**
- Export to JSON (relaxed or canonical Extended JSON) and CSV, streamed, without loading everything in memory.
- Copy and paste documents between connections, types preserved.
- Index management: create, hide, drop.
- In English and French.

Lucarne collects no data. It only talks to the servers you configure.

MongoDB is a registered trademark of MongoDB, Inc. Lucarne is not affiliated with or endorsed by MongoDB, Inc.

## Notes de version 1.0

- **FR :** Première version.
- **EN :** First release.

## Politique de confidentialité (à publier à l'URL de confidentialité)

### Français

Lucarne ne collecte, ne transmet et ne vend aucune donnée personnelle.

- L'app se connecte uniquement aux serveurs MongoDB et SSH que vous configurez. Aucun serveur d'ALLOHOUSTON n'est contacté.
- Vos connexions, l'historique de vos requêtes, le journal des écritures et les empreintes des clés d'hôte SSH restent sur votre Mac, dans le dossier de l'app.
- Les mots de passe sont rangés dans le trousseau macOS. Les passphrases de clé SSH ne sont pas enregistrées.
- Les fichiers que vous choisissez (clé SSH, certificat, export) ne sont lus ou écrits que lorsque vous les sélectionnez.
- L'app ne contient ni publicité, ni mesure d'audience, ni rapport de plantage envoyé à un tiers.

Contact : [adresse de support à définir].

### English

Lucarne does not collect, transmit or sell any personal data.

- The app only connects to the MongoDB and SSH servers you configure. No ALLOHOUSTON server is contacted.
- Your connections, query history, write journal and SSH host key fingerprints stay on your Mac, in the app's folder.
- Passwords are stored in the macOS Keychain. SSH key passphrases are not saved.
- Files you choose (SSH key, certificate, export) are only read or written when you select them.
- The app has no ads, no analytics, and sends no crash reports to third parties.

Contact: [support address to be defined].

## Questionnaire de confidentialité (App Privacy)

- **Collectez-vous des données depuis cette app ?** Non. Rien n'est envoyé à ALLOHOUSTON ni à un tiers, donc l'étiquette est « Aucune donnée collectée ».
- Une donnée qui ne sort jamais de l'appareil ne compte pas comme collectée, au sens d'Apple : c'est le cas des favoris, du journal et du trousseau.
- Ni suivi (tracking) ni SDK tiers d'analyse.

## Chiffrement (export compliance), à vérifier avant soumission

- L'app utilise du chiffrement : TLS vers MongoDB et SSH, via des bibliothèques tierces (swift-crypto/BoringSSL, swift-nio-ssl, Citadel), et pas seulement les API d'Apple.
- **Réponse probable :** oui, l'app utilise du chiffrement, et elle relève d'une exemption (protocoles standard pour un canal sécurisé, produit grand public). C'est à confirmer.
- **À vérifier :** des bibliothèques de chiffrement non fournies par Apple peuvent demander une déclaration, notamment la déclaration de mise sur le marché auprès de l'ANSSI pour la France. Fixer ensuite `ITSAppUsesNonExemptEncryption` dans l'Info.plist selon la réponse retenue.
- Ce n'est pas un avis juridique.

## À fournir par Victor (V-5)

- URL de support et URL de la politique de confidentialité.
- Icône.
- Captures dans les deux langues, en 2880 × 1800 de préférence. Pour basculer la langue : Réglages › Langue, puis relancer l'app.
- Catégorie : Outils de développement. Catégorie secondaire possible : Productivité.

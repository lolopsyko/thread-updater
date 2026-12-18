<p align="center"><img src="docs/icon.png" width="128" alt=""></p>

# Thread Updater

*Mises à jour de firmware pour objets IKEA Matter — anciennement « IKEA Connect ».*

Petite app macOS (SwiftUI, ~700 Ko, aucune dépendance) pour mettre à jour le firmware des objets
**IKEA Matter-over-Thread** appairés directement à Apple Maison, sans hub DIRIGERA.

*A small macOS app that updates the firmware of IKEA Matter-over-Thread devices paired to Apple Home
without a DIRIGERA hub: it joins as an extra Matter controller, checks the CSA's DCL for new firmware and
acts as the OTA provider.*

> [!WARNING]
> Projet personnel, **non affilié à IKEA**, ni à Apple ou à la Connectivity Standards Alliance.
> « IKEA » est une marque d'Inter IKEA Systems B.V. Mettre à jour un firmware comporte toujours un risque :
> utilisation à vos risques (voir la [licence](LICENSE)).

## Fonctionnement

1. L'app devient un **contrôleur Matter supplémentaire** (multi-admin) : l'objet reste dans Apple Maison.
2. Elle lit la version du firmware (cluster *Basic Information*).
3. Elle la compare au **registre officiel Matter (DCL de la CSA)**, où IKEA publie ses firmwares.
4. Si une mise à jour existe : téléchargement depuis `ota.matter.ikea.com`, vérification SHA-256 et de
   l'en-tête OTA, puis l'app joue le rôle de **fournisseur OTA** : elle prévient l'objet, qui vient
   chercher le fichier (BDX), l'installe et redémarre.

Le firmware installé est celui publié par IKEA dans le registre officiel : l'app ne le modifie pas.

## Prérequis

- macOS 15.4 ou plus récent, Xcode (pour compiler).
- Un **routeur de bordure Thread** sur le même réseau local que le Mac : HomePod mini, Apple TV 4K,
  ou hub d'une autre marque (Aqara Hub M200…). Le Mac n'a pas de radio Thread : il passe par ce routeur.
- Pas de réseau invité, de VLAN séparé ni de VPN entre le Mac et le routeur.

## Installation

    git clone https://github.com/lolopsyko/thread-updater.git
    cd thread-updater
    ./build-app.sh
    cp -R build/ThreadUpdater.app /Applications/

L'app est signée localement (signature ad hoc), pas notariée : au premier lancement, faites
clic droit → **Ouvrir**. macOS demande aussi l'accès au réseau local : acceptez-le.

## Ajouter un objet

Maison (iPhone) → objet → Réglages → **Activer le mode de jumelage** → copier le code → coller dans l'app (bouton +).

## Suivi d'une mise à jour

- **Journal** (bouton de la barre d'outils ou ⇧⌘L) : chaque étape (annonce, demande du firmware,
  transfert, installation, redémarrage) et chaque problème. Fichier complet : `journal.log`.
- **Reprise automatique** : si l'app est quittée ou plante pendant une mise à jour, elle la reprend
  au lancement suivant (`pending-updates.json`).
- **L'objet n'est pas dérangé** pendant le transfert ; il n'est interrogé que s'il reste silencieux
  plus de 2 min pendant l'installation. Un transfert coupé est relancé après une pause croissante
  (5 s → 2 min), avec abandon après 10 coupures d'affilée sans progrès, 30 min d'installation sans
  nouvelles, ou 3 h au total.
- Avant l'envoi, l'en-tête du firmware est vérifié (fabricant, produit, versions applicables).

## Confort

- **Progression détaillée** : pourcentage, débit, temps restant estimé ; « En pause » (en orange)
  quand l'objet ne demande plus de blocs depuis 30 s.
- **Tout mettre à jour** (barre du bas, dès 2 mises à jour) : les objets passent un par un ;
  chaque objet en attente peut être retiré de la file (✕).
- **Notifications macOS** : fin de mise à jour, échec, et nouvelles mises à jour disponibles.
- **Vérification quotidienne** tant que l'app est ouverte, et nombre de mises à jour sur l'icône du Dock.

## Bon à savoir

- Les boutons et capteurs sur pile dorment : appuyez sur un de leurs boutons si l'app les attend.
  Leur transfert prend 10 à 30 min ; **laissez l'app ouverte** pendant ce temps (la quitter relance
  le transfert depuis le début).
- Si un transfert cale toujours, rapprochez l'objet du routeur Thread, puis retirez et remettez sa pile
  pour qu'il s'y rattache directement.
- Chaque objet accepte un nombre limité de contrôleurs (~5). « Retirer » dans l'app libère la place.
- L'app utilise l'identifiant fabricant de test Matter (`0xFFF1`) réservé aux contrôleurs non certifiés.
- Données locales : `~/Library/Application Support/ThreadUpdater/` (clés du fabric Matter, liste des
  objets, cache des firmwares, journal, mises à jour en cours). Rien n'est envoyé ailleurs que vers
  le registre DCL et le serveur de firmwares d'IKEA.

## Développement

    swift test          # tests de la logique (en-tête OTA, BDX, versions, suivi des mises à jour)
    swift Resources/make-icon.swift   # régénère l'icône

Le code est séparé en deux : `Sources/ThreadUpdaterCore` (logique pure, testée) et
`Sources/ThreadUpdater` (app SwiftUI et dialogue Matter via `Matter.framework`).

## Licence

[MIT](LICENSE)

<div align="center">

<img src="icon.png" width="112" alt="Icône DualStream">

# DualStream

### Le Remote Play PlayStation, repensé nativement pour le Mac.

Jouez à votre PS5 et PS4 sur n'importe quel Mac Apple Silicon ou Intel : décodage matériel,<br>correction d'erreurs en temps réel et prise en charge complète de la DualSense.

[![Dernière version](https://img.shields.io/github/v/release/Nadhir-BM/DualStream?label=version&color=6E56CF&style=flat-square)](https://github.com/Nadhir-BM/DualStream/releases/latest)
[![Téléchargements](https://img.shields.io/github/downloads/Nadhir-BM/DualStream/total?label=t%C3%A9l%C3%A9chargements&color=2EA043&style=flat-square)](https://github.com/Nadhir-BM/DualStream/releases)
![macOS 13+](https://img.shields.io/badge/macOS-13%2B-111111?style=flat-square&logo=apple&logoColor=white)
![Apple Silicon et Intel](https://img.shields.io/badge/Apple_Silicon_%2B_Intel-natif-1F6FEB?style=flat-square)
![Swift](https://img.shields.io/badge/Swift-SwiftUI-F05138?style=flat-square&logo=swift&logoColor=white)
[![Licence : AGPL-3.0](https://img.shields.io/badge/licence-AGPL--3.0-informational?style=flat-square)](LICENSE)

<a href="https://github.com/Nadhir-BM/DualStream/releases/latest"><img src="https://img.shields.io/badge/T%C3%A9l%C3%A9charger_pour_Mac-6E56CF?style=for-the-badge&logo=apple&logoColor=white" alt="Télécharger pour Mac" height="40"></a>

<sub>Gratuit · Open source · App native Apple Silicon et Intel · Aucune dépendance</sub>

[Fonctionnalités](#fonctionnalités) · [Captures](#captures-décran) · [Installation](#installation) · [Premiers pas](#premiers-pas) · [FAQ](#faq) · [English](README.md)

<br>

<img src="assets/screenshots/fr/home.png" width="860" alt="Accueil de DualStream : bouton Jouer, consoles et amis connectés">

</div>

<br>

## Fonctionnalités

<table>
<tr>
<td width="33%" valign="top">

**▶ Un clic pour jouer**<br>
<sub>DualStream sort la console du mode repos, attend qu'elle soit prête et lance la session. Le bouton <b>Jouer</b> de l'accueil lance la dernière console jouée.</sub>

</td>
<td width="33%" valign="top">

**⚡ Fluide, même en Wi-Fi**<br>
<sub>La correction d'erreurs Reed-Solomon reconstruit les paquets perdus en temps réel, et la qualité s'adapte à votre connexion. AirDrop est coupé pendant le jeu pour éviter les micro-coupures Wi-Fi.</sub>

</td>
<td width="33%" valign="top">

**🖥 Décodage matériel**<br>
<sub>HEVC, HEVC HDR10 et H.264 décodés par la puce du Mac et affichés avec Metal : faible latence, faible consommation, ventilateurs silencieux.</sub>

</td>
</tr>
<tr>
<td width="33%" valign="top">

**🎮 DualSense complète**<br>
<sub>Vibrations, gâchettes adaptatives, barre lumineuse, pavé tactile et capteurs de mouvement. DualShock 4, Xbox et les autres manettes reconnues par macOS fonctionnent aussi, en filaire ou en Bluetooth.</sub>

</td>
<td width="33%" valign="top">

**⌨️ Clavier & souris**<br>
<sub>Attribuez chaque bouton sur une manette interactive, réglez les sticks et enregistrez plusieurs profils.</sub>

</td>
<td width="33%" valign="top">

**🔍 FSR 1 & MetalFX**<br>
<sub>Agrandissement et netteté avec AMD FidelityFX Super Resolution 1 (tous les Mac) ou Apple MetalFX, jusqu'à la résolution native de votre écran.</sub>

</td>
</tr>
<tr>
<td width="33%" valign="top">

**🚀 Génération d'images**<br>
<sub>DualStream Motion Flow (flux optique Metal, tous les Mac) ou l'interpolation d'Apple (macOS 26) : un jeu à 30 FPS affiché à 60 FPS.</sub>

</td>
<td width="33%" valign="top">

**🌐 Jouez de partout**<br>
<sub>Connectez votre compte PlayStation : vos consoles apparaissent automatiquement et restent joignables via Internet.</sub>

</td>
<td width="33%" valign="top">

**🔄 Mises à jour automatiques**<br>
<sub>Les nouvelles versions s'installent en un clic, après vérification de leur signature. Vos consoles et réglages sont conservés.</sub>

</td>
</tr>
<tr>
<td width="33%" valign="top">

**💬 Amis et chats**<br>
<sub>Vos amis PlayStation connectés sur l'accueil, et vos chats dans un panneau. En lecture seule, avec une connexion séparée.</sub>

</td>
<td width="33%" valign="top">

**🎚 L'image en un clic**<br>
<sub>Automatique, Réactif ou Belle image, ou choisissez votre jeu. Tous les réglages techniques restent en mode Avancé.</sub>

</td>
<td width="33%" valign="top">

**🎨 Votre couleur**<br>
<sub>Cinq icônes : le fond, les boutons et les contours suivent celle que vous choisissez.</sub>

</td>
</tr>
</table>

Qualité d'image, profils et panneau de diagnostic en jeu en détail : **[VIDEO_QUALITY.fr.md](VIDEO_QUALITY.fr.md)**.

## Captures d'écran

<table>
<tr>
<td width="50%"><img src="assets/screenshots/fr/chat.png" alt="Chats PlayStation"><p align="center"><sub><b>Chat</b> · vos chats et amis PlayStation, en lecture seule</sub></p></td>
<td width="50%"><img src="assets/screenshots/fr/controls.png" alt="Touches clavier et souris"><p align="center"><sub><b>Manette</b> · chaque bouton au clavier et à la souris</sub></p></td>
</tr>
<tr>
<td width="50%"><img src="assets/screenshots/fr/video.png" alt="Image et fluidité"><p align="center"><sub><b>Image et fluidité</b> · une carte à choisir, rien de technique</sub></p></td>
<td width="50%"><img src="assets/screenshots/fr/performance.png" alt="Cartes de jeux"><p align="center"><sub><b>Cartes de jeux</b> · GTA VI, Call of Duty, Les Sims 4</sub></p></td>
</tr>
<tr>
<td width="50%"><img src="assets/screenshots/fr/consoles.png" alt="Liste des consoles"><p align="center"><sub><b>Consoles</b> · réveil, association et jeu</sub></p></td>
<td width="50%"><img src="assets/screenshots/fr/appearance.png" alt="Langue et icône"><p align="center"><sub><b>Langue & Style</b> · cinq icônes, toute l'app suit leur couleur</sub></p></td>
</tr>
<tr>
<td width="50%"><img src="assets/screenshots/fr/audio.png" alt="Réglages audio"><p align="center"><sub><b>Audio</b> · volume, casque, microphone</sub></p></td>
<td width="50%"><img src="assets/screenshots/fr/network.png" alt="Réglages réseau"><p align="center"><sub><b>Réseau</b> · test de connexion, débit, coupure d'AirDrop</sub></p></td>
</tr>
</table>

<p align="center"><a href="assets/demo/dualstream-demo.mp4">▶ Voir la démo de 30 secondes</a></p>

## Configuration requise

| | |
|---|---|
| **Mac** | Apple Silicon (M1 ou plus récent), ou Intel (2017 ou plus récent ; pas encore testé sur un vrai Mac Intel) |
| **macOS** | 13 Ventura ou plus récent · l'interpolation d'Apple nécessite macOS 26 |
| **Console** | PS5 ou PS4 avec le Remote Play activé |
| **Réseau** | Même réseau local, ou compte PlayStation pour jouer via Internet · Ethernet recommandé |

## Installation

1. Téléchargez **`DualStream-vX.Y.Z.dmg`** depuis la [dernière version](https://github.com/Nadhir-BM/DualStream/releases/latest).
2. Ouvrez le DMG et glissez **DualStream** dans **Applications**.
3. Premier lancement : DualStream n'est pas distribuée par l'App Store, donc **clic droit sur l'app → Ouvrir**, puis confirmez.

> [!TIP]
> Si macOS la bloque encore, allez dans **Réglages Système → Confidentialité et sécurité** et cliquez sur **Ouvrir quand même**.
> Mise à jour ? Remplacez l'app dans Applications : vos consoles et réglages sont conservés.

Guide pas à pas avec la configuration de la console et le dépannage : **[INSTALL.fr.md](INSTALL.fr.md)**.

## Premiers pas

À faire une seule fois, environ deux minutes :

| | Dans DualStream | Sur la console |
|:-:|---|---|
| **1** | **Réglages** → **Compte PSN** → connexion avec PlayStation | — |
| **2** | **Réglages** → **Consoles** → **Associer (PIN)** | Paramètres → Système → Remote Play → **Lier un appareil** |
| **3** | Saisissez le code à 8 chiffres | — |

Ensuite, il suffit de cliquer sur **Jouer**. L'interface passe du français à l'anglais dans **Réglages → Langue & Style**.

> [!NOTE]
> Pour un flux le plus fluide possible, branchez la console en **Ethernet** et utilisez le **Wi-Fi 5 GHz / Wi-Fi 6** sur le Mac. Pendant le jeu, la barre du stream affiche les FPS, le débit et les pertes de paquets.

## FAQ

<details>
<summary><b>Ma console n'apparaît pas</b></summary>
<br>

Vérifiez que le Mac et la console sont sur le même réseau, que la console est allumée ou en mode repos, et que le **Remote Play** y est activé. Vous pouvez aussi l'ajouter par son adresse avec **IP Manuelle**.
</details>

<details>
<summary><b>La console ne sort pas du mode repos</b></summary>
<br>

Sur la console : **Paramètres → Système → Économie d'énergie → Fonctionnalités disponibles en mode repos**, puis activez **Rester connecté à Internet** et **Activer l'allumage de la PS5 depuis le réseau**.
</details>

<details>
<summary><b>L'image saccade ou se pixelise</b></summary>
<br>

Choisissez **Automatique** dans **Réglages → Image et fluidité**. Sur une connexion faible, passez en **Avancé** et choisissez **Flux pour Wi-Fi faible / instable** dans **Vidéo**. Un câble Ethernet reste la solution la plus efficace.
</details>

<details>
<summary><b>La mise à jour automatique ne fonctionne pas</b></summary>
<br>

Téléchargez la dernière version sur la [page des versions](https://github.com/Nadhir-BM/DualStream/releases/latest) et remplacez l'app dans **Applications**. Vos consoles et réglages sont conservés.
</details>

<details>
<summary><b>Où sont enregistrés mes réglages ?</b></summary>
<br>

Dans `~/Library/Application Support/DualStream/`, lisible uniquement par votre compte macOS. Votre connexion PSN et les clés d'association des consoles ne quittent pas votre Mac, sauf pour communiquer avec PlayStation et vos consoles.
</details>

## Sous le capot

| Module | Langage | Rôle |
|---|---|---|
| `DualStreamCrypto` | C (`-O3`, NEON) | Correction d'erreurs Reed-Solomon de Cauchy, ECDH secp256k1, réglage temps réel des sockets |
| `DualStreamKit` | Swift | Protocole Takion, assemblage des images, audio Opus, découverte, association, PSN |
| `DualStream` | SwiftUI | Interface, décodage VideoToolbox, rendu Metal (FSR 1, MetalFX, génération d'images), manettes, mises à jour |

La réception se fait sans allocation : les paquets sont déchiffrés sur place, les images assemblées dans des tampons réutilisés puis décodées par VideoToolbox en textures Metal, sans copie.

<details>
<summary><b>Compiler depuis les sources</b></summary>
<br>

Nécessite macOS 14+ et Xcode 15+ pour compiler. L'app fonctionne à partir de macOS 13, sur Apple Silicon et Intel.

```bash
# Lancer les tests
swift test

# Build Release, DMG et ZIP
./Scripts/build_dmg.sh 1.0.7
```
</details>

## Contribuer

Les signalements de bugs et suggestions sont les bienvenus dans les [Issues](https://github.com/Nadhir-BM/DualStream/issues). Indiquez votre modèle de Mac, la version de macOS, le modèle de console et, si possible, le journal de l'onglet **Diagnostic**.

## Licence

DualStream est un logiciel libre sous **[GNU Affero General Public License v3.0](LICENSE)**. Vous pouvez l'utiliser, l'étudier, le partager et le modifier ; si vous distribuez une version modifiée ou la proposez comme service en ligne, vous devez publier son code source sous la même licence.

Le code du protocole Remote Play est un portage en Swift de parties de [chiaki-ng](https://github.com/streetpea/chiaki-ng) (AGPL-3.0). Les shaders FSR 1 proviennent d'AMD FidelityFX (MIT). Voir [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

<br>

<div align="center">
<sub>DualStream est un projet indépendant, ni affilié ni approuvé par Sony Interactive Entertainment.<br>PlayStation, PS4, PS5 et DualSense sont des marques de Sony Interactive Entertainment Inc.</sub>
</div>

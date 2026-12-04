<div align="center">

<img src="docs/icon.png" width="128" alt="Icône DualStream">

# DualStream

**Jouez à votre PS5 et PS4 sur votre Mac, en toute fluidité.**

Application Remote Play 100 % native pour macOS (Swift / SwiftUI), optimisée Apple Silicon.

[![Dernière version](https://img.shields.io/github/v/release/Nadhir-BM/DualStream?label=version&color=6E56CF&style=for-the-badge)](https://github.com/Nadhir-BM/DualStream/releases/latest)
[![Téléchargements](https://img.shields.io/github/downloads/Nadhir-BM/DualStream/total?color=2EA043&style=for-the-badge)](https://github.com/Nadhir-BM/DualStream/releases)
![macOS 14+](https://img.shields.io/badge/macOS-14%2B-000000?style=for-the-badge&logo=apple&logoColor=white)
![Apple Silicon](https://img.shields.io/badge/Apple_Silicon-M1%20→%20M4-1F6FEB?style=for-the-badge)

<br>

<a href="https://github.com/Nadhir-BM/DualStream/releases/latest">
  <img src="https://img.shields.io/badge/⬇%20Télécharger%20pour%20Mac-Dernière%20version-6E56CF?style=for-the-badge" alt="Télécharger DualStream" height="44">
</a>

<sub>Fichier .dmg • gratuit • aucune dépendance à installer</sub>

</div>

---

## ✨ Pourquoi DualStream ?

<table>
<tr>
<td width="50%" valign="top">

### 🎮 Un seul bouton : Jouer
DualStream réveille votre console si elle est en repos, attend qu'elle soit prête et lance la partie. Votre dernière console apparaît toujours en premier avec **Reprendre**.

</td>
<td width="50%" valign="top">

### ⚡ Fluide, même en Wi-Fi
Correction d'erreurs en temps réel, aucune image figée après une perte de paquet, et une qualité choisie automatiquement selon votre connexion (Ethernet ou Wi-Fi).

</td>
</tr>
<tr>
<td width="50%" valign="top">

### 🖥️ Décodage matériel Apple
HEVC, HEVC HDR10 et H.264 décodés par la puce de votre Mac : faible latence, faible consommation, ventilateurs silencieux.

</td>
<td width="50%" valign="top">

### 🕹️ DualSense complète
Vibrations, gâchettes adaptatives, barre lumineuse, pavé tactile… ou jouez au clavier et à la souris.

</td>
</tr>
<tr>
<td width="50%" valign="top">

### 🔐 Connexion PSN intégrée
Connectez-vous à votre compte PlayStation directement dans l'app. Vos consoles liées au compte s'affichent automatiquement.

</td>
<td width="50%" valign="top">

### 🔄 Mises à jour automatiques
DualStream vous prévient quand une nouvelle version sort et l'installe en un clic. Vos consoles associées sont conservées.

</td>
</tr>
<tr>
<td width="50%" valign="top">

### 🚀 Génération d'images
Deux technologies au choix : **DualStream Motion Flow** (flux optique Metal, tous les Mac) ou l'interpolation d'**Apple** (Metal + Neural Engine, macOS 26). Un flux 30 FPS affiché à 60 FPS, ou 60 → 120 FPS sur écran 120 Hz.

</td>
<td width="50%" valign="top">

### 🔍 AMD FSR & MetalFX
Agrandissement et netteté avec **AMD FidelityFX Super Resolution 1** (tous les Mac) ou **Apple MetalFX Upscaling**, jusqu'à la résolution native de votre écran.

</td>
</tr>
</table>

---

## 🚀 Installation

1. **Téléchargez** le fichier `DualStream-vX.Y.Z.dmg` depuis la [dernière version](https://github.com/Nadhir-BM/DualStream/releases/latest).
2. **Ouvrez le DMG** et glissez **DualStream** dans le dossier **Applications**.
3. **Premier lancement** : l'app n'étant pas distribuée par l'App Store, faites **clic droit → Ouvrir** sur DualStream, puis **Ouvrir**.
   <br><sub>Si macOS bloque quand même : Réglages Système → Confidentialité et sécurité → <b>Ouvrir quand même</b>.</sub>

> [!TIP]
> Si vous aviez déjà une ancienne version, remplacez-la simplement dans Applications : vos consoles et réglages sont conservés.

## 🎯 Premiers pas (2 minutes, une seule fois)

| Étape | Dans DualStream | Sur la console |
|:-:|---|---|
| **1** | **Compte PSN** → *Se connecter avec PlayStation* | — |
| **2** | Cliquez **Associer avec PIN** sur votre console | Paramètres → Système → Lecture à distance → **Associer un appareil** |
| **3** | Tapez le code à 8 chiffres, puis **Jouer maintenant** | — |

Ensuite, il suffit de cliquer sur **Jouer**. 🎉

## 💡 Conseils pour la meilleure fluidité

- 🔌 **Câble Ethernet** sur la console (et si possible sur le Mac) : c'est ce qui change le plus.
- 📶 En Wi-Fi, préférez le **5 GHz / Wi-Fi 6** et restez proche de la box.
- 📴 Désactivez **AirDrop** pendant que vous jouez : il provoque des micro-coupures Wi-Fi.
- 📊 Pendant le jeu, la barre du haut affiche **FPS, débit et % de perte** pour vérifier votre connexion.

## ❓ Questions fréquentes

<details>
<summary><b>La mise à jour automatique ne fonctionne pas</b></summary>
<br>

Téléchargez la dernière version depuis la [page des versions](https://github.com/Nadhir-BM/DualStream/releases/latest), puis glissez-la dans **Applications** en remplaçant l'ancienne. Vos consoles et réglages sont conservés.
Depuis la v1.0.4, l'onglet **Mises à jour** propose aussi un lien de téléchargement manuel.
</details>

<details>
<summary><b>Ma console n'apparaît pas</b></summary>
<br>

Vérifiez que le Mac et la console sont sur le même réseau, que la console est allumée ou en mode repos, et que **Lecture à distance** est activée sur la console. Vous pouvez aussi ajouter son adresse IP avec **IP Manuelle**.
</details>

<details>
<summary><b>La console ne se réveille pas depuis le mode repos</b></summary>
<br>

Sur la console : Paramètres → Système → Économie d'énergie → Fonctions disponibles en mode repos → activez **Rester connecté à Internet** et **Activer la mise sous tension de la PS5 depuis le réseau**.
</details>

<details>
<summary><b>L'image saccade ou se pixelise</b></summary>
<br>

Laissez la **qualité automatique** activée (onglet Vidéo). Si votre Wi-Fi est faible, choisissez le préréglage **Wi-Fi faible / instable**. Un câble Ethernet reste la meilleure solution.
</details>

---

<details>
<summary><b>🛠️ Pour les développeurs</b></summary>
<br>

**Architecture**

| Module | Rôle |
|---|---|
| `DualStreamCrypto` (C, `-O3`) | Reed-Solomon Cauchy vectorisé ARM64 NEON, ECDH secp256k1, réglage des sockets temps réel |
| `DualStreamKit` (Swift) | Protocole Takion, assemblage vidéo + FEC, audio Opus (AudioToolbox), découverte, association, PSN |
| `DualStream` (SwiftUI) | Interface, décodage VideoToolbox, rendu `AVSampleBufferDisplayLayer` ou Metal (FSR 1, MetalFX, interpolation Motion Flow et VideoToolbox), manettes, mises à jour |

**Compiler**

```bash
# Tests unitaires
swift test

# Build Release + DMG + ZIP
./Scripts/build_dmg.sh 1.0.14
```

Prérequis : macOS 14+, Xcode 15+, Mac Apple Silicon.
</details>

<div align="center">
<sub>DualStream n'est pas affilié à Sony Interactive Entertainment. PlayStation, PS4, PS5 et DualSense sont des marques de Sony Interactive Entertainment Inc.</sub>
</div>

# DualStream

Client PlayStation 4 & PlayStation 5 Remote Play **100 % natif macOS** écrit en Swift, SwiftUI et C/NEON pour Apple Silicon, conçu pour offrir la latence la plus basse et une résilience réseau maximale sans aucune dépendance externe.

## Points forts

- **Architecture 100 % native Apple (`DualStreamCrypto` + `DualStreamKit`)** :
  - Cryptographie matérielle via `CommonCrypto` (AES-ECB / AES-CTR / AES-CFB128), `CryptoKit` (AES-128-GMAC), et noyau `secp256k1` intégré.
  - Correction d'erreurs **Cauchy Reed-Solomon vectorisée ARM64 NEON** (`vqtbl1q_u8`) avec reconstruction immédiate dès que $k$ fragments sont reçus.
  - Transport UDP temps réel : tampon noyau `SO_RCVBUF` 6 Mo, fenêtre annoncée 2 Mo, priorité QoS Wi-Fi Voice (`NET_SERVICE_TYPE_VO`), thread RX Mach temps réel (`THREAD_TIME_CONSTRAINT_POLICY`) et lecture en rafale sans allocation tas.
  - Anneau d'assemblage vidéo à **4 trames concurrentes**, récupération rapide d'image clé IDR (200 ms) et compensation des micro-coupures Wi-Fi / AWDL.
- **Pipeline média matériel macOS** :
  - Décodage matériel `VTDecompressionSession` (**HEVC 10 bits HDR10 BT.2020 PQ**, **HEVC 8 bits**, **H.264**) avec rendu zéro copie `IOSurface` via `AVSampleBufferDisplayLayer`.
  - Encodage et décodage **Opus 48 kHz natifs Apple `AudioToolbox`** (`kAudioFormatOpus`) + moteur audio `AVAudioEngine` basse latence avec tampon anti-dérive.
- **DualStream Studio** :
  - Interface macOS native `NavigationSplitView` avec préréglages Apple Silicon en 1 clic, découverte LAN & Wake-on-LAN, association PIN à 8 chiffres, authentification PSN OAuth2, support DualSense (`GameController` + `CoreHaptics` + gâchettes adaptatives + barre LED) et HUD flottant translucide.
- **Mises à jour automatiques** intégrées via GitHub Releases (`version.json`).

## Compilation

```bash
# Tests unitaires SwiftPM
swift test

# Build Release + génération du DMG et du ZIP
./Scripts/build_dmg.sh 1.0.1
```

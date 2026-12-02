# DualStream (macOS)

Client PlayStation Remote Play natif pour macOS en **Swift / SwiftUI**, bâti autour du cœur protocole `libchiaki` issu de `chiaki-ng`.

## Architecture

- **`Sources/CChiaki/`** : Pont C/Clang (`CChiakiBridge.h`, `CChiakiShim.c`, `module.modulemap`) exposant l'ensemble des API de `libchiaki` (`Discovery`, `Regist`, `Session`, `Takion`, `OpusDecoder`/`Encoder`, `Holepunch`/`RUDP`).
- **`Vendor/lib/libchiaki_full.a`** : Bibliothèque statique autonome regroupant `libchiaki`, `libcurl` (WebSocket + OpenSSL 3), `nanopb`, `jerasure`, `gf-complete`, `opus`, `json-c`, `miniupnpc`, `libevent`, `libssl` et `libcrypto`.
- **`Sources/ChiakiCore/`** : Couche Swift idiomatique (`ChiakiTypes`, `ChiakiLogger`, `ChiakiDiscoveryManager`, `ChiakiRegistrationService`, `PSNAuthService`, `ChiakiSessionController`).
- **`App/`** : Application macOS SwiftUI native :
  - **Vidéo** : `VideoToolboxDecoder` & `VideoRendererView` (`AVSampleBufferDisplayLayer`, H.264 / H.265 / H.265 HDR matériel Apple).
  - **Audio & Micro** : `AudioOutputEngine` (`AVAudioEngine` + `AVAudioSourceNode` faible latence) & `MicrophoneCaptureEngine` (`AVAudioEngine.inputNode` + `AVAudioConverter` 48 kHz Opus).
  - **Manettes & Clavier/Souris** : `GameControllerManager` (`GameController` DualSense, gâchettes adaptatives, haptique `CoreHaptics`, LED, gyroscope/accéléromètre, pavé tactile) + `KeyboardMouseMapper`.
  - **Énergie** : `MacPowerManager` (prévention de veille écran pendant le stream et gestion veille macOS).
  - **Mises à jour** : `UpdateManager` (vérification automatique via `version.json` / GitHub Releases, notifications macOS, téléchargement `.dmg`/`.zip`, remplacement atomique dans `/Applications/DualStream.app` et relance).

## Ouvrir, compiler et publier

- **Xcode** : Ouvrir `DualStream.xcodeproj`, sélectionner le schéma `DualStream` et lancer (`Cmd+R`).
- **DMG Release local** : `./Scripts/build_dmg.sh 1.0.0` génère `build/DualStream-v1.0.0.dmg` et `build/DualStream-v1.0.0.zip`.
- **Swift Package / Tests** : `swift test` dans `ChiakiSwift/`.
- **Release GitHub** : Pousser un tag `v*` (ex: `git tag v1.0.1 && git push origin v1.0.1`) déclenche `.github/workflows/release.yml`.

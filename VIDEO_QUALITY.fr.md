# Pipeline vidéo DualStream — qualité d'image (refonte)

[English](VIDEO_QUALITY.md) · **Français**

Ce document décrit le diagnostic, l'architecture retenue, les mesures avant/après et les limites connues.

## 1. Diagnostic (état avant la refonte)

| # | Problème constaté dans le code | Effet visible |
|---|---|---|
| 1 | Qualité automatique PS5 en Wi-Fi : **18 Mbps** (`SettingsStore.automaticProfile`) | blocs, « moustiques », végétation floue. **Cause principale des artefacts.** |
| 2 | `CAMetalLayer` **sans espace colorimétrique** : sur un écran Display P3 (tous les Mac récents), les valeurs BT.709 sont affichées telles quelles | couleurs sursaturées (verts, rouges) |
| 3 | Matrice YUV→RGB **codée en dur en BT.709**, 8 bits seulement ; la matrice/plage du flux (VUI) est ignorée | dérive des teintes si le flux n'est pas en BT.709, troncature d'un flux 10 bits |
| 4 | Chroma 4:2:0 suréchantillonnée en bilinéaire, sans tenir compte de la position (décalage de 0,5 px) | contours colorés baveux |
| 5 | FSR RCAS **sans « denoise »** | la netteté amplifie les blocs et le bruit de compression |
| 6 | Aucun niveau FSR ; mise à l'échelle finale bilinéaire | image molle sans upscaler |
| 7 | Aucune réduction d'artefacts ni de traitement temporel | — |
| 8 | Allocation d'une clé `String` par texture et par image, cache CoreVideo jamais vidé, temps GPU non mesuré | gaspillage, pas de diagnostic |

Points vérifiés comme **non problématiques** : assemblage des paquets + FEC Reed-Solomon (`VideoFrameAssembler`), décodage matériel VideoToolbox (zéro copie via IOSurface → `CVMetalTextureCache`), resynchronisation sur image clé, pacing (`FramePacer`).

## 2. Ce que le protocole permet (et ne permet pas)

- **Résolution du flux** : le protocole Remote Play n'offre que 360p, 540p, 720p et 1080p (`DSResolutionPreset`, identique à chiaki-ng, qui ne définit pas non plus de 1440p ou de 4K). **1440p et 4K ne sont donc que des résolutions de rendu local**, obtenues par agrandissement. L'interface sépare explicitement « Flux demandé à la PS5 » et « Rendu local ».
- **FSR 2/3 et MetalFX temporel** exigent la profondeur et les vecteurs de mouvement du moteur du jeu. Un flux vidéo ne les contient pas : seuls **FSR 1** (spatial) et **MetalFX spatial** sont utilisables. Rien n'est simulé.
- **Aucun filtre ne recrée le détail détruit par l'encodeur de la console** : le débit reste le premier levier de qualité.

## 3. Architecture

```
paquets → FEC → Annex-B → VTDecompressionSession (matériel, NV12 8 ou 10 bits selon le SPS)
   └─ HDR10 → AVSampleBufferDisplayLayer (EDR, inchangé)
   └─ SDR   → MetalVideoPresenter (jitter buffer + CAMetalDisplayLink)
                 1. dsYUVToRGB : matrice/plage/profondeur lues dans les attachements du buffer (VUI),
                    chroma Catmull-Rom à la vraie position d'échantillonnage, anti-ringing
                 2. dsDering (option) : bilatéral 5×5 limité aux zones plates / bords de contours
                 3. dsTemporal (option) : mélange avec l'image précédente + clamp de voisinage
                 4. FSR 1 EASU + RCAS avec FSR_RCAS_DENOISE, ou MetalFX spatial
                    cible = min(fenêtre, résolution de sortie choisie, flux × facteur FSR)
                 5. tracé final : Catmull-Rom (agrandissement) / identité / bilinéaire + dithering
                 → drawable bgr10a2 (10 bits), espace colorimétrique sRGB
```

Efficacité :
- Le résultat de la chaîne est mis en cache par image : un rafraîchissement ou un redimensionnement de la même image ne relance ni la conversion ni les filtres.
- Les textures intermédiaires sont réutilisées (clé `struct` hashable, aucune allocation par image).
- `CVMetalTextureCacheFlush` est appelé toutes les 120 images.
- Rien ne s'exécute sur le thread principal.

## 4. Réglages (Réglages › Vidéo › Qualité vidéo), persistants

- **Profil** : Automatique (selon ce Mac) / Qualité maximale / Équilibré / Performance / Latence minimale / Personnalisé. Modifier une option bascule en « Personnalisé » à partir des valeurs du profil. Les installations existantes démarrent en « Personnalisé » avec leurs réglages actuels.
- **Détection du Mac** : nom de la puce (`machdep.cpu.brand_string`), famille GPU Apple (7 = M1, 8 = M2, 9 = M3+), disponibilité de MetalFX spatial.
- **Résolution de sortie** : native / 720p / 1080p / 1440p / 4K / personnalisée. Elle plafonne le rendu local, jamais le flux.
- **Mise à l'échelle** : désactivée (bicubique) / MetalFX spatial / FSR 1. Si MetalFX n'est pas disponible, FSR 1 est utilisé.
- **Niveau FSR** : Automatique, Ultra Qualité ×1,3, Qualité ×1,5, Équilibré ×1,7, Performance ×2,0, Ultra Performance ×3,0. En qualité automatique, le niveau choisit aussi la résolution de flux demandée (la plus petite résolution du protocole dont l'agrandissement couvre la sortie), car à débit égal un flux plus petit reçoit plus de données par pixel.
- **Netteté** (RCAS avec anti-bruit), **réduction des artefacts** (désactivée / faible / moyenne / forte), **débruitage temporel**, **HDR automatique** (PS5 + écran EDR détecté, qualité automatique uniquement), **diagnostic vidéo détaillé**.
- Les options d'image s'appliquent **en direct** pendant la session. La résolution et le débit du flux s'appliquent à la connexion suivante.
- Le profil « Qualité maximale » augmente le débit automatique : PS5 à 26 Mbps en Wi-Fi et 40 Mbps en Ethernet (contre 18 et 30), PS4 à 15 et 22 Mbps.

## 5. Diagnostic en jeu

Il s'active depuis l'onglet Vidéo et affiche :
- FPS reçus, décodés et affichés ;
- codec, décodage matériel ou logiciel, temps de décodage moyen ;
- résolution reçue et matrice/plage/profondeur de couleur ;
- résolution de rendu → résolution à l'écran, upscaler réellement utilisé ;
- temps GPU par image ;
- latence du pipeline (image complète reçue → image à l'écran) et part du tampon anti-saccades ;
- débit, pertes, images perdues ou réparées par FEC ;
- mémoire (`phys_footprint`).

## 6. Mesures avant / après (MacBook Air M3, macOS 27, banc hors-ligne)

Protocole : une capture de jeu réelle est transformée en séquence 1080p60 de 180 images (panoramique + zoom), encodée en HEVC temps réel par VideoToolbox. Elle est décodée en NV12 exactement comme dans l'app, puis passe dans le pipeline Metal. La fidélité est mesurée contre les images d'origine, avant agrandissement. Le temps GPU couvre la chaîne complète jusqu'à une sortie 2560×1440.

| 16 Mbps | GPU moy. | PSNR-Y | SSIM-Y | PSNR-RGB |
|---|---|---|---|---|
| Avant (BT.709 fixe, chroma bilinéaire, FSR) | 2,57 ms | 44,91 dB | 0,9889 | 42,01 dB |
| Après : conversion corrigée + FSR (RCAS denoise) | 2,63 ms | 44,91 dB | 0,9889 | **42,20 dB** |
| Après + artefacts « faible » | 3,79 ms | 44,91 dB | **0,9892** | **42,29 dB** |
| Après + artefacts « moyenne » | 3,89 ms | 44,78 dB | 0,9889 | 42,24 dB |
| Après + artefacts « forte » | 3,87 ms | 44,59 dB | 0,9885 | 42,15 dB |
| Après + « moyenne » + temporel | 4,49 ms | 43,76 dB | 0,9852 | 41,53 dB |
| Après, MetalFX spatial au lieu de FSR | 1,79 ms | 44,91 dB | 0,9889 | 42,20 dB |
| *Référence : même clip à 25,5 Mbps, avant* | — | *46,47 dB* | *0,9917* | — |

À 8 Mbps, le PSNR-RGB passe de 40,26 dB avant à 40,34 dB (conversion corrigée), puis à 40,42 dB avec les artefacts « faible ».

Lecture honnête :
- La conversion corrigée (matrice + chroma) apporte un gain réel, gratuit et systématique en couleur : +0,1 à +0,3 dB en RGB.
- La réduction « faible » est légèrement positive. « Moyenne » et « forte » lissent davantage et baissent un peu le PSNR : à réserver aux flux très compressés.
- Sur ce clip, le **temporel n'apporte rien de mesurable** et floute en mouvement. Il reste une option manuelle, désactivée dans tous les profils.
- **Le débit domine** : passer de 16 à 25,5 Mbps apporte +1,6 dB PSNR-Y, soit bien plus que tous les filtres réunis.
- Non mesurable hors-ligne : la correction de l'espace colorimétrique (sursaturation sur écran P3) et le RCAS « denoise ». Ils sont corrects par construction, à confirmer à l'œil en jeu.

Test d'endurance du présentateur réel (fenêtre AppKit, `CAMetalDisplayLink`, 60 FPS avec gigue de ±3 ms, 90 s, redimensionnement à chaud à 10 s) :
- 60,0 FPS affichés en continu, sans erreur ;
- mémoire stable (pas de fuite) ;
- rendu recalculé correctement après redimensionnement (2560×1440 → 3168×1782).

En présentation réelle, les temps GPU sont gonflés par les fréquences basses du GPU (DVFS) à faible charge, pour l'ancien code comme pour le nouveau. Dans les mêmes conditions : FSR passe de 9,6 ms avant à ~10 ms après, et le mode sans agrandissement de 1,2 ms à 2,9 ms (bicubique + chroma de qualité + dithering).

## 7. Limites et suites possibles

- Le test sur une vraie session PS5/PS4 (diagnostic en jeu, latence réelle, HDR automatique) n'a pas été fait. Seuls le banc hors-ligne et le test d'endurance ont tourné.
- Le banc utilise l'encodeur d'Apple, plus propre que l'encodeur temps réel de la PS5 : les artefacts réels sont plus marqués, et l'effet des filtres peut donc différer en jeu.
- La génération d'images (Motion Flow / Apple) reste inchangée. Elle peut produire des halos en mouvement rapide : à désactiver si l'on privilégie la netteté.

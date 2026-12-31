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
- **FSR 2/3 et MetalFX temporel** exigent la profondeur et les vecteurs de mouvement du moteur du jeu. Un flux vidéo ne les contient pas : seuls les agrandisseurs d'image seule sont utilisables : **FSR 1**, **MetalFX spatial** et, sur macOS 26, l'**IA d'Apple** (section 9). Rien n'est simulé.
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
                 3a. dsEdges : escalier des contours lissé dans leur longueur (section 11)
                 3b. dsDetail (option) : textures et relief renforcés, avant l'agrandissement
                 4. FSR 1 EASU + RCAS avec FSR_RCAS_DENOISE, ou MetalFX spatial
                    cible = résolution de sortie choisie (jusqu'à 2× la fenêtre), flux × facteur FSR
                 5. tracé final : Catmull-Rom (agrandissement) / identité / bilinéaire + dithering
                 → drawable bgr10a2 (10 bits), espace colorimétrique sRGB
```

Efficacité :
- Le résultat de la chaîne est mis en cache par image : un rafraîchissement ou un redimensionnement de la même image ne relance ni la conversion ni les filtres.
- Les textures intermédiaires sont réutilisées (clé `struct` hashable, aucune allocation par image).
- `CVMetalTextureCacheFlush` est appelé toutes les 120 images.
- Rien ne s'exécute sur le thread principal.

## 4. Réglages (Réglages › Avancé › Vidéo › Qualité vidéo), persistants

Mis à jour en décembre 2026 (voir la section 8 pour le détail et les mesures).

- **Mac détecté** : modèle (`IODeviceTree:/product`, par exemple « MacBook Air (13-inch, M3, 2024) »), puce, nombre de cœurs GPU (`AGXAccelerator`), mémoire, disponibilité de MetalFX spatial.
- **Écran** : dalle physique (mode natif le plus grand), taille de rendu du bureau macOS, fréquence.
- **Recommandé pour ce Mac** : résolution de sortie et profil, avec la raison affichée. Le bouton « Rétablir les réglages recommandés » repasse en profil recommandé et en résolution automatique.
- **Résolution de sortie** : Automatique (la recommandation), Native de l'écran, 1280×720, 1920×1080, 2560×1440, 2560×1600, 2880×1800, 3200×1800, 3840×2160. Sans agrandissement, seules les sorties qui tiennent dans un écran branché sont proposées ; avec agrandissement, elles le sont toutes, jusqu'à la 4K. Et les sorties 16:10 seulement si une dalle 16:10 est branchée. C'est la résolution de rendu sur le Mac, jamais celle du flux.
- **Flux reçu de la console** : la résolution et le codec réellement reçus (session en cours ou dernière session).
- **Profil** : Performance, Équilibré, Haute qualité, Qualité maximale (et Personnalisé dès qu'une option est modifiée).
- **Mise à l'échelle** (bicubique / MetalFX spatial / FSR 1 / IA Apple), **détails**, **niveau FSR**, **netteté** (RCAS bornée, active avec tous les modes), **réduction des artefacts**, **débruitage des zones unies**, **débruitage temporel**, **HDR automatique**, **diagnostic détaillé**.
- **Rendu local** et **passes GPU par image** : ce que la chaîne fera ; **dernière mesure en jeu** : temps GPU réel et résolutions de la dernière session.
- Les options d'image s'appliquent en direct. La résolution et le débit du flux s'appliquent à la connexion suivante.
- Migration : l'ancien profil « Automatique » devient le profil recommandé, « Latence minimale » devient Performance, une hauteur personnalisée devient le préréglage le plus proche en dessous.

## 5. Diagnostic en jeu

Il s'active depuis la page Vidéo (mode Avancé) et affiche :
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

## 8. Résolution de sortie, passes fusionnées et recommandation par Mac (décembre 2026)

### 8.1 Audit de la chaîne : où se perd la qualité

| Étape | Qui décide | Constat |
|---|---|---|
| Encodage console | **Console / protocole** | Encodeur temps réel, flux 360p à 1080p, débit fixé à la connexion. C'est la perte principale. DualStream peut seulement demander plus de débit (profil Qualité maximale) : aucun paramètre du protocole n'a été modifié. |
| Réseau | Réseau | Une perte devient une image réparée par FEC ou perdue. Pas de perte de qualité d'image tant que la FEC suffit. |
| Décodage | DualStream | VideoToolbox matériel, NV12 8 ou 10 bits, zéro copie : sans perte. |
| Conversion YUV→RGB | DualStream | rgba16Float, matrice, plage et profondeur du flux, chroma à la bonne position (vérifié en décembre 2026) : sans perte. |
| Filtres anti-artefacts | DualStream | Passe séparée : écriture puis relecture d'une texture 1080p en 16 bits. **Fusionnés** dans la conversion. |
| FSR 1 | DualStream | RCAS dans une passe séparée à la résolution de sortie : écriture puis relecture de 66 Mo en 4K. **Fusionné** dans la passe d'affichage. |
| Netteté | DualStream | Ignorée en bicubique et avec MetalFX. **Disponible partout**, et bornée (aucun halo). |
| Redimensionnements | DualStream | Un seul agrandissement quand la sortie correspond à la fenêtre (affichage 1:1). Deux (upscaler puis bicubique d'affichage) seulement si l'on choisit une sortie plus petite que la fenêtre : c'est inhérent à ce choix. |
| Mise à l'échelle macOS | macOS | Sur un écran Retina en mode « mis à l'échelle », le bureau est rendu plus grand que la dalle (2940×1912 pour une dalle 2560×1664), puis réduit par macOS. « Native » désigne donc la taille de rendu du bureau. Les préréglages proches de la dalle (2560×1600) évitent de calculer des pixels que macOS jettera ensuite. |
| Upscalers temporels | Protocole | MetalFX temporel et FSR 2/3 exigent profondeur et vecteurs de mouvement, absents du flux : non utilisés. Deux upscalers ne sont jamais enchaînés. |

### 8.2 Ce qui a changé

- **Résolution de sortie** (section 4). Le rendu s'inscrit dans la sortie choisie en gardant le 16:9 : une sortie 2560×1600 affiche une image de 2560×1440. Avec un agrandissement, il peut dépasser l'image affichée (jusqu'à 2×) : il est alors réduit à l'affichage.
- **Recommandation par Mac**. Points de départ :
  - MacBook Air M1/M2 : 1080p, profil Équilibré ;
  - MacBook Air M3 et plus récents : 1440p/1600p, profil Haute qualité ;
  - MacBook Pro, puces Pro/Max/Ultra ou GPU de 14 cœurs et plus : native ;
  - GPU de 10 à 13 cœurs : 1440p ;
  - autres GPU ou GPU inconnu : 1080p ;
  - 8 Go de mémoire : 1440p au plus.

  La mesure prime ensuite. En résolution automatique, si le GPU dépasse 80 % du temps d'un rafraîchissement **et** qu'au moins une image sur dix est abandonnée pendant 3 s de suite, la sortie descend d'un cran pendant la session. Cette limite est mémorisée, puis réessayée à la première partie après 1 jour (2, 4, 8 jours… 30 au plus si elle revient), et « Oublier cette mesure » l'efface. La résolution ne remonte jamais en cours de session (pas d'oscillation). Une sortie choisie à la main n'est jamais modifiée.
- **Quatre profils** qui changent vraiment la chaîne :

  | Profil | Passes GPU | Agrandissement | Filtres | Netteté | Débit auto |
  |---|---|---|---|---|---|
  | Performance | 2 | bicubique dans l'affichage | aucun | 30 % | normal ; sortie auto un cran sous la recommandation |
  | Équilibré | 5 | FSR 1 | détails 30 % | 30 % | normal |
  | Haute qualité | 5 | FSR 1 | détails 50 % | 50 % | normal |
  | Qualité maximale | 5 | IA Apple (MetalFX pendant la génération d'images) | détails 20 % ; artefacts faible avec MetalFX | 20 % | 26 Mbps Wi-Fi / 40 Mbps Ethernet (PS5) |

  MetalFX spatial et le débruitage restent des choix manuels : les mesures ci-dessous ne montrent pas de gain de fidélité pour eux.
- **Passes fusionnées** :
  - conversion, réduction d'artefacts et débruitage dans un seul kernel (tuile de 16×16 avec 2 px de marge en mémoire de groupe) ;
  - RCAS dans la passe d'affichage (exact en 1:1, sinon autour de la valeur rééchantillonnée) ;
  - FSR 1 n'exécute plus qu'EASU dans sa propre passe.

  Un test vérifie que le kernel fusionné donne le même résultat que les deux passes séparées (écart inférieur à 0,002). Si un GPU ne peut pas lancer 256 threads pour ce kernel, la version en deux passes est utilisée.
- **Netteté sans halo**. RCAS seul évite seulement l'écrêtage : un test a mesuré un dépassement de 0,4 % de la pleine échelle à netteté maximale. Le résultat est maintenant borné aux 5 pixels voisins, et un test le vérifie.
- **Débruitage des zones unies** (nouveau, manuel). Il est appliqué dans le même kernel et n'agit que là où le voisinage est presque uni.
- **Diagnostic en jeu** :
  - source → rendu (upscaler réellement utilisé) → écran, et sortie choisie ;
  - filtres, netteté et nombre de passes ;
  - temps GPU des images traitées et temps moyen, durée d'un rafraîchissement ;
  - occupation GPU du système entier (statistiques du pilote, pas seulement DualStream) ;
  - abaissement automatique éventuel, avec sa raison.

### 8.3 Mesures (MacBook Air 13" M3, GPU 8 cœurs, macOS 27, banc hors ligne)

Banc : `DS_BENCH=1 swift test -c release -Xswiftc -enable-testing --filter VideoQualityBenchmarkTests`.

Protocole :
- **Référence** : 2560×1440. Une photo macOS (Sonoma) avec, ajoutés, du texte d'interface, des traits fins et une texture fine procédurale. Le contenu est **synthétique et déterministe**, car la photo seule est trop lisse pour produire des artefacts.
- **Séquence** : panoramique de 90 images à 6 px par image, réduite en 1920×1080.
- **Encodage** : HEVC temps réel VideoToolbox à 5, 16 et 50 Mbps, puis décodage en NV12 comme dans l'app.
- **Traitement et comparaison** : la chaîne Metal agrandit chaque image en 2560×1440 (sortie bgr10a2), puis PSNR et SSIM sont mesurés sur la luminance par rapport à la référence.
- **Temps GPU** : médiane de 150 images par chaîne, chaînes entrelacées, 3 passages. L'écart entre passages est inférieur à 3 %.

**Temps GPU par image, source 1080p (ms, avant → après)**

| Sortie | Bicubique | FSR 1 | FSR 1 + artefacts | MetalFX |
|---|---|---|---|---|
| 1920×1080 | 0,59 → 0,59 | 0,59 → 0,65 (*) | 1,70 → 1,71 | 0,59 → 0,59 |
| 2560×1440 / 2560×1600 | 0,82 → 0,82 | **2,53 → 1,97** | **3,66 → 3,03** | 1,67 → 1,68 |
| 2880×1800 | 0,92 → 0,94 | **3,10 → 2,40** | **4,27 → 3,48** | 2,01 → 2,03 |
| 3200×1800 | 1,05 → 1,07 | **3,75 → 2,88** | **4,93 → 3,98** | 2,40 → 2,40 |
| 3840×2160 | 1,36 → 1,39 | **5,35 → 3,99** | **6,65 → 5,14** | 3,29 → 3,28 |

(*) En 1080p sur 1080p, la netteté RCAS s'applique désormais aussi en 1:1 (avant, elle n'existait qu'avec un agrandissement).

- **FSR 1 : −22 à −25 % de temps GPU** grâce à RCAS fusionné, pour une fidélité identique.
- Netteté ajoutée là où elle n'existait pas : +0,3 ms en 1440p, +0,7 ms en 4K (bicubique ou MetalFX).
- Kernel conversion + filtre fusionné contre deux passes (même passage, entrelacé) : **1,39 contre 1,45 ms en 1080p (−4 %)**. Le gain est faible, car la conversion est refaite sur la marge de chaque tuile.

**Fidélité 1080p → 2560×1440 (PSNR-Y en dB / SSIM-Y), après**

| Chaîne | 5 Mbps | 16 Mbps | 50 Mbps |
|---|---|---|---|
| Bicubique | 33,34 / 0,9389 | 34,76 / 0,9690 | 35,14 / 0,9759 |
| Bicubique + netteté 50 % | 33,38 / 0,9396 | 34,81 / 0,9690 | 35,21 / 0,9760 |
| FSR 1 (RCAS 50 %) | **33,48** / 0,9391 | **34,92** / 0,9683 | **35,31** / 0,9750 |
| FSR 1 + artefacts faible | 33,48 / 0,9387 | 34,91 / 0,9678 | 35,30 / 0,9745 |
| FSR 1 + artefacts + débruitage faibles | 33,47 / 0,9381 | 34,90 / 0,9673 | 35,28 / 0,9741 |
| MetalFX spatial | 33,03 / 0,9311 | 34,11 / 0,9560 | 34,40 / 0,9619 |
| MetalFX + netteté 30 % | 32,86 / 0,9270 | 33,80 / 0,9503 | 34,05 / 0,9558 |

Avant les changements : mêmes valeurs à ±0,01 dB pour bicubique, FSR 1 et MetalFX sans netteté. RCAS borné ne change pas la fidélité.

Lecture honnête :
- **FSR 1 est l'agrandissement le plus fidèle mesuré**, et le bicubique a le meilleur SSIM. **MetalFX spatial est le moins fidèle** (−0,4 à −0,9 dB), mais moins coûteux que FSR 1. Sa netteté peut plaire à l'œil, ce que PSNR et SSIM ne mesurent pas. Il reste donc proposé, sans être imposé.
- **La réduction d'artefacts et le débruitage n'améliorent rien de mesurable sur ce clip** : SSIM très légèrement en baisse. Elle coûte +1,05 ms par image 1080p sur un M3 : elle a donc été retirée de Haute qualité (décembre 2026). Elle ne s'applique pas aux images agrandies par l'IA et reste en réglage manuel, pour les flux très compressés. Le débruitage reste manuel.
- **Le débit domine** : passer de 5 à 16 Mbps apporte +1,4 dB, bien plus que tout filtre.
- Sur ce M3, toutes les chaînes restent sous 5,2 ms en 4K, soit moins du tiers d'un rafraîchissement à 60 Hz.

### 8.4 Limites

- **Pas de test sur une vraie session PS5/PS4** : abaissement automatique, occupation GPU en jeu, écran externe, changement d'écran à chaud et veille n'ont tourné que dans les tests unitaires. Ces chemins de code existent, mais n'ont pas été observés en jeu.
- **Seul un M3 (8 cœurs GPU) a été mesuré**. Les recommandations pour M1, M2, M4 et les puces Pro/Max sont des points de départ. La mesure en jeu les corrige vers le bas, jamais vers le haut.
- **L'occupation GPU affichée concerne tout le système** (statistique du pilote), pas DualStream seul.
- **HDR10** (chemin AVSampleBufferDisplayLayer) : aucun de ces traitements ne s'applique, sans changement.

## 9. IA d'Apple et détails (29 décembre 2026)

- **IA Apple** (`NeuralUpscaler`, `VTLowLatencySuperResolutionScaler`, macOS 26) : agrandit chaque image sur le Neural Engine. Elle n'accepte pas le 1080p d'un coup : l'image est coupée en 2 tuiles de 992×1088, agrandies ×1,5 puis raccordées en 2880×1620. FSR 1 complète jusqu'à la 4K.
- **Détails** (`dsDetail`) : renforce textures et relief avant l'agrandissement, sans halo sur les contours forts.
- **Secours** : si l'IA dépasse son temps trois fois de suite, elle se met en pause et MetalFX prend le relais. Pendant la génération d'images, c'est toujours MetalFX : les deux ensemble prennent 29 à 31 ms sur 33 à 30 FPS, avec des pointes à 49.

Mesures sur un vrai clip de GTA VI, MacBook Air M3 :

| Sortie 2560×1440 | Contraste local par rapport à « sans » (la netteté le fait monter aussi) | Délai mesuré à l'écran |
|---|---|---|
| Ancien FSR 1 | +4 % | non mesuré |
| Haute qualité (FSR 1 + détails) | +38 à 39 % | 36 à 38 ms |
| Qualité maximale (IA, détails et netteté 20 %) | +42 à 44 % | 51 à 68 ms (69 à 73 ms en 4K) |

- **Fidélité** : sur un aller-retour 540p → 1080p, l'IA a un PSNR plus bas (34,92 dB) que FSR 1 (36,70 dB). Elle recrée du détail plausible, elle ne retrouve pas l'original. Elle est jugée meilleure à l'œil, pas au PSNR.
- **Non testé** : session PS5/PS4 réelle, écran externe 4K, autres puces que le M3.

## 10. MetalFX et images générées (29 décembre 2026)

Dix scènes d'un vrai clip de GTA VI, MacBook Air M3. « Détail » : finesse par rapport à l'image réelle (100 % = identique, au-delà = contours exagérés).

- **MetalFX** calcule maintenant l'image un quart plus grande que demandé (4K au plus), puis le dessin final la réduit. Demandé directement à la bonne taille, il exagérait la netteté. En 4K, il n'y a pas de place pour l'agrandir davantage : rien ne change.

| Agrandissement | 810p → 1080p | 540p → 1080p |
|---|---|---|
| FSR 1 | 45,28 dB, détail 100 % | 40,89 dB, détail 85 % |
| MetalFX avant | 42,51 dB, détail 132 % | 39,91 dB, détail 110 % |
| MetalFX maintenant | 44,87 dB, détail 106 % | 40,79 dB, détail 90 % |

  Une fois et demie donne 0,4 dB de plus, mais l'attente à 30 FPS passait de 9 à 17 ms : écarté. Ces mesures remplacent celles de MetalFX dans les parties précédentes.
- **Garde-fou** : si une image prend plus de 70 % d'un rafraîchissement, 30 images de suite, MetalFX revient à la taille demandée jusqu'à la fin de la session, avant que l'app n'ait à baisser la résolution.
- **Moteur Apple** : ses images gardaient 81 % du détail de celles du jeu (72 % en ×3). Une image sur deux était plus floue. Leur détail est renforcé pendant la conversion des couleurs, sans passe en plus et sans dépasser les pixels voisins : 98 % en ×2, 97 à 99 % en ×3, 96 à 101 % en ×4.
- **Motion Flow** : là où plusieurs mouvements se touchent, leurs versions sont mélangées selon leur accord entre les deux images. Moins de coutures en escalier (SSIM 0,908 → 0,913), mais une image un peu plus douce (détail 88 → 81 %). La mini-carte peut encore se dédoubler, plus faiblement. Le moteur Apple reste nettement meilleur (29,96 contre 27,95 dB).
- **Essayé et écarté** : mélanger les images d'Apple et de Motion Flow, figer les zones immobiles, repérer l'interface sur plusieurs images. Aucun gain.
- **Non testé** : session PS5/PS4 réelle, écran à 120 Hz, autres puces que le M3.

## 11. Contours (30 décembre 2026)

- **`dsEdges`** : chaque contour oblique est moyenné dans sa longueur, jamais en travers, avant l'agrandissement. Ce n'est pas de la netteté. Les coins, les lettres, les feuillages et les lignes droites sont laissés tels quels. Actif avec FSR 1 et MetalFX ; l'IA d'Apple lisse déjà les contours.
- **Mesure** (trois scènes de GTA VI, MetalFX, 2560×1440) : escalier −27 à −31 %, netteté en travers −5 %, +0,7 ms de GPU par image sur un M3 (4,8 → 5,5 ms, médiane à 60 images/s).
- **Non testé** : session PS5/PS4 réelle.

## 12. Moins de travail pour le GPU (30 décembre 2026)

Sur un MacBook Air M3, 1080p 30 → 60 images/s avec le moteur Apple, MetalFX en 2560×1440. Aucun réglage ni filtre retiré.

| Étape (temps GPU) | Avant | Après |
|---|---|---|
| Bandes du haut et du bas des images d'Apple (deux par image) | 3,04 ms | 1,12 ms |
| Détection des changements de scène | 0,78 ms | 0,38 ms |
| Conversion et filtre anti-artefacts, image du jeu | 1,17 ms | 0,86 ms |
| Conversion, image ajoutée | 0,53 ms | 0,31 ms |
| **Total pour deux images affichées** | **12,3 ms** | **9,5 ms (−23 %)** |

- **Bandes** : seules les 20 et 32 lignes utilisées sont calculées, au lieu de 256 (`neededLines`).
- **Changement de scène** : la luminosité vient directement de l'image décodée, sans conversion en couleurs. 59 réponses identiques sur 59.
- **Conversion** : les couleurs sont lues une fois par bloc de 16×16 pixels. Le filtre s'arrête là où il n'aurait rien changé.
- **Puissance du GPU** au rythme du jeu, sans le repos du Mac : environ 1,1 → 0,86 W (médianes de sept et huit mesures).
- **Image** : conversion à 2/1023 près au plus. Image finale : PSNR de 59 à 62 dB avec l'ancienne, 0,4 % des pixels au plus changent de plus d'un niveau sur 255.
- **Non testé** : session PS5/PS4 réelle, durée avant que le Mac chauffe.

## 13. Super résolution DualStream et fluidité (30 décembre 2026)

- **Réseau** (`SuperResolutionNetwork`, 2 632 poids) : lit la luminosité et calcule ce qu'il faut ajouter à un agrandissement simple, au double de la taille. Il tourne sur le GPU, y compris sur les images ajoutées, sans délai en plus. Il est précédé des passes Contours et Détails (70 % du réglage) et remplace MetalFX. Réduction d'artefacts et débruitage sont ignorés avec lui.
- **Fidélité** : sept images de GTA VI absentes de l'entraînement, flux 480×270 simulé à la douceur du vrai flux, agrandies ×2 (réseau d'essai, 170 s d'entraînement, sans Contours ni Détails) : bicubique 32,2 dB, réglage MetalFX actuel 32,8 dB, réseau 34,4 dB. Le réseau livré, entraîné plus longtemps, gagne 0,06 dB de plus à l'entraînement. Sur un dessin de synthèse : 32,1 dB contre 30,2 (MetalFX) et 29,5 (FSR 1).
- **Coût (M3, 1080p vers 1440p)** : 3,2 ms par image contre 4,2. Puissance du GPU : 1,18 W contre 1,31 W, écart inférieur à la dispersion des mesures : pas plus de chaleur, pas moins non plus.
- **Images ajoutées** : 98 % du détail des vraies après le réseau ; leur netteté est relevée de 15 % pour arriver vers 100 %.
- **Fluidité** (jeu 30 FPS doublé, vrai affichage, 16 s) : quand la fenêtre prend un rafraîchissement de plus, le tampon suit tout de suite. Images jetées : 17 à 34 avant, 0 à 3 après (arrivée régulière). Arrivée « internet » : 1 (un seul essai, écart important d'un essai à l'autre).
- **Démarrage** : un modèle un peu lent la première seconde ne coupe plus les images ajoutées ; au tout premier lancement, la pause dure 1 s au lieu de 5.
- **Écarté** : réseaux plus gros (aucun gain net pour 2 à 25 fois le coût).
- **Non fait** : HDR, Mac Intel. Profils inchangés : le réseau se choisit à la main.

### Première vraie partie (31 décembre 2026, GTA VI, PS5 par internet, MacBook Air M3 en charge)

| | MetalFX (version 1.0.9) | Réseau DualStream |
|---|---|---|
| Durée, débit moyen | 6 min 34, 16,5 Mbps | 14 min 27, 9,5 Mbps |
| Latence moyenne / p95 | 110 / 146 ms | 95 / 136 ms |
| Images jetées, par seconde sans allègement | 1,8 | 1,3 |
| Première alerte de chaleur | 3 min 11 | 3 min 52 |
| Temps en image allégée | 27 % | 42 % |

Scènes différentes (débit presque deux fois plus bas avec le réseau) : ni la latence ni la fluidité ne prouvent un gain. **La chaleur n'est pas réglée** : une alerte toutes les 2 à 4 minutes, qui coupe l'agrandissement et les images ajoutées.

Batterie presque vide (7 %), même branché : macOS ralentit le GPU (12 ms par image au lieu de 3 à 4, réseau comme MetalFX). La résolution automatique abaissée dans ce cas ne vaut plus que pour la partie en cours.

### Chaleur : les effets partent un par un (31 décembre 2026)

Puissance du Mac entier, clip GTA VI 1080p 30 FPS vers 1440p en plein écran, MacBook Air M3 (deux mesures de 11 s ; sans images ajoutées : quatre, dont une aberrante à 10,0 W écartée) :

| Effets | Mac entier |
|---|---|
| Aucun | 6,0 et 6,1 W |
| Réseau DualStream, sans images ajoutées | 7,3 à 7,7 W |
| MetalFX, sans images ajoutées | 7,1 W |
| Images ajoutées, sans agrandissement | 9,0 W (l'autre mesure, 8,3 W, avait des images ajoutées en pause) |
| Tout (réseau DualStream et images ajoutées) | 11,4 et 11,5 W |

- Les images ajoutées font environ les trois quarts du coût des effets. À la première alerte, elles partent seules : l'agrandissement reste.
- Toujours chaud 4 minutes après, ou niveau de chaleur au-dessus : les autres effets partent aussi (`HeatStep`).
- Retour dans l'autre sens, une étape à la fois, après au moins une minute au frais.
- **À vérifier** : une vraie partie longue. Rien ne prouve encore que la première étape suffise à refroidir le Mac.

### Images jetées et un plantage (31 décembre 2026)

Chaque vraie partie jetait 1 à 2 images par seconde. Des compteurs écrits en fin de partie (« Images jetées : … ») disent pourquoi : 471 sur 486, dans une partie de 704 s, étaient deux images prévues pour le même rafraîchissement. L'affichage, lui, était à l'heure (15 réveils tardifs, 5 ms au pire).

Cause : quand la connexion prend du retard, toutes les images arrivent 20 à 80 ms plus tard qu'avant, et le tampon ne suivait que de 1 ms par image. Une image sur deux était perdue en attendant.

- Après deux groupes en retard de suite, `FramePacer` augmente maintenant son délai d'un coup, de ce qui manque, et le tient 5 s. Quand l'horloge lissée suit le retard, le délai rend d'autant.
- La première version ne le rendait pas. En vraie partie (237 s, `test-fluide`), elle jetait 0,5 image par seconde, mais la latence moyenne était de 124,5 ms, contre 100 à 111 avant : le retard était compté deux fois.
- Fluidité « Très stable » : le délai peut atteindre 150 ms au lieu de 120.

| Heures d'arrivée enregistrées en vraie partie (109 s), rejouées | Avant | Après |
|---|---|---|
| Images jetées | 156 | 26 |
| Rafraîchissements avec une image répétée | 201 | 71 |
| Latence moyenne (simulée) | 106,5 ms | 102,3 ms |

Ce sont des chiffres simulés, sur un seul enregistrement (quatre variantes plus dures vont dans le même sens : moins de latence qu'avant, environ trois fois moins de pertes) : **une longue vraie partie avec la version finale reste à mesurer.** Une courte (89 s, `test-fluide2`) : 0,5 image jetée par seconde, 33 ms dans le tampon au lieu de 49, 116 ms en tout avec une réception plus lente (20 ms au lieu de 13).

La tâche qui dessine demande aussi la priorité temps réel, comme les tâches audio. Les parties ne montrent pas qu'elle était nécessaire.

Plantage corrigé : à la fermeture d'un flux, si le GPU finissait sa dernière image, le cache de textures CoreVideo pouvait partir avant ses textures (`GPUHold` le garde maintenant). Vu une fois, dans `testResetWhileDrawing`.

### Moins de travail pour la même image (31 décembre 2026)

Relecture de toute la chaîne d'image, sur MacBook Air M3 avec le clip GTA VI 1080p à 30 FPS. Aucun réglage retiré, aucune baisse de qualité choisie.

| Temps par image | Avant | Après |
|---|---|---|
| Motion Flow (30 → 60) | 9,56 ms | 6,35 ms (−34 %) |
| Motion Flow (×4) | 12,6 ms | 9,35 ms (−26 %) |
| Motion Predict | 8,4 ms | 5,1 ms (−38 %) |
| Moteur Apple, délai de génération | 14,6 à 15,0 ms | 14,3 ms |
| Réseau DualStream | 2,17 ms | 2,08 ms (−4 %) |

MetalFX et FSR 1 sont inchangés : rien à retirer sans toucher à l'image.

**Image** : 15 modes sur 15 identiques au bit près à l'ancien code (tous les agrandissements, Motion Flow, Motion Predict). Moteur Apple : 77,2 dB, 1 niveau sur 255 d'écart au plus, sur 0,13 % des valeurs.

**Mac entier**, plein écran, moteur Apple 30 → 60 et réseau DualStream (5 mesures avant, 4 après, celles où d'autres programmes chargeaient le Mac écartées) :

| | Avant | Après |
|---|---|---|
| Processeur utilisé par DualStream | 34,8 % d'un cœur | 27,3 % (−22 %) |
| Mac entier | 10,8 W (10,6 à 11,2) | 10,6 W (10,4 à 10,8) |
| Tampon | 76 à 101 ms | 77 à 102 ms |

**Image immobile** (pause, menu, écran fixe) : le nouveau code ne fabrique plus d'images entre deux images pareilles et ne retraite pas la même image. Mac entier : 10,9 W avant (une seconde mesure à 11,5 W, faite pendant que d'autres programmes travaillaient), 5,0 à 5,2 W après ; processeur 34 % puis 8,5 %. Mesuré avec une image répétée à l'identique : dans un vrai flux, une pause dont le fond bouge encore ne profite pas de ce gain.

- **Mesures avec Motion Flow** : 10,0 et 12,3 W avant, 9,3 et 10,0 W après. **Motion Predict** : 7,4 W avant, 6,8 W après (une mesure chacun).
- **Moteur Apple** : ses images ajoutées coûtent environ 4 W dans le Mac entier, dont environ 2,6 W pour le modèle d'Apple lui-même, que DualStream ne peut pas alléger. Quand l'image bouge, **le gain sur la chaleur est donc faible avec ce moteur**.
- **Réception** : la boucle réseau ne se réveille plus 500 fois par seconde quand rien n'est en attente. Un paquet la réveille toujours tout de suite.
- **Fenêtres** : les vagues de l'accueil passent à 20 images par seconde et s'arrêtent quand une autre app est au premier plan (6,5 % d'un cœur, puis environ 0). Trois flous posés sur le jeu sont devenus des fonds sombres unis. La courbe des statistiques est redessinée 30 fois par seconde au lieu de 60.

**Première vraie partie** (GTA VI, PS5 par internet, 417 s, `test-optimise`), comparée à une partie du matin avec les mêmes réglages (704 s) :

| | 09:32, avant | 14:06, après |
|---|---|---|
| Alerte de chaleur | à 10 min 41 | aucune en 6 min 57 |
| Images jetées par seconde | 0,69 | 0,42 |
| Latence moyenne / p95 | 100 / 122 ms | 105 / 131 ms |
| Latence moyenne sans la réception | 94 ms | 96 ms |
| Débit moyen reçu | 7,5 Mbps | 10,7 Mbps |

La baisse des images jetées vient au moins en partie du tampon corrigé juste avant (0,53 par seconde avec `test-fluide2`, sur 89 s). Pour la chaleur, **rien n'est prouvé** : partie trop courte, Mac sorti de veille et sur batterie. Deux parties du matin de 6 à 7 min, avec MetalFX, n'avaient pas eu d'alerte non plus. **À refaire** : 15 à 20 min.

**Essai de chaleur** (clip GTA VI décodé en direct, 10,8 Mbps, plein écran, moteur Apple et réseau DualStream, règle `HeatStep` active, Mac sur batterie) : 17 min 26 sans aucune alerte, arrêté à la main. Mac entier stable à 12,7 W, écran compris. 9 images jetées dans les 16 premières minutes, puis un à-coup de cause inconnue (62 en 20 s).

**La charge de la batterie est la cause la plus probable des alertes.** Toutes les parties du 31 décembre avec alerte se jouaient Mac branché, batterie en charge (de 2 % dans la nuit, de 50 à 84 % le matin). Sur batterie, aucune : quatre parties du matin avec l'ancien code (18 min en tout, entre 9 h 02 et 9 h 26), celle de 14 h 06 et cet essai. L'absence d'alerte ne prouve donc pas l'effet du nouveau code. C'est une corrélation : **le même essai en charge reste à faire.**

**Conseil ajouté** (`adviseUnplugging`) : Mac chaud, batterie en charge et à 40 % ou plus, DualStream propose de débrancher, une fois par partie, sans toucher à l'image. En dessous de 40 %, rien : débranché, il resterait moins de 50 minutes environ avant 20 %. Même explication dans le tableau de bord et dans Réglages › Général.

**Deuxième vraie partie** (14 h 48, 383 s, `test-conseil`, sur batterie) : aucune alerte, donc pas de conseil. Latence 119 / 153 ms (moyenne / p95), 107 ms sans la réception, contre 96 ms à 14 h 06 : le réseau était moins régulier (réception p99 à 39 ms contre 30) et le tampon est monté de 37 à 47 ms. 0,55 image jetée par seconde. Le conseil n'a toujours pas été vu en vraie partie.

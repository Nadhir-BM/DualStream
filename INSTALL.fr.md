# Installer DualStream

[English](INSTALL.md) · **Français**

Comptez 5 minutes. Vous n'aurez à le faire qu'une seule fois.

## Ce qu'il vous faut

- Un **Mac avec puce Apple** (M1 ou plus récent) ou un **Mac Intel** (2017 ou plus récent), sous **macOS 13 Ventura** ou plus récent.
- Une **PS5 ou PS4** sur le même réseau que le Mac, ou accessible par Internet.
- Un **compte PlayStation Network** (celui de la console).
- Une manette, ou simplement le clavier et la souris.

## 1. Télécharger

1. Ouvrez la page de la [dernière version](https://github.com/Nadhir-BM/DualStream/releases/latest).
2. Dans **Assets**, cliquez sur `DualStream-vX.Y.Z.dmg`.

## 2. Installer

1. Ouvrez le fichier `.dmg` téléchargé.
2. Glissez **DualStream** sur le dossier **Applications**.
3. Éjectez le disque DualStream dans le Finder.

## 3. Premier lancement

DualStream n'est pas distribué par l'App Store, macOS demande donc une confirmation la première fois.

1. Ouvrez le dossier **Applications**.
2. Faites **clic droit** (ou Ctrl + clic) sur **DualStream** → **Ouvrir**.
3. Cliquez sur **Ouvrir** dans la fenêtre qui apparaît.

Si macOS refuse quand même : **Réglages Système → Confidentialité et sécurité**, descendez jusqu'au message sur DualStream et cliquez sur **Ouvrir quand même**.

## 4. Préparer la console (une seule fois)

Sur la PS5 :

1. **Paramètres → Système → Lecture à distance** → activez **Activer la lecture à distance**.
2. Pour pouvoir allumer la console depuis le Mac : **Paramètres → Système → Économie d'énergie → Fonctions disponibles en mode repos** → activez **Rester connecté à Internet** et **Activer la mise sous tension de la PS5 depuis le réseau**.

Sur la PS4 : **Paramètres → Paramètres de connexion de la lecture à distance** → activez **Activer la lecture à distance**, puis **Paramètres d'économie d'énergie → Définir les fonctions disponibles en mode repos** → cochez **Rester connecté à Internet** et **Activer la mise sous tension du système PS4 depuis le réseau**.

## 5. Connecter DualStream

1. Dans DualStream, **Réglages → Compte PSN** → **Se connecter avec PlayStation**, puis connectez-vous.
2. Vos consoles apparaissent dans **Réglages → Consoles**. Cliquez sur **Associer avec PIN** sur la vôtre.
3. Sur la console : **Paramètres → Système → Lecture à distance → Associer un appareil**. Un code à 8 chiffres s'affiche.
4. Tapez ce code dans DualStream, puis cliquez sur **Jouer maintenant**.

C'est fait. Les fois suivantes, un clic sur **Jouer** suffit : DualStream réveille la console et lance la partie.

## 6. Brancher une manette

- **DualSense ou DualShock 4** : câble USB, ou Bluetooth (Réglages Système → Bluetooth, en maintenant PS + Create/Share jusqu'au clignotement).
- **Xbox, Switch Pro, MFi** : en Bluetooth ou en câble, comme pour n'importe quel jeu Mac.
- **Sans manette** : jouez au clavier et à la souris, et changez les touches dans **Manette**, en haut.

## Mettre à jour

DualStream vous prévient quand une nouvelle version sort et l'installe en un clic. Vous pouvez aussi télécharger le nouveau `.dmg` et remplacer l'app dans Applications : vos consoles et réglages sont conservés.

## Désinstaller

Glissez **DualStream** depuis Applications vers la Corbeille.

## En cas de problème

| Problème | Solution |
|---|---|
| La console n'apparaît pas | Le Mac et la console doivent être sur le même réseau, et la lecture à distance activée. Sinon, ajoutez l'adresse IP de la console avec **IP Manuelle**. |
| La console ne s'allume pas | Vérifiez les réglages du mode repos (étape 4). |
| L'image saccade | Choisissez **Automatique** dans Réglages → Image et fluidité, passez la console en Ethernet, ou choisissez **Flux pour Wi-Fi faible / instable** dans Réglages → Vidéo (mode Avancé). |
| « DualStream est endommagé » | Retéléchargez le `.dmg` depuis la page des versions, puis refaites l'étape 3. |

Toujours bloqué ? [Ouvrez un ticket](https://github.com/Nadhir-BM/DualStream/issues) en joignant le texte de **Réglages → Diagnostic** (bouton **Copier**).

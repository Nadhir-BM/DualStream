# Installing DualStream

**English** · [Français](INSTALL.fr.md)

It takes about 5 minutes, and you only do it once.

## What you need

- A **Mac with Apple silicon** (M1 or later) or an **Intel Mac** (2017 or later), running **macOS 13 Ventura** or later.
- A **PS5 or PS4** on the same network as the Mac, or reachable over the Internet.
- A **PlayStation Network account** (the one used on the console).
- A controller, or just your keyboard and mouse.

## 1. Download

1. Open the [latest release](https://github.com/Nadhir-BM/DualStream/releases/latest).
2. Under **Assets**, click `DualStream-vX.Y.Z.dmg`.

## 2. Install

1. Open the downloaded `.dmg` file.
2. Drag **DualStream** onto the **Applications** folder.
3. Eject the DualStream disk in Finder.

## 3. First launch

DualStream is not distributed through the App Store, so macOS asks you to confirm the first time.

1. Open the **Applications** folder.
2. **Right-click** (or Control-click) **DualStream** → **Open**.
3. Click **Open** in the window that appears.

If macOS still refuses: **System Settings → Privacy & Security**, scroll to the message about DualStream and click **Open Anyway**.

## 4. Set up the console (once)

On a PS5:

1. **Settings → System → Remote Play** → turn on **Enable Remote Play**.
2. To turn the console on from your Mac: **Settings → System → Power Saving → Features Available in Rest Mode** → turn on **Stay Connected to the Internet** and **Enable Turning On PS5 from Network**.

On a PS4: **Settings → Remote Play Connection Settings** → turn on **Enable Remote Play**, then **Power Save Settings → Set Features Available in Rest Mode** → check **Stay Connected to the Internet** and **Enable Turning On PS4 from Network**.

## 5. Connect DualStream

DualStream follows your Mac's language. To switch to English, open **Réglages → Langue & Style** and pick **English**: the change is instant. Button names below are the English ones, with the French name in brackets.

1. In DualStream, open **Settings → PSN Account** (Réglages → Compte PSN) → **Sign in with PlayStation** and sign in.
2. Your consoles appear in **Settings → Consoles** (Réglages → Consoles). Click **Pair with PIN** (Associer avec PIN) on yours.
3. On the console: **Settings → System → Remote Play → Link Device**. An 8-digit code appears.
4. Type the code in DualStream, then click **Play now** (Jouer maintenant).

Done. Next time, one click on **Play** (Jouer) is enough: DualStream wakes the console and starts the session.

## 6. Connect a controller

- **DualSense or DualShock 4**: USB cable, or Bluetooth (System Settings → Bluetooth, holding PS + Create/Share until the light flashes).
- **Xbox, Switch Pro, MFi**: Bluetooth or cable, like with any Mac game.
- **No controller**: play with keyboard and mouse, and change the keys in **Controller** (Manette), at the top.

## Updating

DualStream tells you when a new version is out and installs it in one click. You can also download the new `.dmg` and replace the app in Applications: your consoles and settings are kept.

## Uninstalling

Drag **DualStream** from Applications to the Trash.

## Troubleshooting

| Problem | Fix |
|---|---|
| The console doesn't show up | The Mac and the console must be on the same network, with Remote Play enabled. Otherwise, add the console's IP address with **Manual IP** (IP Manuelle). |
| The console doesn't turn on | Check the rest mode settings (step 4). |
| The picture stutters | Choose **Automatic** in Settings → Picture & Smoothness, connect the console with Ethernet, or pick **Stream for weak / unstable Wi-Fi** in Settings → Video (Advanced mode). |
| "DualStream is damaged" | Download the `.dmg` again from the releases page, then repeat step 3. |

Still stuck? [Open an issue](https://github.com/Nadhir-BM/DualStream/issues) and paste the text from **Settings → Diagnostics** (**Copy** button).

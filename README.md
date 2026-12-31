# astraOS sur ASUS Chromebook CM1406 — port non officiel

Installer et démarrer **astraOS** sur une clé USB dans l'**ASUS Chromebook CM1406** (`google,tarkin`, MediaTek MT8189, Mali-G57, Wi-Fi MT7925), depuis ChromeOS en mode Développeur — **sans SSH et sans second ordinateur**, exactement comme le port Arch Linux du même appareil : [boot-arch-linux-on-CM1406-asus-without-using-ssh](https://github.com/codebutnotnerd/boot-arch-linux-on-CM1406-asus-without-using-ssh).

ChromeOS reste intact sur le stockage interne. On démarre Astra depuis la clé (Ctrl+U), on la retire pour retrouver ChromeOS.

> **Statut : v0.1, premier port — pas encore testé sur matériel réel.** La mécanique d'installation (partitionnement GPT, noyau ChromeOS re-signé, flags USB) est reprise du port Arch éprouvé sur ce même appareil. Ce qui reste à valider sur la machine : le bureau Astra sur le GPU Mali (Pilote Mesa Panfrost/Panthor face au noyau 6.6 de ChromeOS), l'audio et les détails d'ergonomie. Voir [État du matériel](#etat-du-materiel) et la [check-list de test](docs/PORT.md#check-list-de-test-sur-lappareil).

## Pourquoi l'ISO astraOS ne démarre pas telle quelle sur le CM1406

astraOS (Debian 13 + bureau maison) fournit une ISO ARM64 qui démarre en **UEFI via Limine**, avec un **noyau Debian** et un système *live* en squashfs. Le CM1406 n'a pas d'UEFI : il démarre via le **boot vérifié ChromeOS (vboot/depthcharge)** qui charge un noyau **signé** depuis une partition GPT, et son noyau 6.6.x est le seul à connaître le MT8189 (DTB + overlays dans le FIT, firmware, audio).

Ce port fait donc trois adaptations, sans toucher au système Astra lui-même :

| | ISO astraOS officielle | Port astra-cm1406 |
|---|---|---|
| Amorçage | UEFI + Limine (`BOOTAA64.EFI`) | Noyau ChromeOS **recopié et re-signé** (`futility vbutil_kernel --repack --flags 0`) sur la p1 GPT de la clé, flags `dev_boot_usb` |
| Noyau / modules | Kernel Debian `linux-image-arm64` | **Noyau ChromeOS en cours d'exécution**, ses `/lib/modules/<version>` et `/lib/firmware` recopiés sur la clé par l'installeur |
| Racine | Live squashfs + installateur EFI | Rootfs Debian+Astra extrait du squashfs et installé **en ext4** sur la p2 ; `astra-init` (PID 1) monte lui-même proc/sys/dev/run — aucun initrd requis |

Le rootfs pré-construit (`astra-cm1406-rootfs-<version>.tar.gz`) est fabriqué à partir de l'ISO aarch64 officielle : voir [Construction du rootfs](#construction-du-rootfs) et `tools/make-rootfs.py`. Il ne contient **ni noyau Debian, ni compte utilisateur** : au premier démarrage, c'est l'assistant de configuration natif d'astraOS qui crée le compte (c'est son comportement quand aucun utilisateur n'existe).

## Prérequis

- ASUS Chromebook CM1406 en **mode Développeur** (écran de vérification désactivée). Un Chromebook administré peut bloquer le mode Développeur.
- Clé USB ou SSD USB de **16 Go conseillés** (8 Go minimum), intégralement effacée.
- Wi-Fi : pour télécharger le rootfs (~1,5 Go) pendant l'installation, puis une fois au premier démarrage pour l'activation Astra. Un partage de connexion téléphonique convient.
- Uniquement votre machine : ne lancez pas ceci sur un appareil qui ne vous appartient pas.

## Installation (depuis ChromeOS, sans SSH)

1. Téléchargez la source de ce dépôt (zip de release ou `rootfs-v…`) **et** le rootfs `astra-cm1406-rootfs-<version>.tar.gz` + son `.sha256` dans **Téléchargements** de ChromeOS. L'installateur détecte ce fichier local (vérifié par son `.sha256`) et ne télécharge alors **rien** ; sans fichier local, il télécharge le tarball **directement dans le dossier du dépôt** (il y reste pour les installations suivantes, hors-ligne) avec reprise automatique après chaque coupure, sans relance manuelle. Chaque téléchargement affiche une **barre de progression** en temps réel, et tout le journal de l'installation s'affiche en direct sous tes yeux (il est aussi écrit dans `/var/tmp/astra-cm1406-install.log`, visible en `tail -f` depuis un autre terminal). (Le tarball n'est pas dans le dépôt git lui-même : GitHub refuse les fichiers > 100 Mio dans l'historique.)

2. Ouvrez crosh (`Ctrl+Alt+T`), entrez `shell`, dézippez :

   ```sh
   cd /var/tmp
   bsdtar -xf ~/MyFiles/Downloads/<zip-du-depot>.zip
   ls
   ```

3. Branchez la clé USB. Ouvrez **VT2** (`Ctrl+Alt+Refresh`), connectez-vous en `chronos`, puis :

   ```sh
   cd /var/tmp/<dossier-extrait>
   bash scripts/identify-device.sh   # verification de l'appareil et des outils
   sudo bash install.sh
   ```

   VT2 est en QWERTY — sans gravité ici : aucun mot de passe n'est demandé par l'installeur (le compte Astra se crée au premier démarrage, dans l'assistant, au clavier du bureau).

4. Vérifiez le périphérique affiché, retapez son chemin (`/dev/sdX`) pour confirmer l'effacement. L'installeur **refuse le disque interne** (eMMC) et tout disque non vu comme USB. Une installation interrompue reprend en relançant la même commande.

5. Éteignez, rallumez, et à l'écran de vérification : **Ctrl+U** (ou « Boot from external disk »). Attendez 1–2 minutes : le démarrage Astra puis l'assistant de configuration apparaissent.

Options utiles : `sudo bash install.sh --dry-run` (rien n'est écrit), `--fresh`, `--rootfs <fichier>`.

## Après le premier démarrage

- L'assistant Astra vous fait choisir langue, réseau et compte ; une connexion internet est nécessaire une fois pour l'activation, comme sur l'ISO officielle.
- Un autodiagnostic matériel (`cm1406`) tourne au démarrage et écrit `/var/log/astra/cm1406.log` : GPU vu (panfrost/panthor ?), Wi-Fi MT7925, carte audio `mt8189_rt5650`, firmwares en erreur.
- Touches F6/F7 (luminosité), F8 (rétroéclairage clavier) et volume : gérées par le bureau Astra comme sur les autres machines — à confirmer sur ce modèle.
- Suspension désactivée (le matériel dort mal, constat du port Arch) ; la fermeture du rabat n'éteint pas l'écran.

## ⚠️ Mises à jour : ne lancez pas la mise à jour système d'astraOS

Le mécanisme de mise à jour d'astraOS écrit un noyau Debian et une partition EFI/Limine (`crates/init/src/boot.rs`) — inexécutable sur ce materiel. **N'utilisez pas « Mettre à jour » dans Astra sur cette clé.** Pour changer de version : régénérez la clé avec `install.sh` (le rootfs est reconstruit depuis la nouvelle ISO officielle, voir ci-dessous). Les applications Linux/Flatpak, elles, s'installent normalement.

Après une **mise à jour ChromeOS**, le noyau en cours change : la clé garde l'ancien noyau et ses modules (elle démarre toujours, ses modules sont sur p2). Si elle ne démarre plus : `sudo bash scripts/repair-boot.sh`. Pour suivre le nouveau noyau ChromeOS : refaites la clé.

## Dépannage

| Problème | Action (depuis ChromeOS VT2 sauf mention contraire) |
| --- | --- |
| ChromeOS démarre au lieu de la clé | `sudo bash scripts/repair-boot.sh` (flags USB + noyau réécrit) |
| Écran noir / bloqué sur le logo | `sudo bash scripts/check-usb.sh` : lit les journaux Astra sur la clé (GPU, modules, fstab) |
| Bureau sans accélération ou cassé | `sudo bash scripts/set-cmdline.sh /dev/sdX --basic` (rendu logiciel forcé), puis `--normal` pour revenir |
| Démarrage bloqué mystérieux | `set-cmdline.sh /dev/sdX --debug` (délai racine + panic/reboot auto), puis relire `/sys/fs/pstore/console-ramoops-0` |
| L'installeur ne voit pas la clé | Rebranchez, attendez quelques secondes, autre port, sans hub ni Files app ouvert |
| « Clé en cours d'utilisation » | Fermez le Files app / démontez la clé, relancez (l'installeur refuse d'écrire tant qu'elle est montée) |
| Plus de Wi-Fi après une mise à jour ChromeOS | Les modules de la clé ne correspondent plus au noyau copié : refaites la clé (`install.sh`) |
| « Recherche de réseaux Wi-Fi… » sans aucun réseau (clé 0.1.0) | Firmwares MT7925 manquants : `sudo bash scripts/fix-wifi.sh` depuis ChromeOS (sans réinstaller), puis redémarrez sur la clé |
| Pilotes dit « MediaTek Wi-Fi — Fonctionne » mais aucun réseau trouvé | Pilote+firmware OK. Cause n°1 (terrain) : domaine réglementaire sans pays (`country=FR` requis dans wpa_supplicant — posé par `fix-wifi.sh`, qui fournit aussi l'outil `iw` absent de l'ISO Astra (release `tools-v0.1.0`)) ; ensuite rfkill/radio et scan sans MAC randomisée (même script). Cause racine terrain : service `wpa-supplicant` absent d'Astra (NM `unavailable`, aucun scan) — ajouté par `fix-wifi.sh`. Connexion refusée malgré le scan : domaine FR forcé à tous les niveaux (modprobe + service + dispatcher) et firmware ChromeOS prioritaire — même script. Depuis Astra : `sudo /usr/local/libexec/cm1406/wifi-diag` tranche ; antenne seulement si pays OK + radio débloquée + scan forcé vide (fils coaxiaux sur la carte MT7925, machine éteinte, à reclipser) |

## État du matériel

Testé sur CM1406 **par le port Arch** (même noyau ChromeOS, mêmes firmwares — donc acquis pour la plate-forme) ; **à confirmer sous Astra** tant que le premier test matériel du port n'a pas eu lieu :

- ✅ amorçage USB en mode Développeur, écran/clavier/touchpad intégrés — testés sous Astra sur l'appareil (l'assistant démarre). Wi-Fi MT7925 : ✅ sous le port Arch, bug de firmwares manquants sous Astra 0.1.0 corrigé en 0.1.1 (`fix-wifi.sh` pour les clés existantes, test matériel en attente)
- ✅ audio (carte `mt8189_rt5650`, profils UCM et règles WirePlumber repris et adaptés dans `hardware/overlay/`)
- ❓ GPU Mali-G57 : le bureau Astra est un compositeur DRM/KMS qui dessine via Mesa/EGL (Panfrost ou Panthor selon le module du noyau 6.6 ChromeOS) avec repli logiciel automatique — le module réellement présent et la compatibilité Mesa ↔ noyau sont **le point à valider en premier** (journal `cm1406.log`)
- ❓ rétroéclairage clavier, micro casque, jack 3,5 mm, tactile : non confirmés (déjà incertains sous le port Arch)
- Décodage vidéo matériel : absent (comme sous le port Arch), la vidéo passe par le CPU
- Suspension : désactivée volontairement

Détails techniques et check-list de validation : [docs/PORT.md](docs/PORT.md).

## Construction du rootfs

Sur un PC Linux ou en CI (pas sur le Chromebook : ChromeOS n'a ni python3 ni git) :

```sh
sudo apt install squashfs-tools libarchive-tools
gh release download --repo tnuproject/astraos --pattern '*-aarch64.iso' --pattern 'SHA256SUMS' --dir upstream
sudo python3 tools/make-rootfs.py --iso upstream/astraOS-*-aarch64.iso \
  --expected-sha256 <sha256-de-la-ligne-aarch64-de-SHA256SUMS> \
  --out astra-cm1406-rootfs-0.1.0.tar.gz --version 0.1.0
```

Le workflow `.github/workflows/build-rootfs.yml` automatise exactement cela (tag `rootfs-v*` → release avec archive + `.sha256`). Le builder retire le noyau Debian, applique `hardware/overlay/` (modules à charger, quirks touchpad, elogind sans suspension, UCM audio, autodiagnostic), vide `machine-id`, et vérifie le résultat (PID 1 = `astra-init`, binaire ARM64, aucun compte/lock racine) avant empaquetage.

## Remerciements et licences

- **astraOS** — [tnuproject/astraos](https://github.com/tnuproject/astraos) (GPL-3.0-or-later). Ce port réutilise son rootfs ARM64 officiel ; il n'est ni affilié ni approuvé par ses auteurs, et le nom/les logos astraOS restent les leurs.
- **Port Arch du CM1406** — [codebutnotnerd/boot-arch-linux-on-CM1406-asus-without-using-ssh](https://github.com/codebutnotnerd/boot-arch-linux-on-CM1406-asus-without-using-ssh) : géométrie GPT, re-signature du noyau, ligne de commande, sécurité USB et réglages matériels éprouvés sur cette machine. Les fichiers d'`hardware/overlay/` issus de ce travail (profils audio UCM, WirePlumber, quirks) restent sous leur licence (PolyForm Noncommercial 1.0, usage non commercial) — voir [NOTICE.md](NOTICE.md). Le reste de ce dépôt est sous GPL-3.0.
- ASUS, MediaTek, Google : marques de leurs propriétaires ; aucune affiliation.

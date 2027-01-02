# Notes techniques du port astra-cm1406

Pourquoi l'ISO astraOS ARM64 ne peut pas démarrer sur le CM1406, comment ce
port la fait démarrer, et ce qui reste à valider sur l'appareil.

## La chaîne de démarrage des deux côtés

**astraOS officielle (UEFI)** : firmware → Limine (`BOOTAA64.EFI` sur l'ESP)
→ noyau Debian + initrd (`initramfs-tools` + crochet `astra-init live`)
→ squashfs live monté en overlay, ou racine installée + partition EFI que
`astra-init kernel` (`crates/init/src/boot.rs`) maintient à jour.

**CM1406 (ChromeOS vboot)** : ROM → depthcharge → partition **noyau signée**
(GPT type `kernel`, ici la p1 de la clé) → noyau ChromeOS 6.6.x (FIT avec
DTB `mt8189-skywalker-tarkin` + overlays clavier/touchpad/rétroéclairage)
→ racine désignée par la ligne de commande, PID 1 = `/sbin/init`.

Il n'y a ni UEFI, ni GRUB/Limine possible : depthcharge ne charge que des
noyaux vérifiés/signés avec les clés développeur (`kernel_data_key`).

## Ce que fait ce port

1. **Builder** (`tools/make-rootfs.py`, PC/CI) : extrait `astra/root.sqfs`
   de l'ISO aarch64 officielle, retire le noyau Debian (`/boot/vmlinuz*`,
   `/usr/lib/modules/*` — remplacés au moment de l'installation), applique
   `hardware/overlay/`, vide `machine-id`, et paquette le tout en tar.gz.
   Aucun compte humain n'est créé : `astrad` (`crates/astrad/src/session.rs`)
   démarre alors le bureau en mode « setup » (`ASTRA_SETUP=1`) et l'assistant
   crée le premier compte avec les droits `wheel`/sudo, exactement comme sur
   une installation officielle neuve.

2. **Installeur** (`install/install-usb.sh`, ChromeOS VT2) : suit la recette
   éprouvée du port Arch du même appareil :
   - GPT p1 (64 Mio, type kernel, `KERN-A`, priorité 15) + p2 (reste, `ASTRA`) ;
   - noyau de la partition active ChromeOS recopié, re-signé par
     `futility vbutil_kernel --repack --config <cmdline> --flags 0`
     (le flag `0x1` gelait cette carte ; `0` est la valeur du noyau stock) ;
   - ligne de commande :
     `console= loglevel=7 init=/sbin/init root=PARTUUID=%U/PARTNROFF=1 rootwait rw noinitrd net.ifnames=0 lsm=capability,landlock,yama,bpf cpuidle.governor=teo irqchip.gicv3_pseudo_nmi=1`
     Le point critique est **`lsm=` sans `loadpin`** : le noyau ChromeOS
     épingle le chargement de modules sur sa racine vérifiée ; depuis une
     clé USB, `loadpin` refuserait les modules du Wi-Fi/GPU ;
   - **modules et firmwares recopiés depuis ChromeOS en cours**
     (`/lib/modules/<kver>` → `/usr/lib/modules/`, `/lib/firmware` →
     `/usr/lib/firmware/updates/`) : le noyau Debian de l'ISO ignore le
     MT8189 et le MT7925 en l'état, les firmwares MediaTek inclus dans
     ChromeOS non ;
   - `fstab` avec le PARTUUID réel de p2 (lu par `astra-init` pour remonter
     la racine en lecture-écriture) ;
   - relecture + `futility verify` du noyau écrit, `crossystem
     dev_boot_external/dev_boot_usb=1`, `dev_boot_signed_only=0`.

3. **Sans initrd** : c'est viable parce qu'`astra-init` en PID 1 monte
   lui-même proc/sys/devtmpfs/devpts/shm/run/tmp/cgroup2 (`one.rs::places()`),
   démarre `systemd-udevd`, honore `/etc/modules-load.d/*.conf` par
   `modprobe -b`, `sysctl --system`, tmpfiles, puis les services de
   `/System/Library/Astra/services/` dont `astrad`, qui lance le bureau.
   Le noyau ChromeOS a tout ce qu'il faut en dur (ext4, USB, eMMC, PCIe)
   pour atteindre la racine sur clé USB — c'est le fonctionnement déjà
   éprouvé du port Arch sur cette machine.

## GPU Mali-G57 : pilotes permux embarqués (terrain 37)

Le bureau Astra (`sysboard`) est son propre compositeur DRM/KMS : il ouvre
`/dev/dri/card*`, prend la carte (KMS master) et dessine via **EGL/GLES**
chargé dynamiquement (`sysboard/src/egl.rs`). Il lui faut un pilote Mesa
pour le Mali-G57. Comme permux (Debian pour la même machine), nous
embarquons leurs paquets userspace arm64 — **le noyau reste celui de
ChromeOS ré-signé**, seuls les pilotes utilisateurs changent :

* `permux-opengl` — Mesa 26.3.3 + correctif permux : GLSL ES 3.00 pour
  le bureau standard (mutations / GLFW sans `PAN_MESA_DEBUG=gl3`), plus
  de flushes inutiles, correctif de tuile noire (`nocrc`). Bibliothèques
  **à côté** (`/usr/lib/permux/gl/lib`), activées par
  `/etc/ld.so.conf.d/00-permux-opengl.conf` (prioritaire sur Debian).
* `permux-vulkan` — `panvk` pour Mali-G57 (expérimental) : bibliothèque
  système + ICD JSON dans `/usr/share/vulkan/icd.d/`.
* `permux-vaapi` — driver VA-API `v4l2_request` (décodage matériel
  H.264/VP9…) + firmware SCP dans
  `/usr/lib/firmware/updates/mediatek/mt8189/`.

Intégration : le builder CI (`tools/permux_gpu.py`, appelé par
`embed_gpu()` dans `make-rootfs.py`) télécharge les `.deb` depuis le
dépôt APT permux (`apt.permux.qd.je`, suite `trixie`) et les extrait
(ar + tar.xz/gz, zstd si dispo), puis complète les bibliothèques
d'exécution Debian manquantes (`libvulkan1`, `libva2`, `libva-drm2`,
`libdisplay-info2`). Aucune vérification de hache des paquets
(terrain 38, demande utilisateur). Piège du dépôt permux (terrain
37b) : son index échappe les `_` des `Filename` en `\_` et liste deux
versions par paquet — les URLs doivent être déséchappées et la
version la plus élevée choisie (comparaison Debian), sinon le
téléchargement part en 404 et le SHA256 diverge. Désactivable avec
`ASTRA_EMBED_GPU=0`. Pour les tarballs antérieurs au terrain 37,
l'installateur provisionne au moment de l'installation
(`provision_gpu` dans `install/install-usb.sh`) — non bloquant : en cas
d'échec, le Mesa Debian reste en place.

**Terrain 54 — constats GPU vérifiés sur l'appareil (2026-12-30) :
le noyau ChromeOS tient le Mali-G57 en DDK proprio, pas en
mainline.** La prémisse ci-dessus (« seuls les pilotes utilisateurs
changent ») est **infirmée pour ce noyau** par mesures directes :
`dmesg` → `mali 13000000.gpu: Kernel DDK version r54p1-12eac0`,
« Detected G-57 variant » ; le DDK est **compilé dans le noyau**
(`lsmod` vide), nœud `/dev/mali0` présent ; `modinfo panfrost` et
`modinfo panthor` → **« Module not found »** : aucun des deux
pilotes mainline n'existe dans ce noyau. Or Mesa panfrost/panvk
(permux) exigent un pilote noyau panfrost/panthor — incompatibles
avec le DDK (interface différente) : **l'intégration permux du
terrain 37 est donc inerte sur le noyau ChromeOS** (et, sur la clé
de test antérieure au terrain 37, les libs permux sont absentes de
toute façon). `/dev/dri/renderD128` appartient à `mediatek-drm`
(l'affichage), pas au GPU. Aucune `libmali` userspace dans le
rootfs : le bureau tourne en **rendu logiciel Mesa** (cohérent avec
un usage fonctionnel mais sans accélération). Le champ GPU vide du
gestionnaire de tâches est un **troisième** sujet, indépendant :
l'amont (`sysboard/src/host.rs`, `cards()`) ne lit que
`/sys/bus/pci/devices` classe `03xx` — un Mali de plateforme n'y
paraît jamais, même avec un pilote fonctionnel (limitation amont,
cosmétique). Pistes d'accélération réelles : blob userspace DDK
`libmali` assorti r54p1 (externe, licence à clarifier) ou noyau
mainline avec panfrost. La seconde voie a été prise au terrain 55.
Pour les builds mono-noyau ChromeOS, `ASTRA_EMBED_GPU=0` évite
d'embarquer des libs inertes.

**Terrain 55 — double slot noyau, essai permux/panfrost (2026-12-30,
à valider au champ) :** permux (Debian pour la même machine) prouve
qu'un noyau mainline (linux-next + patches MT8189/tarkin) avec
panfrost fait tourner KDE/Wayland sur ce CM1406. Nous adoptons la
même voie sans jamais bricker la clé : le builder
(`tools/permux_kernel.py`, `embed_kernel()`, désactivable par
`ASTRA_EMBED_KERNEL=0`) télécharge le `.deb` `linux-image-permux`
(depuis `apt.permux.qd.je`, version résolue via le `Depends` du
méta-paquet) et embarque `Image`, les DTBs tarkin et les modules
dans le tarball, plus les outils Debian nécessaires sur la machine
(`update-initramfs`/`kmod`/`cpio`/`klibc-utils`, `mkimage`,
`cgpt`/`futility`). Si le tarball porte ce noyau, l'installateur
partitionne en **deux slots de 128 Mio** : p1 = noyau permux en
**slot d'essai** (`successful=0`, 3 essais, priorité 15), p2 =
noyau ChromeOS re-signé en **repli garanti**, p3 = racine. Le
slot d'essai est un **FIT mono-DTB signé devkeys** (`mkimage` +
`futility vbutil_kernel --pack` ; `vtbuild` de permux n'est pas
disponible ici) : le DTB est celui de **cet** appareil, choisi par
comparaison du `compatible` et de la propriété `linux,keymap` avec
l'arbre en cours d'exécution ; l'initrd est généré sur la machine
en chroot arm64 natif (`update-initramfs`). Si le firmware échoue
3 fois sur p1, il démarre p2 automatiquement. Après 1 minute de
session bureau sous le noyau permux, le service overlay
`cm1406-kernel-check` promeut le slot d'essai
(`successful=1`, définitif) — miroir du `permux-kernel-check` de
permux. Toute préparation permux qui échoue dégrade en
installation ChromeOS seule sur ce layout (cmdline adaptée) : la
clé démarre toujours. Forcer le repli ChromeOS à tout moment,
depuis ChromeOS VT2 : `sudo cgpt add -i 1 -P 0 <clé>`. Reste à
valider au champ : boot du FIT par depthcharge, initrd (racine
USB), panfrost effectif (`glxinfo`/renderer), et le reste du
matériel sous noyau mainline (Wi-Fi mt7925e, son nau8825,
rétroéclairage, veille) — le repli p2 garantit le retour.

**Terrain 56 — pile graphique maison, zéro binaire Permux (2026-12-30,
demande utilisateur) :** les paquets userspace Mesa de Permux
(terrain 37) sont **retirés** : plus d'`embed_gpu` téléchargeant
leur dépôt APT, plus de provisionnement `provision_gpu` à
l'installation, plus de `/usr/lib/permux/gl/lib` ni de
`00-permux-opengl.conf`, plus de chemin VAAPI dédié. À la place,
notre CI construit Mesa depuis le paquet source Debian trixie
(code Mesa upstream : panfrost + gallium-va `v4l2_request`) —
workflow `.github/workflows/build-mesa.yml`, publication en
release `mesa-v0.1.0` — et le builder l'intègre par-dessus le Mesa
Debian du rootfs (`embed_mesa`, mêmes chemins standards ;
`ASTRA_EMBED_MESA=0` pour désactiver), avec le même repli côté
installateur (`provision_mesa`). Release injoignable = le Mesa
Debian du rootfs est conservé (il contient déjà `panfrost_dri.so`).
Le noyau d'essai du terrain 55 ne change pas : le pilote noyau
panfrost est du code upstream Linux/Mesa, pas un pilote Permux
(seul l'emballage « noyau mainline + patches MT8189 » vient de
chez eux). Validation attendue après réinstallation : sous le
noyau d'essai, `glxinfo` annonce un renderer Panfrost (Mali-G57)
avec notre Mesa ; sous le noyau ChromeOS de repli, rendu logiciel
inchangé (terrain 54).

Session (overlay `/etc/astra/environment`, terrain 56) :
`PAN_MESA_DEBUG=gl3,nocrc` (OpenGL 3.3 pour le bureau, tuiles noires
évitées sur Mali-G57) ; `GDK_DISABLE=vulkan` (notre pile ne livre
pas de Vulkan) ; `LIBVA_DRIVER_NAME=v4l2_request` (driver VAAPI de
notre Mesa, chemin standard `dri/`). Le cache du chargeur est
régénéré au démarrage par le service `cm1406-gpu`, et par
`ldconfig -r <root>` au build quand c'est possible.

Vérification sur la machine : lancer le bureau (écran sans artefacts),
`glxinfo` (renderer Panfrost sous le noyau d'essai), `vainfo`
(driver `v4l2_request`, profils H.264/VP9). `vulkaninfo` sans ICD
est normal : notre pile ne livre pas de Vulkan (terrain 56).

- module noyau : **Panfrost** (OpenGL ES) ou **Panthor** (Vulkan) selon les
  options du noyau 6.6 ChromeOS du CM1406 — à lire dans le journal
  `cm1406.log` et dans `/lib/modules/<kver>/kernel/drivers/gpu/drm/` ;
- replis intégrés : si EGL échoue, le CPU dessine (software) ; si le bureau
  meurt plusieurs fois, `astrad` bascule en Recovery Tool ; la commande
  **`astra.graphics=basic`** force ce mode dès le départ (`cards_off()` dans
  `one.rs`, `ASTRA_SAFE=1` côté `astrad`) — c'est `--basic` de
  `set-cmdline.sh` ;
- nota : la liste de modules blacklistés par `cards_off()` (i915, amdgpu,
  nouveau…) ne contient **ni panfrost ni panthor**, le Mali n'est donc pas
  coupé par ce mécanisme.

## Audio

La carte est `mt8189_rt5650` (codec RT5650 sur SoC MT8189). Debian apporte
PipeWire/WirePlumber/ALSA ; l'overlay ajoute le profil UCM `mt8189_rt5650`
et les règles WirePlumber repris du port Arch, où ils ont été établis sur
l'appareil.

**Terrain 39 — retour au combo prouvé (terrains 29+34), après l'échec
du terrain 36.** Le terrain 36 avait remplacé ce combo par l'UCM de
permux (`BootSequence` + `JackControl`, écrit pour leur driver mainline
patché) en espérant un profil HiFi natif : sur le noyau 6.6 ChromeOS,
aucun profil HiFi n'est exposé et la machine reste muette. Le combo
restauré est celui qui a effectivement produit du son sur l'appareil :

- WirePlumber force `pro-audio` (un nœud par PCM, `api.acp.auto-profile`
  off) en 48 kHz S16LE, haut-parleur et micro interne prioritaires, et
  `session.suspend-timeout-seconds = 0` sur ces deux nœuds (terrain 34 :
  sans cela, SPA relit le volume ALSA à 0 à la reprise et le volume
  réglé s'effondre au repos) ;
- au boot, le service `cm1406-audio` lance `audio-route` : alsaucm
  applique le profil UCM HiFi du port Arch (devices Speaker/Headphone/
  Internal Mic/Mic) hors ACP et borne le gain matériel du haut-parleur
  à 22 (`audio-route headphone` pour basculer sur la prise jack ;
  `audio-route info` pour l'état) ;
- le superviseur de session des terrains 30–35 (volume/jack automatiques)
  ne revient pas : il était fragile, et le correctif terrain 34 rend le
  volume au repos stable sans lui.

**Terrain 40 — tout par les Réglages.** La page Son d'AstraOS choisit la
sortie via wpctl/pactl dans la session (`sysboard/speak.rs`, vérifié
amont) ; en pro-audio, cela change le sink par défaut sans router le
codec. Le gardien `cm1406-audio-gui` fait le pont : il surveille le sink
par défaut (et l'événement jack evdev) et applique la route codec
(`audio-route`) dès que la sélection GUI change — brancher un casque
bascule aussi automatiquement. Les nœuds pro-audio portent les libellés
`Speakers` / `Headphones` / `Internal microphone` pour les afficher
correctement dans la page Son. Aucune commande terminal requise.

**Terrain 48 — le pont Son passe sur `wpctl`.** Constat terrain :
`pactl` est absent du rootfs publié (`wpctl` y est), donc la
surveillance du sink par défaut du terrain 40 échouait en silence
et la page Son des Réglages ne routait pas le codec. Le gardien
interroge désormais `wpctl status` (marqueur `*` de la section
Sinks ; les noms affichés sont les libellés `Speakers`/
`Headphones` du terrain 40, que `route_for` reconnaît déjà) et
`wpctl set-default <id>` pour aligner le défaut GUI sur le jack ;
`pactl` reste en repli s'il est présent. La bascule jack reste
directe par evdev (et les périphériques d'entrée ne sont plus
ouverts en double).

**Terrain 49 — F13/F14 règlent le gain matériel.** Constat terrain :
l'OSD de volume bouge mais le son ne change pas — en pro-audio, le
volume du nœud PipeWire ne pilote pas le gain du codec (fixé par
`audio-route` : « Speaker Playback Volume », borné à 22 pour éviter
la distorsion des petits haut-parleurs). Le gardien capte donc
aussi `KEY_VOLUMEUP`/`KEY_VOLUMEDOWN` sur les evdev déjà surveillés
pour le jack : il ajuste le volume ALSA de la route active
(haut-parleur borné à 22 comme `audio-route` ; casque : contrôle
découvert dans `amixer scontrols`, borné à son maximum) et
resynchronise le volume du nœud (`wpctl set-volume`) pour que
l'OSD reflète le gain réel. `audio-route` continue de rappliquer
la borne 22 du haut-parleur à chaque changement de route
(terrain 39, inchangé). (L'échec du premier essai terrain 49 sur
le stick était un artefact de déploiement : le gardien avait
démarré une minute *avant* le téléchargement du nouveau fichier,
donc tournait sur l'ancien code — `stat` du fichier contre
`lstart` du processus tranche ce genre de doute. Une hypothèse
49b « le poll gelait la boucle » a été réfutée sur place : aucun
enfant bloqué, `wpctl status` répond en rc=0 immédiat.)

**Terrain 50 — repli quand WirePlumber n'a aucun sink par défaut.**
Constat terrain (sortie `wpctl status` complète) : aucun sink
n'est étoilé et « Default Configured Devices » est vide — l'état
WirePlumber frais n'a pas de défaut. Le parseur terrain 48 est
innocent (les lignes réelles `49. Speakers [vol: 1.00]` matchent),
mais faute d'étoile le poll ne journalisait jamais de route et la
resynchronisation de volume `wpctl set-volume` du terrain 49 ne
visait aucun sink. Correctif : sans étoile, le poll retombe sur
la route du jack (haut-parleur sinon, comme au boot via
`audio-route`), et la resynchronisation vise le sink de la route
active. Reste ouvert, en diagnostic : à chaque F13/F14 le shell
réécrit le volume du nœud (retour observé à 1.00) et PipeWire
resynchronise le mixer ALSA dessus, écrasant le gain matériel du
gardien (le contrôle « Speaker Playback Volume » revient à 2
après chaque appui, alors qu'il tient 20 tout seul sans appui).

**Terrain 51 — le shell écrase le contrôle ALSA à chaque touche.**
Identification terrain en trois probes : (1) sans appui, le
contrôle tient 20 indéfiniment ; (2) `wpctl set-volume` du nœud à
0.5/0.9/0.1 laisse le contrôle à 20 — PipeWire ne resynchronise
pas ce mixer (volume logiciel, pas de `api.alsa.soft-mixer` aux
props) ; (3) surveillance horodatée toutes les 250 ms pendant des
appuis F13/F14 : la valeur ne montre jamais 2, elle oscille entre
les écritures du gardien (1 et 3), alors que le gardien lit
**toujours 2** au moment de l'appui — le shell écrit donc 2 dans
le contrôle ALSA au moment même de la touche, et le gardien
l'écrase dans la milliseconde suivante avec sa valeur fausse
(lue après l'écrasement). Correctif : les pas ne partent plus de
la valeur lue mais d'une cible interne au gardien par contrôle
(`_TARGETS`), réaffirmée au matériel même en borne (22), et
invalidée à chaque changement de route (`audio-route` réapplique
ses bornes). Validation simulée : lectures forcées à 2 → pas
2→3→4→5→4 et réaffirmation à 22. Le shell gardant ses propres
écritures du nœud, l'OSD reste approximatif ; le gain audible,
lui, suit la cible du gardien.

**Terrain 52 — le « 2 » lu partout était un regex, pas le shell.**
Relecture des projets amont (`tnuproject/astraos`) à la demande :
le shell (`sysboard/src/board.rs`, action `volup`/`voldown`) ne
fait que `wpctl set-volume @DEFAULT_AUDIO_SINK@` sur le volume du
nœud (±0,0625, `host.volume()`) — jamais d'ALSA, jamais `pactl`
dans le Rust (l'amont installe `pulseaudio-utils`, notre rootfs
publié non, d'où le terrain 48). Le shell est donc innocent de
l'écrasement ALSA soupçonné au terrain 51. La vraie cause, cette
fois lue dans la sortie `amixer cget` du stick : la ligne
d'en-tête `; type=INTEGER,...,values=2,min=0,max=39` compte les
**canaux** ; notre regex `values=(\d+)` prenait la première
occurrence et lisait donc **toujours 2** comme volume depuis le
terrain 49 — les pas écrivaient 3/1 depuis cette fausse base, et
avec la cible interne du terrain 51 initialisée sur cette lecture,
le gain matériel pouvait être conduit à 0 (perte totale de son
rapportée après déploiement 50+51, récupérable par
`audio-route speaker` + `cset ... 22,22`). Correctif : lecture
sur la ligne `: values=N,N` uniquement
(`":\s*values=(\d+)"`), validée sur la sortie `cget` réelle du
stick (`(20, 39)` au lieu de `(2, 39)`) — les mocks de validation
des terrains 49/51 ne contenaient pas la ligne d'en-tête, d'où les
faux positifs. La cible interne du terrain 51 reste en place
(inoffensive, et elle réaffirme la borne). **Validation terrain**
(2026-12-30) : son restauré par `audio-route speaker` + `cset
22,22` avant déploiement, puis téléchargement du gardien corrigé
et reboot — F13/F14 règlent audiblement le gain matériel (progression
22→21→… dans le log), critère d'acceptation du terrain 49 atteint.
Les terrains 49 à 52 sont fusionnés sur `main` (PR #57, #59, #60,
#61 ; snapshot propre vérifié : 62 tests OK, 1 skipped). La PR #58
(49b, hypothèse « poll gelé ») reste fermée sans fusion, réfutée
sur le stick.

**Terrain 53 — F8 redevient un interrupteur 0 ↔ 100 %.** Constat
terrain (lectures sysfs `/sys/class/leds/chromeos::kbd_backlight`
`brightness`, max = 100, entre appuis F8 uniques) : 70 → 35 → 70
→ 100 → 0 — le gardien `kbdlight` cycle par paliers
(0/35/70/100 %) à chaque F8, faute de réponse d'`astrad` dans son
délai de 250 ms. Le comportement d'origine (AstraOS amont :
`sysboard` bascule un état interne 0/1, `astrad` écrit
`v × max_brightness`) est un va-et-vient direct éteint ↔ pleine
puissance. Correctif dans `kbdlight` : le TOGGLE suit
`< seuil 0.5 → 1.0` sinon `0.0`, comme l'amont ; les touches
UP/DOWN gardent leurs paliers. Si `astrad` répond un jour dans le
délai, le gardien s'efface toujours (son `read_level` comparé) —
et son va-et-vient produit le même résultat que celui d'`astrad`.
**Validation terrain** : test sysfs avant application (séquence
70 → 35 → 70 → 100 → 0 ci-dessus), puis déploiement du gardien
corrigé (téléchargement + `pkill`, service `Restart=always`) —
va-et-vient 0 ↔ 100 % confirmé sur la machine ; `main` vérifié en
snapshot propre (63 tests OK, 1 skipped), PR #57–#63 fusionnées
(#58 fermée sans fusion, réfutée).

## Mises à jour — le piège

`astra-update` et le crochet postinstaleurs du noyau Debian appellent
`astra-init kernel` → `boot.rs::lay()` : copie de `vmlinuz`/`initrd.img`
Debian sur une partition `/boot/efi` FAT et génération d'un `limine.conf`.
Sur le CM1406, cette partition n'existe pas (la p1 est un noyau signé
vboot) et un noyau Debian ne connaît pas le MT8189. **Ne pas lancer la
mise à jour système d'Astra sur cette clé.** La voie de mise à jour du port :
reconstruire le rootfs (builder CI) et réinstaller la clé. Les paquets
Debian applicatifs (apt/Flatpak) restent utilisables.

Après une mise à jour ChromeOS (nouveau noyau), la clé démarre toujours sur
son propre noyau+modules copiés ; suivre le nouveau noyau ChromeOS demande
de refaire la clé. `set-cmdline.sh` refuse d'écrire un noyau dont les
modules correspondants ne sont pas sur la clé.

### Pilotes vidéo / GPU (terrain 37)

- [ ] Bureau sans artefacts sur le Mali-G57 avec notre Mesa maison
      (terrain 56, panfrost) sous le noyau d'essai ; `ASTRA_SAFE=1`
      toujours disponible en repli.
- [ ] `vulkaninfo` sans ICD : normal, notre pile ne livre pas de
      Vulkan (terrain 56 ; ne pas réintroduire l'ICD panvk Permux).
- [ ] `vainfo` montre le driver `v4l2_request` avec H.264/VP9 en
      décodage matériel (mesa-va-drivers maison, chemin standard) ;
      le firmware SCP est en place sous
      `/usr/lib/firmware/updates/mediatek/mt8189/`.

## Check-list de test sur l'appareil

À dérouler dans l'ordre, en notant les résultats (registre à créer dans
`docs/` ou en issue, sans UUIDs de partition, HWID, MAC ni SSID) :

1. `bash scripts/identify-device.sh` depuis VT2 : carte, noyau, outils.
2. `sudo bash install.sh --dry-run` : programme affiché conforme.
3. Installation complète sur clé (16 Go), démarrage Ctrl+U.
4. Premier écran : photo de démarrage Astra (framebuffer simpledrm) ou
   écran noir ? Si noir > 3 min : éteindre, `check-usb.sh` depuis ChromeOS.
5. Assistant Astra : affichage, clavier (AZERTY/QWERTY), touchpad.
6. Bureau ouvert : `cm1406.log` — relever le pilote GPU (`card*/device/driver`),
   présence de `/dev/dri/renderD128`, erreurs firmware MT7925.
7. Wi-Fi (bug 0.1.0 : « Recherche de réseaux… » sans aucun réseau —
   firmwares linux-firmware MT7925 absents du rootfs, corrigé en 0.1.1) :
   associer un réseau dans l'assistant ; vérifier dans les journaux
   NetworkManager (`/var/log/astra/network.log`). Clés 0.1.0 déjà installées :
   `sudo bash scripts/fix-wifi.sh` depuis ChromeOS (télécharge les 3 blobs,
   charge `mt7925e` au boot, débloque le rfkill — sans réinstaller).
   Bug terrain 2 (même symptôme, pilote « Fonctionne » dans l'assistant —
   astrad exige une netdev pour ce statut, donc chip+firmware OK) : scan
   toujours vide. Correctif porté au service `cm1406-wifi` : tentatives
   espacées (l'EC re-bloque après coup), `iw reg set FR`, `nmcli radio wifi
   on`. Diagnostic tranchant : `wifi-diag` (scan forcé) — vide radio
   débloquée ⇒ antenne physique déconnectée, pas un réglage.
   Bug terrain 3 (rapport matériel de l'assistant : « network: Wi-Fi
   down », pilote `mt7925e` lié, commande `wifi-diag` absente car le
   correctif PR#6 n'était pas sur la clé) : ajout d'un hook dispatcher
   NetworkManager (`01-cm1406-rfkill`) qui débloque le rfkill wlan à
   chaque action NM — couvre les re-blocages EC tardifs qu'un service
   one-shot au boot peut manquer. Fenêtre de retentatives du service
   portée à 10 essais.
   Bug terrain 4 (radio ON confirmée par `nmcli radio all`, rfkill non
   bloqué, scan toujours vide) : **domaine réglementaire 00**. L'ISO
   Astra n'inclut pas le paquet `iw` (vérifié dans `packages.txt`
   amont) — `iw reg set FR` du service ne pouvait donc pas s'appliquer.
   Correctif : `country=FR` dans `/etc/wpa_supplicant/wpa_supplicant.conf`
   (overlay) — wpa_supplicant applique le pays au démarrage, mécanisme
   déjà utilisé par le port Arch. Au passage, l'installeur applique
   désormais l'overlay du dépôt sur le rootfs extrait (les correctifs
   ne dépendent plus d'un rebuild du tarball) et appelle enfin
   `ensure_mt7925_firmware` (fonction définie mais jamais appelée
   depuis PR#5 — les firmwares étaient heureusement dans l'ISO via
   `firmware-mediatek`).
   Bug terrain 5 (`sudo: iw : commande introuvable` sur l'appareil) :
   l'utilisateur ne peut donc pas tester `iw reg set FR` à chaud.
   Ceinture-bretelles : (a) paramètre noyau
   `cfg80211.ieee80211_regdom=FR` ajouté aux templates cmdline
   (installeur + set-cmdline — mécanisme type Raspberry Pi OS, sans
   effet si le noyau l'ignore) ; (b) `provision_iw` dans fix-wifi.sh
   ET l'installeur : télécharge les .deb Debian arm64 `iw` 5.19 +
   `libnl-genl-3-200`, extraction ar+lzma (python3 stdlib, repli
   ar/tar), auto-test `iw --version` sur l'appareil, installation dans
   le rootfs — échec non bloquant, `country=FR` reste le mécanisme
   principal ; (c) scan de repli `wpa_cli` + lignes dmesg cfg80211
   dans `wifi-diag`/`bootcheck` (diagnostic complet même sans iw).
   Bug terrain 6 (toujours aucun réseau après le correctif pays) :
   suspect ajouté = `wifi.scan-rand-mac-address=yes` d'`astra.conf`
   amont — le firmware MT7925 peut refuser le MAC randomisé du scan et
   ne rien renvoyer. Overlay `zz-cm1406.conf` (priorité lexicale après
   `astra.conf`) le passe à `no`. L'antenne est pratiquement exclue :
   l'installeur a téléchargé le rootfs (1,4 Go) sous ChromeOS sur cette
   machine — sauf dock Ethernet, la carte et ses antennes fonctionnent.
   Reste à trancher par les données : sortie `wifi-diag` (domaine vu
   par le noyau, journal NM, compte NO-IR, scan wpa_cli/iw).
   Bug terrain 7 (sortie wifi-diag reçue) : rfkill=1, radio enabled,
   `country=FR` présent, firmwares présents ×2 — mais **état NM
   `unavailable`**, **aucune ligne cfg80211 de pays dans dmesg**, scan
   wpa_cli forcé = 0, et **iw toujours absent** : la fourniture par
   extraction `.deb` sur ChromeOS a échoué en silence (avertissement
   non relayé). Remplacement : release `tools-v*` (workflow
   `build-tools.yml` : .deb épinglés extraits en CI, archive
   `astra-cm1406-tools-X.tar.gz`, extraction `tar -xzf` sur l'appareil,
   auto-test `iw --version`). `wifi-diag` dump désormais les dernières
   lignes cfg80211, les `GENERAL.CAPABILITIES` NM et journalise la
   raison du `unavailable` pour trancher au prochain passage.
   Bug terrain 8 (**cause racine**, sortie blocs utilisateur) :
   `pgrep wpa_supplicant` vide, socket ctrl wlan0 absent
   (« Failed to connect to non-global ctrl_ifname »), NM
   `GENERAL.STATE=unavailable REASON="Device is now managed"`.
   Astra n'a **aucun service wpa_supplicant** dans ses services
   astra-init (sous systemd Debian, il est démarré par l'unité
   wpasupplicant) → le processus ne démarre jamais → NM ne peut ni
   scanner ni associer, quelle que soit la santé pilote/radio/pays.
   Correctif : service overlay `wpa-supplicant.service`
   (`Exec=/usr/sbin/wpa_supplicant -u -s`, calqué sur `network.service`),
   installé par fix-wifi.sh, vérifié par check-usb.sh. Au démarrage,
   le supplicant lit `country=FR` de l'overlay — le domaine est alors
   appliqué sans même avoir besoin d'`iw`.
   Terrain 9 (le scan fonctionne, la connexion échoue partout malgré
   la proximité du routeur) : traitement **groupé** demandé par
   l'utilisateur, élimination ensuite — (a) `options cfg80211
   ieee80211_regdom=FR` en modprobe.d (le paramètre cmdline ne vaut que
   pour un cfg80211 builtin ; ici module chargé par mt7925e) ;
   (b) `wifi-unblock` vérifie le domaine réel en boucle (3 essais,
   relecture `iw reg get`) + `power_save off` ; (c) le hook dispatcher
   repose FR si un acteur remet 00 ; (d) firmware MT7925 ChromeOS
   normatif aux deux emplacements (`updates/` + chemin ISO) dans
   l'installeur et fix-wifi. Si échec persistant, élimination par les
   données : `iw reg get`, test réseau ouvert, lignes auth/deauth du
   journal NM.
   Terrain 10 (même erreur de connexion après le traitement groupé) :
   maillon restant identifié — notre service démarrait wpa_supplicant
   **sans `-c`** (`-u -s` seuls) : lancé sans fichier de configuration,
   il ne lisait jamais `country=FR`, d'où un domaine « monde » malgré
   modprobe/iw (dont la présence sur la clé n'était pas confirmée par
   l'utilisateur). Correctifs : `Exec` du service avec
   `-c /etc/wpa_supplicant/wpa_supplicant.conf` ; `fix-wifi.sh` affiche
   en fin de sortie une ligne de vérification (iw/service/country
   présents sur la clé) pour rendre tout échec de fourniture visible
   immédiatement ; `bootcheck` journalise le domaine réel et l'état
   wpa_cli à chaque déma)
   et NM (PMF « optional » par défaut). Leviers globaux NM confirmés
   par la doc (`[connection]` dans nm.conf supporte `wifi-sec.pmf`,
   `wifi-sec.fils`, `wifi.powersave` en défauts) : `zz-cm1406.conf`
   passe PMF et FILS à `disable`, force `wifi.band=bg` et
   `wifi.mlo=disable` (clés non supportées silencieusement ignorées
   par NM). `bootcheck` journalise aussi les lignes assoc/auth/deauth
   du journal NM à chaque démarrage.
   Terrain 12 : les profils Wi-Fi créés **avant** le terrain 11 peuvent
   avoir figé d'anciennes valeurs (bande/PMF/MAC) dans leur keyfile, que
   les défauts globaux ne rattrapent plus. `fix-wifi.sh` supprime donc
   les `*.nmconnection` existants (recréés au prochain essai ; mot de
   passe à retaper une fois). `wifi-diag` affiche en plus l'état
   `wpa_cli status` et les erreurs d'association récentes, avec le test
   décisif intégré au verdict : un réseau **ouvert** qui passe = faute
   d'authentification (mot de passe / disposition clavier) ; qui échoue
   aussi = association (bande, profil, domaine).
   Terrain 13 (recette du port Arch `tarkin-wifi`, qui fonctionne sur le
   même matériel) : **aucun NetworkManager** — `wpa_supplicant@wlan0`
   nu + systemd-networkd, profil minimal (`ssid` hex + `psk` via
   `wpa_passphrase`, `key_mgmt=WPA-PSK` en mode installateur), seul
   réglage réglementaire = `country=` dans le fichier supplicant,
   **aucun** hack cmdline/modprobe/rfkill/powersave, et copie intégrale
   de `/lib/firmware` ChromeOS (dont `regulatory.db`) vers
   `usr/lib/firmware/updates/`. Adaptation Astra (l'assistant reste sur
   NM) : nouveau script `cm1406-wifi-connect` — mode NM à profil
   explicite façon Arch (PMF/FILS off, MAC préservée), et mode `--bare`
   qui réplique l'original (supplicant nu sur l'interface + DHCP) ;
   `fix-wifi.sh` recopie aussi `regulatory.db` ChromeOS aux deux
   emplacements firmware.
   Terrain 14 (à la demande de l'utilisateur) : retour volontaire à
   l'état Wi-Fi **d'avant le terrain 8** pour retrouver l'accès au
   terminal — `scripts/terminal-mode.sh` supprime le service
   `wpa-supplicant` de la clé (aucun réseau détecté, l'assistant ne
   bloque plus sur la connexion, bureau/terminal accessible). C'est
   l'état exact des terrains ≤ 7 côté détection. Annulation en une
   commande : relancer `scripts/fix-wifi.sh` (réinstalle le service ;
   sa ligne `Verification` affichera alors `ABSENT` tant que le mode
   terminal est actif, ce qui est normal).
   Terrain 15 (retour terrain : les réseaux étaient encore détectés) :
   retirer le supplicant ne suffit pas — `terminal-mode.sh` masque
   désormais la **carte elle-même** : `blacklist mt7925e` dans
   `/etc/modprobe.d/blacklist-cm1406.conf`, ligne `mt7925e` retirée des
   `modules-load.d`, et `unmanaged-devices` NM pour `wlan*`. Plus
   aucune interface Wi-Fi au démarrage : l'assistant ne voit aucune
   carte et laisse passer jusqu'au bureau/terminal. `fix-wifi.sh`
   démantèle ces trois traces (et réinstalle modules/service) pour
   l'annulation complète en une commande.
   Terrain 16 (demande utilisateur : « on fait tout de 0 à chaque fois,
   mets le truc dans l'installation de 0, tout sur main ») :
   `install/install-usb.sh` applique le même masquage dès
   l'installation neuve (après l'overlay du dépôt) : pas de service
   supplicant, `blacklist mt7925e`, `mt7925e` retiré des modules-load,
   `unmanaged-devices` NM — et pas de téléchargement de `iw` (inutile,
   carte masquée). Opt-out : `CM1406_UNMASK_WIFI=1` avant `install.sh`.
   Annulation inchangée : `scripts/fix-wifi.sh` depuis ChromeOS.
   `scripts/check-usb.sh` signale « mode terminal ACTIF » au lieu de
   s'alarmer des absences voulues.
   Terrain 17 (installation de 0 optimisée, connexion faible de
   l'utilisateur) : `get_rootfs()` détecte un tarball local déjà
   présent (dépôt, dossier courant, Téléchargements ChromeOS ;
   terrain 38 : utilisé tel quel, sans vérification de hache) →
   **zéro téléchargement** ; sinon boucle
   de reprise **automatique** (max 60 tentatives, abandon seulement
   après 5 échecs sans progrès ; le partiel reste dans
   `/var/tmp/astra-cm1406-install/download/` entre tentatives et entre
   exécutions). `tools/make-rootfs.py` intègre désormais `iw`+libnl
   (release tools) et les 3 blobs MT7925 (linux-firmware) dans le
   tarball construit (`embed_extras`, échec = avertissement) : au
   prochain build, l'installation ne télécharge plus que le tarball
   lui-même — et rien du tout s'il est déjà sur la machine.
   Terrain 18 (demande : « intègre le rootfs direct dans les files ») :
   impossible en l'état dans git — GitHub refuse les fichiers >
   100 Mio dans l'historique (le tarball fait ~1,48 Go ; un clone
   téléchargerait de toute façon les mêmes octets). Compromis mis en
   place : `install.sh` télécharge le tarball **dans le dossier du
   dépôt** quand il est en écriture (`$REPO_ROOT`), où la détection
   terrain 17 le retrouve aux runs suivants — après le premier
   téléchargement, le tarball fait partie des files locaux et
   l'installation de 0 est 100 % hors-ligne. `.gitignore` exclut
   `*.tar.gz` (+ `.sha256`) des commits accidentels.
   Terrain 19 (visibilité temps réel demandée par l'utilisateur) :
   `--progress-bar` forcé sur **tous** les téléchargements de
   `install-usb.sh` (sha, tarball rootfs en reprise incluse,
   firmwares, outils) et de `fix-wifi.sh` — sans cela, le compteur
   curl par défaut est supprimé dès que la sortie passe dans le pipe
   `tee` du journal, et les téléchargements firmware/outils étaient
   carrément silencieux (`-sS` + `2>/dev/null` retirés). Bannière au
   démarrage rappelant les logs temps réel (terminal + fichier,
   `tail -f` depuis un autre terminal).
   Terrain 20 (retour logs terrain) : l'utilisateur a lancé le
   repérage **sans le bloc de démasquage et sans root** sur une
   installation de 0 (carte masquée terrain 16) — logs cohérents
   (aucune `wlan0`, NM `WIFI-HW missing`, service supplicant absent,
   `zz-cm1406-terminal.conf` présent) mais `wifi-diag` concluait à
   tort « pilote/firmware en cause ». Le diag détecte désormais la
   blacklist et affiche un verdict « MODE TERMINAL » avec les
   commandes de démasquage ; `bootcheck` journalise l'état masqué.
   Le reste du terrain est sain : carte PCI `14c3:7925`, firmwares et
   regulatory.db présents, BT fonctionnel, internet via `usb0`.
   Terrain 21 (logs suivants) : le copier-coller du bloc de
   démasquage a été avalé par le prompt de `sudo -i` (blacklist
   toujours présente, pilote jamais chargé) — procédure clarifiée
   (`sudo -i` **seul** d'abord). Découverte au passage :
   `/etc/modprobe.d/astra-wifi.conf` upstream existe sur l'appareil ;
   `wifi-diag` l'affiche désormais dans sa section modprobe. Le
   module `mt7925e.ko.gz` est bien présent dans les modules du noyau
   6.6.141, et le BT du même chip charge son firmware
   (`btmtk_setup_firmware_79xx`) : le chemin PCIe/firmware est sain.
   Terrain 22 (logs vides expliqués) : sur l'appareil,
   `/var/log/astra/network.log` **et** `wpa-supplicant.log` font
   0 octet alors que `dbus.log` se remplit — astra-init n'a pas de
   syslog, or NM (défaut) et `wpa_supplicant -s` journalisent via
   syslog : tout partait dans le vide, d'où des diagnostics aveugles
   depuis le terrain 8. Correctif : `[logging] no-syslog=true` dans
   `zz-cm1406.conf` (NM → stdout, capturé par astra-init) et retrait
   de `-s` dans le service supplicant (logs sur stderr) ;
   `wifi-diag`/`bootcheck` lisent aussi `wpa-supplicant.log`.
   Au passage, le démasquage manuel terrain a montré qu'il faut
   redémarrer NM pour appliquer la suppression du
   `zz-cm1406-terminal.conf` (`unmanaged` persistant sinon) —
   l'installation de 0 et `fix-wifi.sh` n'ont pas ce souci (boot
   suivant).
   Terrain 23 (suite logs) : sur l'appareil NM 1.52,
   `no-syslog=true` seul reste **sans effet** constaté
   (`network.log` toujours 0 octet, NM en premier plan muet) :
   `zz-cm1406.conf` ajoute `backend=stderr`. À défaut de logs NM,
   le journal **supplicant** (stderr depuis le retrait de `-s`)
   suffit au diagnostic d'association (`CTRL-EVENT-ASSOC-REJECT`,
   codes de raison) et il est désormais redémarré avec la nouvelle
   Exec via `Restart=always`.
   Terrain 24 (suite terrain 23) : testé sur l'appareil,
   `backend=stderr` **et** `backend=stdout` laissent
   `network.log` à 0 octet sur NM 1.52 Debian (build journal) —
   clés conservées dans `zz-cm1406.conf` (inoffensives, utiles sur
   d'autres builds) mais le journal d'association de référence est
   `wpa-supplicant.log` (stderr depuis le terrain 22, vérifié :
   « Successfully initialized wpa_supplicant » après reboot).
   Probe `mt7925e` propre au dmesg (4,4 s, firmware `____000000`
   normal) ; aucun événement d'association dans le journal
   supplicant tant qu'aucune tentative GUI n'a été jouée pendant le
   suivi — la procédure « tentative d'abord, journal ensuite » est
   celle à utiliser.
   Terrain 25 — **première connexion Wi-Fi réussie sur l'appareil** :
   après démasquage manuel complet + reboot propre (blacklist retirée,
   `mt7925e` chargé, service supplicant recréé, conf terminal
   supprimée, NM relancé par astra-init), `nmcli dev wifi connect`
   active `wlan0` sur Freebox-2203 (WPA2/WPA3, bande 2,4 GHz via les
   défauts terrain 11) et l'appareil est `connected`. Les échecs
   « connexion impossible » des terrains 9–13 s'expliquent a
   posteriori par les états transitoires empilés (instances NM/
   supplicant relancées à la main sous l'init, `unmanaged` en cache,
   logs syslog perdus) autant que par les réglages eux-mêmes — en
   état propre au boot, le chemin NM+supplicant+cfg80211 FR
   fonctionne tel quel. La séquence manuelle gagnante est figée dans
   `cm1406-wifi-unmask` (overlay, sur la machine) : démasquage en une
   commande depuis un terminal Astra, sans retour ChromeOS.
   Validation restante : reconnexion automatique après reboot
   complet et ouverture de l'assistant en état `connected`.
   Terrain 27 (validation + application aux builds) : l'utilisateur
   confirme que les Paramètres acceptent le profil créé depuis le
   terminal — le même profil NM fonctionne en CLI et en GUI, le
   correctif Wi-Fi est validé de bout en bout. Application aux
   builds GitHub : l'installateur de 0 (mode masqué) affiche la
   commande de démasquage intégrée (`cm1406-wifi-unmask`, terrain 25)
   dès l'installation ; tous les correctifs des terrains 22–26 sont
   dans l'overlay appliqué par l'installateur et par `fix-wifi.sh`
   (ils seront aussi dans le prochain tarball rootfs reconstruit).
   Nouveau problème signalé par l'utilisateur : **pas de son**
   (carte `mt8189_rt5650` attendue) — repérage audio lancé
   (cartes ALSA, modules, UCM, PipeWire/WirePlumber, dmesg).
   Terrain 28 (cause du silence trouvée) : matériel et pile sains
   (carte `mt8189rt5650`, périphériques DL0–DL25/HDMI énumérés,
   modules `snd_soc_mt8189_afe`/`mt8189_nau8825` chargés,
   PipeWire+WirePlumber+pipewire-pulse actifs), mais **aucune sink
   réelle** : seul `auto_null` (Dummy Output) existe côté
   PipeWire. Cause racine prouvée par `alsaucm` : l'import de
   notre UCM échoue (`failed to import mt8189rt5650 use case
   configuration -2`). Les deux `HiFi.conf` de l'overlay (copies
   `mt8189_rt5650/` et `conf.d/mt8189_rt5650/`) contiennent des
   `EDIDFile` vers `/sys/class/drm/card0-DP-1/edid` et
   `card0-HDMI-A-1/edid`, connecteurs absents du CM1406 (panneau
   eDP interne) : alsa-lib rejette toute la configuration à
   l'import, WirePlumber ne peut donc créer aucun profil/sink ALSA
   (et `speaker-test hw:0,0` échoue en `EINVAL` faute de verbe UCM
   appliqué). Correctif : lignes `EDIDFile` retirées des deux
   copies (les périphériques HDMI restent définis, sans détection
   EDID).
   Terrain 29 (suite audio : le profil HiFi n'existe pas côté ACP) :
   après le correctif EDID, l'UCM se charge (`alsaucm` sans erreur) mais
   PipeWire n'expose toujours que `off`/`pro-audio`, même avec
   `api.acp.auto-profile=true` bien posé par règles (propriétés
   vérifiées à `"true"` sur le périphérique 48) — l'ACP de SPA ne
   reconstruit aucun profil UCM pour cette carte. C'est exactement le
   constat du port ArchLinuxARM du même appareil, dont la voie éprouvée
   est reprise : profil `pro-audio` forcé par règle WirePlumber
   (`device.profile`), un noeud par PCM avec priorités de session
   (haut-parleur `pro-output-0` et micro interne `pro-input-2` par
   défaut), et routage du codec fait à la main hors ACP par le service
   astra `cm1406-audio` (`audio-route` : `alsaucm` verrou HiFi +
   haut-parleur/micros, gain matériel `Speaker Playback Volume` borné
   à 22 — le DSP ChromeOS n'est pas reproduit). Forcer `pro-audio` à la
   main avait déjà prouvé sur l'appareil que les noeuds PCM sortent du
   matériel.
   Terrain 30 (alignement sur le projet Arch de référence) : étude
   détaillée de `tarkin-audio` du port Arch — unité systemd --user qui
   attend PipeWire, force `pro-audio` via `pactl set-card-profile`,
   route l'UCM à la main, borne le gain matériel à 22, met les volumes
   à 60 %/40 % au premier démarrage puis les mémorise, désigne les
   défauts (sans jamais déplacer une sortie/micro Bluetooth), et
   suit le jack casque/micro en evdev (`SW_HEADPHONE_INSERT`/
   `SW_MICROPHONE_INSERT` sur le périphérique nommé par l'UCM).
   Adaptation Astra : pas de manager systemd --user (astrad lance
   dbus/pipewire/wireplumber directement comme processus de
   l'utilisateur) — le nouveau service root `cm1406-audio-session`
   attend le socket de session `/run/user/<uid>/pipewire-0` (uid >=
   1000) et lance `audio-profile` dans le contexte de cet utilisateur
   (`setpriv --init-groups`, `XDG_RUNTIME_DIR`, bus de session),
   sauvegarde les volumes à la fermeture et relance le profil s'il
   meurt. `audio-jack` (python3, présent dans l'image Astra) lit
   l'état du jack ; sans droit evdev sur le compte, dégradation
   propre : routage haut-parleur unique, pas de bascule. Le service
   root `cm1406-audio` du terrain 29 reste pour la phase pré-session
   (assistant de première installation). Réglages :
   `/etc/cm1406/audio.conf`. Validation terrain en attente (son,
   branchement casque, micro interne).
   Terrain 31 (premier retour terrain 30) : les noeuds pro-audio existent
   et le defaut est bien le haut-parleur, mais volumes a 0 % et journal
   `cm1406-audio.log` absent — le profil de session n'a jamais ete
   lance par le superviseur (service absent de la cle ou session non
   detectee). Le superviseur journalise des son demarrage dans
   `cm1406-audio.log` (la presence du fichier prouve qu'il tourne) ;
   diagnostic terrain en cours (presence du service, processus,
   socket de session, journal de demarrage astra-init).
   Terrain 32 (lancement manuel du profil sur l'appareil) : deux bugs
   reveles — (a) la substitution de processus (`read < <(jack_state)`)
   echoue (`/dev/fd/63` introuvable dans l'environnement astra-init) et
   `set -u` tue le script avant le routage : lectures d'etat desormais
   en chaines pures, sans `< <(` ; (b) le volume retombe a 0 % apres
   recreation du noeud consecutivement a `set-card-profile` (l'etat
   stocke par WirePlumber, jamais regle, gagne) : `wait_volume`
   reapplique jusqu'a tenue, et un volume sauvegarde a 0 % est traite
   comme absent (defauts 60/40). Reste ouvert : `audio-jack --status`
   en echec sur l'appareil (peripherique evdev absent ou droits du
   compte) — diagnostic en cours ; et le superviseur de session, dont
   la presence sur la cle reste a confirmer.
   Terrain 33 (cause trouvee du profil jamais lance) : bug de
   sentinelle dans `audio-session` — `child_pid=0` est une chaine non
   vide, donc `[[ -z "$child_pid" ]]` etait toujours faux et
   `start_child` jamais appele (le superviseur tournait, pid present,
   mais ne lancait rien et ne journalisait rien en version terrain
   30). Sentinelle `""` partout. Dans le meme passage terrain :
   `audio-jack --status` repond `Permission denied` alors que le
   peripherique `mt8189_rt5650 Headset Jack` existe bien
   (`/dev/input/event4`) — le compte cree par l'assistant Astra n'a
   pas le groupe `input` ; le superviseur ajoute desormais
   l'utilisateur de session aux groupes `audio` et `input`
   (`usermod -aG`, idempotent) avant chaque lancement, et
   `setpriv --init-groups` applique les nouveaux groupes sans
   redemarrer la session. Note : un `curl` de mise a jour du profil
   a echoue en ecriture sur la cle (curl 23) pendant le diagnostic —
   a surveiller (`df -h /`) ; les scripts recopies sont a verifier
   par un `grep` apres transfert.
   Terrain 34 (validation partielle terrain 33, volume) : scripts
   recopies de facon complete (21 Gio libres, `grep` de controle OK),
   groupe `input` effectif (`audio-jack --status` en rc=0 via
   setpriv), profil manuel sans crash et route appliquee — mais le
   volume ne tient pas : `wait_volume` echoue sur les deux sinks
   (toujours 0 % apres 15 reapplications pactl). Mecanisme retenu :
   a la reprise apres suspension, SPA relit le volume du mixer ALSA
   (0 par defaut ; astra-init ne lance pas alsa-restore, classe dans
   ses services ignores) et ecrase le volume du noeud. Correctif :
   `session.suspend-timeout-seconds = 0` sur les noeuds haut-parleur
   et micro interne (jamais suspendus, volume conserve) ; les autres
   PCM gardent la suspension par defaut. Validation au reboot :
   journal du superviseur (terrain 33) + volume a 60 % + son + jack.
   Terrain 35 (premier reboot terrain 33/34) : le journal du
   superviseur existe (demarrage logge) mais l'enfant n'est toujours
   jamais lance — aucune ligne de lancement, boucle « termine code
   127 » : signature exacte de l'ancienne sentinelle (`wait 0` dans
   la branche de mort du terrain 31). Le fichier sur la cle est donc
   encore le terrain 31 : le `curl` du terrain 33 n'a pas pris
   (cache CDN de raw.githubusercontent ou erreur silencieuse) —
   les transferts sont desormais a verifier par `grep` systematique.
   Durcissement du superviseur : chemins absolus pour tous les
   outils externes (setsid/setpriv/env/timeout/id/getent/ps/usermod,
   PATH d'astra-init inconnu), ligne de lancement journalisee AVANT
   exec, et ligne « outils: » au demarrage (command -v + PATH) pour
   trancher au prochain boot si un binaire manque.
   Terrain 36 (alignement sur permux — arret de la pile manuelle) :
   etude du projet permux (Debian pour CM1406/tarkin, Wi-Fi et son
   fonctionnels). Leur UCM explique notre panne « profil HiFi jamais
   expose » : les front ends doivent etre routes AVANT le probing ACP
   (BootSequence du fichier `mt8189_rt5650.conf` : mux DAC, I2SOUT
   DL0/DL1, UL0/UL1, volumes materiels bornes), sinon chaque PCM
   refuse l'ouverture et PipeWire laisse tomber tout le profil.
   Bascule casque/micro par JackControl ALSA (priorites,
   ConflictingDevice), HDMI/DP seulement si les controls existent.
   Adoption : UCM permux dans l'overlay (valeurs `Channel Switch` en
   "1,1" pour le driver ChromeOS 6.6, celui de permux utilisant des
   booleens simples), WirePlumber reduit a la regle 48 kHz S16LE,
   suppression des services/scripts des terrains 29-35
   (`cm1406-audio`, `cm1406-audio-session`, `audio-profile`,
   `audio-jack`, `audio-route`). Wi-Fi : permux = Debian stock
   (NetworkManager, firmware-mediatek, regulatory.db upstream via
   alternatives car la signature Debian est rejetee) ; notre pile
   NM + supplicant + firmwares ChromeOS est equivalente et validee
   (terrains 25/27) — rien a changer. Validation terrain en attente :
   `amixer controls | grep -i jack` (les JackControl existent-ils
   sous le noyau 6.6 ?), `alsaucm list _devices/HiFi`, puis profil
   HiFi + son + casque apres reboot.
   Terrain 26 (retour terrain : CLI OK, GUI KO) : `nmcli dev wifi
   connect` active la connexion, mais depuis les Paramètres/
   l'assistant, la connexion échoue toujours. Hypothèse directrice :
   l'assistant crée son profil avec des valeurs **explicites** figées
   dans le keyfile (bande, PMF, MAC…) qui écrasent les défauts
   globaux `[connection]` du terrain 11 — alors que le profil créé
   par `nmcli` les hérite et fonctionne. `wifi-diag` affiche donc le
   détail des propriétés sensibles par profil (bande/bssid/MAC
   clonée/PMF/MLO/powersave, jamais le `psk`) pour comparer le profil
   CLI fonctionnel au profil GUI défaillant ; le correctif visera
   ensuite la propriété divergente (normalisation du profil GUI ou
   dispatcher), pas les défauts globaux déjà en place.
   Terrain 40 : l'installation de 0 ne masque plus la carte Wi-Fi
   (demande utilisateur : tout par les Réglages) — l'assistant propose
   « Plus tard » après 30 s sans réseau (amont, `ALONE=30`) et la
   connexion se fait ensuite dans les Réglages → Réseau. L'ancien
   masquage reste opt-in via `CM1406_MASK_WIFI=1`.
   Terrain 42 : les réseaux sont vus mais la connexion depuis les
   Réglages échoue (constat sur une installation antérieure au
   terrain 39, réparée à chaud). Cause : la page Réseau d'AstraOS
   lance `nmcli dev wifi connect` dans la session utilisateur
   (`sysboard/host.rs::join`, vérifié amont) ; créer un profil
   système exige une autorisation polkit sans mot de passe que la
   règle amont `50-astra.rules` n'accorde qu'au groupe `netdev` —
   absent chez l'utilisateur créé par l'assistant sur ce port. Le
   scan fonctionne (pilote/antenne OK), la demande de connexion est
   refusée avant l'association ; en root, polkit passe et le CLI du
   terrain 25 fonctionne. L'hypothèse terrain 26 du profil GUI
   divergent tombe : le profil n'est jamais créé côté utilisateur
   faute d'autorisation. Correctif : service `cm1406-groups` au boot
   (`ensure-groups` : premier utilisateur ≥ 1000 ajouté à `users`,
   `netdev`, `audio`, `input`, `video`, `render`, `bluetooth`) et
   règle `49-cm1406-nm.rules` (NM autorisé pour la session locale
   active / groupes `users`+`netdev`) ; `wifi-diag` affiche groupes
   et règles polkit. Sur une installation existante : les trois
   fichiers + `zz-cm1406.conf` à jour, puis redémarrage.
   Terrain 43 : la sémantique de `Late` (lue dans
   `crates/init/src/one.rs` amont) — une unité `Late>0` ne démarre
   qu'après la présence de `/run/astra-desktop` (+ `Late` secondes) ;
   `Late=0` est la vague initiale. Le `cm1406-groups` du terrain 42
   était en `Late=2`, donc après la session de bureau, alors que les
   groupes effectifs d'un processus sont figés à l'ouverture de sa
   session : course perdue possible avec la session ouverte par
   `astrad`. Passé en `Late=0` (la règle polkit 49 reste le filet
   via la détection de session elogind). `wifi-diag` est durci sur
   constats terrain : le grep scan-rand affiche les noms de fichiers
   (le `=yes` est `/etc/NetworkManager/conf.d/astra.conf` amont ;
   notre `zz-…=no` l'emporte lexicalement depuis le terrain 6) et
   compare MAC permanente (`perm_address`) et actuelle ; le scan de
   secours passe par `nmcli dev wifi list` (`iw` absent du rootfs
   publié) — le socket de contrôle `wpa_cli` injoignable faisait
   conclure à tort à un scan vide ; le verdict distingue « scan
   mesuré vide » de « scan non mesurable ». Rappel : après un ajout
   manuel de groupes, il faut rouvrir la session.
   Terrain 44 : `wifi-diag` affiche aussi les groupes *effectifs* de
   la session de bureau (lecture `/proc/<pid>/status` de
   `sysboard`/`astrad`) et la présence de `polkitd` — constat
   terrain : `id <user>` (l'état de `/etc/group`) ne suffit pas, les
   groupes d'une session sont figés à son ouverture ; et le scan NM
   affiche la bande (2,4/5 GHz) de chaque SSID, pour trancher
   l'hypothèse « SSID 5 GHz seulement vs défaut `wifi.band=bg` ».
   Terrain 45 : `polkitd` ne démarrait jamais sur l'appareil —
   l'activation D-Bus échoue (`Permission denied` à l'exécution,
   relevé terrain par `dbus-send` Ping et `pkcheck`) alors que le
   binaire est sain (démarrage manuel root OK) et qu'aucun service
   ne le lance. Toute autorisation demandée au nom de l'utilisateur
   (création de profil Wi-Fi par les Réglages) est donc refusée
   avant même l'examen des règles ; le CLI root passe car l'uid 0
   est autorisé d'office. Correctif : service `cm1406-polkit`
   (`Late=0`, `After=dbus`, `Restart=always`) qui lance
   `polkitd --no-debug` au boot comme `dbus` — les règles des
   terrains 42 (`49-cm1406-nm.rules`) et amont (`50-astra.rules`)
   s'appliquent alors réellement.
   Terrain 46 : la cause profonde — sur l'appareil, `/etc`
   appartient à l'utilisateur (uid 1000) au lieu de root (relevé
   dans le journal : `Detected unsafe path transition /etc (owned
   by 1000) -> /etc/polkit-1 (owned by root)`). La canonicalisation
   sécurisée de `polkitd` refuse alors `/etc/polkit-1` : les règles
   ne sont pas chargées, la politique par défaut (`auth_admin`)
   s'applique (`pkcheck` en `rc=2` malgré `polkitd` tournant,
   terrain 45), aucun agent ne peut répondre (pas de session
   elogind pour le bureau) → join refusé avant le supplicant. Le
   tarball actuel force `--owner=0` à l'empaquetage, mais les
   tarballs anciens et l'extraction ne garantissaient pas les
   propriétaires des répertoires de premier niveau : l'installeur
   impose désormais `root:root` sur ces répertoires après
   extraction (non récursif), le builder de même dans
   `transform_root`, et `wifi-diag` signale un `/etc` non-root.
   Sur une clé existante : `chown root:root /etc` + relancer
   `polkitd` (le service du terrain 45 le redémarre).
   Terrain 47 : le maillon suivant — `/etc/polkit-1/rules.d` en
   `750 root:root` (créé tel quel par un `mkdir -p` en root sous
   umask 027) est illisible pour `polkitd` après chute de
   privilèges vers son utilisateur dédié (993) : aucune règle
   chargée, celles de `49-` comme de `50-astra.rules`, `pkcheck`
   reste en `rc=2` malgré `/etc` corrigé et daemon relancé.
   L'installeur crée désormais ce répertoire en `0755 root:root`
   (idem builder dans `transform_root`, mode explicite même sans
   privilèges), et `wifi-diag` signale un `rules.d` illisible par
   les autres. Sur une clé existante : `chmod 0755
   /etc/polkit-1/rules.d` + relancer `polkitd`.
8. Son : sortie haut-parleurs, volume F13/F14 ; casque (jack) :
   choisir « Headphones » dans Réglages → Son (routage codec
   automatique, terrain 40 ; `audio-route headphone` reste possible
   en terminal).
9. Luminosité F6/F7, rétroéclairage F8 ; luminosité via centre de contrôle.
10. Repli : `set-cmdline.sh <cle> --basic` puis redémarrage ; retour `--normal`.
11. Redémarrage à froid x3 (le mécanisme `graphics()` d'`astra-init` marque
    le GPU « mauvais » si personne n'a touché l'écran après un démarrage —
    vérifier qu'il ne blackliste pas le Mali par erreur).
12. GPU (terrain 37) : bureau sans artefacts sur le Mali-G57 avec le
    Mesa permux 26.3 (panfrost) ; `ASTRA_SAFE=1` toujours disponible
    en repli si EGL échoue. **Infirmé terrain 54** : noyau ChromeOS en
    DDK ARM r54p1 sans modules panfrost/panthor — Mesa permux inerte,
    rendu logiciel (voir section GPU). **Terrain 55** : double slot
    avec essai noyau permux/panfrost (p1) + repli ChromeOS (p2) —
    valider `glxinfo` (renderer Panfrost) sous le noyau permux, la
    promotion automatique après 1 minute de session, et le repli
    automatique après 3 échecs simulés. **Terrain 56** : le Mesa
    est construit par notre CI depuis les sources upstream/Debian
    (plus aucun binaire Permux) ; `glxinfo` doit annoncer Panfrost
    avec notre Mesa sous le noyau d'essai.
13. Vulkan : notre pile ne livre pas d'ICD (terrain 56, Mesa OpenGL
    uniquement) — `vulkaninfo` sans ICD est normal.
14. `vainfo` montre le driver `v4l2_request` avec H.264/VP9 en
    décodage matériel (mesa-va-drivers maison, terrain 56) ; le
    firmware SCP est en place sous
    `/usr/lib/firmware/updates/mediatek/mt8189/`.
15. Rétroéclairage clavier (terrain 39) : F8 allume/éteint ; à défaut,
    le bootcheck doit montrer un nœud `*kbd_backlight*` dans
    `/sys/class/leds` (sinon pilote EC non chargé).
16. Veille (terrain 39) : noter le comportement (écran seul ou vraie
    suspension) ; le bootcheck journalise `mem_sleep`, `sleep.json`
    et `suspend_stats` pour trancher.

## Risques connus

- **Mesa ↔ noyau 6.6 ChromeOS** pour le Mali (voir GPU ci-dessus) : risque n°1.
  Terrain 55 y répond par le slot d'essai permux/panfrost ; risques
  déplacés sur le boot du FIT/depthcharge et l'initrd USB, couverts
  par le repli ChromeOS automatique (p2) tant que le slot d'essai
  n'est pas promu.
- **Rétroéclairage clavier** : dépend du nœud LED EC (`*kbd_backlight*`
  dans `/sys/class/leds`, listé au bootcheck). F8 passe par astrad
  (`keylight`) avec repli par le gardien evdev `cm1406-kbdlight`
  (terrain 39) ; aucun nœud = pilote `cros_kbd_led_backlight` non chargé.
- **Veille** : astrad désactive durablement la suspension
  (`AllowSuspend=no`, état dans `/var/lib/astra/sleep.json`) après un
  réveil manqué, et le lid est ignoré (suspend réputée cassée sur ce
  matériel par le port Arch). État dans le bootcheck (`mem_sleep`,
  `sleep.json`, `suspend_stats`) ; repartir de zéro = supprimer
  `sleep.json` et redémarrer.
- `zram` tenté par `astra-init` (`modprobe zram`) : présent en module dans le
  noyau ChromeOS, échec non bloquant sinon.
- Splash sur `/dev/fb0` : dépend du framebuffer simpledrm fourni par le
  noyau sous depthcharge ; absence = démarrage sans image, non bloquant.
- elogind et la session du bureau : `astrad` crée la session via elogind
  (dossier `/run/user/<uid>`) ; le compositeur ouvre DRM/evdev directement.
  À confirmer (pas de `seatd` dans le rootfs Astra, c'est elogind qui fait foi).
- Tailles : rootfs ~1,5 Go compressé, ~4–5 Go installé ; clé de 8 Go juste,
  16 Go confortable. `astra-update` refusé par conception (ci-dessus).

# Licences et provenances

Ce dépôt est un port non officiel, à but non commercial, construit à partir
de deux projets amont :

## Scripts de ce dépôt — GPL-3.0-or-later

`install.sh`, `install/`, `scripts/`, `tools/make-rootfs.py`, `tests/` et la
documentation sont des distributions du projet astra-cm1406 sous licence
GNU GPL version 3 ou ultérieure (texte complet : voir `LICENSE`).

## Réglages matériels (`hardware/overlay/`) — PolyForm Noncommercial 1.0

Les profils matériels CM1406 suivants sont adaptés du projet
[codebutnotnerd/boot-arch-linux-on-CM1406-asus-without-using-ssh](https://github.com/codebutnotnerd/boot-arch-linux-on-CM1406-asus-without-using-ssh),
dont les réglages ont été établis sur le matériel réel, et restent soumis à
sa licence **PolyForm Noncommercial License 1.0.0** (usage personnel et non
commercial uniquement, avis de licence à conserver) :

- `usr/share/alsa/ucm2/mt8189_rt5650/` (+ liens `conf.d/`) — profils UCM audio
- `etc/wireplumber/wireplumber.conf.d/` — règles PipeWire/WirePlumber
- `etc/libinput/local-overrides.quirks` — quirk touchpad 04F3:31C6

Les idées et paramètres de partitionnement, de re-signature du noyau et de
sécurité USB sont repris de ce même projet (même machine, même firmware) et
réécrits pour ce dépôt.

## astraOS en amont — GPL-3.0-or-later

L'archive rootfs installée sur la clé est construite depuis l'image
officielle astraOS aarch64 ([tnuproject/astraos](https://github.com/tnuproject/astraos),
GPL-3.0-or-later pour le code propre ; le noyau Linux et les paquets Debian
conservent leurs licences propres, listées dans `/usr/share/doc/` de la
racine installée). Le nom « astraOS » et son logo ne sont pas couverts par
la GPL et appartiennent à leurs auteurs : ce port est une adaptation
communautaire, sans affiliation avec TNU Project, ASUS, MediaTek ou Google.

## Marques

ASUSTek, MediaTek, Google et ChromeOS sont des marques de leurs
propriétaires respectifs, citées uniquement pour identifier le matériel
compatible.

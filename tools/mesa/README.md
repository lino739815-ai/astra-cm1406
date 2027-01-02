# Mesa maison (terrain 56)

Notre pile graphique est **construite par notre CI** depuis le paquet
source Mesa de Debian trixie (code Mesa upstream : pilote panfrost
OpenGL pour Mali-G57 + gallium-va `v4l2_request` pour le décodage
vidéo MT8189). Aucun binaire ne vient de Permux.

- Build : `.github/workflows/build-mesa.yml` (runner arm64 natif,
  conteneur `debian:trixie`, `apt-get source mesa` +
  `dpkg-buildpackage`), manuel ou sur push touchant ce dossier.
- Publication : release GitHub `mesa-v0.1.0`, asset
  `astra-mesa-v0.1.0.tar.gz` (arborescence `usr/lib/aarch64-linux-gnu/`
  + marqueur `usr/share/astra-cm1406/mesa-ours.version`).
- Intégration : `embed_mesa()` du builder rootfs (par-dessus le Mesa
  Debian de l'ISO, mêmes chemins) ; repli installateur
  `provision_mesa()` télécharge la même release. Si la release est
  absente/injoignable, le Mesa Debian du rootfs (qui contient déjà
  `panfrost_dri.so`) est conservé tel quel.
- Accélération effective : uniquement sous le noyau d'essai du
  terrain 55 (pilote noyau panfrost upstream). Sous le noyau ChromeOS
  de repli (DDK ARM r54p1, terrain 54), même Mesa = rendu logiciel.

Pour republier une nouvelle version : relancer le workflow
`build-mesa` (bump manuel du tag `mesa-vX.Y.Z` dans le workflow, le
builder et l'installeur si la version de release change).

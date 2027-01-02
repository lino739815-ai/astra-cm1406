"""Garde-fou du correctif Wi-Fi MT7925 (bug 0.1.0 : aucun réseau vu).

Les 3 firmwares linux-firmware du MT7925 doivent toujours être
garantis par l'installeur ET par scripts/fix-wifi.sh ; le modules-load
de l'overlay doit charger mt7925e explicitement.
"""
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
BLOBS = [
    "WIFI_MT7925_PATCH_MCU_1_1_hdr.bin",
    "WIFI_RAM_CODE_MT7925_1_1.bin",
    "BT_RAM_CODE_MT7925_1_1_hdr.bin",
]


class TestWifiOverlay(unittest.TestCase):
    def test_modules_load_charges_mt7925e(self):
        conf = ROOT / "hardware/overlay/etc/modules-load.d/astra-cm1406.conf"
        lines = [ln.strip() for ln in conf.read_text().splitlines()]
        self.assertIn("mt7925e", lines)
        self.assertIn("btusb", lines)

    def test_firmwares_garantis_partout(self):
        for rel in ("install/install-usb.sh", "scripts/fix-wifi.sh",
                    "scripts/check-usb.sh"):
            text = (ROOT / rel).read_text()
            for blob in BLOBS:
                self.assertIn(blob, text, msg=f"{blob} absent de {rel}")

    def test_service_rfkill_present(self):
        svc = ROOT / ("hardware/overlay/System/Library/Astra/services/"
                      "cm1406-wifi.service")
        self.assertTrue(svc.exists())
        self.assertIn("wifi-unblock", svc.read_text())

    def test_unblock_plus_robuste(self):
        # Bug terrain 2 : pilote OK (« Fonctionne ») mais scan vide.
        # Le service doit reessayer, poser le domaine FR et rallumer la
        # radio NetworkManager.
        ub = (ROOT / "hardware/overlay/usr/local/libexec/cm1406/"
              "wifi-unblock").read_text()
        self.assertIn("iw reg set FR", ub)
        self.assertIn("nmcli radio wifi on", ub)
        self.assertIn("sleep 3", ub)  # boucle de tentatives espacees

    def test_dispatcher_rfkill_present(self):
        # Bug terrain 3 : « Wi-Fi down » malgre le service de demarrage
        # (re-blocage EC tardif) -> hook dispatcher NM en filet de securite.
        hook = (ROOT / "hardware/overlay/etc/NetworkManager/dispatcher.d/"
                "01-cm1406-rfkill")
        self.assertTrue(hook.exists())
        self.assertIn("pre-up", hook.read_text())
        fix = (ROOT / "scripts/fix-wifi.sh").read_text()
        self.assertIn("01-cm1406-rfkill", fix)
        chk = (ROOT / "scripts/check-usb.sh").read_text()
        self.assertIn("01-cm1406-rfkill", chk)

    def test_country_fr_wpa(self):
        # Bug terrain 4 : radio ON + rfkill OK + scan vide = domaine
        # reglementaire 00 (l'ISO Astra n'a pas le paquet iw). Le pays FR
        # doit venir de wpa_supplicant (mecanisme du port Arch).
        conf = (ROOT / "hardware/overlay/etc/wpa_supplicant/"
                "wpa_supplicant.conf")
        self.assertTrue(conf.exists())
        self.assertIn("country=FR", conf.read_text())
        fix = (ROOT / "scripts/fix-wifi.sh").read_text()
        self.assertIn("wpa_supplicant.conf", fix)
        chk = (ROOT / "scripts/check-usb.sh").read_text()
        self.assertIn("country=FR", chk)
        diag = (ROOT / "hardware/overlay/usr/local/libexec/cm1406/"
                "wifi-diag").read_text()
        self.assertIn("DOMAINE REGLEMENTAIRE", diag)

    def test_installeur_applique_overlay_et_firmware(self):
        # L'installeur doit appliquer l'overlay du depot (les correctifs
        # ne doivent pas dependre d'un rebuild du tarball rootfs) et
        # appeler ensure_mt7925_firmware (regression : fonction definie
        # mais jamais appelee dans le passe).
        inst = (ROOT / "install/install-usb.sh").read_text()
        self.assertIn('ensure_mt7925_firmware "$MNT"', inst)
        self.assertIn('hardware/overlay/.', inst)
        self.assertIn("__ASTRA_CM1406_VERSION__", inst)

    def test_iw_provisionne_et_cmdline_regdom(self):
        # Bug terrain 5 : iw confirme absent de l'ISO Astra (sudo: iw
        # introuvable). Bug terrain 7 : l'extraction .deb SUR le
        # Chromebook a echoue silencieusement (iw toujours absent) ->
        # fourniture par archive release "tools-v*" (tar.gz, workflow
        # build-tools), extraction au simple tar. Ceinture : parametre
        # noyau cfg80211.ieee80211_regdom=FR (type Raspberry Pi OS).
        for rel in ("scripts/fix-wifi.sh", "install/install-usb.sh"):
            text = (ROOT / rel).read_text()
            self.assertIn("astra-cm1406-tools-", text, msg=rel)
            self.assertIn("TOOLS_URL", text, msg=rel)
            self.assertIn("libnl-genl-3.so.200", text, msg=rel)
            self.assertIn("provision_iw", text, msg=rel)
            self.assertNotIn("deb_extract_want", text, msg=rel)
        self.assertTrue((ROOT / ".github/workflows/build-tools.yml").exists())
        self.assertIn("/usr/sbin/iw",
                      (ROOT / "scripts/check-usb.sh").read_text())
        self.assertIn("GENERAL.CAPABILITIES",
                      (ROOT / "hardware/overlay/usr/local/libexec/cm1406/"
                       "wifi-diag").read_text())
        self.assertIn("cfg80211.ieee80211_regdom=FR",
                      (ROOT / "install/install-usb.sh").read_text())
        self.assertIn("cfg80211.ieee80211_regdom=FR",
                      (ROOT / "scripts/set-cmdline.sh").read_text())
        diag = (ROOT / "hardware/overlay/usr/local/libexec/cm1406/"
                "wifi-diag").read_text()
        self.assertIn("wpa_cli", diag)       # scan de repli sans iw
        self.assertIn("cfg80211", diag)      # pays enregistre vu en dmesg

    def test_scan_rand_mac_desactive(self):
        # Scan vide malgre pilote/radio/pays OK : le MAC randomise du
        # scan (astra.conf) peut etre refuse par le firmware MT7925.
        # Notre conf doit etre lexically apres astra.conf (zz-...).
        conf = (ROOT / "hardware/overlay/etc/NetworkManager/conf.d/"
                "zz-cm1406.conf")
        self.assertTrue(conf.exists())
        self.assertIn("wifi.scan-rand-mac-address=no", conf.read_text())
        # Terrain 11 (recherche) : defauts globaux de profil NM — PMF/FILS
        # desactives (le port Arch fonctionnel ne les active jamais),
        # bande 2,4 GHz + MLO off (signature connac 5 GHz KO / 2,4 OK).
        for needle in ("wifi-sec.pmf=disable", "wifi-sec.fils=disable",
                       "wifi.band=bg", "wifi.mlo=disable"):
            self.assertIn(needle, conf.read_text())
        fix = (ROOT / "scripts/fix-wifi.sh").read_text()
        self.assertIn("zz-cm1406.conf", fix)
        chk = (ROOT / "scripts/check-usb.sh").read_text()
        self.assertIn("scan-rand-mac", chk)
        diag = (ROOT / "hardware/overlay/usr/local/libexec/cm1406/"
                "wifi-diag").read_text()
        self.assertIn("network.log", diag)
        self.assertIn("NO-IR", diag)

    def test_service_supplicant_present(self):
        # Bug terrain 8 (cause racine) : wpa_supplicant n'avait aucun
        # service sous astra-init -> jamais demarre -> NM unavailable,
        # scan impossible. Le service doit exister et etre installe.
        svc = (ROOT / "hardware/overlay/System/Library/Astra/services/"
               "wpa-supplicant.service")
        self.assertTrue(svc.exists())
        self.assertIn("wpa_supplicant -u", svc.read_text())
        # Sans -c, le supplicant demarre sans lire country=FR -> domaine
        # "monde" -> scan OK mais emission (assoc) interdite (terrain 10).
        self.assertIn("-c /etc/wpa_supplicant/wpa_supplicant.conf",
                      svc.read_text())
        self.assertIn("V_IW", (ROOT / "scripts/fix-wifi.sh").read_text())
        fix = (ROOT / "scripts/fix-wifi.sh").read_text()
        self.assertIn("wpa-supplicant.service", fix)
        chk = (ROOT / "scripts/check-usb.sh").read_text()
        self.assertIn("wpa-supplicant.service", chk)

    def test_regdom_groupes_et_firmware_prioritaire(self):
        # Terrain 9 (traitement groupe, elimination ensuite) : scan OK
        # mais connexion impossible. Tous les leviers domaine d'un coup :
        # modprobe cfg80211 (le cmdline ne vaut que pour builtin),
        # verification en boucle dans wifi-unblock, repose par le
        # dispatcher, firmware ChromeOS prioritaire aux deux endroits.
        mod = ROOT / "hardware/overlay/etc/modprobe.d/cfg80211.conf"
        self.assertTrue(mod.exists())
        self.assertIn("options cfg80211 ieee80211_regdom=FR", mod.read_text())
        ub = (ROOT / "hardware/overlay/usr/local/libexec/cm1406/"
              "wifi-unblock").read_text()
        self.assertIn("vise FR", ub)
        disp = (ROOT / "hardware/overlay/etc/NetworkManager/dispatcher.d/"
                "01-cm1406-rfkill").read_text()
        self.assertIn("reg set FR", disp)
        fix = (ROOT / "scripts/fix-wifi.sh").read_text()
        self.assertIn("cfg80211.conf", fix)
        self.assertIn("/lib/firmware/mediatek/mt7925/.", fix)
        inst = (ROOT / "install/install-usb.sh").read_text()
        self.assertIn("mediatek/mt7925/.", inst)
        chk = (ROOT / "scripts/check-usb.sh").read_text()
        self.assertIn("ieee80211_regdom=FR", chk)

    def test_wifi_diag_present_et_installe(self):
        diag = ROOT / "hardware/overlay/usr/local/libexec/cm1406/wifi-diag"
        self.assertTrue(diag.exists())
        text = diag.read_text()
        for needle in ("scan", "ANTENNE", "rfkill"):
            self.assertIn(needle, text)
        fix = (ROOT / "scripts/fix-wifi.sh").read_text()
        self.assertIn("wifi-diag", fix)

    def test_terrain12_profils_purges_et_diag_assoc(self):
        # Les keyfiles crees avant les defauts terrain 11 peuvent figer
        # d'anciennes valeurs : fix-wifi les supprime (routes recrees).
        fix = (ROOT / "scripts/fix-wifi.sh").read_text()
        self.assertIn("system-connections/*.nmconnection", fix)
        # Le diag doit montrer l'etat d'association et les erreurs assoc.
        diag = (ROOT / "hardware/overlay/usr/local/libexec/cm1406/wifi-diag").read_text()
        self.assertIn("wpa_cli -i", diag)
        self.assertIn("erreurs d'association recentes", diag)

    def test_terrain13_recette_arch(self):
        # Port Arch : pas de NM dans le recette d'origine — un profil
        # minimal (ssid+psk via wpa_passphrase bare), country=FR, et
        # regulatory.db ChromeOS recopie par fix-wifi.
        script = ROOT / "hardware/overlay/usr/local/libexec/cm1406/cm1406-wifi-connect"
        self.assertTrue(script.exists())
        text = script.read_text()
        for needle in ("wpa_passphrase", "country=FR", "managed no",
                       "wifi-sec.key-mgmt wpa-psk", "wifi-sec.pmf disable",
                       "dhclient"):
            self.assertIn(needle, text)
        fix = (ROOT / "scripts/fix-wifi.sh").read_text()
        self.assertIn("cm1406-wifi-connect", fix)
        self.assertIn("regulatory.db", fix)

    def test_terrain14_mode_terminal(self):
        # Retour demande a l'etat pre-terrain 8 : plus de service
        # supplicant sur la cle (aucun scan), terminal accessible,
        # annulation par un simple fix-wifi.sh.
        script = ROOT / "scripts/terminal-mode.sh"
        self.assertTrue(script.exists())
        text = script.read_text()
        for needle in ("wpa-supplicant.service", "rm -f", "ac_is_astra_stick",
                       "fix-wifi.sh"):
            self.assertIn(needle, text)

    def test_terrain15_carte_masquee_et_demasquage(self):
        # Retrait du supplicant insuffisant (retour terrain) : la carte
        # elle-meme est masquee (blacklist mt7925e + modules-load vide +
        # NM unmanaged) et fix-wifi.sh demasque tout.
        text = (ROOT / "scripts/terminal-mode.sh").read_text()
        for needle in ("blacklist mt7925e", "unmanaged-devices",
                       "blacklist-cm1406.conf", "zz-cm1406-terminal.conf"):
            self.assertIn(needle, text)
        fix = (ROOT / "scripts/fix-wifi.sh").read_text()
        self.assertIn("blacklist-cm1406.conf", fix)
        self.assertIn("zz-cm1406-terminal.conf", fix)

    def test_terrain40_install_wifi_sans_masquage(self):
        # Terrain 40 (demande utilisateur : tout par les Reglages, rien
        # par le terminal) : l'installation de 0 ne masque plus la
        # carte Wi-Fi — l'assistant amont propose "Plus tard" apres
        # 30 s sans reseau (setup.rs, ALONE=30) et la connexion se fait
        # ensuite dans les Reglages. Le masquage mode terminal
        # (terrain 16) reste disponible en opt-in CM1406_MASK_WIFI=1.
        inst = (ROOT / "install/install-usb.sh").read_text()
        self.assertIn("CM1406_MASK_WIFI", inst)
        self.assertIn("carte Wi-Fi presente des l'installation", inst)
        for needle in ("blacklist-cm1406.conf", "zz-cm1406-terminal.conf",
                       "wpa-supplicant.service"):
            self.assertIn(needle, inst)
        chk = (ROOT / "scripts/check-usb.sh").read_text()
        self.assertIn("mode terminal ACTIF", chk)

    def test_terrain17_install_optimisee(self):
        # Install de 0 rapide sur mauvaise connexion : tarball local
        # detecte sans telechargement + reprise automatique en boucle.
        inst = (ROOT / "install/install-usb.sh").read_text()
        for needle in ("Rootfs local trouve", "/home/chronos/user/Downloads",
                       "reprise automatique", "stalled"):
            self.assertIn(needle, inst)
        builder = (ROOT / "tools/make-rootfs.py").read_text()
        self.assertIn("embed_extras", builder)

    def test_terrain18_tarball_dans_les_files(self):
        # Le tarball rootfs ne peut pas etre committe (GitHub > 100 Mio) :
        # l'installateur le telecharge dans le dossier du depot, ou il
        # est retrouve tel quel ensuite (terrain 17) ; .gitignore le
        # protege des commits accidentels.
        inst = (ROOT / "install/install-usb.sh").read_text()
        self.assertIn('[[ -w "$REPO_ROOT" ]]', inst)
        self.assertIn('ROOTFS_FILE="$REPO_ROOT/$ROOTFS_NAME"', inst)
        ignore = (ROOT / ".gitignore").read_text()
        self.assertIn("*.tar.gz", ignore)

    def test_terrain19_barres_de_progression(self):
        # Logs temps reel + barre de progression sur CHAQUE telechargement
        # (installeur : rootfs x2 modes, firmwares, outils — le
        # telechargement du .sha256 a disparu au terrain 38 ;
        # fix-wifi : firmwares, outils). Sans --progress-bar, le pipe
        # tee supprime le compteur curl par defaut.
        inst = (ROOT / "install/install-usb.sh").read_text()
        self.assertGreaterEqual(inst.count("--progress-bar"), 4)
        self.assertIn("Logs en temps reel", inst)
        fix = (ROOT / "scripts/fix-wifi.sh").read_text()
        self.assertGreaterEqual(fix.count("--progress-bar"), 2)

    def test_terrain20_diag_connait_le_mode_terminal(self):
        # Sur une install de 0 (carte masquee par defaut, terrain 16),
        # le diag ne doit plus conclure "pilote en cause" a tort.
        diag = (ROOT / "hardware/overlay/usr/local/libexec/cm1406/wifi-diag").read_text()
        self.assertIn("MODE TERMINAL actif", diag)
        self.assertIn("blacklist-cm1406.conf", diag)
        boot = (ROOT / "hardware/overlay/usr/local/libexec/cm1406/bootcheck").read_text()
        self.assertIn("MODE TERMINAL", boot)

    def test_terrain21_diag_montre_astra_wifi_conf(self):
        # Fichier upstream decouvert sur l'appareil : le diag le montre.
        diag = (ROOT / "hardware/overlay/usr/local/libexec/cm1406/wifi-diag").read_text()
        self.assertIn("astra-wifi.conf", diag)

    def test_terrain22_logs_visibles_sans_syslog(self):
        # astra-init sans syslog : NM/supplicant loggaient dans le vide
        # (network.log a 0 octet constate sur l'appareil). NM force en
        # stdout, supplicant sans -s (stderr), diag/bootcheck lisent
        # aussi wpa-supplicant.log.
        conf = (ROOT / "hardware/overlay/etc/NetworkManager/conf.d/zz-cm1406.conf").read_text()
        self.assertIn("no-syslog=true", conf)
        svc = (ROOT / "hardware/overlay/System/Library/Astra/services/wpa-supplicant.service").read_text()
        self.assertIn("wpa_supplicant -u -c", svc)
        self.assertNotIn("wpa_supplicant -u -s -c", svc)
        diag = (ROOT / "hardware/overlay/usr/local/libexec/cm1406/wifi-diag").read_text()
        self.assertIn("wpa-supplicant.log", diag)

    def test_terrain25_script_demasquage_sur_machine(self):
        # Sequence manuelle qui a enfin connecte (terrain 25) figee en
        # script sur la machine : demasquage complet sans retour ChromeOS.
        script = ROOT / "hardware/overlay/usr/local/libexec/cm1406/cm1406-wifi-unmask"
        self.assertTrue(script.exists())
        text = script.read_text()
        for needle in ("blacklist-cm1406.conf", "zz-cm1406-terminal.conf",
                       "wpa-supplicant.service", "modprobe mt7925e"):
            self.assertIn(needle, text)
        self.assertNotIn("wpa_supplicant -u -s -c", text)
        fix = (ROOT / "scripts/fix-wifi.sh").read_text()
        self.assertIn("cm1406-wifi-unmask", fix)

    def test_terrain26_diag_compare_profils(self):
        # Le GUI cree son profil avec des valeurs explicites qui ecrasent
        # les defauts globaux terrain 11 : le diag montre les proprietes
        # sensibles de chaque profil (sans jamais le mot de passe).
        diag = (ROOT / "hardware/overlay/usr/local/libexec/cm1406/wifi-diag").read_text()
        self.assertIn("proprietes sensibles", diag)
        self.assertIn("cloned-mac-address", diag)

    def test_terrain27_installateur_indique_unmask(self):
        # Correctif Wi-Fi valide applique aux builds : l'installateur de 0
        # (mode masque) indique la commande de demasquage integree.
        inst = (ROOT / "install/install-usb.sh").read_text()
        self.assertIn("cm1406-wifi-unmask", inst)

    def test_terrain28_ucm_sans_edidfile(self):
        # Les EDIDFile DP/HDMI pointent vers des connecteurs absents du
        # CM1406 : alsa-lib echoue l'import UCM entier (-2 constate sur
        # l'appareil) et WirePlumber ne cree aucune sink reelle.
        for sub in ("mt8189_rt5650", "conf.d/mt8189_rt5650"):
            hifi = (ROOT / f"hardware/overlay/usr/share/alsa/ucm2/{sub}/HiFi.conf").read_text()
            self.assertNotIn("EDIDFile", hifi)

    def test_terrain39_audio_retour_combo_prouve(self):
        # Terrain 39 : retour au combo prouve sur la machine (terrains
        # 29+34) — l'UCM permux du terrain 36 (BootSequence/JackControl,
        # ecrit pour le driver mainline patche de permux) n'expose
        # aucun profil HiFi sous le noyau 6.6 ChromeOS : aucun son.
        # Combo restaure : UCM Arch (Speaker/Headphone/Internal Mic/Mic),
        # WirePlumber force pro-audio avec suspend-timeout=0 (volume
        # conserve), audio-route au boot. Le superviseur des terrains
        # 30-35, lui, ne revient pas.
        base = ROOT / "hardware/overlay/usr/share/alsa/ucm2"
        conf = (base / "mt8189_rt5650/mt8189_rt5650.conf").read_text()
        self.assertNotIn("BootSequence [", conf)
        hifi = (base / "mt8189_rt5650/HiFi.conf").read_text()
        for dev in ('SectionDevice."Speaker"', 'SectionDevice."Headphone"',
                    'SectionDevice."Internal Mic"', 'SectionDevice."Mic"'):
            self.assertIn(dev, hifi)
        self.assertNotIn("JackControl", hifi)
        self.assertNotIn("EDIDFile", hifi)
        self.assertIn("FullySpecifiedUCM", hifi)
        wp = (ROOT / "hardware/overlay/etc/wireplumber/wireplumber.conf.d/"
              "51-cm1406-audio.conf").read_text()
        self.assertIn('device.profile = "pro-audio"', wp)
        self.assertIn("session.suspend-timeout-seconds = 0", wp)
        self.assertIn("S16LE", wp)
        ov = ROOT / "hardware/overlay"
        self.assertTrue((ov / "usr/local/libexec/cm1406/audio-route").exists())
        self.assertTrue((ov / "System/Library/Astra/services/"
                         "cm1406-audio.service").exists())
        for rel in ("usr/local/libexec/cm1406/audio-profile",
                    "usr/local/libexec/cm1406/audio-jack",
                    "usr/local/libexec/cm1406/audio-session",
                    "System/Library/Astra/services/cm1406-audio-session.service",
                    "etc/cm1406/audio.conf"):
            self.assertFalse((ov / rel).exists(), msg=rel)

    def test_terrain40_gui_son_pont_codec(self):
        # Terrain 40 : la page Son des Reglages (wpctl/pactl en session)
        # doit piloter la route codec — gardien audio-gui-watch (sink
        # par defaut surveille + jack evdev -> audio-route) et libelles
        # explicites des noeuds pro-audio pour la GUI.
        ov = ROOT / "hardware/overlay"
        watch = (ov / "usr/local/libexec/cm1406/audio-gui-watch").read_text()
        self.assertIn("pro-output-1", watch)
        self.assertIn("SW_HEADPHONE_INSERT", watch)
        self.assertIn("get-default-sink", watch)
        self.assertTrue((ov / "System/Library/Astra/services/"
                         "cm1406-audio-gui.service").exists())
        wp = (ov / "etc/wireplumber/wireplumber.conf.d/"
              "51-cm1406-audio.conf").read_text()
        self.assertIn('node.description = "Speakers"', wp)
        self.assertIn('node.description = "Headphones"', wp)
        self.assertIn('node.description = "Internal microphone"', wp)

    def test_terrain42_groupes_polkit_wifi_gui(self):
        # Terrain 42 : les reseaux sont vus mais la connexion depuis
        # les Reglages echoue. La page Reseau lance `nmcli dev wifi
        # connect` en session utilisateur (sysboard/host.rs::join,
        # verifie amont) ; creer un profil systeme exige polkit sans
        # mot de passe, que la regle amont 50-astra.rules n'accorde
        # qu'au groupe netdev — absent chez l'utilisateur cree par
        # l'assistant sur ce port. Correctif : service cm1406-groups
        # au boot (ensure-groups) + regle 49-cm1406-nm.rules.
        ov = ROOT / "hardware/overlay"
        groups = (ov / "usr/local/libexec/cm1406/ensure-groups").read_text()
        self.assertIn("netdev", groups)
        self.assertIn("usermod -aG", groups)
        self.assertIn("$3 >= 1000", groups)
        svc = (ov / "System/Library/Astra/services/"
               "cm1406-groups.service").read_text()
        self.assertIn("ensure-groups", svc)
        rule = (ov / "etc/polkit-1/rules.d/49-cm1406-nm.rules").read_text()
        self.assertIn("org.freedesktop.NetworkManager.", rule)
        self.assertIn("polkit.Result.YES", rule)
        self.assertIn('isInGroup("netdev")', rule)
        diag = (ov / "usr/local/libexec/cm1406/wifi-diag").read_text()
        self.assertIn("polkit-1/rules.d", diag)

    def test_terrain43_late0_groupes_et_diag_scan(self):
        # Terrain 43 : Late>0 dans astra-init (one.rs amont) attend
        # /run/astra-desktop (+ N s) ; les groupes doivent etre poses
        # en vague initiale (Late=0), avant la session — les groupes
        # effectifs d'un processus sont figes a l'ouverture de sa
        # session. wifi-diag : fichiers conf.d nommes, MAC permanente
        # vs actuelle, scan via nmcli quand wpa_cli est injoignable.
        ov = ROOT / "hardware/overlay"
        svc = (ov / "System/Library/Astra/services/"
               "cm1406-groups.service").read_text()
        self.assertIn("Late=0", svc)
        diag = (ov / "usr/local/libexec/cm1406/wifi-diag").read_text()
        self.assertIn("perm_address", diag)
        self.assertIn("dev wifi list", diag)
        self.assertIn("SCAN_OK", diag)

    def test_terrain44_diag_groupes_effectifs(self):
        # Terrain 44 : wifi-diag doit montrer les groupes EFFECTIFS de
        # la session (figes a son ouverture — /etc/group ne suffit
        # pas), la presence de polkitd, et la bande des SSID vus par
        # NM (hypothese SSID 5 GHz vs defaut wifi.band=bg).
        ov = ROOT / "hardware/overlay"
        diag = (ov / "usr/local/libexec/cm1406/wifi-diag").read_text()
        self.assertIn("groupes effectifs", diag)
        self.assertIn("pgrep -af polkitd", diag)
        self.assertIn("SSID,BAND", diag)

    def test_terrain45_service_polkitd(self):
        # Terrain 45 : sur l'appareil, l'activation D-Bus de
        # org.freedesktop.PolicyKit1 echoue (Permission denied a
        # l'execution) et aucun service ne lance polkitd — toute
        # autorisation au nom de l'utilisateur (join Wi-Fi GUI) est
        # donc refusee avant examen des regles. Le binaire est sain
        # (demarrage manuel root OK) : service dedie au boot.
        ov = ROOT / "hardware/overlay"
        svc = (ov / "System/Library/Astra/services/"
               "cm1406-polkit.service").read_text()
        self.assertIn("/usr/lib/polkit-1/polkitd", svc)
        self.assertIn("After=dbus", svc)
        self.assertIn("Late=0", svc)
        self.assertIn("Restart=always", svc)

    def test_terrain46_etc_root_owned(self):
        # Terrain 46 : sur l'appareil, /etc appartenait a l'utilisateur
        # (uid 1000) -> polkitd refuse la canonicalisation de
        # /etc/polkit-1 ('unsafe path transition' au journal), aucune
        # regle chargee, pkcheck rc=2, join Wi-Fi GUI refuse malgre
        # polkitd tournant (terrain 45). Garantie root:root non
        # recursive sur les repertoires de premier niveau, a
        # l'installation comme dans le builder ; wifi-diag signale.
        inst = (ROOT / "install/install-usb.sh").read_text()
        self.assertIn("chown root:root", inst)
        mk = (ROOT / "tools/make-rootfs.py").read_text()
        self.assertIn("os.chown(_p, 0, 0)", mk)
        ov = ROOT / "hardware/overlay"
        diag = (ov / "usr/local/libexec/cm1406/wifi-diag").read_text()
        self.assertIn("stat -c %U /etc", diag)

    def test_terrain47_rulesd_lisible_polkitd(self):
        # Terrain 47 : /etc/polkit-1/rules.d en 750 root:root est
        # illisible pour polkitd (utilisateur polkitd apres chute de
        # privileges) -> aucune regle chargee (49 comme 50), pkcheck
        # rc=2 persistant malgre /etc corrige (terrain 46) et daemon
        # relance (terrain 45). 0755 root:root garanti a l'installation
        # et dans le builder ; wifi-diag signale.
        inst = (ROOT / "install/install-usb.sh").read_text()
        self.assertIn('chmod 0755 "$MNT/etc/polkit-1" "$MNT/etc/polkit-1/rules.d"', inst)
        mk = (ROOT / "tools/make-rootfs.py").read_text()
        self.assertIn("os.chmod(_rd, 0o755)", mk)
        ov = ROOT / "hardware/overlay"
        diag = (ov / "usr/local/libexec/cm1406/wifi-diag").read_text()
        self.assertIn("RD_MODE", diag)

    def test_terrain48_audio_gui_wpctl(self):
        # Terrain 48 : pactl absent du rootfs publie (releve
        # terrain), wpctl present. Le pont Reglages->codec lit le
        # sink par defaut via wpctl status (descriptions
        # Speakers/Headphones du terrain 40) ; pactl en repli.
        ov = ROOT / "hardware/overlay"
        watch = (ov / "usr/local/libexec/cm1406/audio-gui-watch").read_text()
        self.assertIn("def wpctl_sinks", watch)
        self.assertIn('"Speakers"', watch)
        self.assertIn("get-default-sink", watch)  # repli pactl conserve

    def test_terrain49_volume_touches_materiel(self):
        # Terrain 49 : F13/F14 pilotent le gain ALSA materiel (le
        # volume du noeud PipeWire ne pilote pas le codec en
        # pro-audio : l'OSD bougeait, le son non). Le gardien capte
        # KEY_VOLUMEUP/DOWN sur les evdev du jack, borne haut-parleur
        # 22 comme audio-route, resynchro wpctl pour l'OSD.
        ov = ROOT / "hardware/overlay"
        watch = (ov / "usr/local/libexec/cm1406/audio-gui-watch").read_text()
        self.assertIn("KEY_VOLUMEUP", watch)
        self.assertIn("Speaker Playback Volume", watch)
        self.assertIn("def volume_step", watch)

    def test_terrain50_repli_sans_sink_defaut(self):
        # Terrain 50 : sur le stick, wpctl status ne montre aucun
        # sink etoile (WirePlumber frais, Default Configured
        # Devices vide) -> le poll terrain 48 ne journalisait
        # jamais de route et la resynchro volume terrain 49 ne
        # visait aucun sink. Repli : route du jack / haut-parleur
        # pour le poll, sink de la route active pour la resynchro.
        # (La tentative 49b « poll gele » a ete refutee sur le
        # stick : aucun enfant bloque, wpctl rc=0 immediat.)
        ov = ROOT / "hardware/overlay"
        watch = (ov / "usr/local/libexec/cm1406/audio-gui-watch").read_text()
        self.assertIn('if not sink and sinks:', watch)
        self.assertIn('last_route == "headphone"', watch)
        self.assertIn("sinks.get(dname)", watch)

    def test_terrain51_cible_volume_interne(self):
        # Terrain 51 : le shell ecrit aussi le controle ALSA a
        # chaque F13/F14 (le gardien lit toujours 2 a l'appui,
        # jamais observe par un lecteur externe toutes les 250 ms :
        # ecrase dans la milliseconde). PipeWire est innocent
        # (wpctl set-volume 0.5/0.9/0.1 laisse le controle a 20).
        # Correctif : pas calcules depuis une cible interne au
        # gardien, reaffirmee en borne, invalidee aux changements
        # de route (audio-route reapplique les bornes).
        ov = ROOT / "hardware/overlay"
        watch = (ov / "usr/local/libexec/cm1406/audio-gui-watch").read_text()
        self.assertIn("_TARGETS = {}", watch)
        self.assertIn("_TARGETS.get(elem, cur)", watch)
        self.assertIn("_TARGETS[elem] = new", watch)
        self.assertIn("_TARGETS.clear()", watch)

    def test_terrain52_lecture_values_amixer(self):
        # Terrain 52 : la sortie amixer cget commence par une
        # ligne d'en-tete "; type=...,values=2,..." ou values=
        # compte les CANAUX. Le regex large du terrain 49 lisait
        # donc toujours 2 comme volume : les pas F13/F14 ecrivaient
        # 3/1 depuis cette fausse base (et, terrain 51 aidant, le
        # gain materiel pouvait finir a 0 : plus de son). La vraie
        # valeur est sur la ligne ": values=N,N". Le shell amont
        # (sysboard board.rs -> host.volume) ne fait que du wpctl
        # sur le noeud : innocent, relu dans tnuproject/astraos.
        ov = ROOT / "hardware/overlay"
        watch = (ov / "usr/local/libexec/cm1406/audio-gui-watch").read_text()
        self.assertIn(r'":\s*values=(\d+)"', watch)
        self.assertNotIn(r'r"values=(\d+)"', watch)

    def test_terrain53_kbdlight_toggle_pleine_puissance(self):
        # Terrain 53 : sur le stick, F8 cycles par le gardien
        # (lectures sysfs 70 -> 35 -> 70 -> 100 -> 0) au lieu du
        # va-et-vient 0 <-> 100 % d'origine (astrad amont :
        # sysboard bascule 0/1, astrad ecrit v*max). Le gardien
        # minant le SETTLE de 250 ms sans reponse d'astrad,
        # son TOGGLE redevient 0 <-> 1.0 ; UP/DOWN gardent les
        # paliers (0, 0.35, 0.7, 1.0).
        ov = ROOT / "hardware/overlay"
        kbd = (ov / "usr/local/libexec/cm1406/kbdlight").read_text()
        self.assertIn("nxt = 0.0 if level > 0.5 else 1.0", kbd)
        self.assertIn("LEVELS = (0.0, 0.35, 0.7, 1.0)", kbd)

    def test_terrain54_gpu_ddk_constats(self):
        # Terrain 54 : constats GPU verifies sur l'appareil —
        # noyau ChromeOS en DDK ARM r54p1 built-in (/dev/mali0),
        # modules panfrost/panthor absents du noyau (modinfo
        # not found), pas de libmali userspace : l'integration
        # permux du terrain 37 est inerte sur ce noyau (rendu
        # logiciel). Le champ GPU vide du gestionnaire de taches
        # vient de la detection amont PCI-only (cards()).
        ov = ROOT / "hardware/overlay"
        modules = (ov / "etc/modules-load.d/astra-cm1406.conf").read_text()
        self.assertIn("r54p1", modules)
        self.assertIn("/dev/mali0", modules)
        port = (ROOT / "docs/PORT.md").read_text()
        self.assertIn("Terrain 54", port)
        self.assertIn("infirmée pour ce noyau", port)

    def test_terrain55_builder_noyau_permux(self):
        # Terrain 55 : le builder integre Image + DTBs + modules du
        # .deb linux-image-permux resolu via le meta-paquet du depot
        # APT permux (Depends), plus les outils Debian d'amorcage.
        # Echec reseau = warn seulement (mode mono-noyau conserve).
        import gzip
        import importlib.util
        import io
        import sys
        import tarfile
        import tempfile

        sys.path.insert(0, str(ROOT / "tools"))
        spec = importlib.util.spec_from_file_location(
            "permux_kernel", ROOT / "tools/permux_kernel.py")
        pk = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(pk)

        def fake_deb(files):
            buf = io.BytesIO()
            with tarfile.open(fileobj=buf, mode="w:gz") as tf:
                for name, data in files.items():
                    info = tarfile.TarInfo(name)
                    info.size = len(data)
                    tf.addfile(info, io.BytesIO(data))
            payload = buf.getvalue()

            def member(name, body):
                hdr = (name.encode().ljust(16) + b"0".ljust(12)
                       + b"0".ljust(6) + b"0".ljust(6)
                       + b"100644".ljust(8)
                       + str(len(body)).encode().ljust(10) + b"`\n")
                pad = b"\n" if len(body) % 2 else b""
                return hdr + body + pad

            return (b"!<arch>\n" + member("debian-binary/", b"2.0\n")
                    + member("data.tar.gz/", payload))

        kver = "9.9.9-test"
        kernel_deb = fake_deb({
            f"boot/Image-{kver}": b"IMAGEBYTES",
            f"boot/cmdline-{kver}": b"quiet splash loglevel=3",
            f"boot/dtb-{kver}/tarkin-first.dtb": b"DTB1",
            f"boot/dtb-{kver}/tarkin-full.dtb": b"DTB2",
            f"usr/lib/modules/{kver}/modules.dep": b"",
            f"usr/lib/modules/{kver}/kernel/panfrost.ko": b"KO",
        })
        empty_deb = fake_deb({})
        index = (
            "Package: linux-image-permux\n"
            "Version: 9.9\n"
            f"Depends: linux-image-{kver} (= 9.9)\n"
            "Filename: pool/main/linux-image-permux_9.9_arm64.deb\n"
            "\n"
            f"Package: linux-image-{kver}\n"
            "Version: 9.9.9-test\n"
            f"Filename: pool/main/linux-image-{kver}_9.9.9-test_arm64.deb\n"
            "\n"
        )
        listing = ('<a href="tool_1.0_arm64.deb">x</a>'
                   '<a href="tool_1.0_all.deb">y</a>')

        def fake_fetch(url):
            if url.endswith("/Packages"):
                return index.encode()
            if "deb.debian.org" in url and url.endswith("/"):
                return listing.encode()
            if "linux-image-" in url and url.endswith(".deb"):
                return kernel_deb
            return empty_deb

        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            got = pk.install_kernel(str(root), fetch=fake_fetch,
                                    log=lambda *a: None)
            self.assertEqual(got, kver)
            dest = root / "boot/permux-kernel"
            self.assertEqual((dest / "Image").read_bytes(), b"IMAGEBYTES")
            self.assertEqual((dest / "kver").read_text().strip(), kver)
            self.assertEqual(
                sorted(p.name for p in (dest / "dtb").iterdir()),
                ["tarkin-first.dtb", "tarkin-full.dtb"])
            self.assertTrue((dest / "cmdline.upstream").exists())
            self.assertTrue(
                (root / "usr/lib/modules" / kver / "kernel/panfrost.ko").exists())

    def test_terrain55_select_dtb_keymap(self):
        # Terrain 55 : le DTB signe est celui de CET appareil —
        # compatible commun le plus long, departage par la propriete
        # linux,keymap de l'arbre en cours d'execution.
        import importlib.util
        import struct
        import sys
        import tempfile

        sys.path.insert(0, str(ROOT / "tools"))
        spec = importlib.util.spec_from_file_location(
            "permux_kernel", ROOT / "tools/permux_kernel.py")
        pk = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(pk)

        def build_fdt(compat, keymap):
            strings = [b"compatible", b"linux,keymap"]
            strtab, offs = b"", {}
            for s in strings:
                offs[s] = len(strtab)
                strtab += s + b"\0"

            def tok(t):
                return struct.pack(">I", t)

            def prop(name, val):
                pad = (4 - len(val) % 4) % 4
                return tok(3) + struct.pack(">II", len(val),
                                             offs[name]) + val + b"\0" * pad

            def begin(name):
                n = name + b"\0"
                pad = (4 - len(n) % 4) % 4
                return tok(1) + n + b"\0" * pad

            st = (begin(b"") + prop(b"compatible", compat)
                  + begin(b"keyboard-controller")
                  + prop(b"linux,keymap", keymap) + tok(2) + tok(2) + tok(9))
            off_st = 56
            hdr = struct.pack(">10I", 0xD00DFEED,
                              off_st + len(st) + len(strtab), off_st,
                              off_st + len(st), 40, 17, 0, 0,
                              len(strtab), len(st)) + b"\0" * 16
            return hdr + st + strtab

        with tempfile.TemporaryDirectory() as td:
            d = Path(td)
            (d / "tarkin-first.dtb").write_bytes(build_fdt(
                b"asus,tarkin\0mediatek,mt8189\0", b"KM-FIRST\0"))
            (d / "tarkin-full.dtb").write_bytes(build_fdt(
                b"asus,tarkin\0mediatek,mt8189\0", b"KM-FULL\0"))
            run = d / "run"
            kb = run / "soc/spi@11010800/ec@0/keyboard-controller"
            kb.mkdir(parents=True)
            (run / "compatible").write_bytes(
                b"asus,tarkin\0mediatek,mt8189\0")
            (kb / "linux,keymap").write_bytes(b"KM-FULL\0")
            self.assertEqual(pk.select_dtb(str(d), str(run)),
                             "tarkin-full.dtb")
            # Sans keymap connue : repli sur le prefixe compatible.
            (kb / "linux,keymap").unlink()
            self.assertIn(pk.select_dtb(str(d), str(run)),
                          ("tarkin-first.dtb", "tarkin-full.dtb"))

    def test_terrain55_installeur_double_slot(self):
        # Terrain 55 : detection par le tarball, slots 128 Mio x2,
        # essai p1 (pv -S 0 -T 3 -P 15), repli ChromeOS p2, degrade
        # propre si la preparation permux echoue, FIT mono-DTB signe
        # devkeys (mkimage + futility --pack, pas de vtbuild).
        inst = (ROOT / "install/install-usb.sh").read_text()
        self.assertIn("boot/permux-kernel/Image$", inst)
        self.assertIn("PERMUX_MODE", inst)
        self.assertIn("-s 262144 -l KERN-A", inst)
        self.assertIn("-s 262144 -l KERN-B", inst)
        self.assertIn("prepare_permux_kernel", inst)
        self.assertIn("write_kernel_slot", inst)
        self.assertIn("cgpt add -i 1 -S 0 -T 3 -P 15", inst)
        self.assertIn("cgpt add -i 2 -S 1 -T 0 -P 10", inst)
        self.assertIn("PARTNROFF=$((ROOT_IDX - 1))", inst)
        self.assertIn("kernel-dual.bin", inst)
        self.assertIn("kernel-slots.txt", inst)
        self.assertIn("update-initramfs -c -k", inst)
        self.assertIn("mkimage -f", inst)
        self.assertIn("vbutil_kernel --pack", inst)
        self.assertNotIn("vtbuild \"$k\"", inst)
        builder = (ROOT / "tools/make-rootfs.py").read_text()
        self.assertIn("embed_kernel(root)", builder)
        self.assertIn("ASTRA_EMBED_KERNEL", builder)

    def test_terrain55_service_promotion(self):
        # Terrain 55 : service miroir de permux-kernel-check —
        # apres 1 minute de session sous le noyau permux, le slot
        # d'essai est promu (successful=1, tries=0, priorite 15) ;
        # sans effet hors noyau permux vise.
        ov = ROOT / "hardware/overlay"
        script = ov / "usr/local/libexec/cm1406/kernel-check"
        self.assertTrue(script.exists())
        text = script.read_text()
        self.assertIn("kernel-slots.txt", text)
        self.assertIn("uname -r", text)
        self.assertIn("sleep 60", text)
        self.assertIn("cgpt add -i \"$SLOT\" -S 1 -T 0 -P 15", text)
        svc = (ov / "System/Library/Astra/services/"
               "cm1406-kernel-check.service").read_text()
        self.assertIn("Exec=/usr/local/libexec/cm1406/kernel-check", svc)

    def test_terrain55_scripts_layout_aware(self):
        # Terrain 55 : les scripts de diagnostic/reparation ne
        # supposent plus racine=p2/PARTNROFF=1 (layout double slot).
        lib = (ROOT / "scripts/lib-chromeos.sh").read_text()
        self.assertIn("ac_astra_root_index", lib)
        sc = (ROOT / "scripts/set-cmdline.sh").read_text()
        self.assertIn("PARTNROFF=$PARTNROFF", sc)
        self.assertIn("ROOT_IDX", sc)
        ck = (ROOT / "scripts/check-usb.sh").read_text()
        self.assertIn("ac_astra_root_index", ck)
        self.assertIn('cgpt show -i "$ROOT_IDX"', ck)

    def test_terrain39_wifi_backlight_sleep(self):
        # Terrain 39 : demasquage qui lance supplicant (astra-init ne
        # demarre que les services connus au boot), module EC du
        # retro-eclairage, gardien F8, bootcheck qui rapporte LED et
        # etat de veille pour le prochain diagnostic.
        unmask = (ROOT / "hardware/overlay/usr/local/libexec/cm1406/"
                  "cm1406-wifi-unmask").read_text()
        self.assertIn("setsid /usr/sbin/wpa_supplicant", unmask)
        self.assertIn("pidof wpa_supplicant", unmask)
        mods = (ROOT / "hardware/overlay/etc/modules-load.d/"
                "astra-cm1406.conf").read_text()
        self.assertIn("cros_kbd_led_backlight", mods)
        ov = ROOT / "hardware/overlay"
        kbd = (ov / "usr/local/libexec/cm1406/kbdlight").read_text()
        self.assertIn("KEY_KBDILLUMTOGGLE = 228", kbd)
        self.assertIn("kbd_backlight", kbd)
        self.assertTrue((ov / "System/Library/Astra/services/"
                         "cm1406-kbdlight.service").exists())
        boot = (ov / "usr/local/libexec/cm1406/bootcheck").read_text()
        self.assertIn("kbd_backlight", boot)
        self.assertIn("mem_sleep", boot)
        self.assertIn("sleep.json", boot)

    def test_terrain56_mesa_maison(self):
        # Terrain 56 (demande utilisateur) : plus AUCUN binaire GPU
        # permux. Notre Mesa est construit par la CI depuis le
        # paquet source Debian trixie (Mesa upstream panfrost +
        # gallium-va), publie en release mesa-v0.1.0, integre par
        # embed_mesa (builder) / provision_mesa (installateur).
        # L'ancien conf ld.so permux et le chemin VAAPI dedie ont
        # disparu ; environnement : gl3,nocrc, v4l2_request standard.
        ov = ROOT / "hardware/overlay"
        env = (ov / "etc/astra/environment").read_text()
        self.assertIn("PAN_MESA_DEBUG=gl3,nocrc", env)
        self.assertIn("GDK_DISABLE=vulkan", env)
        self.assertIn("LIBVA_DRIVER_NAME=v4l2_request", env)
        self.assertNotIn("/usr/local/lib/va", env)
        self.assertFalse(
            (ov / "etc/ld.so.conf.d/00-permux-opengl.conf").exists())
        svc = (ov / "System/Library/Astra/services/"
               "cm1406-gpu.service").read_text()
        self.assertIn("ldconfig", svc)
        self.assertNotIn("permux", svc.lower())
        builder = (ROOT / "tools/make-rootfs.py").read_text()
        self.assertIn("embed_mesa", builder)
        self.assertIn("mesa-v0.1.0", builder)
        self.assertIn("ASTRA_EMBED_MESA", builder)
        self.assertNotIn("install_gpu", builder)
        self.assertNotIn("def embed_gpu", builder)
        inst = (ROOT / "install/install-usb.sh").read_text()
        self.assertIn("provision_mesa", inst)
        self.assertIn("mesa-v0.1.0", inst)
        self.assertNotIn("provision_gpu", inst)
        self.assertNotIn("permux_gpu.py", inst)
        # permux_gpu.py subsiste comme bibliotheque d'aide .deb/index
        # pour le noyau (terrain 55), plus comme fournisseur GPU.
        self.assertTrue((ROOT / "tools/permux_gpu.py").exists())
        # Workflow CI : build Mesa depuis les sources Debian.
        wf = (ROOT / ".github/workflows/build-mesa.yml").read_text()
        self.assertIn("apt-get source mesa", wf)
        self.assertIn("dpkg-buildpackage", wf)
        self.assertIn("mesa-v0.1.0", wf)
        self.assertIn("astra-mesa-v0.1.0.tar.gz", wf)
        self.assertIn("mesa-ours.version", wf)
    def test_terrain38_sans_verifications_sha(self):
        # Terrain 38 (demande utilisateur) : plus aucune verification
        # SHA256 dans l'installateur ni dans le provisionnement GPU —
        # les controles bloquants (« SHA256 different ») ont disparu.
        # La reprise de telechargement a l'octet pres, elle, reste.
        inst = (ROOT / "install/install-usb.sh").read_text()
        for gone in ("sha_matches_sumfile", "verify_rootfs_file",
                     "sha256_of", "ROOTFS_SHA256", "sha256sum"):
            self.assertNotIn(gone, inst)
        self.assertIn("reprise automatique", inst)
        self.assertIn("stalled", inst)
        self.assertIn("Rootfs local trouve", inst)
        gpu = (ROOT / "tools/permux_gpu.py").read_text()
        self.assertNotIn("_check_sha", gpu)
        self.assertNotIn("hashlib", gpu)

    def test_terrain23_backend_stderr_nm(self):
        # NM 1.52 sur l'appareil : no-syslog=true seul sans effet
        # constate (network.log toujours a 0 octet) -> backend=stderr.
        conf = (ROOT / "hardware/overlay/etc/NetworkManager/conf.d/zz-cm1406.conf").read_text()
        self.assertIn("backend=stderr", conf)


if __name__ == "__main__":
    unittest.main()

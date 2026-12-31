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

    def test_terrain16_install_de_zero_masque_la_carte(self):
        # Demande utilisateur : l'installation de 0 (script de depart)
        # masque la carte Wi-Fi par defaut -> assistant non bloquant,
        # terminal accessible des le 1er demarrage. Tout sur main.
        inst = (ROOT / "install/install-usb.sh").read_text()
        for needle in ("blacklist-cm1406.conf", "CM1406_UNMASK_WIFI",
                       "zz-cm1406-terminal.conf", "wpa-supplicant.service"):
            self.assertIn(needle, inst)
        chk = (ROOT / "scripts/check-usb.sh").read_text()
        self.assertIn("mode terminal ACTIF", chk)

    def test_terrain17_install_optimisee(self):
        # Install de 0 rapide sur mauvaise connexion : tarball local
        # detecte sans telechargement + reprise automatique en boucle.
        inst = (ROOT / "install/install-usb.sh").read_text()
        for needle in ("sha_matches_sumfile", "/home/chronos/user/Downloads",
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
        # (installeur : sha, rootfs x2 modes, firmwares, outils ;
        # fix-wifi : firmwares, outils). Sans --progress-bar, le pipe
        # tee supprime le compteur curl par defaut.
        inst = (ROOT / "install/install-usb.sh").read_text()
        self.assertGreaterEqual(inst.count("--progress-bar"), 5)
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

    def test_terrain29_audio_pro_audio_route_ucm(self):
        # Terrain 29 : l'ACP n'expose que off/pro-audio (EnumProfile
        # constate sur l'appareil, auto-profile=true sans effet) -> meme
        # methode que le port Arch du meme appareil : pro-audio force,
        # priorites sur haut-parleur/micro interne, routage UCM a la main
        # par un service astra (alsaucm hors session PipeWire).
        conf = (ROOT / "hardware/overlay/etc/wireplumber/wireplumber.conf.d/"
                "51-cm1406-audio.conf").read_text()
        self.assertIn('device.profile = "pro-audio"', conf)
        self.assertIn("alsa_output.platform-soc_sound.pro-output-0", conf)
        self.assertIn("alsa_input.platform-soc_sound.pro-input-2", conf)
        self.assertIn("priority.session = 2000", conf)
        route = ROOT / "hardware/overlay/usr/local/libexec/cm1406/audio-route"
        self.assertTrue(route.exists())
        self.assertTrue(route.stat().st_mode & 0o111)
        text = route.read_text()
        for needle in ("alsaucm", "mt8189_rt5650", "Speaker Playback Volume",
                       "set _enadev Speaker"):
            self.assertIn(needle, text)
        svc = (ROOT / "hardware/overlay/System/Library/Astra/services/"
               "cm1406-audio.service")
        self.assertTrue(svc.exists())
        self.assertIn("audio-route", svc.read_text())

    def test_terrain30_audio_session_methode_arch(self):
        # Terrain 30 : methode du port Arch portee sur Astra. Arch tourne
        # en unite systemd --user ; Astra n'a pas de manager --user
        # (astrad lance pipewire/WP directement) -> service root qui
        # attend la session puis lance le profil dans le contexte de
        # l'utilisateur (setpriv), volumes memorises, bascule jack evdev.
        prof = ROOT / "hardware/overlay/usr/local/libexec/cm1406/audio-profile"
        jack = ROOT / "hardware/overlay/usr/local/libexec/cm1406/audio-jack"
        sess = ROOT / "hardware/overlay/usr/local/libexec/cm1406/audio-session"
        for p in (prof, jack, sess):
            self.assertTrue(p.exists(), msg=str(p))
            self.assertTrue(p.stat().st_mode & 0o111, msg=str(p))
        ptext = prof.read_text()
        for needle in ('CM1406_AUDIO_PROFILE=pro-audio',
                       'pactl set-card-profile "$PW_CARD" pro-audio',
                       "restore_volume", "--watch", "bluez_output"):
            self.assertIn(needle, ptext)
        self.assertIn("SW_HEADPHONE_INSERT", jack.read_text())
        stext = sess.read_text()
        for needle in ("pipewire-0", "setpriv", "--init-groups", "audio-profile",
                       "cm1406-audio.log", "tee -a"):
            self.assertIn(needle, stext)
        svc = (ROOT / "hardware/overlay/System/Library/Astra/services/"
               "cm1406-audio-session.service")
        self.assertTrue(svc.exists())
        self.assertIn("audio-session", svc.read_text())
        self.assertIn("Restart=always", svc.read_text())
        conf = (ROOT / "hardware/overlay/etc/cm1406/audio.conf").read_text()
        self.assertIn("CM1406_AUDIO_PROFILE=pro-audio", conf)
        self.assertIn("CM1406_JACK_SWITCH=1", conf)

    def test_terrain32_audio_sans_substitution_processus(self):
        # Terrain 32 (retour terrain : lancement manuel du profil) :
        # - la substitution de processus (< <(...)) plante (/dev/fd/63
        #   introuvable) et set -u tue le script avant le routage ;
        # - le volume retombe a 0 % apres recreation du noeud : il faut
        #   reappliquer jusqu'a tenue, et ignorer un volume sauvegarde a 0.
        prof = (ROOT / "hardware/overlay/usr/local/libexec/cm1406/"
                "audio-profile").read_text()
        self.assertNotIn("< <(", prof)
        self.assertIn("wait_volume", prof)
        self.assertIn('BASH_REMATCH[1]}" != 0', prof)

    def test_terrain33_superviseur_sentinelle_et_groupes(self):
        # Terrain 33 (cause du profil jamais lance) : child_pid=0 est une
        # chaine non vide -> [[ -z ... ]] toujours faux -> start_child
        # jamais appele, superviseur en boucle invisible. Sentinelle ""
        # partout. Et l'utilisateur Astra n'a pas le groupe input
        # (audio-jack en Permission denied) : le superviseur l'y ajoute.
        sess = (ROOT / "hardware/overlay/usr/local/libexec/cm1406/"
                "audio-session").read_text()
        self.assertNotIn("child_pid=0", sess)
        self.assertIn('child_pid=""', sess)
        self.assertIn("usermod -aG", sess)
        self.assertIn("input", sess)

    def test_terrain34_noeuds_sans_suspension_volume_conserve(self):
        # Terrain 34 : a la reprise apres suspension, SPA relit le volume
        # du mixer ALSA (0, pas d'alsa-restore sous astra-init) et ecrase
        # le volume PipeWire regle (0 % persistant constate sur l'appareil
        # malgre 15 reapplications). Les noeuds haut-parleur/micro interne
        # ne doivent jamais se suspendre.
        conf = (ROOT / "hardware/overlay/etc/wireplumber/wireplumber.conf.d/"
                "51-cm1406-audio.conf").read_text()
        self.assertEqual(conf.count("session.suspend-timeout-seconds = 0"), 2)

    def test_terrain35_superviseur_chemins_absolus(self):
        # Terrain 35 : le superviseur sur la cle etait encore la version
        # terrain 31 (curl non pris, cache raw) : boucle "termine code
        # 127" sans aucun lancement. Chemins absolus pour les outils
        # externes (PATH astra-init restreint inconnu), log AVANT
        # lancement, et ligne "outils:" au demarrage pour diagnostic.
        sess = (ROOT / "hardware/overlay/usr/local/libexec/cm1406/"
                "audio-session").read_text()
        self.assertIn("/usr/bin/setsid /usr/bin/setpriv", sess)
        self.assertIn("/usr/bin/env HOME=", sess)
        self.assertIn("lancement de audio-profile pour", sess)
        self.assertIn("outils:", sess)

    def test_terrain23_backend_stderr_nm(self):
        # NM 1.52 sur l'appareil : no-syslog=true seul sans effet
        # constate (network.log toujours a 0 octet) -> backend=stderr.
        conf = (ROOT / "hardware/overlay/etc/NetworkManager/conf.d/zz-cm1406.conf").read_text()
        self.assertIn("backend=stderr", conf)


if __name__ == "__main__":
    unittest.main()

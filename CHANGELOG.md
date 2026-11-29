# Journal des modifications — Phomemo M08F AirPrint

## 0.2.49

- **Corrigé : les compteurs restaient bloqués à 0 malgré des impressions AirPrint réussies.** Le collecteur demandait `requested-attributes` (`job-id`, `job-state`, `job-impressions-completed`) en trois attributs IPP séparés portant chacun le nom complet ; libcups les gardait comme trois attributs distincts et pappl n'en honorait que le premier (`ippCreateRequestedArray`), donc Get-Jobs répondait `job-id` sans `job-state` ni `job-impressions-completed`. Correctif vérifié dans les sources libcups (`ipp_read_io`) et pappl (`ipp_get_jobs`) : l'attribut est désormais encodé en une seule valeur multi-attributs conforme au RFC 8010 (première valeur nommée, suivantes à nom vide, syntaxe « additional value »). Les compteurs s'incrémentent enfin à chaque impression.
- Même correction appliquée à Get-Printer-Attributes (`printer-state`, `queued-job-count`, `printer-up-time`), qui ne renvoyait que `printer-state` par chance d'ordre.
- Note : l'historique des travaux pappl vit en mémoire dans le conteneur ; la mise à jour vers 0.2.49 l'efface, les compteurs démarrent donc à 0 à partir de cette version.

## 0.2.48

- **Corrigé : erreur IPP `0x040b` « The "which-jobs" value 'pending' is not supported »** — pappl n'accepte que les valeurs `not-completed`, `completed` et `all` pour l'attribut `which-jobs` de Get-Jobs. Le collecteur utilisait `pending`, ce qui interrompait chaque cycle de collecte juste avant la publication des capteurs. Il demande désormais la file d'attente avec `not-completed` : les 4 capteurs (`sensor.phomemo_m08f_jobs_total`, `sensor.phomemo_m08f_pages_total`, `sensor.phomemo_m08f_queue_pending`, `sensor.phomemo_m08f_watchdog_restarts`) apparaissent enfin dans Home Assistant.
- Tout le code, les commentaires et les messages de journal de l'add-on sont désormais en anglais (les libellés des capteurs dans Home Assistant restent en français).


## 0.2.47

- **Corrigé : le collecteur de métriques IPP recevait « HTTP 400 Bad Request » de pappl sur toutes ses requêtes** (jobs, pages, file d'attente, watchdog). Cause : la longueur de valeur des attributs IPP était encodée sur 4 octets au lieu des 2 octets prévus par la norme RFC 8010 ; pappl/libcups lisait alors une valeur vide suivie d'un octet nul interprété comme un tag de groupe (« IPP read error (Invalid group tag.) »). Correction vérifiée contre le RFC 8010, le parseur libcups et le client pyipp qui fonctionne déjà sur cette installation ; testée de bout en bout avec un serveur mock qui parse réellement les requêtes IPP.
- Les 4 capteurs apparaissent désormais dans Home Assistant : `sensor.phomemo_m08f_jobs_total`, `sensor.phomemo_m08f_pages_total`, `sensor.phomemo_m08f_queue_pending`, `sensor.phomemo_m08f_watchdog_restarts`.
- Code du collecteur commenté pour faciliter la lecture humaine.
- `changelog: true` : ce journal s'affiche désormais dans l'application Home Assistant.

## 0.2.46

- Client IPP du collecteur réécrit sur socket brut : en-têtes HTTP minimaux (POST/Host/Content-Type/Content-Length, sans le « Connection: close » ajouté automatiquement par urllib), gestion des réponses « Transfer-Encoding: chunked », et matrice de diagnostic (4 chemins × 5 variantes version/utilisateur/Connection).

## 0.2.45

- Variantes d'encodage IPP essayées automatiquement (1.1/2.0, avec/sans « requesting-user-name ») pour diagnostiquer les réponses 400 du serveur.

## 0.2.44

- Sortie du collecteur redirigée vers les journaux Supervisor : erreurs détaillées, endpoint trouvé, et heartbeat périodique toutes les 20 itérations.

## 0.2.43

- Découverte automatique du chemin IPP à partir du nom de l'imprimante (champ « rp= » de l'annonce mDNS).

## 0.2.42

- Ajout du collecteur de métriques IPP (`stats-monitor.py`) : compteurs de travaux et de pages persistants dans `/data/stats.json`, publication des capteurs via l'API Supervisor. Correction du RSSI dans `ble-monitor.sh` (affiche « signal inconnu » quand la valeur est absente).

## 0.2.41

- Réparation d'un `config.yaml` corrompu. Watchdog interne anti-gel de pappl : redémarrage forcé après deux sondes sans réponse, avec core dumps activés pour l'analyse.

## 0.2.27

- Durcissement sécurité : retrait des privilèges `NET_ADMIN`/`SYS_ADMIN` et du mapping `share` inutilisé ; note de sécurité Supervisor passée de 3 à 4. `apparmor: true` et watchdog HTTP `http://[HOST]:8000/` (le Supervisor redémarre l'add-on si le serveur d'impression ne répond plus).

## 0.2.26

- Génération d'un certificat TLS auto-signé au démarrage (`/etc/cups/ssl/<hostname>.local.{crt,key}`, validité 10 ans). Corrige l'impression AirPrint depuis iOS : l'iPhone se connecte en `ipps://` et échouait avant avec « Unable to create server credentials », faisant apparaître puis disparaître l'imprimante sans jamais imprimer. Suppression du fichier de service Avahi statique (port erroné, et redondant : pappl s'enregistre lui-même avec les bons sous-types AirPrint).

## 0.2.23 – 0.2.25

- Ordre de démarrage modifié : l'imprimante est créée avant le lancement d'Avahi, pour que l'enregistrement DNS-SD de pappl réussisse à la reprise et que l'imprimante soit annoncée avec les enregistrements TXT AirPrint complets (URF, pdl, version TLS, Mopria).

## 0.2.17 – 0.2.22

- Politique D-Bus injectée par fichier drop-in (`/etc/dbus-1/system.d/zz-phomemo-avahi.conf`) au lieu d'un patch de `system.conf` ; bus local construit à partir de la configuration Debian par défaut (les configurations entièrement générées figeaient dbus-daemon). Avahi démarré sur le bus local du conteneur ; IPv6 désactivée. Création de l'imprimante dans une boucle supervisée avec vraies vérifications de visibilité AirPrint (avahi-browse sur `_ipp._tcp`/`_universal`).

## 0.2.15 et antérieur

- Premier add-on fonctionnel : D-Bus local, Avahi, serveur pappl, pont BLE, création de l'imprimante, diagnostics mDNS.

# agent-awake

Empêche le Mac de dormir tant qu'un agent travaille. Le daemon autorise la veille
si le Mac chauffe ou si sa batterie descend trop bas. Un secours Wi-Fi vers un
Instant Hotspot peut réveiller le partage de connexion de l'iPhone pendant le travail.

La version Ubuntu, qui éteint la machine quand plus rien ne travaille, est dans
[`linux/`](linux/README.md).

## Architecture

Les hooks appellent `agent-awake acquire`, `heartbeat` et `release`. La CLI écrit
les leases dans `/Users/Shared/agent-awake/leases`. `acquire` et `release`
réveillent la boucle du daemon par `/Users/Shared/agent-awake/control.fifo`.
Le heartbeat actualise un lease existant, sans le recréer après un release.

Le daemon vérifie le PID et l'âge de chaque lease. Pour un PID égal à zéro,
seul l'âge compte. Un lease expire après 600 secondes sans heartbeat.
L'activité dépend exclusivement des leases. Il n'y a pas de détecteur CPU.
Chaque intégration d'agent doit fournir les hooks de début, de heartbeat et de fin.

Le LaunchDaemon exécute `/usr/local/bin/agent-awake-daemon` en root pour appliquer
`pmset disablesleep`. La configuration est `/usr/local/etc/agent-awake.conf`.
Le journal des décisions est `/var/log/agent-awake.log`.

La bibliothèque `/usr/local/bin/agent-awake-network` appartient au même daemon.
Le parent conserve l'état réseau et lance un seul worker à la fois pour les
commandes lentes. Le worker ne modifie ni les leases ni `pmset`. Le daemon
continue ses contrôles de sécurité pendant les sondes et la connexion.
Si la bibliothèque manque, la gestion de la veille continue sans secours réseau.

## Sécurités et durée d'activité

| Déclencheur | Effet |
|---|---|
| Pression thermique `Heavy`, `Trapping` ou `Sleeping`, deux échantillons consécutifs | Veille autorisée et blocage de 300 secondes |
| Batterie sous 10 % en décharge | Veille autorisée immédiatement |
| Lease dont le PID est mort | Lease supprimé |
| Lease sans heartbeat depuis 600 secondes | Lease supprimé |
| Démarrage ou arrêt du daemon | `disablesleep` remis à zéro |

Sans lease, la protection contre la veille continue pendant `RELEASE_GRACE`,
soit 180 secondes par défaut. Cette grâce ne prolonge pas le secours réseau.
La fin ou l'expiration de l'activité annule le worker réseau, même pendant la
grâce. Un blocage thermique ou batterie l'annule aussi.
Le TTL des leases reste identique pendant une panne Internet.

## Installer et consulter l'état

Depuis ce répertoire, exécutez les commandes nécessaires.

```bash
sudo ./install.sh
agent-awake status
```

L'installation conserve une configuration existante et écrit les nouveaux
réglages dans `/usr/local/etc/agent-awake.conf.new`. Reportez les réglages utiles
dans `/usr/local/etc/agent-awake.conf`. L'installateur place la bibliothèque à
côté du daemon et conserve un seul LaunchDaemon. Elle compile le client IPC et
le bundle natif avec les outils de Xcode avant toute installation ou relance.
Elle vérifie les fichiers plist et la signature du bundle.

L’option `sudo ./install.sh --with-hotspot` installe aussi
`/Applications/Agent Awake Hotspot.app` et son LaunchAgent permanent pour
l’utilisateur appelant. Le LaunchAgent exécute directement le binaire de l’app.
Il déclare `AssociatedBundleIdentifiers` et relance un processus neuf après
chaque demande. Les écritures dans `Library/LaunchAgents` et les commandes du
job utilisateur passent par `sudo -u`. `launchctl asuser` seul ne suffit pas
à abandonner les identifiants root. L’installateur conserve la configuration
existante et ne demande aucune permission Location.

Avant d'arrêter les jobs, l'installateur valide et prépare le plist utilisateur
avec les identifiants de cet utilisateur. Il conserve les anciens fichiers et
l'app jusqu'au démarrage des deux nouveaux jobs. Si l'installation échoue, il
restaure ces fichiers et relance les jobs qui étaient chargés. Si une commande
de restauration échoue aussi, il conserve les sauvegardes et affiche leur chemin.

Après une modification de la configuration, redémarrez le daemon.

```bash
sudo launchctl kickstart -k system/local.agent-awake
```

Pour désinstaller et rendre la veille au système, exécutez `sudo ./uninstall.sh`.
La configuration et les journaux sont conservés.

## Préparer le secours iPhone

Le secours iPhone est désactivé par défaut.

Le Mac et l'iPhone doivent utiliser le même compte Apple avec l'identification à
deux facteurs. Le Wi-Fi et le Bluetooth doivent être actifs sur les deux appareils.
L'iPhone doit être proche et disposer d'une connexion mobile avec partage de
connexion. Le bouton **Autoriser d'autres utilisateurs** peut rester désactivé
avec Instant Hotspot. Consultez les
[conditions Apple d'Instant Hotspot](https://support.apple.com/en-gb/109321).

Avec l’option d’installation du hotspot, ouvrez **Agent Awake Hotspot** depuis
votre session pour autoriser la localisation. Ce lancement demande uniquement
cette permission, puis quitte. Il ne découvre aucun appareil, ne demande aucune
coordonnée et ne touche pas au réseau. Le service automatique ne demande jamais
de permission. Si elle manque, la tentative échoue.

Une session utilisateur doit être ouverte sur le Mac. Son utilisateur doit posséder
le répertoire des leases. Une session root, `loginwindow`, un propriétaire différent
ou un répertoire symbolique empêchent la tentative.

Dans `/usr/local/etc/agent-awake.conf`, renseignez le nom exact de l'iPhone
affiché sous **Partage de connexion** dans le menu Wi-Fi, puis activez le secours.

```bash
HOTSPOT_ENABLED=1
HOTSPOT_DEVICE_NAME="Nom de votre iPhone"
```

Redémarrez ensuite le daemon avec la commande indiquée plus haut.
Un nom vide ou un helper natif absent désactive le secours sans interrompre
la gestion de la veille.

Pendant une activité valide, une sonde HTTPS réussie suffit à conserver le réseau.
Le daemon utilise les deux réponses suivantes.

| Adresse | Réponse acceptée |
|---|---|
| `https://connectivitycheck.gstatic.com/generate_204` | HTTP 204 et corps vide |
| `https://captive.apple.com/hotspot-detect.html` | HTTP 200 et corps exact `<HTML><HEAD><TITLE>Success</TITLE></HEAD><BODY>Success</BODY></HTML>`, avec au plus un saut de ligne final |

Les redirections et les portails captifs échouent à la vérification. Les sondes
ignorent les proxys et la configuration personnelle de curl. Elles vérifient TLS.
Chaque appel curl limite la connexion à 3 secondes, la durée totale à 5 secondes
et le corps à 1 024 octets. Un délai parent borne aussi les workers bloqués.

Après trois campagnes consécutives en échec, espacées de 15 secondes par défaut,
le daemon lance `/usr/local/bin/agent-awake-hotspot connect`. Le client IPC transmet
la demande à l’app utilisateur. Cette app attend un rappel CoreLocation autorisé,
découvre un seul appareil portant le nom exact, demande son activation à `Sharing.framework`,
puis recherche le SSID retourné et s'y associe avec CoreWLAN. Un doublon d'appareil,
un résultat Wi-Fi ambigu, une erreur de scan ou un réseau ouvert fait échouer la
tentative. Les mots de passe restent en mémoire dans le processus utilisateur.
Ils ne passent ni dans les arguments, ni dans les fichiers, ni dans les journaux.

Le client et le bundle installés appartiennent à root. L’app refuse de s’exécuter
avec les identifiants root avant de créer un objet AppKit ou CoreLocation.
Le client root ne lie ni AppKit, ni CoreLocation, ni CoreWLAN. Il ne lance aucun
sous-processus. L’app accepte uniquement un pair root et le client vérifie
que son pair possède le répertoire privé des leases.

Un verrou protège l’instance. Une demande valide retire le socket d’écoute avant
le premier accès aux frameworks utilisateur. Une deuxième demande reçue pendant
la tentative échoue immédiatement. Le client ne la conserve pas pour la relance.
Une demande reçue pendant le délai de relance launchd peut donc échouer aussi.
Le processus utilisateur traite une seule demande, puis quitte. Ses mots de passe
et ses rappels ne passent jamais dans le processus suivant.

La disparition du processus appelant arrête le client. La disparition du client
ferme son unique socket. Un thread natif indépendant dans l’app quitte sur EOF,
sur données supplémentaires ou à l’échéance, même pendant un appel bloqué.
Une seule échéance `CLOCK_MONOTONIC`, créée par le client, borne toutes les étapes.
Les deux processus conservent le descripteur du répertoire de leases et vérifient
son propriétaire, ses permissions, son inode et la session console. Une demande
déjà acceptée par macOS ne peut pas être retirée. Un changement survenu juste après
le dernier contrôle peut donc encore laisser partir cette demande.

Le [contrat IPC](native/IPC.md) décrit les trames, les limites et la durée de vie
exacte des processus.

Le code de sortie du helper ne prouve pas qu'Internet fonctionne.
Le daemon sonde Internet après son retour, y compris en cas d'échec.
Il journalise séparément la tentative et le rétablissement d'Internet.
Les tentatives sont espacées d'au moins 300 secondes par défaut. Ce délai
survit à une fin puis une reprise d'activité dans le même daemon.
Le redémarrage du daemon réinitialise cet état.

Les réglages disponibles sont `HOTSPOT_PROBE_INTERVAL`, `HOTSPOT_FAILURE_ROUNDS`,
`HOTSPOT_RETRY_INTERVAL` et `HOTSPOT_JOIN_TIMEOUT`. Les durées sont en secondes.
Le délai total de connexion vaut 20 secondes et ne peut pas dépasser cette valeur.
Un réglage réseau invalide désactive le secours sans interrompre la gestion de la veille.

Le helper utilise une API privée de macOS. Une mise à jour peut la rendre
indisponible. Le helper ne demande pas de permission Accessibilité et n'utilise
pas l'interface graphique. Il ne modifie ni les DNS, ni les réseaux préférés,
ni les réglages de connexion automatique. Il ne restaure pas l'ancien Wi-Fi.

### Essai de bascule

Le 1er décembre 2026, un Mac sous macOS 26.6.2 a quitté la portée de son
réseau Wi-Fi pendant qu'un agent travaillait. Après trois échecs de sonde,
le LaunchDaemon a lancé la connexion à l'iPhone configuré. Huit secondes
après le début de la tentative, une sonde HTTPS indépendante a reçu une
réponse HTTP 204 avec un corps vide via le hotspot. Le daemon a confirmé le
retour d'Internet dans son journal 19 secondes après le début de la tentative.

Le LaunchAgent a ensuite redémarré avec un nouveau PID. Le fonctionnement
avec l'écran verrouillé ou le capot fermé, ainsi que la conservation de
l'autorisation de localisation après une nouvelle signature, restent à vérifier.

## Vérifier sans changer de réseau

Le build produit le client et `Agent Awake Hotspot.app` dans le même répertoire.
Il n’installe rien et ne lance pas l’app.

```bash
HOTSPOT_BUILD_DIR=$(mktemp -d)
./build-hotspot.sh "$HOTSPOT_BUILD_DIR/agent-awake-hotspot"
```

Après installation et autorisation Location, une vérification réelle de découverte
utilise le client root. Elle exige un essai autorisé.

```bash
sudo /usr/local/bin/agent-awake-hotspot check "Nom exact de l’iPhone" /Users/Shared/agent-awake/leases 8
```

`check` ne demande aucune activation et n’effectue aucun scan Wi-Fi ni association.
Le résultat `request_finished` confirme uniquement qu’un appareil unique a été
découvert. Les autres résultats fixes sont `target_missing`, `ambiguous_target`,
`session_unavailable`, `unsupported`, `failed`, `timed_out`, `cancelled` et
`invalid_request`. La commande `connect`, avec les mêmes arguments, active et
associe le hotspot. Elle peut interrompre le réseau actuel.

Les tests exécutent la bibliothèque réelle, le daemon réel, le client IPC et l’app
avec un backend et un gestionnaire Location simulés. L’app de test utilise le vrai
code d’attente des rappels Location. Elle ne lie ni AppKit, ni CoreLocation, ni
Sharing, ni CoreWLAN. Les commandes réseau et d’alimentation sont simulées.
Une option de compilation réservée aux tests autorise un client du même utilisateur.
La variante stricte vérifie le refus d’un client non root. Le build de production
ne contient pas cette option. Les tests d'installation exécutent les vrais scripts
dans un répertoire temporaire. Ils remplacent les chemins système, la compilation,
les commandes d'identité et launchctl. Ils vérifient les fichiers et les jobs
simulés après une réussite ou un échec. Aucun test n'exécute le vrai backend,
une demande de permission ou un enregistrement launchd permanent.

```bash
/bin/bash tests/network.sh
python3 tests/native.py
python3 tests/install.py
for script in agent-awake agent-awake-network agent-awake-daemon build-hotspot.sh install.sh uninstall.sh manage-hotspot-agent.sh tests/network.sh tests/fakes/*; do
	/bin/bash -n "$script" || exit 1
done
shellcheck -x -P . agent-awake-network agent-awake-daemon build-hotspot.sh install.sh uninstall.sh manage-hotspot-agent.sh tests/network.sh tests/fakes/*
```

## Limites de la veille

Fermer le capot déclenche une veille que les assertions de `caffeinate` ne
bloquent pas. `pmset disablesleep` demande root. macOS peut toutefois imposer
la veille sur batterie critique. La sécurité thermique ne permet pas de laisser
sans risque le Mac fermé dans un sac.

Une tâche de fond qui survit au hook de fin n'a plus de lease. La grâce de veille
peut la couvrir pendant 180 secondes. Le secours réseau s'arrête dès la fin du lease.

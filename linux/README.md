# agent-awake pour Ubuntu

Éteint la tour Ubuntu après deux heures sans travail. La version Mac empêche la
veille. Celle-ci décide quand arrêter la machine.

## Ce qui garde la tour allumée

`agent-awake.service` vérifie toutes les 15 secondes :

- les sessions de connexion où un programme travaille, et la saisie récente ;
- les agents T3 Code en cours, et les leases des hooks ;
- les conteneurs Docker actifs, hors Supabase CLI ;
- les calculs GPU et la charge processeur soutenue ;
- les programmes dans tmux ou screen, sauf les serveurs de dev au repos dans une session tmux détachée.

Si l'état de Docker ou de la base T3 est illisible, la tour reste allumée.

Un programme qui survit à la fermeture de sa session SSH compte comme du travail,
sauf si plus personne ne lit sa sortie. Il reste protégé avec `nohup` ou tmux, si
sa sortie va dans un fichier, ou s'il a un fichier ouvert en écriture. Un long
travail lancé par un simple `ssh tour 'commande'` n'est donc pas protégé si la
connexion tombe. À l'inverse, une suite de commandes reliées par `|` peut encore
garder la tour allumée après une coupure.

## Installer

```bash
sudo linux/install.sh
```

Le script remplace la configuration de `/etc/tour` par celle de ce dossier, puis
redémarre le service. Adaptez d'abord les chemins et l'utilisateur dans
`agent-awake.env`, ainsi que dans la règle sudo de `install.sh`.

| Fichier | Rôle |
|---|---|
| `agent-awake.env` | Délais, seuils et chemins |
| `agent-awake-support` | Services de fond à ignorer : exécutable et arguments, séparés par une tabulation |
| `agent-awake-docker-thresholds.json` | Seuils par nom de conteneur |
| `fstrim.*.d` | Entretien du SSD, lancé aussi avant l'extinction s'il date de plus d'une semaine |

## Vérifier

Le diagnostic montre ce qui garde la tour allumée. Il n'éteint rien.

```bash
sudo /usr/local/lib/tour/agent-awake-daemon --diagnose
python3 linux/test-t3.py
python3 linux/test-abandoned.py
python3 linux/test-docker.py
```

# Architecture — Cocker

> Cette page est lue par les agents autant que par toi. Décris les
> décisions structurantes et leurs raisons, pas ce que le code dit déjà.

## Le principe

Cocker ne parle jamais à l'API Docker ni à lima directement : il appelle les
CLI (`brew`, `colima`, `docker`) et lit leur sortie JSON. C'est plus lent
qu'une socket, mais ça suit gratuitement les évolutions de colima et de docker,
et ça garde le code lisible. Une app qui gère un environnement de dev n'a pas
besoin de millisecondes.

## Pourquoi SwiftPM et pas un projet Xcode

Tout est en texte : `Package.swift`, les sources, `Resources/Info.plist`,
`Scripts/bundle.sh`. Aucun `.pbxproj` à relire dans un diff. SwiftPM ne sait
produire qu'un binaire, donc `Scripts/bundle.sh` assemble le `.app` à la main —
c'est une vingtaine de lignes et ça reste compréhensible.

La signature ad hoc du script n'est pas cosmétique : sans elle, `SMAppService`
refuse d'inscrire l'app au démarrage, et macOS redemande l'autorisation à
chaque recompilation.

## Le PATH

Une app lancée par le Finder n'hérite pas du `PATH` du shell. Homebrew, colima
et docker sont donc invisibles par défaut. `Shell.environment()` reconstruit un
`PATH` explicite (`/opt/homebrew/bin` en tête) ; toute exécution passe par là.
C'est aussi pour ça que `Shell.which(_:)` fouille une liste de dossiers plutôt
que d'appeler `which`.

## La socket Docker

Après `colima start --activate`, le contexte docker actif pointe vers la VM.
Mais rien ne garantit qu'une app GUI lise le même contexte que ton shell : on
force donc `DOCKER_HOST` sur `~/.colima/default/docker.sock` quand ce fichier
existe. Un seul endroit à corriger si le chemin change : `Docker.environment()`.

## Le regroupement par projet

Compose étiquette ses conteneurs avec `com.docker.compose.project` et
`com.docker.compose.service`. C'est la seule source de vérité utilisée pour
grouper ; les conteneurs lancés à la main tombent dans un groupe « Sans
projet », toujours affiché en dernier.

## Les plugins docker

Homebrew installe `docker-compose` et `docker-buildx` dans
`/opt/homebrew/lib/docker/cli-plugins`, un dossier que le CLI docker ne fouille
pas. Résultat classique : `docker compose` répond « unknown command » alors que
le binaire est là. Cocker détecte l'écart (`Tool.needsLinking`) et le répare
par un lien symbolique dans `~/.docker/cli-plugins` — un lien et pas une copie,
pour que `brew upgrade` suffise ensuite.

## La VM fait foi

`Preferences.desiredResources` et `Preferences.desiredOptions` sont ce que
l'utilisateur règle ; `VMStatus` est ce que colima applique vraiment. Les
ressources viennent de `colima list --json`, les réglages que `list` ne donne
pas (Rosetta, agent SSH, transfert de ports, type de VM, partage de fichiers)
de `~/.colima/<profil>/colima.yaml`, lu par un analyseur de clés de premier
niveau (`ColimaConfig`) plutôt que par une dépendance YAML.

Trois règles en découlent :

**Un démarrage ne passe aucune ressource.** `colima start` sur une VM
existante reprend sa configuration. Lui repasser les préférences de Cocker
écrasait des réglages faits ailleurs (en ligne de commande, par exemple) et
échouait carrément quand le disque demandé était plus petit que l'actuel.
Seule la création (`createArguments`) et « Appliquer » (`applyArguments`)
passent des ressources et des réglages.

**Au premier sondage d'une VM existante, Cocker adopte ses réglages.** Les
préférences s'alignent sur la VM ; il n'y a alors aucun écart, donc pas de
bouton « Appliquer » fantôme. L'adoption est refaite après une création et
après chaque application.

**Appliquer passe tous les réglages explicitement, faux compris.** Un drapeau
absent laisse colima garder l'ancienne valeur : décocher une case ne ferait
rien. Rosetta n'est jamais demandé à une VM qemu, et le type de VM ne se change
pas après création.

L'écart entre voulu et appliqué est la seule raison d'être du bouton
« Appliquer », qui impose un cycle stop/start — et donc l'arrêt des conteneurs.
C'est pour ça que l'interface le dit avant le clic plutôt qu'après.

Le disque ne peut qu'augmenter : colima refuse de réduire un disque existant.
Le curseur commence donc à la taille actuelle, et `Colima.apply` refuse une
réduction avant d'arrêter la VM.

## Les arrêts inattendus et le réveil

Une transition « en marche → arrêtée » que Cocker n'a pas demandée est
signalée : bandeau dans le panneau, ligne de journal, et notification système
si l'utilisateur ne l'a pas coupée. `UNUserNotificationCenter` plante hors d'un
bundle `.app` ; `Notifier` ne fait rien dans ce cas (`swift run`).

Au réveil de la machine, l'état d'avant la veille est périmé. Cocker attend
5 s que le réseau et l'hyperviseur reviennent, puis force un sondage de la VM.

## Le bilan après Docker Desktop

Docker Desktop laisse des traces qui cassent docker sous colima sans message
clair : `credsStore: desktop` dans `~/.docker/config.json` (chaque `pull`
échoue), un contexte docker qui pointe vers sa socket, des liens dans
`/usr/local/bin` vers une app désinstallée ou qui masquent le docker de
Homebrew, et `/var/run/docker.sock` qui vise sa socket.

`Checkup` les repère. Ce qui se répare sans droits administrateur (assistant
d'identifiants, contexte) a un bouton ; le fichier de configuration est
sauvegardé avant d'être réécrit. Ce qui demande `sudo` ne se répare pas depuis
l'app : la commande exacte est affichée, avec un bouton pour la copier. Même
règle que pour Homebrew — une app sans terminal ne réclame pas le mot de passe
administrateur.

## Le rythme de sondage

Chaque sondage lance un processus. Coûts mesurés sur une machine Apple Silicon :

| Commande | Coût |
|---|---|
| `colima list --json` | 0,10 s |
| `colima status --json` | 0,37 s |
| `docker ps` | 0,01 s |
| `docker system df` | 0,01 s |
| sondage des outils (5 processus) | 0,40 s |

D'où trois décisions :

**On lit l'état de la VM avec `list`, pas `status`.** Trois fois et demie moins
cher, et `status` échoue quand la VM dort — on payait alors les deux. `list`
porte déjà tout ce que l'interface affiche.

**Les conteneurs sont sondés bien plus souvent que la VM.** À 0,01 s, `docker
ps` peut tourner toutes les 3 secondes sans qu'on le sente ; l'état de la VM ne
change qu'à la demande, donc toutes les 10 s. Panneau fermé, la boucle ralentit
à 15 s, et à 60 s quand la VM est arrêtée — plus rien ne peut alors changer sans
une action délibérée.

**Les outils ne sont pas sondés périodiquement du tout.** Ils ne s'installent
pas seuls : au lancement, après chaque opération, et à l'ouverture de
l'assistant. Le faire à la minute coûtait 0,40 s de processus pour constater
qu'il ne s'était rien passé.

Au repos, panneau fermé, l'app consomme 84 Mo de RSS stables et ne fait
tourner que 0,44 s de processus enfants par minute.

## Ce que Cocker ne fait pas

- Il n'installe pas Homebrew : le script officiel réclame le mot de passe
  administrateur dans un terminal, ce qu'une app sans terminal ne peut pas
  offrir honnêtement. L'assistant donne la commande à copier.
- Il ne gère qu'un profil colima (`default`). Plusieurs profils
  compliqueraient l'interface pour un besoin rare.
- Il ne suit pas les logs en flux (`docker logs -f`) : il relit les 300
  dernières lignes toutes les 3 s tant que la fenêtre est ouverte, ce qui évite
  de garder un processus vivant par fenêtre.

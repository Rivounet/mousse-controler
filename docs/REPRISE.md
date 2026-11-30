# Reprise — Mousse-controler

**État documentaire au 30 novembre 2026.**

## Source de vérité

- Le SHA exact de `main` au moment de la porte de qualification est la seule
  source admissible pour construire la release.
- Une release active antérieure, même saine, n'est pas une preuve pour le
  `main` courant.
- Les qualifications historiques réalisées avec `MonOrdinateur` ne qualifient
  pas `DESKTOP-NPIHO8K`.
- Les deux noms sont des identités distinctes. Résoudre l'alias, le rôle, le
  canal et le nom Windows avec `Resolve-QualificationHost.ps1`; ne jamais
  réutiliser automatiquement un canal `MonOrdinateur` pour la cible HOGP.
- La production `mini-pc-backend` est préservée. Le chantier like-prod utilise
  une instance HOGP, une configuration et des tâches de qualification distinctes.

## Architecture à reprendre

- `MouseApplicationService` sépare les protocoles du métier ;
- `OperationCoordinator` possède l'unique voie de commande locale ;
- `PositionAgent --config` publie uniquement télémétrie et captures, sans code
  Bluetooth ; le pilote HID Windows possède seul la connexion HOGP cible ;
- l'absence d'abonné ne redémarre jamais le provider ; `hogp_health` ne recrée
  le moteur qu'après une panne réelle de son canal ;
- le plan de contrôle optionnel `/v1/hogp-control` est servi sur le même HTTPS
  mais utilise une clé, une séquence et un runtime cible distincts. Ses actions
  de probe HID/PnP sont désactivées par défaut et exigent les identités
  enrôlées ; le probe GATT s'exécute en tâche limitée, reste ponctuel et libère
  toutes les références avant la preuve native. Les reprises PnP nécessitent un
  helper privilégié distinct, non installé pour cette qualification ;
- « agent cible » désigne `HogpControlAgent.exe`, le runtime déployé sur la
  cible, et non Codex ; binaire/configuration sont protégés sous
  `Program Files`/`ProgramData`, l'état mutable sous `LOCALAPPDATA`, et tous sont
  liés au même SID et vérifiés par empreinte/ACL ;
- l'enrôlement Bluetooth est une opération atomique : annonce unique au nom
  exact, connectable et HID, résolution immédiate de cette adresse rotative,
  pairage standard chiffré, puis émission de l'identité AEP durable ;
- le moteur HOGP exige exactement un abonné actif autorisé et lui envoie la
  notification de manière ciblée ;
- la release contrôleur est construite depuis les objets d'un SHA propre,
  vérifiée avant lancement et exécutée avec `python -B` ;
- un arrêt protocolaire non acquitté mais suivi d'une terminaison confirmée est
  publié comme `last_stop_outcome=forced`; seul un processus non terminé impose
  `recovery_required` ;
- les actions matérielles exigent une paire de baux de qualification fraîche,
  croisée et liée au même `run_id` et au même SHA.
- la cible conserve son bail sous le profil interactif (`LOCALAPPDATA`), jamais
  dans le répertoire administrateur de l'agent. Son acquisition et ses
  renouvellements ne demandent donc pas d'UAC ; le fichier de verrou est
  éphémère et supprimé après chaque opération.
- après un unique amorçage administratif, la tâche de maintenance protégée
  n'accepte que le binaire de contrôle lié à une requête RSA signée, séquencée,
  expirante et liée au hash de configuration courant. Elle ne modifie ni la
  configuration, ni les tâches, ni PnP/HID et permet les mises à jour suivantes
  sans UAC.

## Porte de qualification like-prod

1. Obtenir un arbre propre et exécuter
   `python -B scripts/qualification/qualify.py --profile full-local`.
2. Construire les artefacts et la release immuable depuis ce SHA, puis vérifier
   les manifestes et empreintes avant transfert.
3. Acquérir un bail `backend` sur `mini-pc-backend` et un bail `target` sur
   `DESKTOP-NPIHO8K` avec `Manage-QualificationLease.ps1`. Les deux statuts
   doivent désigner l'autre machine, le même `run_id` et le même SHA. Acquérir
   le bail cible en session non élevée sous
   `%LOCALAPPDATA%\MousseControler\Qualification`, avant tout provisioning
   administratif.
4. Utiliser uniquement les tâches `MC-HID-EXEC-001` et l'instance HOGP de
   qualification. Ne pas démarrer ni repointer la tâche de production.
5. Exécuter le pairage atomique depuis la cible pendant la fenêtre interactive,
   conserver uniquement l'identité AEP produite après preuve du chiffrement et
   l'imposer au diagnostic ponctuel `Connect`. Fermer ensuite cet outil et
   prouver la reconnexion par le pilote HID Windows sans client GATT applicatif.
   Enrôler séparément l'empreinte de la cible observée par le moteur HOGP côté
   backend.
6. Exiger `authorized_subscriber=True`, `subscriber_count=1`, l'empreinte
   attendue, une session `Active`, `buttons=0`, une position fraîche et aucune
   action active.
7. Ouvrir la surface sûre visible et exécuter le scénario borné avec
   `qualify_mouse_actions_runtime.py`, qui refuse d'agir sans la paire de baux.
8. Arrêter le témoin, l'agent, le contrôleur et l'advertising de qualification ;
   prouver l'absence de processus/tâche résiduel, puis libérer les deux baux.
9. Archiver les preuves expurgées au SHA exact. Fusion, synchronisation de
   `main` et éventuel déploiement de production restent des portes distinctes.

Si le plan de contrôle est activé pour la qualification, construire
`HogpControlAgent.exe`, l'inscrire sous le nom de tâche qualificatif dédié avec
`RunLevel=Limited`, vérifier que son premier échange ne commande rien, puis
n'autoriser qu'une action à la fois. Cette installation et l'amorçage de
`Manage-HogpMaintenanceAgent.ps1` doivent être réalisés dans le même et dernier
wrapper élevé : ensuite, démarrage au logon, mise à jour signée du binaire,
récupération et état expurgé `hogp_control_status` ne nécessitent plus de
validation UAC. Une
installation refusée, un runtime qui n'est pas `Limited` ou une politique PnP
activée sans helper distinct est un blocage explicite, jamais une raison de
désactiver l'UAC ou de relâcher les contrôles.
Le probe GATT partage un budget total de 120 secondes entre ouverture du device
et découverte HID non cachée ; son acquittement d'échec expose uniquement une
catégorie fermée, jamais le texte d'exception.

## Reprise après incident

Ne jamais rejouer une action non idempotente à issue ambiguë. Un bail expiré ne
se renouvelle pas : arrêter les composants de qualification, constater leur
état, puis acquérir un nouveau run. Si `termination_failed=True` ou
`recovery_required=True`, ne pas relancer avant disparition vérifiée du processus
HOGP. Les jetons de bail, secrets DPAPI, identités WinRT brutes et captures non
expurgées ne sont pas des artefacts Git.

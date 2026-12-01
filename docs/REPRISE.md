# Reprise — Mousse-controler

**État documentaire au 1 décembre 2026.**

## Source de vérité

- Le SHA exact de `main` au moment de la porte de qualification est la seule
  source admissible pour construire la release.
- Une release active antérieure, même saine, n'est pas une preuve pour le
  `main` courant.
- Les qualifications historiques réalisées avec `MonOrdinateur` ne qualifient
  pas `DESKTOP-NPIHO8K`.
- La production `mini-pc-backend` est préservée. Le chantier courant utilise
  `lan_input`, une configuration et des tâches de qualification distinctes ;
  aucune instance HOGP n'est nécessaire.

## Chantier courant D-078

- Branche : `dev/lan-remote-input-qualification-001`, issue du `origin/main`
  courant au démarrage du chantier.
- Backend : `RemoteInputBroker` et `RemoteInputTransport` remettent au plus une
  commande signée dans la réponse HTTPS de position.
- Cible : `RemoteInputProcessor` journalise avant effet, déduplique et délègue à
  `WindowsMouseAdapter`; le watchdog libère localement les boutons.
- Valeurs par défaut inchangées : `transport_kind=hogp` et
  `EnableRemoteInput=false`.
- Aucune qualification matérielle, persistance après redémarrage, activation,
  publication ou fusion n'est encore prouvée.

## Architecture à reprendre

- `MouseApplicationService` sépare les protocoles du métier ;
- `OperationCoordinator` possède l'unique voie de commande locale ;
- `PositionAgent --config` publie télémétrie et captures ; dans l'instance D-078
  seulement, il reçoit aussi une commande signée dans la réponse et renvoie son
  résultat dans le POST suivant ;
- l'identité d'instance et de session cible est couverte par la commande et tout
  changement invalide une commande pendante comme `UNKNOWN` ;
- le journal cible écrit `EXECUTING` avant l'adaptateur Windows, empêche le
  rejeu après crash et force une libération locale des boutons à la reprise ;
- le journal est initialisé une seule fois, verrouillé par processus et toute
  disparition/corruption produit un reçu de récupération puis un NO-GO ;
- la session du processus doit être `WTSActive` et son bureau d'entrée
  accessible juste avant chaque injection ; console physique et RDP actif sont
  admis, session déconnectée refusée ; l'arrêt n'empêche jamais la garde
  distincte de relâchement ;
- la release contrôleur est construite depuis les objets d'un SHA propre,
  vérifiée avant lancement et exécutée avec `python -B` ;
- l'arrêt préempte l'attente, conserve le serveur de position jusqu'à la
  tentative de `release` et s'appuie aussi sur le watchdog cible ;
- les actions matérielles exigent une paire de baux de qualification fraîche,
  croisée et liée au même `run_id` et au même SHA.

## Porte de qualification LAN input

État autoritatif au 1 décembre 2026 : le transport réel sortant est prouvé sur
`DESKTOP-NPIHO8K`, mais le provisioning persistant ne l'est pas. Deux tentatives
ont rollbacké proprement à `seal-staged-acls`; aucune tâche, aucun processus et
aucun répertoire stable ne restent sur la cible. Le correctif local qui valide
l'héritage ACL au lieu de resceller le ledger n'a volontairement pas été rejoué
à distance. Un audit lecture seule ultérieur a confirmé session console active,
DPAPI cible réutilisable, binaire historique .NET Framework 4.8 et état propre,
avec verdict `PREPROVISION_READ_ONLY_GO`. Ne reprendre l'étape 4 qu'après une
nouvelle autorisation explicite et avec l'artefact local corrigé, jamais avec le
candidat historique observé.

1. Obtenir un arbre propre et exécuter
   `python -B scripts/qualification/qualify.py --profile full-local`.
2. Construire les artefacts et la release immuable depuis ce SHA, puis vérifier
   les manifestes et empreintes avant transfert.
3. Préparer une configuration backend `transport_kind=lan_input` et une
   configuration cible `EnableRemoteInput=true`, toutes deux distinctes des
   chemins et tâches de production. Vérifier les identités et empreintes.
4. Déléguer l'audit et la préparation cible par Codex Collaboration, jamais par
   SSH direct. Confirmer session interactive, tâche limitée, journal persistant,
   endpoint sortant et absence de port entrant.
5. Démarrer sans commande réelle ; exiger une position fraîche, une instance et
   une session explicites, `buttons=0`, aucune action active et une lane vide.
6. Ouvrir la surface sûre visible, annoncer la prise de souris et attendre le
   consentement immédiat. Exécuter ensuite le scénario borné.
7. Prouver l'arrêt concurrent, la coupure du backend, la récupération sans
   rejeu, puis le redémarrage autorisé et la mise à jour transactionnelle sans
   nouveau provisioning. Une transaction interrompue se reprend par
   `Manage-LanInputQualificationAgent.ps1 -Action RecoverUpdate`, jamais par
   l'updater générique.
8. Arrêter témoin, agent et contrôleur de qualification ; prouver la libération
   des boutons et l'absence de processus/tâche résiduel.
9. Archiver les preuves expurgées au SHA exact. Fusion, synchronisation de
   `main` et éventuel déploiement de production restent des portes distinctes.

## Reprise après incident

Ne jamais rejouer une action non idempotente à issue ambiguë. Une commande sans
acquitté devient `UNKNOWN`; attendre la libération locale et constater la
position avant toute nouvelle action. Un journal absent, invalide ou non
persistant est un NO-GO : ne pas le recréer silencieusement. Secrets DPAPI,
identités brutes, chemins privés et captures non expurgées ne sont pas des
artefacts Git.

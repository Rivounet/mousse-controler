# MC-HOGP-FIRST-PRINCIPLES-001

## Etat

`IN_PROGRESS` — branche `dev/hogp-first-principles-qualification-001`, issue du
`main` GitHub `6b6de0caf2c354b9855922439c6449b272246161`.

Cette qualification est distincte de la production. La tache HOGP de production
a ete observee desactivee, aucun processus correspondant n'etait actif et le
port de commande local etait ferme avant la creation de tout objet GATT.

## Architecture retenue

`MINI-PC-BACKEND` est l'unique BLE Peripheral, serveur GATT et peripherique
HOGP. `DESKTOP-NPIHO8K` est l'unique BLE Central et hote HID natif Windows.
Le runtime cible de telemetrie ne possede plus de client GATT HOGP, de
`GattSession` maintenue ni de mode `--hogp-reconnect`.

## Gate locale pre-appairage

Le probe WinRT ephemere, sans publicite, a confirme :

- support du role Peripheral ;
- creation du service HID `0x1812` ;
- creation de HID Information, Report Map, HID Control Point et Input Report ;
- creation du descripteur Report Reference ;
- creation du service Battery `0x180F` ;
- refus attendu de la creation applicative du Device Information Service
  `0x180A` avec `DisabledByPolicy`.

Le dernier point reste une gate inter-machine : Windows reserve le DIS, mais la
qualification doit encore prouver que le Report Host le voit effectivement,
avec la caracteristique PnP ID, avant de conclure a la forme HOGP complete.

Preuve expurgee :
[`evidence/local-prepair-summary.json`](evidence/local-prepair-summary.json).

## Correctif architectural initial

Le moniteur GATT persistant du `PositionAgent` a ete retire. Une session GATT
applicative active ne prouve ni le chargement du pilote HID Windows ni la
reception de rapports. Apres appairage, les preuves autoritatives seront le
noeud `BTHLEDEVICE` HID present et sain, son pilote Microsoft, l'abonnement du
Report Host et un effet borne mesure independamment.

## Gate de publicite reelle

Le package MSIX de qualification `1.0.0.2`, signe par le meme certificat de
confiance que le rollback `1.0.0.1`, a ete installe sans remplacer l'identite
de production `1.0.0.3`. Le provider a ete lance au premier plan, a publie une
annonce `Started` sans abonne, puis l'observateur independant de la cible a
confirme en une seule fenetre le nom exact `MINI-PC-BACKEND`, le type
`ConnectableUndirected` et le service HID `0x1812` sur la meme identite radio.

L'arret WinRT n'a pas atteint l'etat `Stopped` dans la borne de trois secondes ;
le processus de qualification a donc ete termine de maniere fail-closed. Aucun
rapport HID n'avait ete emis et aucun abonne n'etait present. Cette anomalie de
nettoyage est conservee comme finding de persistance et devra etre requalifiee
au redemarrage du provider. Une recreation immediate, publicite arretee, a
ensuite recree HID et Battery puis s'est arretee proprement ; la ressource radio
n'est donc pas restee bloquee. La persistance apres bond reste a prouver.

Preuve expurgee :
[`evidence/backend-advertisement-summary.json`](evidence/backend-advertisement-summary.json).

## Contrainte de plateforme a trancher apres appairage

HOGP exige un Device Information Service et une caracteristique PnP ID. Or
Windows reserve le Device Information Service aux composants systeme et renvoie
`DisabledByPolicy` lorsqu'une application tente de le publier. La gate
post-appairage doit donc determiner si Windows l'expose automatiquement au Report
Host ; sinon, cette architecture GATT applicative sera un `NO-GO` HOGP conforme,
independamment de la presence du service HID.

Sources primaires : [HOGP 1.0](https://www.bluetooth.com/wp-content/uploads/Files/Specification/HTML/HOGP_v1.0/out/en/index-en.html),
[serveur GATT Windows et services reserves](https://learn.microsoft.com/windows/uwp/devices-sensors/gatt-server).

## Verification logicielle courante

- qualificateur logiciel officiel au commit `6dcc35c` : `362/362 PASS`, zero
  echec, zero erreur, depot propre au depart ;
- batterie restreinte HOGP : compilations C# `/warnaserror+`, executable de
  tests, PowerShell 7 et Windows PowerShell 5.1, puis `25/25` contrats Python ;
- compilation `PositionAgent.exe` : `PASS` ;
- MSIX de qualification `1.0.0.2` : construit, signe, verifie et installe ;
- publicite et observation cible : `PASS`, un candidat unique, zero abonne ;
- aucune connexion GATT applicative, notification, action HID ou ceremonie
  d'appairage executee.

## Gates restantes

1. Unique ceremonie Windows d'appairage validee par l'utilisateur.
2. Preuve bond, services complets, pilote HID natif et abonne unique.
3. Rapport neutre puis mouvement minimal sur la surface sure.
4. Persistance apres recreation du provider, redemarrage cible et mise a jour
   du code, sans nouveau consentement.

La tache historique ControlAgent de la cible est arretee dans la session
courante mais reste activee avec un declencheur a l'ouverture de session, sa
desactivation non elevee ayant ete refusee par Windows (`0x80070005`). Aucun
logoff ou redemarrage cible n'est autorise tant que cette concurrence durable
n'est pas resolue.

L'audit ACL explique ce refus : la tache appartient a `Administrators` et le
compte interactif ne possede que le masque de lecture `0x00120089`, sans droit
d'ecriture ni `WRITE_DAC`. L'arret de sa propre instance reste permis, mais la
modification de `Enabled` exige une intervention administrative Windows
normale. Aucun bridge privilegie ni contournement UAC ne sera utilise. La
correction durable demandera une intervention elevee unique pour desactiver
cette seule tache ou son seul declencheur `AtLogOn`, puis conserver sa definition
pour le rollback.

Le binaire cible refuse maintenant fail-closed toute tentative de pairage tant
que cette tache est activee avec au moins un declencheur active, meme si son
processus est arrete. La
gate post-appairage exige egalement HID, Battery, Device Information et la lecture
ponctuelle d'un PnP ID valide ; l'identifiant d'instance PnP Windows n'est plus
presente comme une preuve du PnP ID GATT.

Le mode cible sans radio `--inspect-pairing-task` a ensuite ete compile et execute
sur `DESKTOP-NPIHO8K`. Il a observe `exists=true`, `task_enabled=true` et un
declencheur active, puis calcule `BLOCKED` avant toute initialisation Bluetooth.
Le correctif distant reconcilie applique egalement la garde avant le diagnostic
GATT et ne conserve ni valeur ni empreinte du PnP ID.

Preuve expurgee :
[`evidence/target-task-acl-summary.json`](evidence/target-task-acl-summary.json).
Preuve d'execution de la gate :
[`evidence/target-pairing-task-gate-summary.json`](evidence/target-pairing-task-gate-summary.json).

Une unique elevation standard `RunAs` a ensuite ete demandee pour desactiver
cette tache exacte. L'invite UAC s'est fermee apres `122,86 s` sans retourner de
processus eleve. L'inventaire COM apres tentative prouve que la tache et son
declencheur sont restes actives ; aucun changement, appairage, scan, GATT, HID
ou redemarrage n'a eu lieu. Aucune seconde tentative automatique n'a ete faite.

Preuve expurgee :
[`evidence/target-task-disable-attempt-summary.json`](evidence/target-task-disable-attempt-summary.json).

## Retour d'experience de collaboration distante

Le delegateur contractuel appele avec l'alias `MonOrdinateur` a resolu l'hote
`MONORDINATEUR`, et non la cible requise `DESKTOP-NPIHO8K`. Il s'est arrete
avant toute inspection ou modification. Son resultat `blocked` n'a pas ete
utilise comme preuve de qualification. Le suivi a repris dans le chat Codex
deja lie explicitement au bon `hostId`, sans SSH ni SCP.

Ce routage doit etre corrige avant de reutiliser la delegation generique : un
alias humain ne suffit pas a prouver l'hote. Chaque mandat distant doit sceller
le nom machine attendu, verifier cette precondition avant toute action, puis
retourner l'hote effectivement observe. Les invites UAC doivent en outre etre
coordonnees dans une fenetre utilisateur explicite ; leur simple lancement a
distance ne constitue pas une autorisation obtenue.

Preuve de routage :
[`evidence/collaboration-routing-summary.json`](evidence/collaboration-routing-summary.json).

La fusion et toute activation de production restent hors perimetre.

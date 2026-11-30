# Développement, activation et retour arrière locaux

## Principe

Le développement et l'exécution ont lieu sur la même machine,
`mini-pc-backend`. Il n'existe plus de transfert obligatoire depuis un poste de
développement distinct. La séparation importante est désormais **logique** :
clone Git, artefacts, releases actives, état et journaux.

| Zone | Usage | Règle |
|---|---|---|
| `source/` | clone Git, branches, tests | jamais écrasé par une release |
| `staging/` | vérification d'un artefact | incomplet ou invalide = non activé |
| `releases/` | versions immuables par SHA/hash | aucune modification en place |
| `state/` | actif, précédent, verrous, santé | écritures atomiques et bornées |
| `logs/` | traces d'exécution | secrets et identifiants expurgés |

## Cycle local cible

1. Travailler sur une branche issue de `origin/main`, sans modifier `main`.
2. Exécuter `python -m unittest discover` et les diagnostics applicables.
3. Construire un artefact depuis un SHA complet et un arbre Git propre.
4. Vérifier manifeste, empreintes, chemins et absence de secrets.
5. Préparer une release isolée ; conserver l'active et la précédente.
6. Activer au premier plan ou sous contrôle explicite, puis vérifier la santé.
7. En cas d'échec, arrêter le candidat et rétablir la précédente.
8. Publier code et preuves expurgées dans une PR Draft, sans fusion implicite.

## Release contrôleur immuable

Une tâche planifiée ne doit jamais pointer vers `source/` ni vers un worktree.
Après qualification et commit du SHA exact, préparer la release :

```powershell
python -B scripts/runtime/controller_release.py prepare `
  --repository . --ref <SHA_40> `
  --releases-root C:\Projets\Mousse-controler\releases
```

Le préparateur refuse un dépôt sale, extrait uniquement
`src/mousse_controler` et `scripts/runtime` depuis les objets Git, puis écrit
une release `<SHA>-<HASH>` avec `.mousse-release.json`. Une release existante
n'est réutilisée que si chaque taille, empreinte et fichier concorde ; tout
fichier supplémentaire ou modifié est refusé.

Le gestionnaire exige ensuite `-ReleasePath` pour `Start`. Il vérifie la
release avant d'inscrire la tâche, et `Start-MousseController.ps1` la vérifie à
nouveau à chaque démarrage. `-AllowMutableSource` existe seulement pour un
lancement manuel de développement et ne doit pas apparaître dans une tâche.
La première migration d'une tâche historique pointant vers `worktrees/` exige
en plus `-AllowLegacyTaskMigration`; cette dérogation ne s'applique ni aux
activations suivantes ni à un chemin extérieur à la racine des worktrees.

Les scripts consolidés dans `scripts/remote/` implémentent déjà le modèle local
d'artefact/release et ses tests. Leur transport SSH/SFTP n'est pas nécessaire au
cycle courant ; voir le document d'accès distant pour son statut secondaire.

## Bluetooth

Le diagnostic en lecture seule peut être lancé librement :

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\bluetooth\diagnose.ps1
```

La création d'un service GATT visible, la publicité, l'appairage et l'émission
HID ne font jamais partie d'un déploiement ordinaire. Chaque session suit le
protocole autorisé, au premier plan, avec `StopAdvertising()` et un arrêt local
immédiat. Aucun démarrage automatique avant qualification du MVP.

## Contrôles de sécurité

- révision exacte et arbre propre ;
- idempotence, verrou anti-concurrence et chemins contenus ;
- contrôle de santé borné et rollback explicite ;
- API sur loopback, aucun pare-feu ou port modifié implicitement ;
- aucune installation ou reconfiguration Bluetooth implicite ;
- aucune commande souris sans utilisateur présent et surface de test sûre.

## Preuves attendues

Pour une activation : branche, SHA demandé, SHA actif, commande, résultat des
tests, santé, rollback éventuel et fichiers de logs expurgés. Pour HOGP : ajouter
reconnaissance côté cible, type de pilote chargé, événements minimaux observés et
preuve d'arrêt.

## Composants MC-HID-EXEC-001

```powershell
# Compilation de l'agent cible
powershell.exe -NoProfile -File .\scripts\build\Build-PositionAgent.ps1

# Construction du MSIX HOGP (ne l'installe pas)
powershell.exe -NoProfile -File .\scripts\build\Build-HogpPackage.ps1 `
  -CertificateThumbprint <EMPREINTE_VERIFIEE>

# Tests
python -m unittest discover -v
```

Le paquet HOGP doit être signé par le certificat exact préalablement vérifié.
Toute mise à jour doit aussi porter une version de manifeste strictement
supérieure à celle déjà installée ; réutiliser la même version avec un contenu
différent n'est pas une procédure de mise à jour supportée.
Le moteur WinRT est un script livré dans le catalogue MSIX et hébergé par la
copie intacte et Authenticode-valide du `powershell.exe` Windows. Cette
architecture conserve l'identité MSIX nécessaire au serveur GATT tout en
respectant Smart App Control, qui refuse le binaire C++ auto-signé. Le manifeste
déclare uniquement `runFullTrust` et `bluetooth`; aucun service, mode développeur
ou démarrage automatique.

L'exécution contrôlée utilise `python -m mousse_controler.app serve --config
<runtime-config>`. Le fichier de configuration reste hors Git, ACL utilisateur +
SYSTEM, et ne contient que des blobs DPAPI. L'arrêt est `Ctrl+C` ou la commande
locale authentifiée `stop`, qui libère les boutons, arrête la publicité et ferme
les serveurs.

MC-MOUSE-ACTIONS-001 ajoute des valeurs optionnelles sans casser les anciennes
configurations : `event_port` (8767, loopback uniquement), `capture_directory`
(par défaut à côté de la configuration), quotas `capture_max_*`,
`action_queue_size`, `action_max_records`, `event_max_subscribers` et
`action_journal`. `action_id_retention_seconds` vaut 2 592 000 (30 jours) par
défaut et doit rester strictement positif. Le jeton WebSocket est le bearer de
commande déjà protégé par DPAPI. Le journal, son registre anti-rejeu compagnon
`<action_journal>.ids`, l'index `<capture_directory>/.capture-index.json` et les
PNG restent hors Git ; le serveur ne fournit aucun endpoint de téléchargement
d'image.

Le journal et son fichier `.ids` forment un même état persistant : sauvegarde,
restauration, déplacement ou suppression doivent les traiter ensemble. La
garantie anti-rejeu s'applique pendant la rétention configurée à compter de la
première acceptation et au-delà tant que l'action demeure dans le registre. Un
fichier manquant après acceptation réduit cette garantie ; un fichier présent
mais invalide bloque le démarrage plutôt que d'autoriser un rejeu.

De même, ne pas effacer manuellement `.capture-index.json`. Une suppression
refusée apparaît en `DELETE_FAILED`; le fichier reste compté dans le quota et
identifiable par `capture_status`/`capture_list`, puis `capture_delete` permet
une nouvelle tentative contrôlée. Au redémarrage, les PNG non indexés sont
récupérés au lieu d'être considérés supprimés.

La cible est mise à jour dans sa session interactive avec
`scripts/target/Update-InteractivePositionAgent.ps1`. `Plan` ne mute rien ;
`Install` vérifie la tâche exacte, les SHA-256, arrête l'agent avec délai borné,
conserve un seul binaire `.mc-mouse-actions.previous`, remplace atomiquement et
redémarre ; `Rollback` restaure ce binaire. Le script refuse toute tâche dont
l'action n'est pas `PositionAgent.exe` et ne touche ni au fichier `agent.json`,
ni à DPAPI, au pare-feu, aux certificats ou à l'appairage.

Restauration : arrêter le contrôleur, désenregistrer les tâches temporaires
cible, retirer la règle pare-feu privée dédiée, restaurer chaque radio à son état
initial, supprimer le paquet `Rivounet.MousseControler.Hogp` et retirer uniquement
les certificats `CN=MousseControler` dont l'empreinte correspond à l'installation.

## Mise en service contrôlée autorisée — 21 novembre 2026

L'utilisateur a autorisé la transition opérationnelle sur `mini-pc-backend` et `MonOrdinateur` : certificat public MSIX v2 vérifié dans le magasin approprié, installation du MSIX 1.0.0.3 signé, mise à jour transactionnelle de PositionAgent, synchronisation du contrôleur, migration des seules configurations/tâches Mousse-controler, activation et contrôles de santé/communication. Cette autorisation **ne couvre pas** les commandes HID réelles, mouvements de souris ni captures. Ne pas désactiver Defender ou Smart App Control, ni étendre les permissions système générales.

Exécuter la séquence documentée dans `scripts/operations/README.md` et `qualification/MC-OPERATIONAL-FINALIZATION-001/PROCEDURE-MISE-EN-SERVICE.md`. Vérifier les sauvegardes, les persistances par ensembles (journal + `.ids`, index + PNG), les états de tâche/processus, les SHA, le verrou d'installation et la disponibilité du rollback. L'installation du **certificat public** dans un magasin de confiance doit rester distincte du stockage de la **clé privée** de signature. Vérifier la chaîne et le signataire exact du MSIX réellement installé, pas seulement du package de staging.

Le résultat final doit prouver les versions actives, tâches, processus, sessions, API/WebSocket, authentification, communication et récupération sans HID ni capture. `OPERATIONAL_PASS` désigne uniquement ce périmètre non matériel ; l'acceptation HID/captures exige un accord ultérieur au moment des essais. Une opération ambiguë impose arrêt contrôlé et restauration ou `RECOVERY_REQUIRED`.

## Déploiement de MC-HID-PRECISION-001

Ce correctif modifie uniquement le contrôleur Python, le catalogue et leur
documentation. Le MSIX HOGP, son identité/version/signature et
`PositionAgent.exe` ne changent pas. Une publication Git ou une qualification
`full-local` n'active donc rien dans le processus en service.

Après qualification du SHA exact et autorisation opérationnelle distincte :

1. conserver le worktree actif et les persistences (`action_journal`, `.ids`,
   index de captures et configuration DPAPI) comme point de retour ;
2. préparer une release contrôleur immuable au SHA qualifié et vérifier son
   manifeste, la configuration référencée et l'unicité du processus ;
3. arrêter le contrôleur par la procédure qualifiée, repointer uniquement sa
   tâche vers cette release, puis redémarrer et contrôler position fraîche,
   `authorized_subscriber=True`, `subscriber_count=1`, l'empreinte attendue,
   une session `Active`, `buttons=0` et aucune action active ;
4. ne lancer le scénario matériel minimal qu'après un nouvel accord explicite.

Rollback : arrêter le candidat, repointer la tâche vers la release précédente,
redémarrer et répéter les mêmes contrôles de santé. Aucun rollback de MSIX,
certificat, appairage ou PositionAgent n'est requis pour ce changement.

## État après MC-FINAL-VALIDATION-001

Le contrôleur de la PR #26 est actif via la tâche qualifiée ; le MSIX 1.0.0.3
et PositionAgent sont inchangés. Avant activation, la configuration, le journal
et son registre `.ids`, l'index/captures et la définition de tâche ont été
sauvegardés ensemble. Le rollback contrôleur repointe vers le worktree
`fc88e330…` et ne modifie ni MSIX, ni certificat, ni appairage, ni agent cible.

Après un arrêt global dont le canal HOGP n'acquitte pas la fermeture dans le
délai, ne pas réutiliser le processus : exécuter le gestionnaire de tâche
qualifié, vérifier `Running`, une seule instance, les trois ports, position
fraîche, `authorized_subscriber=True`, `subscriber_count=1`, l'empreinte
attendue, une session `Active`, `buttons=0` et zéro action active. Vérifier ensuite
que l'identifiant annulé est toujours refusé comme doublon.

## Qualification like-prod distincte — DESKTOP-NPIHO8K

Cette qualification ne repointe pas `MousseControler-HOGP` de production. Elle
utilise une release immuable du `main` retenu, une configuration HOGP dédiée et
des tâches `MC-HID-EXEC-001`. Avant toute action matérielle, acquérir sur chaque
machine un bail via `scripts/qualification/Manage-QualificationLease.ps1` avec
le même `run_id` et le même SHA. Les rôles `backend` et `target`, machines et
`peer_host` doivent se correspondre exactement.
Le bail cible est acquis et renouvelé par l'utilisateur interactif non élevé
dans `%LOCALAPPDATA%\MousseControler\Qualification`; il ne doit pas être créé
sous `ProgramData` par la console administrative de provisioning. Le verrou
`*.lock` est un rendez-vous éphémère supprimé après chaque appel, afin qu'une
acquisition élevée accidentelle ne laisse pas un fichier administrateur
bloquant les opérations courantes. Le jeton propriétaire reste protégé DPAPI
et hors Git.

Le pairage et le diagnostic ponctuel refusent le nom seul, mais n'emploient pas
la même identité. Une opération atomique de pairage observe une unique annonce
au nom exact, `ConnectableUndirected` et HID `0x1812`, résout immédiatement cette même
adresse avec `FromBluetoothAddressAsync`, puis appelle le `PairAsync(Encryption)`
standard. L'empreinte radio n'est qu'un diagnostic de cette opération : elle ne
doit jamais être réutilisée par une seconde commande, car l'adresse privée BLE
peut tourner. Après preuve du chiffrement, le résultat publie le hachage de
l'identifiant AEP de la paire persistante ; la commande bornée `Connect` exige
cette identité durable, vérifie l'unique service HID puis libère ses références.
Ni l'adresse ni l'identifiant AEP bruts ne sont publiés. `IsConnectable` AEP
reste diagnostique :
les portes effectives sont la publicité brute, le pairage chiffré et le service
HID. Pendant la qualification fonctionnelle, aucune application cible ne garde
de session GATT : le pilote HID Windows possède seul la connexion et la
reconnexion. L'agent de télémétrie ne contient aucun code Bluetooth. Le moteur
backend exige de son côté exactement un abonné actif dont l'identité hachée est
autorisée et emploie l'overload de notification ciblé.
SSH n'est qu'un canal de maintenance de dernier recours ; il ne transporte
jamais une commande souris et ne constitue pas une preuve HOGP.

Le plan de contrôle API est optionnel et séparé. Le backend l'active par un
objet `hogp_control` contenant la clé dédiée, les empreintes AEP/adaptateur/
endpoint BLE/enfant HID et trois autorisations booléennes désactivées par
défaut. La cible utilise `HogpControlAgent.exe`, construit par
`Build-HogpControlAgent.ps1`, avec une configuration DPAPI et certificat
épinglé distincte. `Manage-HogpControlAgent.ps1` inscrit uniquement la tâche
qualificative `MC-HOGP-NATIVE-OWNER-001` à l'ouverture de session avec
`RunLevel=Limited` ; cette inscription et la protection des artefacts exigent
une console déjà administrative.
La même et dernière élévation amorce `Manage-HogpMaintenanceAgent.ps1`. Sa
tâche `Highest` n'a aucun déclencheur automatique et son action protégée est
fixe. Le SID interactif peut la lire et l'exécuter, jamais la modifier ou la
supprimer. Elle n'utilise ni le service SYSTEM de Codex ni une tâche générique.
Les mises à jour suivantes utilisent un build `/deterministic+` et une requête
signée par la clé privée RSA protégée DPAPI sur le backend. Le helper exige la
séquence suivante, une expiration de quinze minutes, le SHA du candidat et le
SHA de la configuration courante, puis remplace atomiquement le seul binaire et
rollbacke si la tâche limitée ne redémarre pas. Une requête ne peut fournir ni
chemin, commande, script ou configuration. Les échanges, reprises et mises à
jour applicatives ultérieurs ne demandent aucun consentement interactif.
L'autorisation `allow_hid_service_probe`/`AllowHidServiceProbe` est distincte
des redémarrages PnP. Le probe GATT est la seule reprise installée dans cette
qualification. `AllowAdapterRestart` et `AllowEndpointRestart` doivent rester
`false` : leur activation est refusée tant qu'un helper privilégié séparé n'a
pas été conçu et qualifié. L'instance de production reste inchangée.

L'enrôlement des identités se prépare en lecture seule avec
`HogpControlAgent.exe --inspect-identities <nom-HOGP> <résultat.json>` après le
pairage réussi. L'inspection et les observations périodiques utilisent le
sélecteur Windows limité aux périphériques BLE déjà appairés et un délai borné
de 30 secondes. Cet appel ne fait que produire une requête AQS : il n'instancie
aucun périphérique BLE et n'ouvre ni client, ni session, ni service GATT.
La configuration emploie `HogpDeviceName`, les quatre empreintes
sélectionnées et un `StatePath` exactement situé sous
`%LOCALAPPDATA%\MousseControler\Qualification\MC-HOGP-NATIVE-OWNER-001`.
L'action `Install` reçoit les empreintes attendues du binaire et de la
configuration, les copie sous `Program Files`/`ProgramData`, retire les droits
d'écriture des utilisateurs standards, réserve le binaire et la configuration
à `SYSTEM`/administrateurs en écriture, accorde au seul SID de la tâche la
lecture de la configuration DPAPI et place l'état anti-rejeu sous
`LOCALAPPDATA` avec écriture limitée à ce SID, `SYSTEM` et Administrators.
Elle inscrit ensuite la tâche et vérifie son action.
`Start` ne réinscrit jamais la tâche : il contrôle les ACL, le manifeste,
les deux empreintes, le principal Windows exact, `RunLevel=Limited` et le chemin
d'état avant lancement. Les ACL des artefacts sont non héritées, possédées par
`Administrators` et refusent tout droit de mutation hors
`SYSTEM`/`Administrators`. L'état est possédé par le SID interactif exact et ne
donne de mutation qu'à ce SID, `SYSTEM` et Administrators. Le contrôle des tiers
porte sur les droits mutateurs primitifs,
sans confondre les bits communs des agrégats `ReadAndExecute` et `FullControl`.
Le type `Interactive`, le déclencheur `AtLogOn` du même SID et le
répertoire de travail protégé sont également vérifiés. `Stop` conserve
l'installation ; `Uninstall` est la suppression administrative explicite.

Le premier échange sert seulement à apprendre la génération courante du
provider et ne commande rien. Une génération différente peut autoriser en
priorité une découverte non cachée et ponctuelle de l'unique service HID de
l'AEP appairé exact. Tous les `GattDeviceService` et le `BluetoothLEDevice` sont
libérés avant d'attendre l'apparition de l'enfant HID ; aucun `GattSession`,
`MaintainConnection`, pairage, rapport ou client persistant n'est créé. Même en
cas de terminaison tardive après timeout, une continuation libère les objets
retournés. L'ouverture et la découverte partagent un budget global de 120
secondes : la latence matérielle globale observée ne justifiait pas la borne de
dix secondes, sans pour autant prouver la sous-opération fautive ni justifier
une session persistante. Le probe s'exécute dans la tâche limitée, qui correspond
au contexte où le Connect ponctuel a réussi. Les redémarrages PnP restent des
capacités de protocole mais ne sont pas déployés : ils nécessitent un helper
privilégié distinct et leurs politiques sont refusées par l'installateur.
Chaque action est unique par génération,
expirable, temporisée, corrélée à la séquence HMAC, acquittée et revalidée par
précondition locale puis postcondition. Si Windows a déjà restauré le nœud,
`not_required` acquitte sans exécuter `pnputil` ni rejouer. Après un redémarrage
du runtime cible, une absence HID continue
doit dépasser la grâce configurée avant la même reprise ciblée. Une empreinte
divergente, plusieurs nœuds candidats ou un statut backend indisponible ferment
la porte sans action. Un runtime non élevé reste suffisant pour le seul probe ;
il interdit toujours toute commande PnP. Le runtime n'appelle aucune API GATT
autre que ce probe ponctuel et le backend ne redémarre jamais le provider pour
la seule absence d'abonné.
La génération, la séquence anti-rejeu, l'historique borné des commandes et les
acquittements sont persistés atomiquement. Une interruption au milieu d'une
reprise produit `outcome_unknown` et interdit un rejeu automatique. Un
acquittement n'est retiré de l'état cible qu'après écho exact de son
identifiant et de son état par le backend. Une reprise interne du moteur fait
tourner la génération ; un statut `advertising=False`
est réparé comme panne provider, alors que `subscriber=False` reste un état
externe sans recréation.

Avant toute opération distante, `Resolve-QualificationHost.ps1` vérifie le rôle,
le canal et le nom Windows observé. `DESKTOP-NPIHO8K` est la cible HOGP actuelle;
`MonOrdinateur` est un hôte historique distinct. Le registre réel reste sous
`runtime/` et aucun fallback implicite entre ces deux machines n'est autorisé.

Le candidat HOGP est construit et qualifié une seule fois sur le backend. Une
recompilation sur la cible ne constitue pas une preuve d'identité binaire si
les empreintes du compilateur ou des références divergent. Pour un transfert
de qualification, créer un jeton hexadécimal aléatoire dans un fichier local
protégé, puis lancer `scripts/qualification/serve_hogp_candidate.py` avec le
chemin du candidat, son SHA-256, une IPv4 LAN explicite, un port et une durée
courte. Transmettre séparément l'URL et le jeton à la cible. Celle-ci vérifie le
SHA-256 avant tout staging. Le serveur s'arrête après le premier GET autorisé
ou au timeout ; il ne remplace jamais la vérification de la requête RSA.

La commande loopback authentifiée `hogp_control_status` expose uniquement un
état expurgé : génération courante, observation cible sans identités, âge,
action en attente, état du dernier acquittement et politiques actives. Elle ne
déclenche aucune action HID. Elle remplace les diagnostics administrateur
interactifs pendant l'exploitation qualificative. Une nouvelle installation,
une modification de configuration/helper/tâche ou une désinstallation reste une
opération de frontière administrative explicite. Le binaire applicatif se met à
jour par la maintenance signée ; le démarrage à l'ouverture de session et les
opérations courantes ne redemandent pas l'UAC.
Un échec de reprise ajoute seulement une catégorie fermée et expurgée
(`precondition_failed`, `hid_service_probe_timeout`, etc.) à l'acquittement ;
aucune exception, identité ou donnée PnP brute ne traverse ce diagnostic.

`Start-InteractiveMouseQualification.ps1` refuse de démarrer la surface sûre si
le bail cible ne correspond pas au run, au SHA et au backend. Le pilote matériel
refuse à son tour toute action sans le bail backend actif et un statut cible de
moins de 30 secondes. `Stop` reste toujours disponible pour le nettoyage, même
si un bail a expiré.

Après l'essai, arrêter tous les composants de qualification et vérifier
`last_stop_outcome`. `clean` et `forced` signifient que le processus est confirmé
terminé ; `failed` ou `recovery_required=True` interdisent toute reprise avant
diagnostic. Libérer enfin les deux baux avec leur jeton propriétaire.

Références Microsoft qui fondent ce protocole :

- [pairage de périphériques Windows](https://learn.microsoft.com/en-us/windows/apps/develop/devices-sensors/pair-devices) ;
- [propriétés AEP et adresse physique](https://learn.microsoft.com/en-us/windows/apps/develop/devices-sensors/device-information-properties) ;
- [sélecteur des périphériques BLE appairés](https://learn.microsoft.com/en-us/uwp/api/windows.devices.bluetooth.bluetoothledevice.getdeviceselectorfrompairingstate) ;
- [client GATT et corrélation par adresse](https://learn.microsoft.com/en-us/windows/uwp/devices-sensors/gatt-client) ;
- [lecture GATT non cachée](https://learn.microsoft.com/en-us/uwp/api/windows.devices.bluetooth.bluetoothcachemode) ;
- [libération d'un service GATT](https://learn.microsoft.com/en-us/uwp/api/windows.devices.bluetooth.genericattributeprofile.gattdeviceservice) ;
- [niveau de protection du pairage](https://learn.microsoft.com/en-us/uwp/api/windows.devices.enumeration.devicepairingprotectionlevel) ;
- [notification GATT ciblée](https://learn.microsoft.com/en-us/uwp/api/windows.devices.bluetooth.genericattributeprofile.gattlocalcharacteristic.notifyvalueasync) ;
- [serveur GATT et clients abonnés](https://learn.microsoft.com/en-us/windows/uwp/devices-sensors/gatt-server) ;
- [niveau d'exécution d'une tâche planifiée](https://learn.microsoft.com/en-us/windows/win32/taskschd/taskschedulerschema-runlevel-principaltype-element) ;
- [limite IoT Core du gestionnaire global de pairage entrant](https://learn.microsoft.com/en-us/uwp/api/windows.devices.enumeration.deviceinformationpairing.tryregisterforallinboundpairingrequests).

Sur Windows Desktop, la cible initie donc le pairage pendant une fenêtre courte
où le backend est explicitement découvrable et connectable. Le résultat doit
indiquer `ProtectionLevelUsed=Encryption`; sinon le pairage est annulé et la
qualification s'arrête.

Cette fenêtre ne supprime pas le consentement entrant de Windows Desktop. La
politique `windows-interactive` exige une validation système unique sur le
backend et la consigne comme étape de provisioning. Après création du bond,
aucun consentement ne doit être requis pour un redémarrage, un cycle radio, une
recréation du provider ou une mise à jour conservant l'identité de package et le
descripteur HOGP ; ces quatre cas doivent être requalifiés avant clôture.
`--consent-policy unattended` est refusé avant toute modification radio, car le
projet ne possède pas de gestionnaire entrant IoT Core et Windows Desktop ne
permet pas de substituer une application au consentement système.

# Protocole HOGP natif — préparation de la cible avant appairage

**Gate d’appairage courante — BLOCKED.** Le mode sans radio
`--inspect-pairing-task`, compilé avec `/warnaserror+`, a confirmé sur
`DESKTOP-NPIHO8K` que la tâche ControlAgent est activée avec un déclencheur
activé. Le verdict est produit avant tout accès Bluetooth. Aucun appairage ne
sera tenté tant que la tâche ou tous ses déclencheurs ne sont pas désactivés.

**Gate de publicité du 30 novembre 2026 sur DESKTOP-NPIHO8K — ADVERTISEMENT_OBSERVED.** Le binaire scellé a identifié en une fenêtre une annonce unique avec le nom exact `MINI-PC-BACKEND`, le type `ConnectableUndirected` et le service HID `0x1812` pour la même identité radio. Les inventaires avant et après n’ont trouvé aucun processus applicatif concurrent connu ni tâche associée en cours. La tâche historique est restée `Ready` et activée pendant cette gate. [Preuve de publicité](evidence/advertisement-summary.json)

L’empreinte radio est liée à cette fenêtre. L’observation ne prouve ni le bond, ni le lien, ni l’attachement du pilote natif.

**Gate d’exclusivité du 30 novembre 2026 sur DESKTOP-NPIHO8K — BLOCKED.** Le Planificateur a arrêté le superviseur de qualification. Son déclencheur d’ouverture de session reste actif après le refus de désactivation `0x80070005` en contexte non élevé. L’observateur a été recompilé à l’identique pour la gate de publicité. [Preuve d’exclusivité](evidence/exclusivity-summary.json)

Quatre relevés sur 12,3 secondes, puis un contrôle final, ont trouvé zéro processus applicatif concurrent connu. La tâche ControlAgent reste `Ready` et activée. La tâche Maintenance reste `Ready` sans déclencheur. L’inventaire porte sur les tâches et processus applicatifs identifiables. Les clients GATT système sont hors de sa visibilité.

La définition ControlAgent étant conservée et activée, le retour arrière consiste à exécuter `Start-ScheduledTask -TaskPath '\' -TaskName 'MousseControler-MC-HOGP-NATIVE-OWNER-001-ControlAgent'` puis à vérifier l’état `Running` et l’unique processus attendu. Le retour arrière est documenté et n’a pas été exécuté.

## Constat lors de la préparation initiale

| Contrôle | Observation |
|---|---|
| Hôte et session | DESKTOP-NPIHO8K, session 1, Explorer dans la même session. |
| Radio | WinRT `On`, LE et Central disponibles. Peripheral indisponible. `AreLowEnergySecureConnectionsSupported=true` est une capacité déclarée. |
| PnP | Adaptateur Qualcomm Atheros Bluetooth 4.0 présent, état OK, code 0. Services `bthserv` et `DeviceAssociationService` actifs. |
| Pilote HID | `hidbthle.inf` disponible. Un nœud historique `BTHLEDEVICE` HID 0x1812 porte le pilote Microsoft et le service `mshidumdf`. Il est non présent. Aucun nœud HID 0x1812 présent. |
| Pair prévu | Un nœud PnP BLE au nom exact MINI-PC-BACKEND est présent. Ce relevé ne prouve ni le bond, ni une annonce actuelle, ni un lien. |
| Concurrence | Un `HogpControlAgent.exe` avec sa tâche ControlAgent active. Aucun processus ni argument de tâche `--hogp-reconnect` observé. |

Le relevé WinRT ne fait que lire l’adaptateur par défaut et sa radio. L’inventaire PnP a été obtenu en lecture seule. La référence Git `origin/main` et le point de départ de la branche isolée correspondent à `6b6de0caf2c354b9855922439c6449b272246161`. Les sources existantes ont été examinées après le constat matériel. Le programme ajouté vit exclusivement sous ce dossier de qualification.

## Séparation des preuves

| Porte | Ce que l’outil sait relever |
|---|---|
| Annonce | Fenêtre de 15 s. Un seul émetteur portant le nom exact. Le nom, le type connectable et le service 0x1812 doivent concorder pour le même couple adresse/type en mémoire. Un homonyme, un nom contradictoire ou des preuves réparties sur deux adresses entraîne un refus. Le résultat ne contient que l’empreinte de fenêtre. |
| Appairage | Hôte exact et session console interactive. Mode explicite avec empreinte validée et nouvel examen de l’annonce. Refus d’un bond préexistant ou d’un client concurrent connu. Une seule invocation standard de `PairAsync(Encryption)`. Windows présente la cérémonie et l’opérateur la valide manuellement. |
| Bond et lien | Une seule identité AEP appairée, vérifiée par empreinte. Protection persistante chiffrée requise. `IsConnected` est rapporté séparément, avec valeur inconnue si Windows ne fournit pas la propriété. |
| Services et pilote natif | Inventaire Windows PnP corrélé au bond via le conteneur ou l’empreinte d’adresse d’endpoint quand Windows l’expose. Il exige exactement un nœud sain pour HID 0x1812, Battery 0x180F et Device Information 0x180A. Le nœud HID exige en plus HIDClass, l’INF Microsoft `hidbthle.inf` et le service `mshidumdf`. Une vérification GATT ponctuelle, bornée et immédiatement libérée exige les trois services puis lit l’unique PnP ID 0x2A50 : sept octets, source Vendor ID 1 ou 2. Seul le booléen de validité est publié ; la valeur du PnP ID n’est ni conservée ni hachée. Un UUID ou une caractéristique absente bloque la gate. |
| Effet souris | Aucune action, mesure, capture ou émission HID dans l’outil. L’effet constitue une porte matérielle séparée. |

Les services relevés par PnP sont des observations de l’inventaire natif. Le mode de vérification ouvre une seule connexion GATT diagnostique, sans `GattSession` maintenue, puis dispose tous les services et le device avant de pouvoir conclure. Cette ouverture ponctuelle est rapportée explicitement ; elle ne devient jamais un client de fond. L’empreinte de fenêtre doit être réacquise si l’adresse tourne. L’empreinte d’AEP est l’ancre de vérification du bond après la cérémonie.

## Gate interactive suivante, à autoriser séparément

L’ancien superviseur est arrêté pour la session courante et l’annonce a été
observée avec succès. Aucun logoff ou redémarrage n’est permis tant que sa tâche
reste activée.

L’exécutable de qualification interroge désormais le Planificateur via l’API COM
en lecture seule avant le pairage et avant toute vérification GATT. Si la tâche
ControlAgent est activée avec au moins un déclencheur activé, ou si son inventaire
échoue, il refuse l’opération même lorsqu’aucun processus n’est actif. Une tâche
désactivée ou privée de tout déclencheur activé reste compatible avec le rollback.

1. Après confirmation immédiate de l’opérateur, relancer l’annonce de
   qualification puis exécuter exactement une fois
   `TargetHogpQualification.exe --pair <window_identity_sha256>
   --approve-interactive-pairing`. L’opérateur valide le dialogue Windows. Un
   bond existant, un autre candidat, un résultat incomplet ou une protection non
   prouvée arrête la gate. Aucun second appairage automatique.
2. Utiliser `Verify-NativeHogpTarget.ps1 -PairedAepSha256
   <paired_aep_sha256>`. Exiger le bond chiffré, les trois services GATT, le PnP
   ID valide, les trois nœuds PnP sains et le pilote HID natif. Recouper avec
   l’abonnement constaté côté pair. Toute mesure d’effet souris exige une autre
   autorisation.

Les points encore non prouvés sont l’apparition et la validation du dialogue,
le bond, le rattachement PnP, la forme GATT complète, la présence durable du
profil natif et la reprise après interruption. Si la réénumération du bond est
retardée, le mode appairage fournit `resolved_aep_sha256` pour une vérification
passive ultérieure. L’appairage n’est pas à rejouer sur ce seul motif.

## Vérifications et retour arrière

- `Build-TargetHogpQualification.ps1 -CompilerPath <csc existant> -WindowsSdkRoot <SDK existant>` et variante `-Tests` ont compilé avec `/warnaserror+` et le SDK 10.0.26100.0. Les binaires sont dans le sous-dossier `out` ignoré par Git.
- `TargetHogpQualificationTests.exe` a exercé les fonctions pures d’identité hôte, d’autorisation, de sélection d’annonce et d’expurgation. Son harness déterministe du `GattProbe` couvre succès, timeout, résultat tardif, refus d’annulation et échec de `Dispose`; ces scénarios ne remplacent pas la gate GATT matérielle.
- Localement, `Test-TargetHogpQualification.ps1` a réussi sous Windows PowerShell 5.1 et PowerShell 7 sur des nœuds synthétiques. Sur la cible, il a réussi sous PowerShell 7; la stratégie `Restricted` a interdit son exécution sous Windows PowerShell 5.1, dont les quatre scripts ont néanmoins été parsés. Les contrôles statiques exigent une unique connexion GATT diagnostique bornée, avec une garde répétée au dernier point avant l’ouverture et la libération fail-closed. La libération réelle post-appairage reste non exécutée.
- Ce mandat n’a modifié que la branche et le worktree isolés. Le retour arrière logiciel consiste à écarter ces artefacts. Aucune restauration système n’est nécessaire. Après une cérémonie ultérieure incertaine, conserver les preuves expurgées et vérifier l’état réel du bond avant toute action. Toute suppression d’une paire doit être isolée au pair vérifié et autorisée séparément.

Références des API utilisées. [Appairage avec protection minimale](https://learn.microsoft.com/en-us/uwp/api/windows.devices.enumeration.deviceinformationpairing.pairasync?view=winrt-28000), [Propriétés d’un endpoint AEP](https://learn.microsoft.com/en-us/windows/apps/develop/devices-sensors/device-information-properties), [Résolution d’une adresse LE](https://learn.microsoft.com/en-us/uwp/api/windows.devices.bluetooth.bluetoothledevice.frombluetoothaddressasync?view=winrt-28000), [Pilote de transport HID Bluetooth LE](https://learn.microsoft.com/en-us/windows-hardware/drivers/hid/hid-transports).

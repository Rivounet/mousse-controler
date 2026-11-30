# Protocole HOGP natif — préparation de la cible avant appairage

**Verdict au 30 novembre 2026 sur DESKTOP-NPIHO8K — NOT_READY.** La cible est apte au rôle Central BLE et possède le pilote HID LE Microsoft. L’outil qualificatif est compilé et ses tests synthétiques passent. Le superviseur installé `HogpControlAgent.exe` reste actif en session 1. L’outil refuse l’appairage en sa présence pour éviter de confondre une activité applicative avec l’attachement natif. Aucun accès GATT de ce superviseur n’a été observé ou testé pendant ce mandat.

## Constat actuel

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
| Services et pilote natif | Inventaire Windows PnP corrélé au bond via le conteneur ou l’empreinte d’adresse d’endpoint quand Windows l’expose. Il liste les nœuds HID 0x1812, Battery 0x180F et Device Information 0x180A exposés par Windows. Un nœud HID présent et sain exige un endpoint unique et sain, un nœud HIDClass unique, l’INF Microsoft `hidbthle.inf`, le service `mshidumdf` et des codes PnP à zéro. Un UUID absent de l’inventaire reste non observé. |
| Effet souris | Aucune action, mesure, capture ou émission HID dans l’outil. L’effet constitue une porte matérielle séparée. |

Les services relevés par PnP sont des observations de l’inventaire natif. L’outil n’ouvre pas de service GATT et ne maintient aucune connexion applicative. L’empreinte de fenêtre doit être réacquise si l’adresse tourne. L’empreinte d’AEP est l’ancre de vérification du bond après la cérémonie.

## Gate interactive suivante, à autoriser séparément

1. Rendre le parcours natif exclusif. Obtenir l’autorisation requise pour suspendre le superviseur de qualification sur la cible, puis constater l’absence de ce processus, d’une tâche de reconnexion active ou planifiée, d’un outil de pairing concurrent et de tout client GATT vers le profil HID. Vérifier également l’exclusivité côté pair.
2. Faire annoncer le pair de qualification sous le nom exact `MINI-PC-BACKEND`. Dans la session console de la cible, lancer `TargetHogpQualification.exe --observe` et relever `window_identity_sha256`. Arrêter si l’identité, la publicité connectable ou l’UUID HID ne sont pas prouvés.
3. Après nouvel ordre explicite, lancer une fois `TargetHogpQualification.exe --pair <window_identity_sha256> --approve-interactive-pairing`, puis laisser l’opérateur valider le dialogue Windows. Un bond existant, un autre candidat, un résultat incomplet ou une protection non prouvée arrête la gate. Aucun second appairage automatique.
4. Utiliser `Verify-NativeHogpTarget.ps1 -PairedAepSha256 <paired_aep_sha256>`. Exiger le bond chiffré, le lien observé et le nœud HID natif sain. Recouper avec l’abonnement constaté côté pair. Battery et Device Information restent des observations séparées. Toute mesure d’effet souris exige une autre autorisation.

Les points encore non prouvés sont l’annonce du pair, la résolution WinRT de l’annonce, l’apparition du dialogue, le bond, le rattachement PnP, la présence durable du profil natif et la reprise après interruption. Si la réénumération du bond est retardée, le mode appairage fournit `resolved_aep_sha256` pour une vérification passive ultérieure. L’appairage n’est pas à rejouer sur ce seul motif. Le niveau de protection persistant et la réussite du chemin interactif restent à mesurer sur cette version de Windows.

## Vérifications et retour arrière

- `Build-TargetHogpQualification.ps1 -CompilerPath <csc existant> -WindowsSdkRoot <SDK existant>` et variante `-Tests` ont compilé avec `/warnaserror+` et le SDK 10.0.26100.0. Les binaires sont dans le sous-dossier `out` ignoré par Git.
- `TargetHogpQualificationTests.exe` a exercé les fonctions pures d’identité hôte, d’autorisation, de sélection d’annonce et d’expurgation.
- `Test-TargetHogpQualification.ps1` a réussi sous Windows PowerShell 5.1 et PowerShell 7 sur des nœuds synthétiques et a vérifié le contrat statique d’absence de connexion GATT applicative. Les quatre scripts ont été parsés sous les deux moteurs.
- Ce mandat n’a modifié que la branche et le worktree isolés. Le retour arrière logiciel consiste à écarter ces artefacts. Aucune restauration système n’est nécessaire. Après une cérémonie ultérieure incertaine, conserver les preuves expurgées et vérifier l’état réel du bond avant toute action. Toute suppression d’une paire doit être isolée au pair vérifié et autorisée séparément.

Références des API utilisées. [Appairage avec protection minimale](https://learn.microsoft.com/en-us/uwp/api/windows.devices.enumeration.deviceinformationpairing.pairasync?view=winrt-28000), [Propriétés d’un endpoint AEP](https://learn.microsoft.com/en-us/windows/apps/develop/devices-sensors/device-information-properties), [Résolution d’une adresse LE](https://learn.microsoft.com/en-us/uwp/api/windows.devices.bluetooth.bluetoothledevice.frombluetoothaddressasync?view=winrt-28000), [Pilote de transport HID Bluetooth LE](https://learn.microsoft.com/en-us/windows-hardware/drivers/hid/hid-transports).

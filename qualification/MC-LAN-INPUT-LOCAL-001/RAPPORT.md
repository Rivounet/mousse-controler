# MC-LAN-INPUT-LOCAL-001 — preuve locale sans injection

Date : 1 décembre 2026

Hôte : `MINI-PC-BACKEND`

Périmètre : repli fonctionnel local D-078, sans commande souris

## Objet

Qualifier la tranche verticale LAN input sur l'hôte backend après la limite de
deux tentatives distantes. Cette preuve couvre le provisioning stable, le
polling HTTPS/HMAC, le cycle du runtime et la mise à jour transactionnelle. Elle
ne couvre ni redémarrage OS, ni injection réelle, ni provisioning de
`DESKTOP-NPIHO8K`.

## Diagnostic de session

- processus Codex et Explorer : session RDP 4, état WTS `Active` ;
- console physique : session 3, sans utilisateur interactif ;
- l'ancienne comparaison à `WTSGetActiveConsoleSessionId` refusait donc la
  session RDP active ;
- la garde corrigée exige l'état `WTSActive` de la session du processus et
  `OpenInputDesktop` avant readiness et avant toute injection.

## Artefacts

| Élément | SHA-256 |
|---|---|
| candidat initial | `316945B74EEFE36026D41E10D6C262494973248C52F09D0464EDF0E900E9DDCC` |
| candidat de mise à jour | `50A19B9799F75A0066F61788BA021F90E0989EDF020964F56DC0A08F7C246323` |
| config source locale | `315C7071AC11E20AF382355B8EDEAED2F358576DCDA44A2E406D3BA88E494198` |
| config installée, chemins canoniques réécrits | `0776B2CFD27D3666ADF55EEC68ACF04457A8DFB91265EE6130753D1E62BD175C` |

La configuration source réutilisait un blob DPAPI uniquement dans le même
contexte machine+utilisateur. Le helper correspondant refuse désormais tout
usage implicite et ne constitue pas un mécanisme d'enrôlement distant.

## Résultats

1. `Provision-LanInputQualificationAgent.ps1 -Action Plan` : destination,
   staging et récupération absents.
2. `-Action Install` : succès ; tâche
   `MousseControler-LanInput-Qualification` `Interactive`/`Limited`, un processus
   en session 4, journal sûr et readiness fraîche liée au premier SHA.
3. Cycle `Stop`/`Start` : tâche et processus absents après arrêt ; nouveau PID
   et nouvel `agent_instance_id` après redémarrage ; journal conservé.
4. `Manage-LanInputQualificationAgent.ps1 -Action Update` : remplacement
   `316945B7…` vers `50A19B97…`, rotation PID/instance, readiness portant le
   nouveau SHA, aucun état de récupération.
5. État de sûreté pendant tout le run : `phase=IDLE`, `highest_sequence=0`,
   `buttons_mask=0`, `risk_buttons_mask=0`, `last_command=null`.
6. Nettoyage final : tâche absente, zéro `PositionAgent`, backend temporaire
   arrêté, journal sûr, intention manager `Stop` durable.

## Qualification logicielle associée

- 70 tests de contrat : PASS ;
- compilation `PositionAgent.exe` avec warnings-as-errors : PASS ;
- `PINNED_HTTPS_CLIENT_TESTS_OK` ;
- `REMOTE_INPUT_PROCESSOR_TESTS_OK` ;
- analyse syntaxique de tous les scripts : PowerShell 7.6.9 et Windows
  PowerShell 5.1 PASS ;
- harness du générateur local : PowerShell 7 et lancement Python vers
  PowerShell 5.1 PASS, incluant DPAPI, X.509, bornes, collisions et remplacement
  `-Force` sans résidu.

## Verdict borné

`LOCAL_NO_INPUT_PASS`.

Ce verdict prouve la composition locale et la persistance lors d'un
redémarrage applicatif et d'une mise à jour de code. Il ne vaut pas GO matériel
ou produit. Restent ouverts : provisioning distant autorisé, redémarrage OS,
consentement immédiat pour la première commande, mesure de latence et limites
UIPI sur `DESKTOP-NPIHO8K`.

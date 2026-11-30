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

## Verification logicielle courante

- contrats HOGP, appairage, PositionAgent et MSIX : `31/31 PASS` ;
- compilation `PositionAgent.exe` : `PASS` ;
- MSIX de qualification `1.0.0.2` : construit et signe, non installe a ce
  stade ;
- aucune publicite, connexion, notification, action HID ou ceremonie
  d'appairage executee.

## Gates restantes

1. Reconciliation de l'outillage cible independant.
2. Publication de l'annonce de qualification et observation cible.
3. Unique ceremonie Windows d'appairage validee par l'utilisateur.
4. Preuve bond, services complets, pilote HID natif et abonne unique.
5. Rapport neutre puis mouvement minimal sur la surface sure.
6. Persistance apres recreation du provider, redemarrage cible et mise a jour
   du code, sans nouveau consentement.

La fusion et toute activation de production restent hors perimetre.

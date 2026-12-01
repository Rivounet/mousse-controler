# MC-LAN-INPUT-TARGET-PREFLIGHT-001 — audit cible en lecture seule

Date : 1 décembre 2026

Cible : `DESKTOP-NPIHO8K`

Verdict : `PREPROVISION_READ_ONLY_GO`

## Périmètre

Audit sans transfert, écriture, réseau actif, tâche, processus agent,
installation, provisioning ou injection. Il ne consomme pas une troisième
tentative et ne l'autorise pas.

## Identité et checkout observés

- machine : `DESKTOP-NPIHO8K` ;
- checkout isolé :
  `C:\Users\sandbox.DESKTOP-NPIHO8K\Desktop\Mousse qualification\D078-target-01a21e7e\repo` ;
- HEAD détaché et propre : `2fcd4e9d8f8e989cf3dc72272dc5b53dc8e8abdf` ;
- arbre : `91bb1310ab1b95a255308a78d9859f178d27f1a5`.

Ce checkout et son candidat sont antérieurs au correctif WTS/ACL local. Ils ne
doivent pas être utilisés comme artefact final de la prochaine activation.

## Session Windows

- session 1 : console, `Active` ;
- session 0 : services, déconnectée ;
- aucune session RDP ;
- Codex et le processus de diagnostic : session 1 ;
- `OpenInputDesktop` : succès pour le processus de diagnostic, handle refermé.

Le dernier résultat reste diagnostique : seule la readiness d'une future tâche
`Interactive` prouvera son propre accès au bureau d'entrée.

## État sûr cible

- zéro tâche de qualification ;
- zéro processus `PositionAgent.exe` ;
- destination stable absente ;
- staging absent ;
- état de récupération absent ;
- journal témoin `IDLE`, aucune commande enregistrée.

## Artefacts historiques contrôlés

| Élément | Résultat |
|---|---|
| candidat historique | SHA-256 `6E2165B933CB5AA1C8C7E83E6D7A98DC36C75D5C8508B440025B439C6ECF6BF2` |
| configuration historique | SHA-256 `103A2D91BAF7C27E9036B5341EED2E639802842238DEDC3EA6111AEC85EA7CEC` |
| `TargetFrameworkAttribute` | `.NETFramework,Version=v4.8` |
| DPAPI `CurrentUser` | réutilisable sous le profil cible |
| identifiant de clé | présent |
| bornes de configuration | valides |

Le blob DPAPI, sa valeur claire, le pin, les adresses et tout secret ont été
omis. Les tableaux d'octets temporaires ont été effacés immédiatement.

## Interprétation

Les préconditions machine, session et secret ne sont plus un NO-GO. La
prochaine activation, si elle est explicitement autorisée, doit transférer un
artefact issu du correctif local qualifié, conserver la configuration protégée
du profil cible et repasser par le provisionneur transactionnel. Le succès
restera conditionné par une readiness fraîche et un rollback intégral en cas
d'échec.

La limite de deux tentatives distantes demeure la seule porte d'autorité avant
ce provisioning. Aucune commande souris ne sera admissible sans un consentement
immédiat distinct après provisioning réussi.

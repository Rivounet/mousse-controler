# Retour d'expérience — qualification LAN input

Statut : **en cours**. Ce document sépare les constats déjà établis des
conclusions qui exigeront la qualification réelle.

## Constats établis

Le chantier Bluetooth a mélangé trop longtemps trois problèmes différents :
transport de commande, reconnaissance HID native et injection dans la session
Windows. HOGP résolvait les trois à la fois, mais imposait appairage, rôles BLE,
GATT, maintien de session et consentement Windows. Une fois l'exigence HID
native retirée, continuer à chercher un autre profil Bluetooth n'était plus le
chemin le plus direct.

Le canal HTTPS sortant existant possédait déjà les propriétés difficiles :
identité HMAC, anti-rejeu, TLS épinglé, retour de position et persistance par
tâche interactive. Le réutiliser évite un port cible et une seconde politique
réseau. L'ajout devait toutefois être traité comme un protocole distribué et non
comme un simple champ JSON : réponse perdue, crash entre intention et effet,
masque de boutons incertain, changement d'instance et arrêt concurrent sont des
cas normaux à modéliser.

La première phase a encore couplé trop de sujets : protocole, injection,
watchdog, persistance, tâche planifiée et mise à jour ont été durcis en même
temps. Les contre-revues ont alors découvert les interactions une par une
(arrêt bloquant le release, ledger réinitialisable, garde de session trop tôt,
updater générique brutal). La fonctionnalité `SendInput` elle-même était courte ;
le coût venait du cycle de vie distribué et d'une séquence de travail trop large.
La méthode corrigée fige d'abord les invariants et qualifie une tranche verticale
sans mouvement réel, avant d'aborder redémarrage puis mise à jour.

La collaboration distante antérieure a souffert de mandats trop interactifs,
d'états concurrents mal réconciliés, de validations UAC répétées et d'une
confusion entre agent Codex distant et runtime applicatif cible. La nouvelle
méthode impose un artefact local qualifié, un mandat cible autonome avec critères
finis, un statut machine autoritatif et une réconciliation par empreintes. Le
mécanisme Codex Collaboration remplace SSH pour cette étape.

La reprise LAN a séparé les couches de diagnostic. Le routage TCP entre
`DESKTOP-NPIHO8K` et le backend, la règle pare-feu privée bornée à la paire
d'adresses, le DNS, le mode proxy direct et TLS 1.2 ont été prouvés avant de
toucher au runtime. `HttpWebRequest`, puis `HttpClient`, expiraient avant toute
réponse exploitable sur cette cible alors qu'un `SslStream` strictement épinglé
réussissait. Le candidat retenu isole donc un client HTTP/1.1 persistant et
borné au-dessus de `TcpClient`/`SslStream`, sans modifier le protocole métier.
La preuve réelle sans injection a ensuite obtenu le premier handshake en
3,127 secondes et au moins quatre cycles authentifiés avant un arrêt code 0.

La contre-revue de l'installation a trouvé un cas plus important que le chemin
nominal : un `Stop` concurrent pouvait être annulé par le rollback d'une mise à
jour, puis un crash pouvait rendre un simple verrou insuffisant. La correction
combine maintenant un verrou inter-processus, un snapshot actif/arrêté dans la
transaction et une intention `Stop` durable prioritaire. Les tests reproduisent
le crash après démarrage du candidat et interdisent toute résurrection pendant
la récupération.

Le premier essai d'installation a aussi révélé que les artefacts qualifiés
étaient encore volontairement isolés sur le Bureau et qu'aucun runtime stable
n'existait sous LOCALAPPDATA. Plutôt que de copier manuellement les fichiers, un
provisionneur distinct a été introduit. Ses contre-revues ont imposé quatre
gardes supplémentaires : chemin canonique exact et marqueur d'appartenance avant
toute suppression, verrou partagé sans bypass, ACL effectives relues après le
move, et snapshot de configuration dont les mêmes octets sont hashés, validés et
installés. L'activation et le commit final restent sous le verrou du gestionnaire
afin qu'un `Stop` concurrent ne puisse jamais être effacé.
Le premier `Install` réel a été correctement rollbacké sur une erreur de
privilège tardive, mais son message initial ne conservait pas la phase fautive.
Le provisionneur expose désormais une phase transactionnelle non sensible dans
toute erreur rollbackée afin de distinguer immédiatement staging, ACL, move et
activation du gestionnaire.
La seconde tentative a localisé l'erreur dans le rescellage des ACL de fichiers
créés par l'initialisation du ledger. Cette réécriture n'est pas nécessaire :
ces fichiers héritent déjà exclusivement du répertoire protégé. La correction
locale vérifie donc l'héritage effectif user+SYSTEM et toute ACE supplémentaire,
sans redemander `SeSecurityPrivilege`. Conformément à la limite convenue, cette
correction n'a pas déclenché de troisième essai distant.

La reprise du 1 décembre a révélé une autre cause de routage erroné : le script
de délégation historique n'acceptait que l'alias `MonOrdinateur`, alors que la
cible du chantier est `DESKTOP-NPIHO8K`. Cet alias a été pris à tort pour la
machine cible avant vérification. La tentative a été interrompue sans résultat
exploité. La règle corrigée est de résoudre d'abord l'inventaire des hôtes Codex
Desktop, puis de vérifier ensemble l'identité d'hôte distante, le nom machine
observé et le répertoire du chat cible. Un alias historique ou un connecteur
tiers ne doit jamais être utilisé comme substitut implicite. Pour ce chantier,
le canal autoritatif est le chat Codex Desktop de `DESKTOP-NPIHO8K` ; le script
limité à `MonOrdinateur` est hors périmètre.

## Changements méthodologiques appliqués

- branche et worktree dédiés issus du `main` courant ;
- contre-revue indépendante avant l'essai matériel ;
- aucune injection réelle pendant la construction des tests ;
- ledger write-ahead et watchdog conçus avant le déploiement ;
- état runtime authentifié, bail signé et quarantaine durable après release de
  sûreté ;
- guards distinctes pour exécution et relâchement, vérifiées au dernier moment ;
- premier provisioning séparé de toute récupération, verrou mono-processus et
  rollback de mise à jour réutilisant l'arrêt prouvé, sérialisation du
  gestionnaire et intention `Stop` durable ;
- production HOGP laissée intacte et désactivée ;
- arrêt de l'admission avant libération, mais conservation du canal position
  jusqu'à la fin de la tentative de `release` ;
- consentement utilisateur demandé au dernier moment, sur une surface témoin.
- routage distant conditionné par une triple preuve hôte Codex, nom machine et
  contexte de travail, avant tout mandat ou commande.

## Points restant à conclure

Le rapport final devra mesurer la latence commande/acquitté/position, confirmer
les limites UIPI observées, prouver la persistance après redémarrage et mise à
jour, et comparer le coût opérationnel LAN input à HOGP. Il devra également
documenter tout écart entre les deux machines, les échecs de délégation distante
et les améliorations nécessaires au mécanisme de collaboration.

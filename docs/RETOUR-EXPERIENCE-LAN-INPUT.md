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

Le repli fonctionnel local a ensuite isolé une hypothèse Windows indépendante
du réseau. L'agent comparait sa session à `WTSGetActiveConsoleSessionId` : sur
`mini-pc-backend`, Codex et Explorer étaient dans une session RDP active tandis
que la console physique vide possédait un autre identifiant. Le runtime se
mettait donc correctement en sécurité, mais pour une définition trop étroite de
« session interactive ». La correction interroge désormais l'état de la
session du processus avec `WTSQuerySessionInformation` et exige `WTSActive`,
tout en conservant `OpenInputDesktop` au dernier moment. Une session RDP
déconnectée ou un processus sur un bureau non interactif restent refusés.

Après cette correction, le provisioning local canonique a réussi sous tâche
`Interactive`/`Limited`. Le marqueur de readiness a prouvé le POST HTTPS/HMAC,
puis un cycle `Stop`/`Start` a changé PID et identifiant d'instance. Une mise à
jour transactionnelle a remplacé le binaire `316945B7…` par `50A19B97…`, relancé
une nouvelle instance et publié le même SHA dans la readiness, sans nouveau
provisioning. Durant toute la séquence, le ledger est resté `IDLE`, séquence 0,
deux masques à zéro et `last_command=null`. L'environnement a ensuite été
arrêté proprement : aucune tâche, aucun processus et aucun backend temporaire ne
restent actifs. Cette preuve locale ne vaut pas redémarrage OS ni qualification
matérielle de `DESKTOP-NPIHO8K`. Les empreintes et transitions expurgées sont
conservées dans `qualification/MC-LAN-INPUT-LOCAL-001/RAPPORT.md`.

La contre-revue du helper ayant produit cette configuration locale a empêché sa
généralisation abusive : un blob DPAPI `CurrentUser` n'est portable ni entre
machines ni entre profils. Le helper vérifie maintenant qu'il sait déchiffrer
le blob dans le contexte courant, exige un opt-in nommé, refuse les collisions
de chemin et applique exactement les bornes du runtime. L'enrôlement de
`DESKTOP-NPIHO8K` reste donc une opération cible distincte, jamais une copie de
la valeur protégée du backend.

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

Un audit cible suivant, strictement en lecture seule, a supprimé trois
incertitudes sans consommer une tentative : `DESKTOP-NPIHO8K` exécute Codex en
session console `Active`, le bureau d'entrée du diagnostic est accessible et le
blob DPAPI historique est déchiffrable sous le profil cible. Aucun reste de
tâche, processus, destination, staging ou récupération n'est présent. Le
verdict `PREPROVISION_READ_ONLY_GO` ne vaut toutefois pas activation : le
candidat distant observé est antérieur aux correctifs locaux et la limite de
deux essais demeure opposable.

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

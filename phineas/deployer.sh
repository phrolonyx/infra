#!/usr/bin/env bash
# Staging de Phineas (CI-4) : déploie sur void la dernière image de dev dont le pipeline a réussi.
# CI-6 : déploie aussi le serveur d'identité (service identite), au même SHA, après l'application.
#
# Lancé par systemd (phineas-deployer.service), réveillé par le webhook GitLab (.path)
# et toutes les 15 minutes par une minuterie (.timer). À la main :
#   sudo /srv/infra/phineas/deployer.sh                # dernière image réussie de dev
#   sudo /srv/infra/phineas/deployer.sh --tag <sha>    # une version précise (retour arrière)
#   sudo /srv/infra/phineas/deployer.sh --forcer       # redéployer même si déjà à jour
#   sudo /srv/infra/phineas/deployer.sh --forcer --essai-echec
#        # test du retour arrière (CI-4) : la nouvelle version démarre avec une configuration invalide,
#        # /sante échoue, et la version précédente est rétablie.
# Journal : journalctl -u phineas-deployer
#
# Aucun code n'est poussé vers void : ce script demande lui-même à l'API GitLab quel SHA déployer
# (jeton en lecture seule) et tire l'image correspondante du registre.
#
# Étapes : SHA cible → images tirées → SQL Server prêt → base et login vérifiés → sauvegarde
# → nouvelle version → /sante → serveur d'identité (CI-6) → document de découverte.
# Si l'un ou l'autre ne répond pas, retour à la version précédente des deux.

set -euo pipefail

readonly DOSSIER=/srv/infra/phineas
readonly ETAT=/var/lib/phineas
readonly SAUVEGARDES=/srv/sauvegardes/phineas
readonly API="https://git.dti.crosemont.quebec/api/v4/projects/ksolhtalab%2Fphineas-web3"
readonly IMAGE="git.dti.crosemont.quebec:5050/ksolhtalab/phineas-web3"
# CI-6 : image du serveur d'identité, publiée par le job image-identite:dev du même pipeline.
readonly IMAGE_IDENTITE="$IMAGE/identite"
# Adresse publique attendue comme émetteur des jetons (Identite:Autorite de l'application).
readonly EMETTEUR_IDENTITE="https://identite.phrolonyx.com"
readonly SAUVEGARDES_GARDEES=10
readonly IMAGES_GARDEES=3
readonly DELAI_SANTE=180   # secondes : migrations et amorçage s'exécutent avant que /sante réponde
readonly DELAI_IDENTITE=60 # secondes : aucune migration ; le premier démarrage crée seulement les clés

journal() { echo "[deployer] $*"; }
echec() { journal "ÉCHEC : $*"; exit 1; }

cd "$DOSSIER"
mkdir -p "$ETAT"

# Un seul déploiement à la fois : un réveil pendant un déploiement ne fait rien
# (la minuterie ou le webhook suivant reprendront s'il reste quelque chose à faire).
exec 9>/run/lock/phineas-deployer.lock
flock -n 9 || { journal "Déploiement déjà en cours : rien à faire."; exit 0; }

# Le fichier de réveil (créé par le webhook) a fait son travail : le retirer évite de relancer en boucle.
rm -f /run/phineas-reveil/reveil

# --- Arguments ---------------------------------------------------------------------------------
cible="" forcer=false essai_echec=false tag_demande=false
while [[ $# -gt 0 ]]; do
    case $1 in
        --tag) cible=${2:-}; tag_demande=true; shift 2 ;;
        --forcer) forcer=true; shift ;;
        --essai-echec) essai_echec=true; shift ;;
        *) echec "argument inconnu : $1 (voir l'en-tête du script)" ;;
    esac
done

# --- Configuration -----------------------------------------------------------------------------
[[ -r /etc/phineas/deployer.env ]] || echec "/etc/phineas/deployer.env manquant (jeton GitLab, voir README)."
# shellcheck source=/dev/null
source /etc/phineas/deployer.env
[[ -n ${JETON_GITLAB:-} ]] || echec "JETON_GITLAB vide dans /etc/phineas/deployer.env."
[[ -r .env ]] || echec "$DOSSIER/.env manquant (copie de .env.example, voir README)."

ip_tailscale=$(sed -n 's/^IP_TAILSCALE=//p' .env | tail -n 1)
[[ -n $ip_tailscale ]] || echec "IP_TAILSCALE absent de .env."

# Lit un secret de .env sans charger tout le fichier dans l'environnement du script.
lire_env() { sed -n "s/^$1=//p" .env | tail -n 1; }

actuel=$(cat "$ETAT/tag-actuel" 2>/dev/null || true)
# CI-6 : version en ligne du serveur d'identité ; différente de tag-actuel après un --tag antérieur à CI-6.
identite_actuel=$(cat "$ETAT/tag-identite" 2>/dev/null || true)

# --- 1. SHA cible ------------------------------------------------------------------------------
if [[ -z $cible ]]; then
    reponse=$(curl -fsS --max-time 20 --header "PRIVATE-TOKEN: $JETON_GITLAB" \
        "$API/pipelines?ref=dev&status=success&per_page=1") \
        || echec "API GitLab injoignable ou jeton refusé."
    cible=$(python3 -c 'import json,sys; d=json.load(sys.stdin); print(d[0]["sha"] if d else "")' <<< "$reponse")
fi

# Un SHA complet de 40 caractères hexadécimaux, rien d'autre : il finit dans un nom d'image et de fichier.
[[ $cible =~ ^[0-9a-f]{40}$ ]] || echec "SHA invalide : « $cible »."

if [[ $cible == "$actuel" && $forcer == false ]]; then
    journal "Déjà à jour (${cible:0:8})."
    exit 0
fi
affiche_actuel=${actuel:0:8}
journal "Déploiement de ${cible:0:8} (actuel : ${affiche_actuel:-aucun})."

# --- 2. Image ----------------------------------------------------------------------------------
# Tirée avant de toucher à quoi que ce soit : si elle n'existe pas (pipeline sans job image:dev),
# la version en ligne reste en place.
docker pull --quiet "$IMAGE:$cible" > /dev/null || echec "image $IMAGE:$cible introuvable dans le registre."

# CI-6 : image du serveur d'identité, tirée elle aussi avant de toucher à quoi que ce soit.
# Absente pour un SHA antérieur à CI-6 : tolérée seulement avec --tag (retour arrière choisi à la main) ;
# le serveur d'identité reste alors sur sa version. Sans --tag, le pipeline réussi l'a forcément publiée.
deployer_identite=true
if ! docker pull --quiet "$IMAGE_IDENTITE:$cible" > /dev/null 2>&1; then
    [[ $tag_demande == true ]] || echec "image $IMAGE_IDENTITE:$cible introuvable dans le registre."
    deployer_identite=false
    journal "Pas d'image du serveur d'identité pour ${cible:0:8} (antérieur à CI-6) : identite reste sur ${identite_actuel:0:8}."
fi

# Les commandes compose ci-dessous ont besoin de TAG ; la valeur importe peu tant que l'app ne change pas.
export TAG=${actuel:-$cible}

# --- 3. SQL Server, base et login de l'application --------------------------------------------
docker compose up -d --wait sqlserver || echec "SQL Server ne démarre pas (sudo ./dc logs sqlserver)."

# Le mot de passe de sa n'apparaît sur aucune ligne de commande : sqlcmd le lit dans SQLCMDPASSWORD,
# copié de l'environnement du conteneur. init.sql lit MDP_APP, passé à docker compose exec.
sql_sa() {
    docker compose exec -T -e "MDP_APP=${MDP_APP:-}" sqlserver \
        sh -c 'SQLCMDPASSWORD="$MSSQL_SA_PASSWORD" /opt/mssql-tools18/bin/sqlcmd -S localhost -U sa -C -b -r1 "$@"' sh "$@"
}

MDP_APP=$(lire_env APP_DB_PASSWORD)
[[ -n $MDP_APP ]] || echec "APP_DB_PASSWORD absent de .env."
# -r1 (dans sql_sa) envoie les erreurs sur stderr : on ne masque que les messages d'information.
sql_sa -i /init/init.sql > /dev/null || echec "initialisation de la base ou du login phineas_app."
unset MDP_APP

# --- 4. Sauvegarde avant migration -------------------------------------------------------------
# Toujours faite : la base est petite (données fictives) et l'image peut contenir une migration.
fichier="phineas-$(date +%Y%m%d-%H%M%S)-avant-${cible:0:8}.bak"
sql_sa -Q "BACKUP DATABASE [Phineas] TO DISK = N'/var/opt/mssql/backup/$fichier' WITH COMPRESSION, CHECKSUM, INIT" > /dev/null \
    || echec "sauvegarde de la base."
journal "Sauvegarde : $SAUVEGARDES/$fichier"

# --- 5. Nouvelle version et vérification -------------------------------------------------------
sante() {
    local fin=$((SECONDS + DELAI_SANTE))
    while ((SECONDS < fin)); do
        # X-Forwarded-Proto : comme derrière Caddy, sans redirection vers HTTPS.
        if curl -fsS --max-time 5 --header "X-Forwarded-Proto: https" \
            "http://$ip_tailscale:8080/sante" > /dev/null 2>&1; then
            return 0
        fi
        sleep 5
    done
    return 1
}

demarrer() {
    TAG=$1 docker compose up -d --no-deps app
}

# CI-6 : le document de découverte répond, avec l'émetteur public. L'en-tête Host est celui que Caddy
# transmet : un émetteur en http:// (ASPNETCORE_FORWARDEDHEADERS_ENABLED absent) ferait refuser
# tous les jetons par l'application ; on le détecte ici plutôt qu'au téléphone.
sante_identite() {
    local fin=$((SECONDS + DELAI_IDENTITE)) document
    while ((SECONDS < fin)); do
        if document=$(curl -fsS --max-time 5 --header "X-Forwarded-Proto: https" \
            --header "Host: ${EMETTEUR_IDENTITE#https://}" \
            "http://$ip_tailscale:8081/.well-known/openid-configuration" 2>/dev/null) \
            && python3 -c 'import json,sys; sys.exit(json.load(sys.stdin).get("issuer") != sys.argv[1])' \
                "$EMETTEUR_IDENTITE" <<< "$document"; then
            return 0
        fi
        sleep 3
    done
    return 1
}

demarrer_identite() {
    TAG=$1 docker compose up -d --no-deps identite
}

# Rétablit la version précédente de l'application, puis celle du serveur d'identité s'il a été remplacé.
retour_arriere() {
    if [[ -n $actuel ]]; then
        journal "Retour à ${actuel:0:8}. Si $cible a appliqué une migration incompatible,"
        journal "restaurez la sauvegarde $fichier (voir README, « Restaurer une sauvegarde »)."
        demarrer "$actuel" && sante && journal "Version précédente rétablie : ${actuel:0:8}." \
            || journal "La version précédente ne répond pas non plus : intervention nécessaire."
    else
        journal "Premier déploiement : aucune version précédente à rétablir."
    fi

    # CI-6
    if [[ $identite_remplace == true ]]; then
        if [[ -n $identite_actuel ]]; then
            demarrer_identite "$identite_actuel" && sante_identite \
                && journal "Serveur d'identité rétabli : ${identite_actuel:0:8}." \
                || journal "Le serveur d'identité précédent ne répond pas non plus : intervention nécessaire."
        else
            journal "Premier déploiement du serveur d'identité : arrêté."
            TAG=$cible docker compose stop identite || true
        fi
    fi
}

identite_remplace=false

if [[ $essai_echec == true ]]; then
    # Adresse http refusée par Qr:UrlPublique (ValidateOnStart) : l'application s'arrête au démarrage.
    journal "Essai du retour arrière : $cible démarre volontairement avec une configuration invalide."
    QR_URL_PUBLIQUE=http://essai-echec-volontaire.invalid demarrer "$cible" \
        || echec "docker compose n'a pas pu démarrer $cible."
else
    demarrer "$cible" || echec "docker compose n'a pas pu démarrer $cible."
fi

if ! sante; then
    journal "/sante ne répond pas après ${DELAI_SANTE} s. Dernières lignes de l'application :"
    TAG=$cible docker compose logs --no-color --tail 40 app || true
    retour_arriere
    exit 1
fi

# CI-6 : serveur d'identité, après /sante (migrations appliquées, comptes amorcés).
if [[ $deployer_identite == true ]]; then
    identite_remplace=true
    demarrer_identite "$cible" || { retour_arriere; echec "docker compose n'a pas pu démarrer identite $cible."; }
    if ! sante_identite; then
        journal "Le serveur d'identité ne répond pas après ${DELAI_IDENTITE} s (ou émetteur ≠ $EMETTEUR_IDENTITE) :"
        TAG=$cible docker compose logs --no-color --tail 40 identite || true
        retour_arriere
        exit 1
    fi
    echo "$cible" > "$ETAT/tag-identite"
fi

echo "$cible" > "$ETAT/tag-actuel"
printf '%s %s %s\n' "$(date --iso-8601=seconds)" "$cible" "$fichier" >> "$ETAT/historique"
journal "En ligne : ${cible:0:8}."

# --- 6. Ménage -----------------------------------------------------------------------------------
# Sauvegardes : les plus récentes seulement.
find "$SAUVEGARDES" -maxdepth 1 -name 'phineas-*.bak' -printf '%T@ %p\n' | sort -rn \
    | tail -n +$((SAUVEGARDES_GARDEES + 1)) | cut -d' ' -f2- | xargs -r rm -f --

# Images : celles des derniers déploiements (retour arrière rapide), les autres sont retirées.
gardees=$(awk '{print $2}' "$ETAT/historique" | tac | awk '!vu[$0]++' | head -n "$IMAGES_GARDEES")
docker images --format '{{.Tag}}' "$IMAGE" | while read -r etiquette; do
    grep -qx "$etiquette" <<< "$gardees" || docker rmi "$IMAGE:$etiquette" > /dev/null 2>&1 || true
done

# CI-6 : mêmes étiquettes pour le serveur d'identité, plus sa version en ligne (si un --tag l'a laissée à part).
gardees_identite=$(printf '%s\n%s\n' "$gardees" "$(cat "$ETAT/tag-identite" 2>/dev/null || true)")
docker images --format '{{.Tag}}' "$IMAGE_IDENTITE" | while read -r etiquette; do
    grep -qx "$etiquette" <<< "$gardees_identite" || docker rmi "$IMAGE_IDENTITE:$etiquette" > /dev/null 2>&1 || true
done

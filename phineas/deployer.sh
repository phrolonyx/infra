#!/usr/bin/env bash
# Staging de Phineas (CI-4) : déploie sur void la dernière image de dev dont le pipeline a réussi.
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
# Étapes : SHA cible → image tirée → SQL Server prêt → base et login vérifiés → sauvegarde
# → nouvelle version → /sante. Si /sante échoue, retour à la version précédente.

set -euo pipefail

readonly DOSSIER=/srv/infra/phineas
readonly ETAT=/var/lib/phineas
readonly SAUVEGARDES=/srv/sauvegardes/phineas
readonly API="https://git.dti.crosemont.quebec/api/v4/projects/ksolhtalab%2Fphineas-web3"
readonly IMAGE="git.dti.crosemont.quebec:5050/ksolhtalab/phineas-web3"
readonly SAUVEGARDES_GARDEES=10
readonly IMAGES_GARDEES=3
readonly DELAI_SANTE=180   # secondes : migrations et amorçage s'exécutent avant que /sante réponde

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
cible="" forcer=false essai_echec=false
while [[ $# -gt 0 ]]; do
    case $1 in
        --tag) cible=${2:-}; shift 2 ;;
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

if [[ $essai_echec == true ]]; then
    # Adresse http refusée par Qr:UrlPublique (ValidateOnStart) : l'application s'arrête au démarrage.
    journal "Essai du retour arrière : $cible démarre volontairement avec une configuration invalide."
    QR_URL_PUBLIQUE=http://essai-echec-volontaire.invalid demarrer "$cible" \
        || echec "docker compose n'a pas pu démarrer $cible."
else
    demarrer "$cible" || echec "docker compose n'a pas pu démarrer $cible."
fi

if sante; then
    echo "$cible" > "$ETAT/tag-actuel"
    printf '%s %s %s\n' "$(date --iso-8601=seconds)" "$cible" "$fichier" >> "$ETAT/historique"
    journal "En ligne : ${cible:0:8}."
else
    journal "/sante ne répond pas après ${DELAI_SANTE} s. Dernières lignes de l'application :"
    TAG=$cible docker compose logs --no-color --tail 40 app || true
    if [[ -n $actuel ]]; then
        journal "Retour à ${actuel:0:8}. Si $cible a appliqué une migration incompatible,"
        journal "restaurez la sauvegarde $fichier (voir README, « Restaurer une sauvegarde »)."
        demarrer "$actuel" && sante && journal "Version précédente rétablie : ${actuel:0:8}." \
            || journal "La version précédente ne répond pas non plus : intervention nécessaire."
    else
        journal "Premier déploiement : aucune version précédente à rétablir."
    fi
    exit 1
fi

# --- 6. Ménage -----------------------------------------------------------------------------------
# Sauvegardes : les plus récentes seulement.
find "$SAUVEGARDES" -maxdepth 1 -name 'phineas-*.bak' -printf '%T@ %p\n' | sort -rn \
    | tail -n +$((SAUVEGARDES_GARDEES + 1)) | cut -d' ' -f2- | xargs -r rm -f --

# Images : celles des derniers déploiements (retour arrière rapide), les autres sont retirées.
gardees=$(awk '{print $2}' "$ETAT/historique" | tac | awk '!vu[$0]++' | head -n "$IMAGES_GARDEES")
docker images --format '{{.Tag}}' "$IMAGE" | while read -r etiquette; do
    grep -qx "$etiquette" <<< "$gardees" || docker rmi "$IMAGE:$etiquette" > /dev/null 2>&1 || true
done

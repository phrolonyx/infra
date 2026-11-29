#!/usr/bin/env bash
# Staging de Phineas : débloque les comptes démo (*.demo@phineas.test) sans toucher aux autres comptes.
#
#   sudo /srv/infra/phineas/debloquer-demo.sh            # complet : mot de passe, 2FA, verrou, activation
#   sudo /srv/infra/phineas/debloquer-demo.sh --verrou   # verrou seulement (5 essais ratés, SEC-1), sans redémarrage
#
# Complet : remet les comptes démo dans l'état de l'amorçage. PasswordHash est vidé puis l'application
# redémarre : l'amorçage (Development ou Staging) repose le mot de passe et la clé 2FA du .env,
# comme décrit dans docs/guides/guide-staging.md §6. L'application est indisponible ~10 s ;
# la base, l'image et le serveur d'identité ne changent pas (pas de sauvegarde ni de déploiement).
# Pour les cas : mot de passe changé, compte verrouillé, 2FA activée ou réinitialisée, compte désactivé,
# mot de passe temporaire imposé par un directeur (SEC-10).

set -euo pipefail

readonly DOSSIER=/srv/infra/phineas
readonly DELAI_SANTE=180   # secondes : l'amorçage s'exécute avant que /sante réponde
readonly COMPTES="Email LIKE N'%.demo@phineas.test'"

journal() { echo "[debloquer-demo] $*"; }
echec() { journal "ÉCHEC : $*"; exit 1; }

[[ $EUID -eq 0 ]] || echec "à lancer avec sudo."

mode=complet
case ${1:-} in
    "") ;;
    --verrou) mode=verrou ;;
    *) echec "argument inconnu : $1 (voir l'en-tête du script)" ;;
esac

cd "$DOSSIER"
[[ -r .env ]] || echec "$DOSSIER/.env manquant."
ip_tailscale=$(sed -n 's/^IP_TAILSCALE=//p' .env | tail -n 1)
[[ -n $ip_tailscale ]] || echec "IP_TAILSCALE absent de .env."

# Même étiquette que la version en ligne : docker compose en a besoin pour lire compose.yaml.
TAG=$(cat /var/lib/phineas/tag-actuel 2>/dev/null) || echec "/var/lib/phineas/tag-actuel absent (aucun déploiement ?)."
export TAG

# La requête passe par une variable d'environnement du conteneur : aucune apostrophe à imbriquer,
# et le mot de passe de sa reste dans le conteneur (comme sql_sa dans deployer.sh).
# -I : QUOTED_IDENTIFIER ON. sqlcmd le laisse à OFF par défaut, et SQL Server refuse alors toute
# modification d'AspNetUsers, qui a un index filtré (UserNameIndex) : erreur 1934.
sql() {
    docker compose exec -T -e "REQUETE=$1" sqlserver \
        sh -c 'SQLCMDPASSWORD="$MSSQL_SA_PASSWORD" /opt/mssql-tools18/bin/sqlcmd -S localhost -U sa -C -d Phineas -b -r1 -I -Q "$REQUETE"'
}

if [[ $mode == verrou ]]; then
    # Comptes actifs seulement : un compte désactivé (SEC-5) est verrouillé sans fin, volontairement.
    sql "SET NOCOUNT OFF; UPDATE AspNetUsers SET AccessFailedCount = 0, LockoutEnd = NULL WHERE $COMPTES AND EstActif = 1;" \
        || echec "requête SQL."
    journal "Verrous retirés. Aucun redémarrage nécessaire."
    exit 0
fi

# Complet. EstActif et DoitChangerMotDePasse : un compte démo n'est jamais désactivé ni soumis au
# mot de passe temporaire. TwoFactorEnabled = 0 : le conseiller et le mécanicien démo n'ont pas de 2FA ;
# l'amorçage la réactive aussitôt pour les deux directeurs, avec la clé du .env (Amorcage.PreparerCles2FAAsync).
# SecurityStamp neuf : les sessions ouvertes sur ces comptes se ferment.
sql "SET NOCOUNT OFF; UPDATE AspNetUsers SET PasswordHash = NULL, AccessFailedCount = 0, LockoutEnd = NULL, EstActif = 1, DoitChangerMotDePasse = 0, TwoFactorEnabled = 0, SecurityStamp = CONVERT(nvarchar(36), NEWID()) WHERE $COMPTES;" \
    || echec "requête SQL."

journal "Redémarrage de l'application (amorçage des comptes démo)…"
docker compose restart app > /dev/null || echec "redémarrage de app (sudo ./dc logs app)."

fin=$((SECONDS + DELAI_SANTE))
until curl -fsS --max-time 5 --header "X-Forwarded-Proto: https" "http://$ip_tailscale:8080/sante" > /dev/null 2>&1; do
    ((SECONDS < fin)) || echec "/sante ne répond pas après ${DELAI_SANTE} s (sudo ./dc logs --tail 40 app)."
    sleep 3
done

journal "Comptes démo débloqués : mots de passe et clés 2FA du .env rétablis."

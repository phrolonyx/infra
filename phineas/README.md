# Staging de Phineas (void)

Projet de session Phineas (cégep, GitLab `ksolhtalab/phineas-web3`), issues CI-3, CI-4 et CI-6.

```
GitLab (pipeline de dev) ──2 images──▶ registre git.dti.crosemont.quebec:5050
          │ webhook (réveil seulement)                    ▲ void tire les images
          ▼                                               │
Internet ─▶ Caddy (phrolonyx) ─▶ Tailscale ─▶ void :8080 (app)   :8081 (identite)   :9000 (receveur)
```

- `https://phineas.phrolonyx.com` → `app` (Phineas.Web) ; `https://identite.phrolonyx.com` → `identite` (Phineas.Identity, serveur OIDC de React, CI-6).

- **Aucun code n'est poussé vers un serveur.** void demande à l'API GitLab le dernier pipeline réussi sur `dev`, puis tire les images `phineas-web3:<sha>` et `phineas-web3/identite:<sha>` (même SHA).
- Réveil : le webhook GitLab (*Pipeline events*) crée `/run/phineas-reveil/reveil`, que surveille `phineas-deployer.path`. Une minuterie relance la vérification toutes les 15 minutes.
- Données fictives seulement : aucune vraie donnée personnelle dans le staging.

## Fichiers

| Fichier | Rôle |
|---|---|
| `compose.yaml` | SQL Server, l'application et le serveur d'identité (durcis : lecture seule, aucune capacité, ports sur l'adresse Tailscale seulement) |
| `.env.example` | Modèle des secrets : copie en `.env`, droits 0600, jamais commitée |
| `deployer.sh` | Un déploiement : SHA cible, images, base et login, sauvegarde, nouvelle version, `/sante`, serveur d'identité (document de découverte et émetteur), retour arrière des deux |
| `debloquer-demo.sh` | Remet les comptes démo dans l'état de l'amorçage (mot de passe, 2FA, verrou, activation) ; `--verrou` : verrou seulement |
| `dc` | `docker compose` avec l'étiquette déployée : `sudo ./dc ps`, `sudo ./dc logs -f app`, `sudo ./dc logs -f identite` |
| `sql/init.sql` | Base `Phineas` et login `phineas_app` (db_owner de cette base seulement) |
| `webhook/hooks.yaml` | Receveur du webhook (paquet `webhook`) |
| `systemd/` | Service et déclencheurs du déploiement, receveur du webhook |

Hors du dépôt, sur void :

| Chemin | Contenu | Droits |
|---|---|---|
| `/srv/infra/phineas/.env` | secrets de l'application et de SQL Server | root, 0600 |
| `/etc/phineas/deployer.env` | `JETON_GITLAB` : jeton d'accès de projet, `read_api` + `read_registry` | root, 0600 |
| `/etc/phineas/webhook.env` | `JETON_WEBHOOK` : jeton secret du webhook GitLab | root, 0600 |
| `/var/lib/phineas/` | `tag-actuel`, `tag-identite` (version en ligne du serveur d'identité), `historique`, `dp-keys/` (clés de session de l'application, UID 1654) | root |
| `/var/lib/phineas/identite/` | `cles/` (clés de signature des jetons, Duende) et `protection/` (clés de protection des données, qui chiffrent aussi `cles/`) | UID 1654, 0700 |
| `/srv/sauvegardes/phineas/` | sauvegardes `.bak` (les 10 dernières) | UID 10001 (mssql) |
| `/root/.docker/config.json` | connexion au registre (`docker login`) | root |

## Installation (une fois)

```bash
# Dossiers
sudo install -d -o 10001 -g 0 -m 0750 /srv/sauvegardes/phineas
sudo install -d -m 0755 /var/lib/phineas
sudo install -d -o 1654 -g 1654 -m 0700 /var/lib/phineas/dp-keys
# CI-6 : clés du serveur d'identité. Sans elles, chaque déploiement invalide jetons et sessions de React.
sudo install -d -o 1654 -g 1654 -m 0700 /var/lib/phineas/identite/cles /var/lib/phineas/identite/protection
sudo install -d -m 0700 /etc/phineas
sudo install -d -o 1654 -g 1654 -m 0700 /srv/donnees/phineas/documents

# Les ports 8080 et 8081 sont liés à l'adresse Tailscale : au démarrage, Docker peut passer avant Tailscale.
echo 'net.ipv4.ip_nonlocal_bind = 1' | sudo tee /etc/sysctl.d/90-phineas.conf && sudo sysctl --system

# Secrets (valeurs : voir .env.example)
sudo install -m 600 -o root -g root .env.example .env && sudoedit .env
sudo install -m 600 /dev/null /etc/phineas/deployer.env && sudoedit /etc/phineas/deployer.env    # JETON_GITLAB=…
sudo install -m 600 /dev/null /etc/phineas/webhook.env && sudoedit /etc/phineas/webhook.env      # JETON_WEBHOOK=…

# Registre (nom d'utilisateur : le bot du jeton, project_<n>_bot_<…>)
sudo docker login git.dti.crosemont.quebec:5050 -u <bot>

# Receveur du webhook
sudo apt install webhook

# Unités systemd (à recopier après chaque modification dans systemd/)
sudo cp systemd/phineas-* /etc/systemd/system/ && sudo systemctl daemon-reload
sudo systemctl enable --now phineas-reveil.service phineas-deployer.path phineas-deployer.timer
```

L'horloge doit être synchronisée (2FA, et validité des jetons) : `timedatectl` doit afficher `System clock synchronized: yes`.

Politique Tailscale : `tag:serveur` (phrolonyx) → void, `tcp:8080`, `tcp:8081` et `tcp:9000` seulement.

## Exploitation

| Je veux… | Commande |
|---|---|
| Déployer maintenant | `sudo systemctl start phineas-deployer` |
| Suivre un déploiement | `journalctl -u phineas-deployer -f` |
| Version en ligne | `cat /var/lib/phineas/tag-actuel` ; serveur d'identité : `cat /var/lib/phineas/tag-identite` ; historique : `cat /var/lib/phineas/historique` |
| Revenir à une version | `sudo /srv/infra/phineas/deployer.sh --tag <sha>` (antérieure à CI-6 : seule l'application change, le serveur d'identité reste en place) |
| Journaux de l'application | `sudo ./dc logs -f app` |
| Journaux du serveur d'identité | `sudo ./dc logs -f identite` |
| Le serveur d'identité répond ? | `curl -s https://identite.phrolonyx.com/.well-known/openid-configuration \| jq -r .issuer` → `https://identite.phrolonyx.com` |
| Suspendre les déploiements | `sudo systemctl stop phineas-deployer.path phineas-deployer.timer` |
| Débloquer les comptes démo | Verrou (5 essais ratés) : `sudo ./debloquer-demo.sh --verrou` ; mot de passe ou 2FA changés, compte désactivé : `sudo ./debloquer-demo.sh` (redémarre app, ~10 s) |
| Tester le retour arrière | `sudo /srv/infra/phineas/deployer.sh --forcer --essai-echec` (environ 3 minutes) |

### Restaurer une sauvegarde

Un retour arrière ne défait pas une migration. Si la version précédente ne fonctionne pas avec le schéma actuel, on restaure la sauvegarde prise avant le déploiement fautif (nommée `…-avant-<sha>.bak`). Les données saisies depuis sont perdues.

```bash
sudo systemctl stop phineas-deployer.path phineas-deployer.timer
# Le serveur d'identité lit la même base : RESTORE exige qu'aucune autre connexion ne reste ouverte.
sudo ./dc stop app identite
sudo ./dc exec -T sqlserver sh -c 'SQLCMDPASSWORD="$MSSQL_SA_PASSWORD" /opt/mssql-tools18/bin/sqlcmd -S localhost -U sa -C -b -Q "RESTORE DATABASE [Phineas] FROM DISK = N'"'"'/var/opt/mssql/backup/<fichier>.bak'"'"' WITH REPLACE"'
sudo /srv/infra/phineas/deployer.sh --tag <sha de la version qui correspond à cette sauvegarde> --forcer
sudo systemctl start phineas-deployer.path phineas-deployer.timer
```

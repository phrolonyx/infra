# infra

Reverse proxy et services de phrolonyx.com.

- **Caddy** : point d'entrée unique (80/443), HTTPS automatique (Let's Encrypt)
- **Docker Compose** : chaque service rejoint le réseau `web` sans publier de port
- `site/` : landing page statique servie par Caddy
- `hz/` : hz lite, horodateur autonome en une page statique (hz.phrolonyx.com)
- `crm/` : démo du portail du centre communautaire (phrolonyx)
- `phineas/` : staging du projet Phineas, déployé sur **void** et publié par le Caddy de phrolonyx (voir `phineas/README.md`)

## Déploiement
    git pull
    docker compose up -d
    docker compose exec -w /etc/caddy caddy caddy reload   # après un changement du Caddyfile

Secrets du stack Caddy : `.env` à la racine (copie de `.env.example`, droits 0600).

-- Staging de Phineas : base et login de l'application. Exécuté par deployer.sh avant chaque
-- déploiement, en tant que sa. Idempotent. $(MDP_APP) vient d'une variable d'environnement.
SET NOCOUNT ON;

IF DB_ID(N'Phineas') IS NULL
    CREATE DATABASE [Phineas];
GO

-- Le mot de passe est réaligné sur .env à chaque exécution : le changer dans .env suffit.
IF SUSER_ID(N'phineas_app') IS NULL
    CREATE LOGIN [phineas_app] WITH PASSWORD = N'$(MDP_APP)', CHECK_POLICY = ON, DEFAULT_DATABASE = [Phineas];
ELSE
    ALTER LOGIN [phineas_app] WITH PASSWORD = N'$(MDP_APP)';
GO

USE [Phineas];
IF USER_ID(N'phineas_app') IS NULL
    CREATE USER [phineas_app] FOR LOGIN [phineas_app];
-- db_owner de cette base seulement : il applique les migrations (MigrateAsync), sans droit sur le serveur.
IF IS_ROLEMEMBER(N'db_owner', N'phineas_app') = 0
    ALTER ROLE [db_owner] ADD MEMBER [phineas_app];
GO

-- ════════════════════════════════════════════════════════════════════════
-- Configuración persistente del portal — v3.3.131.
--
-- Nació por un solo motivo: el SECRETO CON EL QUE SE FIRMAN LOS TOKENS DE
-- SESIÓN necesita un lugar que sea (a) el mismo para todos los pods y (b)
-- estable entre redeploys. El env del chart no lo garantizaba: cada vez que
-- rotaba, la firma HMAC de todos los tokens emitidos dejaba de validar → 401
-- → el portal sacaba de sesión a TODO EL MUNDO, admins incluidos, a mitad de
-- la jornada. Ver el comentario largo en AuthService.token_secret.
--
-- ⚠️ MOTOR: MergeTree, NO ReplacingMergeTree — a propósito.
-- La tabla es append-only y el portal lee la fila MÁS ANTIGUA de cada clave
-- ("el primero que escribe gana", ver QueriesService::Q_CONFIG_GET). Con
-- ReplacingMergeTree, un merge en background se quedaría con la fila más
-- NUEVA y el secreto cambiaría solo → otra vez todos afuera. Ese es
-- exactamente el bug que esta tabla existe para evitar.
--
-- Consecuencia buscada: un INSERT accidental sobre una clave ya escrita no
-- tiene ningún efecto. Para rotar un secreto a propósito hay que borrar la
-- fila vieja (ALTER TABLE ... DELETE WHERE clave = '...'), y eso obliga a que
-- todos vuelvan a iniciar sesión una vez. Es una decisión consciente, no un
-- accidente de un deploy.
--
-- Permisos: el usuario del portal tiene CREATE/INSERT/SELECT, así
-- que el propio portal crea la tabla al arrancar si no existe. Este archivo
-- queda como fuente de verdad del esquema y para correrlo a mano:
--
--   curl -sS --fail-with-body "https://clickhouse.picap.io:8443/?database=picapmongoprod" \
--     --user USUARIO --data-binary @db/clickhouse/dashboard_config.sql
--
-- Si la tabla no existe y no se puede crear, AuthService degrada con gracia:
-- cae a secret_key_base y el portal sigue funcionando igual que antes.
-- ════════════════════════════════════════════════════════════════════════
CREATE TABLE IF NOT EXISTS picapmongoprod.dashboard_config
(
    clave       String,                    -- ej. 'token_secret'
    valor       String,                    -- el valor crudo (secretos: 64 hex)
    nota        String   DEFAULT '',       -- de dónde salió, para auditoría
    actualizado DateTime DEFAULT now()
)
ENGINE = MergeTree
ORDER BY (clave, actualizado);

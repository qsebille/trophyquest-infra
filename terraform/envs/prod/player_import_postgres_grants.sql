\set ON_ERROR_STOP on

BEGIN;

GRANT USAGE ON SCHEMA app TO :"web_service_role", :"psn_fetcher_role";
GRANT SELECT, INSERT, UPDATE ON app.player_import TO :"web_service_role";
GRANT SELECT, INSERT ON app.player_import_requester TO :"web_service_role";
GRANT SELECT (id, online_id, status, expires_at, attempts),
    UPDATE (status, attempts, player_id) ON app.player_import TO :"psn_fetcher_role";

COMMIT;

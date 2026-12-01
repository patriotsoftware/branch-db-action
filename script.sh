#!/bin/bash

# This script deletes, creates or recreates a branch database.
set -e

SECRET_ID="BuildUserDatabaseConnectionSettings"
if [ $DB_CLUSTER = "Service" ];  then
    SECRET_ID="ServiceBuildUserDatabaseConnectionSettings"
fi

get_database_connection_settings() {
    SECRET=$(aws secretsmanager get-secret-value --secret-id $1)

    SECRET_VALUE=$(echo $SECRET | jq -r '.SecretString')
    DBUSERNAME=$(echo $SECRET_VALUE | jq -r '.username')
    DBPASSWORD=$(echo $SECRET_VALUE | jq -r '.password')
    DBHOST=$(echo $SECRET_VALUE | jq -r '.host')
    DBPORT=$(echo $SECRET_VALUE | jq -r '.port')

    DBURL="jdbc:postgresql://${DBHOST}:${DBPORT}/${DATABASE}"

    export PGPASSWORD=$DBPASSWORD
}

drop_triggers() {
    # Remove the triggers copied from the source database that publish DB events
    # and block deletes/truncates. All other triggers are left in place.
    psql -h $DBHOST -U $DBUSERNAME -d $DATABASE -b -c "DO \$\$
DECLARE
    trigger_record record;
BEGIN
    FOR trigger_record IN
        SELECT t.tgname, n.nspname, c.relname
        FROM pg_trigger t
        JOIN pg_class c ON c.oid = t.tgrelid
        JOIN pg_namespace n ON n.oid = c.relnamespace
        WHERE NOT t.tgisinternal
        AND t.tgparentid = 0 -- partition clones are dropped with their parent's trigger
        AND t.tgname IN ('on_data_change', 'zz_dml_guard_delete', 'zz_dml_guard_truncate')
    LOOP
        EXECUTE format('DROP TRIGGER %I ON %I.%I', trigger_record.tgname, trigger_record.nspname, trigger_record.relname);
    END LOOP;
END
\$\$;"
}

dump_source_db() {
    pg_dump --exclude-table-data=audit.audit_log_* --exclude-table-data=audit.page_view_* --exclude-table-data=report.content_security_policy --exclude-table=public.data_change_staging* --disable-triggers --no-owner --no-privileges -h $DBHOST -U $DBUSERNAME -d $SOURCE_DB "$@"
}

database_is_primary() {
    psql -qtAX -h $DBHOST -d postgres -U $DBUSERNAME -c "SELECT EXISTS(SELECT 1 AS result FROM pg_database WHERE datname = '$DATABASE' AND shobj_description( oid, 'pg_database') = 'primary');"
}

get_database_connection_settings $SECRET_ID

if [ $ACTION = "Delete" ]; then

    if [[ "$(database_is_primary)" = *"t"* ]]; then
        echo "Branch database name exists as a primary database. To prevent wiping out a primary db, No Database Deleted."
        exit 1
    fi

    echo "Deleting '$DATABASE' database.."

    psql -U $DBUSERNAME -h $DBHOST -d postgres -c "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = '${DATABASE}';"
    psql -U $DBUSERNAME -h $DBHOST -d postgres -c "DROP DATABASE \"${DATABASE}\";"
    psql -U $DBUSERNAME -h $DBHOST -d control_center -c "UPDATE log.branch_database SET deleted_on = NOW() WHERE database_name = '${DATABASE}' AND deleted_on IS NULL;"

    echo "'$DATABASE' database has been deleted."

elif [[ $ACTION = "Create" ]] || [[ $ACTION = "Recreate" ]]; then

    dbExists=$(psql -U $DBUSERNAME -h $DBHOST -d postgres -qtAX -c "SELECT EXISTS(SELECT 1 AS result FROM pg_database WHERE datname='$DATABASE');")
    dbPrimaryComment=$(database_is_primary)

    # set error to exit script and errors on any part of pipe to fail
    set -eo pipefail

    if [ $DATABASE = $SOURCE_DB ]; then
        echo "Source '$SOURCE_DB' and destination '$DATABASE' cannot be the same"
        exit 1
    elif [ $DATABASE = "patriot_pay" ]; then
        echo "db name set to patriot_pay no db change"
        exit 0
    elif [ $SOURCE_DB = "patriot_pay_prod_restore" ]; then
        echo "Source database cannot be patriot_pay_prod_restore. No Database Created."
        exit 1
    elif [ $DATABASE = "master" ]; then
        echo "Master Branch uses patriot_pay. No Database Created."
        exit 0
    elif [[ "$dbPrimaryComment" = *"t"* ]]; then
        echo "Branch database name exists as a primary database. To prevent wiping out a primary db, No Database Created."
        exit 1
    elif [[ "$dbExists" = *"f"* ]] || [[ $ACTION = "Recreate" ]]; then
        echo "$ACTION '$DATABASE' database, a copy of '$SOURCE_DB' database..."
        psql -h $DBHOST -U $DBUSERNAME -d postgres -c "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = '$DATABASE';"
        dropdb --if-exists -h $DBHOST -U $DBUSERNAME $DATABASE
        createdb --owner=dev_role -h $DBHOST -U $DBUSERNAME $DATABASE --template=template0 --lc-collate=en_US.utf8 --lc-ctype=en_US.utf8 --encoding=UTF-8
        # SET ROLE first so restored objects end up owned by dev_role.
        # pg_dump holds ACCESS SHARE locks on every source table until it exits, and through
        # a pipe it cannot exit before psql consumes its output. Post-data (indexes, constraints,
        # triggers) is captured in full before psql runs it, so no pg_dump is left holding those
        # locks while psql builds indexes, which would block migrations on the source database.
        { echo "SET ROLE dev_role;"; dump_source_db --section=pre-data --section=data; } | psql -h $DBHOST -U $DBUSERNAME -d $DATABASE -f - -b
        POST_DATA=$(dump_source_db --section=post-data)
        { echo "SET ROLE dev_role;"; printf '%s\n' "$POST_DATA"; } | psql -h $DBHOST -U $DBUSERNAME -d $DATABASE -f - -b
        drop_triggers
        psql -h $DBHOST -U $DBUSERNAME -d control_center -c "insert into log.branch_database (database_name, created_by_user, source_database) values ('$DATABASE', '$USERNAME', '$SOURCE_DB');" -b
        psql -h $DBHOST -U $DBUSERNAME -d $DATABASE -c "CREATE EVENT TRIGGER trigger_alter_ownership ON ddl_command_end when tag in ('CREATE TABLE', 'CREATE VIEW', 'CREATE MATERIALIZED VIEW', 'CREATE FUNCTION', 'CREATE INDEX') EXECUTE PROCEDURE db_admin.alter_ownership();" -b
        psql -h $DBHOST -U $DBUSERNAME -d $DATABASE -c "GRANT CREATE ON DATABASE \"$DATABASE\" TO dev_role, patriot_pay_deploy_user;" -b

        echo "Database created."
    fi
fi

/*
 * This trigger maintains the state of logical replication slots used to feed
 * changes made in WAL to pg_ctblmgr forked processes.
 */

CREATE OR REPLACE FUNCTION @extschema@.fn_manage_publication()
RETURNS TRIGGER AS
 $_$
BEGIN
    IF( TG_OP = 'UPDATE' ) THEN
        IF(
                NEW.definition IS NOT DISTINCT FROM OLD.definition
            AND NEW.namespace IS NOT DISTINCT FROM OLD.namespace
            AND NEW.name IS NOT DISTINCT FROM OLD.name
            AND NEW.indexes::VARCHAR IS NOT DISTINCT FROM OLD.indexes::VARCHAR
          ) THEN
            -- Avoid dummy updates
            RETURN NEW;
        END IF;

        IF(
                NEW.namespace IS DISTINCT FROM OLD.namespace
             OR NEW.name IS DISTINCT FROM OLD.name
          ) THEN
            /* Prevent renaming of a resource, this would change the replication slot name
               and detach the worker from its WAL source */
            RAISE EXCEPTION 'Cannot rename a replication slot for %.% - you'
                            ' need to drop this object then create it',
                            NEW.namespace,
                            NEW.name;
        END IF;

        IF( NEW.unique_index::VARCHAR IS DISTINCT FROM OLD.unique_index::VARCHAR AND NEW.definition IS NOT DISTINCT FROM OLD.definition ) THEN
            -- Only fire index update in a transaction iff we're not also updating the definiton. We'll let the worker handle definition mediated updates to avoid a deadlock block party
            EXECUTE 'DROP INDEX IF EXISTS "ix_' || OLD.name || '"';
            EXECUTE 'CREATE UNIQUE INDEX "ix_' || NEW.name || '" ON "' || NEW.namespace || '"."' || NEW.name || '" ( ' || array_to_string( NEW.unique_index, ',' ) || ')';
        END IF;

        IF( NEW.not_null_unique::VARCHAR IS DISTINCT FROM OLD.not_null_unique::VARCHAR AND NEW.definition IS NOT DISTINCT FROM OLD.definition ) THEN
            EXECUTE 'DROP INDEX IF EXISTS "ix_null' || OLD.name || '"';
            EXECUTE 'CREATE UNIQUE INDEX "ix_null"' || NEW.name || '" ON "' || NEW.namespace || '"."' || NEW.name || '" ( ' || array_to_string( NEW.not_null_unique, ',' ) || ')';
        END IF;

        PERFORM pg_notify(
            @extschema@.fn_get_maintenance_channel_name( NEW.namespace, NEW.name ),
            'definition_change'
        );
    ELSIF( TG_OP = 'DELETE' ) THEN
        DELETE FROM @extschema@.__pgctblmgr_repl_slot
              WHERE id = OLD.maintenance_object;
        RETURN OLD;
    END IF;

    INSERT INTO @extschema@.__pgctblmgr_repl_slot
                (
                    id,
                    maintenance_channel,
                    filter
                )
         VALUES
                (
                    NEW.maintenance_object,
                    @extschema@.fn_get_maintenance_channel_name(
                        NEW.namespace,
                        NEW.name
                    ),
                    @extschema@.fn_get_dependencies( NEW.maintenance_object )
                )
             ON CONFLICT ( id ) DO NOTHING;

    RETURN NEW;
END
 $_$
    LANGUAGE 'plpgsql' VOLATILE PARALLEL UNSAFE;

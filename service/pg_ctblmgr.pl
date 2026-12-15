#!/usr/bin/perl

use strict;
use warnings;
use utf8;

use DBI;
use Params::Validate qw( :all );
use Carp;
use Readonly;
use English qw( -no_match_vars );

use JSON::XS;
use IO::Select;
use IO::Handle;
use IO::Socket;
use Getopt::Std;
use Time::HiRes qw( gettimeofday tv_interval );
use POSIX qw( strftime setsid :sys_wait_h );
use File::Basename;

use Data::Dumper;

use FindBin;
use lib "$FindBin::Bin/lib";

use Util;
use ConfigManager;
use DB;
use QueryParser;
use Shm;
use XidService;

# DEV NOTES:
# - This can read queries but is relatively untested against all the possible
#   variations and expressiveness of SQL. Therefore, the simpler and less
#   deeply nested a query can be, the better. There are safety checks to
#   prevent bad queries from executing.
# - This requires, like matviews, that a unique expression exists on the table,
#   though this can support multiple unique indicies.
# enables holding past transactions open for a trailing XID chain we can use
# to lookup historic data

# Expressed in MS:
Readonly my $WS_KEY   => 17783313 + 1;
Readonly my $INT_MAX  => ( 2**53 );
our $OUTPUT_AUTOFLUSH = 1;
our $|                = 1;
our $SKIP_LOCK_CHECK  = 0;

## GLOBAL VARIABLES
$PARENT_PID    = $PROCESS_ID;
$LOG_FILE      = '';
$LOG_FH        = undef;
$DAEMONIZE     = 0;

my $xid_service_port;
my $xid_service_host;
my $got_sighup = 0;
my $xid_service_pid = 0;
my $TIME_BETWEEN_VACUUM = 86400;
my $LOOP_MAINT_LIMIT = 100;

sub connect_to_xid_service($$)
{
    my( $handle, $xid_client ) = validate_pos(
        @_,
        { type => OBJECT },
        { type => OBJECT | UNDEF },
    );

    if( defined( $xid_client ) )
    {
        $xid_client->shutdown( SHUT_RDWR );
        $xid_client->close();
    }

    unless( $ENABLE_FAST_DELETE )
    {
        _log( $LOG_LEVEL_INFO, "Xid service is disabled because fast delete is not enabled" );
    } # no xid service

    $xid_client = IO::Socket->new(
        Domain   => AF_INET,
        proto    => 'tcp',
        PeerPort => $xid_service_port,
        PeerHost => 'localhost'
    );

    if( !defined( $xid_client ) )
    {
        $xid_client = IO::Socket->new(
            Domain => AF_INET,
            proto  => 'tcp',
            PeerPort => $xid_service_port,
            PeerHost => $xid_service_host
        );

        if( !defined( $xid_client ) )
        {
            _log( $LOG_LEVEL_ERROR, "Failed to connect to xid service at $xid_service_host:$xid_service_port" );
        }
    }

    return $xid_client;
}

sub update_status($;$)
{
    my( $info_hash, $override_pid ) = validate_pos(
        @_,
        { type => HASHREF },
        { type => SCALAR, optional => 1 },
    );

    my $success = 0;
    my $target_pid = $PROCESS_ID;

    if( defined $override_pid && $PARENT_PID == $PROCESS_ID )
    {
        $target_pid = $override_pid
    }

    return 0 if( !defined( $info_hash ) );

    do_lock( $WS_KEY, $WRITE_LOCK );

    my $WORKER_STATUSES = readmem( $WS_KEY );

    if( defined( $WORKER_STATUSES ) )
    {
        my $targ = $WORKER_STATUSES->{$target_pid};

        foreach my $key( keys( %$info_hash ) )
        {
            next unless( defined( $info_hash->{$key} ) );
            $targ->{$key} = $info_hash->{$key};
        }

        if( $PROCESS_ID != $PARENT_PID )
        {
            $targ->{backend_pid} = $BACKEND_PID;
        }

        writemem( $WS_KEY, $WORKER_STATUSES );

        $success = 1;
    }
    else
    {
        $success = 0;
    }

    do_lock( $WS_KEY, $WRITE_UNLOCK );
    return $success;
}

sub _handle_sighup()
{
    my $process_name;

    if( $PROCESS_ID == $PARENT_PID )
    {
        $process_name = 'Parent process';
    }
    else
    {
        $process_name = 'Worker process';
    }

    if( $got_sighup )
    {
        _log( $LOG_LEVEL_INFO, "$process_name received SIGHUP while still processing previous SIGHUP, ignoring" );
        return;
    }

    $got_sighup = 1;

    _log( $LOG_LEVEL_INFO, "$process_name received SIGHUP" );

    return;
}

sub _terminate_sigint()
{
    # Wrapper to mask errors
    if( $PROCESS_ID == $PARENT_PID )
    {
        _log( $LOG_LEVEL_INFO, 'Parent process shutting down' );
    }
    else
    {
        _log( $LOG_LEVEL_INFO, 'Worker process shutting down' );
    }

    _terminate();
}

sub terminate_child_conns()
{
    my $handle = db_connect();
    my $WS_DATA;
    do_lock( $WS_KEY, $READ_LOCK );
    $WS_DATA = readmem( $WS_KEY );
    do_lock( $WS_KEY, $READ_UNLOCK );
    my $term_q = <<'END_SQL';
    SELECT pg_terminate_backend( pid )
      FROM pg_stat_activity
     WHERE pid = ?
END_SQL
    my $term_sth = $handle->prepare( $term_q );

    return unless( $term_sth );
    my $child_pids = [];
    foreach my $worker_pid( keys %$WS_DATA )
    {
        push( @$child_pids, $worker_pid );
        my $backend = $WS_DATA->{$worker_pid}->{backend_pid};

        if( $backend )
        {
            $term_sth->bind_param( 1, $backend );
            $term_sth->execute();
        }
    }

    _log( $LOG_LEVEL_DEBUG, "Child backends term'd, performing WAITPID" );
    foreach my $child_pid( @$child_pids )
    {
        my $loop = 0;
        my $st   = 1;
        while( $st > 0 )
        {
            $st = waitpid( $child_pid, WNOHANG );
            select( undef, undef, undef, 0.25 ) if( $loop > 2 );
            $loop++;
            _log( $LOG_LEVEL_INFO, "Still waiting for child $child_pid to terminate" ) if( $loop > 10 );
        }
        _log( $LOG_LEVEL_DEBUG, "Child $child_pid exited" );
    }

    return;
}

sub _terminate(;$$$)
{
    my( $package, $file, $line ) = validate_pos(
        @_,
        { type => SCALAR | UNDEF, optional => 1 },
        { type => SCALAR | UNDEF, optional => 1 },
        { type => SCALAR | UNDEF, optional => 1 },
    );

    if( $PROCESS_ID == $PARENT_PID )
    {
        #this is crucial to prevent running out of shm after crashes / term
        terminate_child_conns();
        unless( defined( $SKIP_SHM_CLEANUP ) && $SKIP_SHM_CLEANUP )
        {
            &do_shm_cleanup();
        }
    }

    if( @_ )
    {
        if( $file && $line )
        {
            CORE::die( $package, $file, $line );
        }
        else
        {
            CORE::die( @_ );
        }
    }

    exit( 0 );
}

$SIG{HUP}     = \&_handle_sighup;
$SIG{INT}     = \&_terminate_sigint;
$SIG{__DIE__} = \&_terminate;

sub shm_pre_cleanup()
{
    do_cleanup_key( $WS_KEY );
    return 1;
}

sub start_xid_service()
{
    if( $xid_service_pid )
    {
        _log( $LOG_LEVEL_ERROR, "XID Service (pid $xid_service_pid) died!" );
        waitpid( $xid_service_pid, WNOHANG );
        $xid_service_pid = 0;
    }
    else
    {
        _log( $LOG_LEVEL_ERROR, "XID service does not seem to be running, launching..." );
    }

    #my $parent_pid = $PROCESS_ID;

    $xid_service_pid = fork();
    if( defined( $xid_service_pid ) && $xid_service_pid == 0 )
    {
        xid_service_entry();
        exit( 0 );
    }
    elsif( defined( $xid_service_pid ) && $xid_service_pid > 0 )
    {
        _log( $LOG_LEVEL_INFO, "XID service launched with pid $xid_service_pid" );
        sleep( 1 );
    }

    return;
}

sub populate_worker_data($$)
{
    my( $handle, $WORKER_DATA ) = validate_pos(
        @_,
        { type => OBJECT },
        { type => HASHREF | UNDEF },
    );

    my $worker_data = get_worker_list( $handle );
    if( $worker_data )
    {
        foreach my $worker_entry( @$worker_data )
        {
            my $pk_maintenance_object = $worker_entry->{maintenance_object};
            $WORKER_DATA->{$pk_maintenance_object}->{hash} = $worker_entry->{hash};
            $WORKER_DATA->{$pk_maintenance_object}->{name} = $worker_entry->{name};
        }
    }
    else
    {
        # no workers yet
        return;
    }

    return $WORKER_DATA;
}

sub check_for_new_cache_tables($$)
{
    my( $current_workers, $new_workers ) = validate_pos(
        @_,
        { type => HASHREF | UNDEF },
        { type => HASHREF },
    );

    my $diff = {
        new    => {},
        change => {},
        old    => {},
    };

    foreach my $pk_mo( keys %$new_workers )
    {
        if( defined( $current_workers->{$pk_mo} ) )
        {
            if(
                  $current_workers->{$pk_mo}->{hash}
               eq $new_workers->{$pk_mo}->{hash}
              )
            {
                next;
            }

            #indicate a change to a CT
            $diff->{change}->{$pk_mo}          = $new_workers->{$pk_mo}->{name};
            $current_workers->{$pk_mo}->{name} = $new_workers->{$pk_mo}->{name};
        }
        else
        {
            #indicate a new CT has been added
            $diff->{new}->{$pk_mo}             = $new_workers->{$pk_mo}->{name};
            $current_workers->{$pk_mo}->{name} = $new_workers->{$pk_mo}->{name};
        }
    }

    foreach my $pk_mo( keys %$current_workers )
    {
        next if( defined( $new_workers->{$pk_mo} ) );
        $diff->{old}->{$pk_mo} = $current_workers->{$pk_mo}->{name};
    }

    foreach my $pk_mo( keys %{$diff->{old}} )
    {
        delete( $current_workers->{$pk_mo} );
    }

    return $diff;
}

## PARENT
sub parent_loop($)
{
    my(
        $worker_mapping,
    ) = validate_pos(
        @_,
        { type => HASHREF  }, # local mapping of pk_maint_obj -> pid
    );

    my $WORKER_STATUSES;
    my $handle = &db_connect();
    my $first_loop_done = 0;
    if( !check_extension_running( $handle ) )
    {
        _log(
            $LOG_LEVEL_FATAL,
            'Failed to secure advisory lock in parent process'
        );
    }

    unless( $handle )
    {
        _log( $LOG_LEVEL_FATAL, 'Failed to connect to database' );
    }

    unless( check_extension_running( $handle ) )
    {
        _log(
            $LOG_LEVEL_FATAL,
            'Failed to obtain lock on database - another '
          . "$EXTENSION_NAME instance seems to be running"
         );
    }

    my $WORKER_DATA            = {};
    $WORKER_DATA               = populate_worker_data( $handle, $WORKER_DATA );
    my $wal_level              = 'M';
    my $dispatched_changes     = {};
    my $last_xid_create;
    my $last_worker_count      = 0;
    # Timing vars
    my $xid_start;
    my $worker_check_start;

    while( 1 )
    {
        if( $got_sighup )
        {
            # Reload configs at the beginning of the loop if we've received a SIGHUP
            $CONFIG_MANAGER->load_configs( 1 );
            $got_sighup = 0;
        }

        $handle = db_connect( $handle );

        ## XID SERVICE CHECKS
        ##===================
        if( xid_service_check( $handle ) )
        {
            my $start_service = 0;

            if( $xid_service_pid == 0 )
            {
                $start_service = 1;
                _log( $LOG_LEVEL_INFO, "XID service is not running" );
            }
            elsif( $xid_service_pid > 0 )
            {
                my $waitpid_result = waitpid( $xid_service_pid, WNOHANG );

                if( $waitpid_result > 0 )
                {
                    _log( $LOG_LEVEL_DEBUG, "XID service has exited" );
                    $xid_service_pid = 0;
                    $start_service = 1;
                }
                elsif( $waitpid_result == -1 ) # does not exist
                {
                    _log( $LOG_LEVEL_ERROR, "XID service PID $xid_service_pid is invalid!" );
                    $xid_service_pid = 0;
                    $start_service = 1;
                }
                else
                {
                    _log( $LOG_LEVEL_DEBUG, "XID service has started but has not obtained locks" );
                }
            }


            if( $start_service )
            {
                _log( $LOG_LEVEL_INFO, "Starting XID Service" );
                $handle->disconnect();
                start_xid_service();
                $handle = db_connect( $handle );
            }
        }

        if( !$first_loop_done && $CONFIG_MANAGER->get_config_value( 'refresh_on_start' ) )
        {
            do_lock( $WS_KEY, $WRITE_LOCK );
            $WORKER_STATUSES = readmem( $WS_KEY );
            foreach my $w_pid( keys %$WORKER_STATUSES )
            {
                $WORKER_STATUSES->{$w_pid}->{replace} = 1;
            }

            writemem( $WS_KEY, $WORKER_STATUSES );
            do_lock( $WS_KEY, $WRITE_UNLOCK );
            # first iteration - lets command all workers to rebuild
        }

        ## CACHE TABLE MANAGEMENT
        $worker_check_start = [ gettimeofday() ] if( $CONFIG_MANAGER->get_config_value( 'timing' ) );
        my $tmp_worker_data = {};
        $tmp_worker_data    = populate_worker_data(
            $handle,
            $tmp_worker_data
        );

        # handle edge case startup with 0 workers
        unless( defined $tmp_worker_data )
        {
            # Idle until we have workers to start
            _log(
                $LOG_LEVEL_DEBUG,
                'It appears there are no workers to create, idling until they exist'
            );
            sleep( 4 );
        }
        else
        {
            if( !defined( $WORKER_DATA ) )
            {
                $WORKER_DATA = populate_worker_data( $handle, $WORKER_DATA );
            }
        }

        my $diff = {};
        # Worker management - handle new / changed / removed definitions
        # Note that workers themselves will handle changes in definitions

        if(
                scalar( keys %$tmp_worker_data ) != $last_worker_count # Oneshot skips expensive diff
             && defined( $WORKER_DATA )
             && defined( $tmp_worker_data )
          )
        {
            $last_worker_count = scalar( keys %$tmp_worker_data );
            $diff = check_for_new_cache_tables(
                $WORKER_DATA,
                $tmp_worker_data
            );

            if(
                   scalar( keys %{$diff->{new}}    ) > 0
                || scalar( keys %{$diff->{change}} ) > 0
                || scalar( keys %{$diff->{old}}    ) > 0
              )
            {
                # Cache table changes detected
                _log(
                    $LOG_LEVEL_INFO,
                    'Detected changes to cache table definitions'
                );

                # we don't want forking or termination of children to tamper with our handle
                # so we undef it for when execve clones the memory space.
                $handle->disconnect();
                undef( $handle );
                # Remove old children
                foreach my $pk_maintenance_object( keys %{$diff->{old}} )
                {
                    _log( $LOG_LEVEL_DEBUG, "Attempting to shut down PID for $pk_maintenance_object" );
                    my $target_pid = $worker_mapping->{$pk_maintenance_object};
                    if( update_status( { shutdown => 1 }, $target_pid ) )
                    {
                        _log( $LOG_LEVEL_DEBUG, "Parent terminating child $target_pid" );
                    }
                    # Unlock, wait for child to exit
                    my $kid;

                    do
                    {
                        sleep( 1 );
                        _log( $LOG_LEVEL_DEBUG, "Waiting on child $target_pid to exit..." );
                        $kid = waitpid( $target_pid, WNOHANG );
                    } while( $kid > 0 );

                    waitpid( $target_pid, 0 );  # reap child
                    _log( $LOG_LEVEL_DEBUG, "Child $target_pid exited!" );
                    delete( $worker_mapping->{$pk_maintenance_object} );
                }

                # Add new children
                foreach my $pk_maintenance_object( keys %{$diff->{new}} )
                {
                    _log(
                        $LOG_LEVEL_DEBUG,
                        "Adding new worker for pk $pk_maintenance_object"
                    );

                    $handle = &db_connect( $handle );
                    my $new_worker_data = get_worker_list(
                        $handle,
                        $pk_maintenance_object
                    );
                    $WORKER_DATA = populate_worker_data( $handle, $WORKER_DATA );
                    $handle->disconnect();
                    undef( $handle );
                    unless( $new_worker_data )
                    {
                        _log(
                            $LOG_LEVEL_ERROR,
                            'Need to spin up new child but could not locate maintenance object'
                        );
                        next;
                    }

                    $new_worker_data      = $new_worker_data->[0];
                    my $filter_tables = $new_worker_data->{filter_tables};
                    my $ct_name       = $new_worker_data->{name};
                    my $child_pid     = fork();
                    if( defined( $child_pid ) and $child_pid == 0 )
                    {
                        &worker_entrypoint(
                            $filter_tables,
                            $pk_maintenance_object
                        );
                        exit( 0 );
                    }
                    elsif( defined( $child_pid ) and $child_pid > 0 )
                    {
                        $worker_mapping->{$pk_maintenance_object} = $child_pid;
                        update_status(
                            {
                                status             => $WORKER_STATUS_STARTUP,
                                shutdown           => 0,
                                maintenance_object => $pk_maintenance_object,
                                name               => $ct_name,
                                replace            => 0,
                                backend_pid        => 0,
                            },
                            $child_pid
                        );
                        _log( $LOG_LEVEL_DEBUG, "Parent created child $child_pid" );
                    }
                    else
                    {
                        _log( $LOG_LEVEL_ERROR, 'Failed to fork worker process' );
                    }
                }

                # We've likely disconnected to prevent execve sillyness - reconnect now
                $handle = &db_connect( $handle );
            }
        }

        if( $CONFIG_MANAGER->get_config_value( 'timing' ) )
        {
            my $worker_check_delta = tv_interval( $worker_check_start, [ gettimeofday() ] );
            _log( $LOG_LEVEL_DEBUG, "Worker check took $worker_check_delta seconds" );
        }

        select( undef, undef, undef, $CONFIG_MANAGER->get_config_value( 'sleep_timer' ) );
        $first_loop_done = 1;

        ## WORKER HEALTH CHECKS
        ##=====================
        foreach my $pk_maintenance_object( keys %$worker_mapping )
        {
            my $child_pid = $worker_mapping->{$pk_maintenance_object};
            my $w_result  = waitpid( $child_pid, WNOHANG );

            if(
                   $w_result == $child_pid # Child reaped
                || $w_result < 0           # Child does not exist
              )
            {
                delete( $worker_mapping->{$pk_maintenance_object} );
                # restart worker after a short pause
                sleep( 1 );
                do_lock( $WS_KEY, $WRITE_LOCK );
                $WORKER_STATUSES = readmem( $WS_KEY );
                delete( $WORKER_STATUSES->{$child_pid} );
                writemem( $WS_KEY, $WORKER_STATUSES );
                do_lock( $WS_KEY, $WRITE_UNLOCK );
                _log(
                    $LOG_LEVEL_DEBUG,
                    "Restarting worker for pk $pk_maintenance_object"
                );

                $handle = &db_connect( $handle );
                my $check_worker_data = get_worker_list(
                    $handle,
                    $pk_maintenance_object
                );
                $handle->disconnect();
                undef( $handle );
                unless( $check_worker_data )
                {
                    _log(
                        $LOG_LEVEL_ERROR,
                        'Need to spin up new child but could not locate maintenance object'
                    );
                    next;
                }

                $check_worker_data      = $check_worker_data->[0];
                my $filter_tables = $check_worker_data->{filter_tables};
                my $ct_name       = $check_worker_data->{name};
                $child_pid        = fork();

                if( defined( $child_pid ) and $child_pid == 0 )
                {
                    &worker_entrypoint(
                        $filter_tables,
                        $pk_maintenance_object
                    );
                    exit( 0 );
                }
                elsif( defined( $child_pid ) and $child_pid > 0 )
                {
                    do_lock( $WS_KEY, $WRITE_LOCK );
                    $WORKER_STATUSES = readmem( $WS_KEY );
                    $WORKER_STATUSES->{$child_pid}->{status}             = $WORKER_STATUS_STARTUP;
                    $WORKER_STATUSES->{$child_pid}->{shutdown}           = 0;
                    $WORKER_STATUSES->{$child_pid}->{replace}            = 0;
                    $WORKER_STATUSES->{$child_pid}->{maintenance_object} = $pk_maintenance_object;
                    $WORKER_STATUSES->{$child_pid}->{name}               = $ct_name;
                    $WORKER_STATUSES->{$child_pid}->{backend_pid}        = 0;
                    writemem( $WS_KEY, $WORKER_STATUSES );
                    do_lock( $WS_KEY, $WRITE_UNLOCK );

                    $worker_mapping->{$pk_maintenance_object} = $child_pid;
                    _log( $LOG_LEVEL_DEBUG, "Parent created child $child_pid" );
                }
                else
                {
                    _log( $LOG_LEVEL_ERROR, 'Failed to fork worker process' );
                }
            }
        }
    }

    return;
}

# This sub consolidates caching function to a CACHE_HASH output which is
# further accessed by subroutines in the main worker loop
sub worker_cache_refresh($$$$)
{
    my(
        $handle,
        $pk_maintenance_object,
        $filter_tables,
        $cache_hash,
    ) = validate_pos(
        @_,
        { type => OBJECT },
        { type => SCALAR },
        { type => ARRAYREF },
        { type => HASHREF | UNDEF },
    );

    unless( &get_ct_definition( $handle, $pk_maintenance_object, $cache_hash ) )
    {
        _log( $LOG_LEVEL_FATAL, "Failed to get cache table definition" );
    }

    # TODO, we should filter the relcache based on our worker's filter tables to save RAM
    $cache_hash->{relcache}      = &get_relcache( $handle, $CONFIG_MANAGER->get_config_value( 'outer_fallback_to_largest' ) );
    $cache_hash->{table_mapping} = {};
    $cache_hash->{parse_tree}    = &find_table_aliases(
        $handle,
        $cache_hash->{relcache},
        $cache_hash->{definition},
        $cache_hash->{table_mapping}
    );

    # This is where we fixup the trigger'd tables in __pgctblmgr_repl_slot. The
    # initial parse will likely be incorrect if the query is complex. We've now
    # had the chance for a much more accurate parse and can update the filters
    # to be 100% correct.
    my $binds = $cache_hash->{table_mapping}->{BINDS};
    my $filter_tables_hash = {};
    my $new_filter_tables  = [];
    my $ft_needs_fixup     = 0; # onshot for said update

    foreach my $bind_position( keys %$binds )
    {
        foreach my $bind_schema( keys %{$binds->{$bind_position}->{rels}} )
        {
            foreach my $bind_alias( keys %{$binds->{$bind_position}->{rels}->{$bind_schema}} )
            {
                foreach my $bind_table( keys %{$binds->{$bind_position}->{rels}->{$bind_schema}->{$bind_alias}} )
                {
                    # Note - no need to attempt to discover relations in the outer-join bind infos, if present.
                    # This will not lead to undiscovered tables but is more for bind planning.
                    next unless( $cache_hash->{relcache}->{rels}->{$bind_schema}->{$bind_table} );
                    next if defined( $filter_tables_hash->{$bind_schema}->{$bind_table} );
                    $filter_tables_hash->{$bind_schema}->{$bind_table} = 1;
                    my $rel = "${bind_schema}.${bind_table}";
                    push( @$new_filter_tables, $rel );
                    unless( grep /^$rel$/, @$filter_tables )
                    {
                        $ft_needs_fixup = 1;
                        _log( $LOG_LEVEL_DEBUG, "Relation $rel detected in query but not present in filter set" );
                    }

                }
            }
        }
    }

    foreach my $rel( @$filter_tables )
    {
        unless( grep /^$rel$/, @$new_filter_tables )
        {
            _log( $LOG_LEVEL_DEBUG, "Relation $rel is in filter set but not detected in query" );
            $ft_needs_fixup = 1;
        }
    }

    if( $ft_needs_fixup )
    {
        _log( $LOG_LEVEL_INFO, "Detected new filter tables update for __pgctblmgr_repl_slot!" );
        @$filter_tables = @$new_filter_tables;
        unless( update_filter_tables( $handle, $new_filter_tables, $pk_maintenance_object ) )
        {
            _log(
                $LOG_LEVEL_ERROR,
                'Failed to update filter tables (and install triggers) '
              . "for maintenance object $pk_maintenance_object. This is likely "
              . 'due to deadlocking. The service WILL miss some updates. Please '
              . 'restart the service at a time when your cluster is less busy.'
            );
        }
    }

    # Prune down cache_hash to preserve some memory
    foreach my $schema( keys %{$cache_hash->{relcache}->{rels}} )
    {
        foreach my $table( keys %{$cache_hash->{relcache}->{rels}->{$schema}} )
        {
            unless( grep /^${schema}\.${table}$/, @$filter_tables )
            {
                my $oid = $cache_hash->{relcache}->{rels}->{$schema}->{$table};
                delete( $cache_hash->{relcache}->{oid}->{$oid} );
                delete( $cache_hash->{relcache}->{rels}->{$schema}->{$table} );
                delete( $cache_hash->{relcache}->{fks}->{$schema}->{$table} );
                delete( $cache_hash->{relcache}->{size}->{$schema}->{$table} );
                delete( $cache_hash->{relcache}->{deps}->{$schema}->{$table} );
            }
        }
    }

    foreach my $schema( keys( %{$cache_hash->{relcache}->{rels}} ) )
    {
        delete( $cache_hash->{relcache}->{rels}->{$schema} ) if( scalar( keys( %{$cache_hash->{relcache}->{rels}->{$schema}} ) ) == 0 );
        delete( $cache_hash->{relcache}->{fks}->{$schema}  ) if( scalar( keys( %{$cache_hash->{relcache}->{fks}->{$schema}}  ) ) == 0 );
        delete( $cache_hash->{relcache}->{size}->{$schema} ) if( scalar( keys( %{$cache_hash->{relcache}->{size}->{$schema}} ) ) == 0 );
        delete( $cache_hash->{relcache}->{deps}->{$schema} ) if( scalar( keys( %{$cache_hash->{relcache}->{deps}->{$schema}} ) ) == 0 );
    }

    # Optimization to cache relevant typmods to this worker
    $cache_hash->{relcache}->{typmods} = &populate_typmods( $handle, $filter_tables );

    # Columns in order of appearance on table
    $cache_hash->{cache_table_columns} = &get_cache_table_columns(
        $handle,
        $cache_hash->{schema},
        $cache_hash->{name}
    );
    # Array of uniques (index/constraints) containing array of constrained cols
    $cache_hash->{cache_table_uniques} = &get_cache_table_unique(
        $handle,
        $cache_hash->{schema},
        $cache_hash->{name}
    );

    if(
          !defined( $cache_hash->{cache_table_uniques} )
       || ref( $cache_hash->{cache_table_uniques} ) ne 'ARRAY'
       || scalar( @{$cache_hash->{cache_table_uniques}} ) == 0
      )
    {

        unless( create_cache_table_unique( $handle, $cache_hash ) )
        {
            _log(
                $LOG_LEVEL_ERROR,
                "Failed to generate cache table unique index"
            );
        }
    }

    # Last pre-flight check - validate TABLE_MAPPING against filter tables
    foreach my $schema( keys %{$cache_hash->{table_mapping}->{RELS}} )
    {
        foreach my $table( keys %{$cache_hash->{table_mapping}->{RELS}->{$schema}} )
        {
            my $relname = "${schema}.${table}";

            unless( grep( /^$relname$/, @$filter_tables ) )
            {
                # This is mainly for debugging, but we could add this relation
                # to the filter tables array rather than complaining
                _log(
                    $LOG_LEVEL_ERROR,
                    "Relation $relname is not present in filter tables "
                  . 'provided by parent! Updates may be missed.'
                );
                return;
            }
        }
    }

    return;
}

## WORKER
sub worker_entrypoint($$)
{
    my(
        $filter_tables,
        $pk_maintenance_object,
      ) = validate_pos(
        @_,
        { type => ARRAYREF },
        { type => SCALAR },
    );

    &set_program_name( undef, "worker startup" );
    my $CACHE_HASH           = {};
    my $WORKER_STATUSES      = {};
    my $backend_pid          = 0;
    my $worker_pid           = $PROCESS_ID;
    my $worker_shm_err       = 0;
    $LOCAL_PK_MAINTENANCE_OBJECT = $pk_maintenance_object;

    $worker_shm_err = 1 unless( get_or_create_shm( $WS_KEY ) );

    if( $worker_shm_err )
    {
        _log( $LOG_LEVEL_FATAL, "Worker failed to initialize SHM segments" );
    }

    my $count = 0;
    my $lim   = 15;

    until( do_lock( $WS_KEY, $READ_NOWAIT ) )
    {
        if( $count > $lim )
        {
            _log( $LOG_LEVEL_FATAL, "Parent took > $lim seconds to start!" );
        }

        _log(
            $LOG_LEVEL_DEBUG,
            "Worker $worker_pid waiting to enter running state"
        );

        sleep( 1 );
        $count++;
    }

    # we dont use update status as we're competitively transitioning WSKEY from shared read to excl write
    do_lock( $WS_KEY, $READ_UNLOCK );
    update_status( { status => $WORKER_STATUS_RUNNING } );

    my $handle = &db_connect();

    _log( $LOG_LEVEL_FATAL, 'Worker failed to connect to DB' ) unless( $handle );

    unless( &get_ct_definition( $handle, $pk_maintenance_object, $CACHE_HASH ) )
    {
        _log(
            $LOG_LEVEL_FATAL,
            "Failed to look up CT '$pk_maintenance_object' definition"
        );
    }

    $xid_service_port = get_xid_service_port( $handle );
    $xid_service_host = get_xid_service_host( $handle );
    $MAINTENANCE_CHANNEL = $CACHE_HASH->{maintenance_channel};
    # Table mapping and parse tree are (relatively) static and only change if
    # our query changes underneath us
    # TODO: Add detection and correction for the above
    _log( $LOG_LEVEL_DEBUG, "Worker $worker_pid running" );
    &set_program_name( $handle, "Idle: $CACHE_HASH->{name}" );
    do_listen( $handle );

    if( $CACHE_HASH->{driver} eq 'postgresql' )
    {
        my $ct_check_start = [ gettimeofday() ];
        &check_ct_exists(
            $handle,
            $CACHE_HASH
        );
        my $ct_check_delta = tv_interval( $ct_check_start, [ gettimeofday() ] );
        _log( $LOG_LEVEL_DEBUG, "CT startup validation took $ct_check_delta seconds" );

        # Main worker loop
        &worker_cache_refresh(
            $handle,
            $pk_maintenance_object,
            $filter_tables,
            $CACHE_HASH,
        );

        check_indexes( $handle, $pk_maintenance_object );

        my $BLOWOUT_FACTORS = {};
        # MAIN LOOP
        my $l_counter = 0;
        my $idle_loops = 0;
        my $last_vacuum;
        my $vacuum_worker_pid;

        while( 1 )
        {
            # Check for commanded exit or replacement
            my $exit    = 0;
            my $replace = 0;

            do_lock( $WS_KEY, $READ_LOCK );
            $WORKER_STATUSES = readmem( $WS_KEY );

            if( defined( $WORKER_STATUSES ) && defined( $WORKER_STATUSES->{$worker_pid} ) )
            {
                if( defined( $WORKER_STATUSES->{$worker_pid}->{shutdown} ) )
                {
                    $exit    = $WORKER_STATUSES->{$worker_pid}->{shutdown};
                }

                if( defined( $WORKER_STATUSES->{$worker_pid}->{replace} ) )
                {
                    $replace = $WORKER_STATUSES->{$worker_pid}->{replace};
                }
            }

            do_lock( $WS_KEY, $READ_UNLOCK );

            if( defined $exit && $exit == 1 )
            {
                _log( $LOG_LEVEL_INFO, "PID $worker_pid commanded to shutdown" );
                update_status( { status => $WORKER_STATUS_EXITED } );

                my $dct = try_query( $handle, "DROP TABLE IF EXISTS $CACHE_HASH->{schema}.$CACHE_HASH->{name}" );

                unless( $dct )
                {
                    _log(
                        $LOG_LEVEL_ERROR,
                        "Failed to drop cache table $CACHE_HASH->{schema}.$CACHE_HASH->{name}"
                    );
                }

                exit( 0 );
            }

            if( defined $replace && $replace == 1 )
            {
                _log( $LOG_LEVEL_DEBUG, "Commanded to replace $CACHE_HASH->{name}" );
                update_status( { status => $WORKER_STATUS_REPLACE, replace => 0 } );
                my $try_count = 0;
                until( &replace_cache_table( $handle, $pk_maintenance_object ) )
                {
                    _log(
                        $LOG_LEVEL_ERROR,
                        "Replacement of $CACHE_HASH->{name} failed after command to replace, retrying..."
                    );
                    $try_count++;

                    if( $try_count > 3 )
                    {
                        _log( $LOG_LEVEL_FATAL, "Aboring worker after $try_count attempt to rebuild cache table $CACHE_HASH->{name}" );
                    }
                }

                $replace = 0;
                update_status( { status => $WORKER_STATUS_IDLE, replace => 0 } );
            }

            # Process changes
            my $changes  = {};
            my $WAL_DATA = {};

            # Note: There's a strange behavior in DBI's control methods here for pg_notifies.
            # If notifications happen too closely, they can sometime pile up into the next notification
            # without triggering the file_handle->can_read logic. I've opted to switch this out to a polling-based
            # timeout setup, where if an update occurs we pass this block without waiting for timeout, but if we're in
            # a period of heavy updates, there's not a chance we won't see the data until the next notification.

            # I did a crap job of explaining the above, so the behavior can be reproduced by spamming something like
            # UPDATE <table> SET <some_attribute> WHERE <pk> IN( SELECT <pk> FROM <table> ORDER BY random() LIMIT 1 );
            # with the $SELECTOR->can_read uncommented and the call to IO::SELECT commented
            #$SELECTOR->can_read;

            my $ret                = [];
            my $missed_notifs      = [];
            my $notifications_mat  = [];
            my $xid_idle_timeout   = $CONFIG_MANAGER->get_config_value( 'xid_idle_timeout' );
            $ENABLE_FAST_DELETE    = $CONFIG_MANAGER->get_config_value( 'enable_fast_delete' );

            NOTIFY_LOOP: while( !defined( $ret->[0] ) )
            {
                # This loop traps idle workers here. We can still jog them away
                # with a NOTIFY to their maintenance channel but they will not
                # miss updates as described above. Using a timeout-polled loop
                # here uses less resources compared to letting the worker flow
                # through all the logic below.
                $OS_ERROR = 0;
                our $SELECTOR;
                our $FILE_DESCRIPTOR;
                @$ret = IO::Select::select( $SELECTOR, undef, undef, 2.5 );

                if( $OS_ERROR && !$got_sighup )
                {
                    _log( $LOG_LEVEL_ERROR, "Error reading file handle: $OS_ERROR. Resetting selector..." );
                    do_listen( $handle );
                }

                $missed_notifs = $handle->func( 'pg_notifies' ) if( scalar( @$ret ) == 0 );

                if( defined $missed_notifs && ref( $missed_notifs ) eq 'ARRAY' && scalar( @$missed_notifs ) > 0 )
                {
                    push( @$notifications_mat, $missed_notifs );
                    last NOTIFY_LOOP;
                }
                elsif( !defined $missed_notifs && $OS_ERROR > 0 && $OS_ERROR != 11 ) # EAGAIN
                {
                    print "Handle cleanup: '$OS_ERROR'" . int( $ERRNO ) . "\n";
                    # Some kind of issue with handle - clean up old handle and FDs
                    $handle = db_connect( $handle );
                }

                if( $got_sighup )
                {
                    $got_sighup = 0;

                    # reload configs before exiting loop
                    $CONFIG_MANAGER->load_configs( 1 );

                    if( $CONFIG_MANAGER->get_config_value( 'clear_stats_on_sighup' ) )
                    {
                        _log( $LOG_LEVEL_INFO, "Worker received HUP, clearing count approximations" );
                        print Dumper( $BLOWOUT_FACTORS ) if( $CONFIG_MANAGER->get_config_value( 'debug' ) );
                        $BLOWOUT_FACTORS = {};
                    }

                    $xid_service_host = get_xid_service_host( $handle );
                    $xid_service_port = get_xid_service_port( $handle );
                    last NOTIFY_LOOP;
                }

                if( defined( $vacuum_worker_pid ) )
                {
                    if( waitpid( $vacuum_worker_pid, WNOHANG ) != 0 )
                    {
                        _log( $LOG_LEVEL_DEBUG, "vacuum worker $vacuum_worker_pid exited!" );
                        waitpid( $vacuum_worker_pid, 0 );
                        $vacuum_worker_pid = undef;
                    }
                }

                if( $idle_loops >= 10 )
                {
                    $idle_loops = 0;
                    _log( $LOG_LEVEL_DEBUG, "Checking vacuum state" );
                    if(
                           !defined( $vacuum_worker_pid )
                        && (
                                 !defined( $last_vacuum )
                              || tv_interval( $last_vacuum, [ gettimeofday() ] ) > $TIME_BETWEEN_VACUUM
                           )
                      )
                    {
                        my $quoted_relname = "\"$CACHE_HASH->{schema}\".\"$CACHE_HASH->{name}\"";
                        # Vacuum Freeze
                        my $pid = vacuum_freeze_relation(
                            $handle,
                            $pk_maintenance_object,
                            $quoted_relname,
                            $CACHE_HASH->{name}
                        );

                        if( $pid > 0 )
                        {
                            $last_vacuum = [gettimeofday()];
                            $vacuum_worker_pid = $pid if( $pid > 1 );
                        }
                    }
                }

                if( $l_counter > $LOOP_MAINT_LIMIT )
                {
                    $l_counter = 0;
                    _log( $LOG_LEVEL_DEBUG, "Validating $CACHE_HASH->{name} exists" );
                    # May need to add a check for pg_restore here iff user uses this service in downstream
                    # environments
                    &check_ct_exists( $handle, $CACHE_HASH, 1 );

                    # check to see if definition has changed
                    my $test_hash = &get_ct_digest( $handle, $pk_maintenance_object );
                    my $test_ind_hash = &get_ct_index_digest( $handle, $pk_maintenance_object );

                    if( !defined $test_hash )
                    {
                        _log(
                            $LOG_LEVEL_ERROR,
                            'Failed to check maintenance object '
                          . 'for definition change (SHA256)'
                        );
                        # CT may have been removed, lets exit
                        do_lock( $WS_KEY, $WRITE_LOCK );
                        $WORKER_STATUSES = readmem( $WS_KEY );
                        $WORKER_STATUSES->{$worker_pid}->{shutdown} = 1;
                        writemem( $WS_KEY, $WORKER_STATUSES );
                        do_lock( $WS_KEY, $WRITE_UNLOCK );
                        last NOTIFY_LOOP;
                    }
                    else
                    {
                        if( $test_hash ne $CACHE_HASH->{digest} )
                        {
                            _log(
                                $LOG_LEVEL_INFO,
                                'Cache table definition has changed, replacing the '
                              . 'cache table'
                            );

                            #worker cache refresh was here
                            update_status( { status => $WORKER_STATUS_REPLACE } );

                            # Update cache now so that we don't miss updates
                            &worker_cache_refresh(
                                $handle,
                                $pk_maintenance_object,
                                $filter_tables,
                                $CACHE_HASH,
                            );

                            unless( &replace_cache_table( $handle, $pk_maintenance_object ) )
                            {
                                _log( $LOG_LEVEL_FATAL, "Replacement of $CACHE_HASH->{name} failed" );
                            }

                            # Update with the new definition so that columns and other stuff is correct
                            &worker_cache_refresh(
                                $handle,
                                $pk_maintenance_object,
                                $filter_tables,
                                $CACHE_HASH,
                            );

                            update_status( { status => $WORKER_STATUS_IDLE, replace => 0 } );
                        }
                    }

                    if( !defined( $test_ind_hash ) )
                    {
                        _log(
                            $LOG_LEVEL_ERROR,
                            'Failed to check index definition changes'
                        );
                    }
                    else
                    {
                        if( $test_ind_hash ne $CACHE_HASH->{index_digest} )
                        {
                            _log(
                                $LOG_LEVEL_INFO,
                                'Cache Table index changes detected'
                            );
                            check_indexes( $handle, $pk_maintenance_object );
                            $CACHE_HASH->{index_digest} = $test_ind_hash;
                        }
                    }

                    # Check on parent
                    check_parent_is_running();
                }

                $l_counter++;
                $idle_loops++;
            }

            while( my $notification = $handle->func( 'pg_notifies' ) )
            {
                push( @$notifications_mat, $notification );
            }

            my $change_count = 0;
            foreach my $notifications( @$notifications_mat )
            {
                my $notify_channel = $notifications->[0];
                my $notify_pid     = $notifications->[1];
                my $notify_data    = $notifications->[2];

                next if( !defined( $notify_data ) || length( $notify_data ) == 0 );
                my $data;

                if( $notify_data =~ /^definition_change$/ )
                {
                    _log(
                        $LOG_LEVEL_INFO,
                        'Received notification of cache table definition change'
                    );
                    $l_counter = $LOOP_MAINT_LIMIT + 1;
                    next;
                }

                eval { $data = decode_json( $notify_data ); };

                if(
                       $@
                    || !defined( $data )
                    || ref( $data ) ne 'HASH'
                    || scalar( keys( %$data ) ) == 0
                    || !exists( $data->{data} )
                    || !exists( $data->{data}->{table_name} )
                  )
                {
                    _log( $LOG_LEVEL_INFO, "Got spurious or corrupt data '$notify_data' from PID $notify_pid" );
                    next;
                }

                push( @{$WAL_DATA->{$data->{data}->{table_name}}}, $data );
                $change_count++;
            }

            my $oldest_xid;
            my $change_metadata = {};

            foreach my $filter_table( keys %{$WAL_DATA} )
            {
                my $change;

                while( scalar( @{$WAL_DATA->{$filter_table}} ) > 0 )
                {
                    $change = pop( @{$WAL_DATA->{$filter_table}} );

                    if( $change )
                    {
                        my $schema = $change->{data}->{schema_name};
                        my $table  = $change->{data}->{table_name};

                        if( !defined $oldest_xid || $change->{xid} < $oldest_xid )
                        {
                            $oldest_xid = $change->{xid};
                        }

                        foreach my $key( keys %{$change->{data}->{key}} )
                        {
                            if( !defined( $change_metadata->{$filter_table} ) )
                            {
                                $change_metadata->{$filter_table} = 1;
                            }
                            else
                            {
                                $change_metadata->{$filter_table} = $change_metadata->{$filter_table} + 1;
                            }

                            my $val = $change->{data}->{key}->{$key};

                            if( !defined( $changes->{$schema}->{$table}->{$key} ) )
                            {
                                $changes->{$schema}->{$table}->{$key} = [ $val ];
                            }
                            else
                            {
                                push(
                                    @{$changes->{$schema}->{$table}->{$key}},
                                    $val
                                );
                            }
                        }
                    }
                }

                # Digest changes for this filter table
            }

            my $aged_handle;
            my $aged_snapshot;

            next if( scalar( keys %{$changes} ) == 0 );
            $idle_loops = 0;
            # Lets check if the stuff in changes exists and if it is outer joined
            #print Dumper( $changes );
            my $map = {
                handle                    => $handle,
                query_data                => $CACHE_HASH->{parse_tree},
                table_mapping             => $CACHE_HASH->{table_mapping},
                definition                => $CACHE_HASH->{definition},
                relcache                  => $CACHE_HASH->{relcache},
                filters                   => $changes,
                outer_fallback_to_largest => $CONFIG_MANAGER->get_config_value( 'outer_fallback_to_largest' ),
                outer_grouped_rels_only   => $CONFIG_MANAGER->get_config_value( 'outer_grouped_rels_only' ),
            };

            my $where_expression_map        = generate_where_expressions( $map );
            my $where_expressions           = $where_expression_map->{where};
            my $alternate_where_expressions = $where_expression_map->{alternate};
            # Alternate and where are very close but contain slight variations of how filtering occurs
            # for when outer relations are being filtered
            if( scalar( keys %$where_expressions ) == 0 )
            {
                _log( $LOG_LEVEL_ERROR, "No where clause fragments generated for $CACHE_HASH->{name} with the following changes:" );
                _log( $LOG_LEVEL_ERROR, Dumper( $changes ) );
                _log( $LOG_LEVEL_ERROR, "This is likely a bogus update (or a bug). If it is not, add this table(s) to filter_tables. pg_ctblmgr will continue and run the unfiltered query to maintain data integrity." );
                # Actually honor the above by faking out the apply loop
                $where_expressions           = { '' => undef };
                $alternate_where_expressions = { '' => undef };
            }

            $NO_TEMP_TABLES = 0;
            if( !$CONFIG_MANAGER->get_config_value( 'enable_blowout_approximate' ) )
            {
                $NO_TEMP_TABLES = 1 if( $change_count < $CONFIG_MANAGER->get_config_value( 'temp_table_cutoff' ) );
            }
            # Note that we iterate over the different bind positions so that we do not accidentally logically ANDing
            # two disparate changes together:
            #  Example Query:
            #
            #  WITH tt_foo AS
            #  (
            #      SELECT bar
            #        FROM tb_bar
            #  )
            #      SELECT a.baz
            #        FROM tb_baz a
            #  INNER JOIN tt_foo b
            #          ON b.bar = a.bar
            #
            # with change { tb_baz => { baz => [ 1 ] }, tb_bar => { bar => [ 5 ] } }
            # If we naively bound all filters, we'd end up with
            #
            # WITH tt_Foo AS
            # (
            #     SELECT bar
            #       FROM tb_bar
            #      WHERE tb_bar.bar = '5'::INT
            # )
            #     SELECT a.baz,
            #       FROM tb_baz a
            # INNER JOIN tt_foo b
            #         ON b.bar = a.bar
            #      WHERE a.baz = '1'::INT
            my $filtered = 0;
            $FORCE_MATERIALIZE = $CONFIG_MANAGER->get_config_value( 'explicit_materialize_ops' );
            my $conservative_table_filtering = $CONFIG_MANAGER->get_config_value( 'conservative_table_filtering' );

            foreach my $bind_position( keys %$where_expressions )
            {
                if( $conservative_table_filtering )
                {
                    $map->{where_expressions}->{$bind_position} = $where_expressions->{$bind_position};
                }
                else
                {
                    last if( $filtered );
                    $map->{where_expressions} = $where_expressions;
                    $filtered = 1;
                }

                # Timing variables
                my $query_parse_time;
                my $temp_table_time;
                my $fast_delete_time;
                my $slow_delete_time;
                my $update_time;
                my $insert_time;

                # Fast delete variables / flags
                my $can_fast_delete   = 0;
                my $tried_fast_delete = 0;

                update_status( { status => $WORKER_STATUS_QUERY_PARSE } );
                _log( $LOG_LEVEL_DEBUG, "Applying changes" );

                my $query_parse_start = [ gettimeofday() ];
                my $bind_count        = 0;
                my $query             = &apply_filters( $map, \$bind_count );

                if( $conservative_table_filtering )
                {
                    $map->{where_expressions}->{$bind_position} = $alternate_where_expressions->{$bind_position};
                }
                else
                {
                    last if( $filtered );
                    $map->{where_expressions} = $alternate_where_expressions;
                    $filtered = 1;
                }

                my $alternate_query = &apply_filters( $map );
                # The queries are similar but in the case of outer joins, query contains an XOR'd operand.
                if( !&test_query( $handle, $query ) )
                {
                    _log(
                        $LOG_LEVEL_ERROR,
                        'Failed to apply filters to query for cache '
                      . "table '$CACHE_HASH->{name}'"
                    );
                    next;
                }

                if( !&test_query( $handle, $alternate_query ) )
                {
                    _log(
                        $LOG_LEVEL_ERROR,
                        'Failed to apply alternate filters to query for '
                      . "cache table '$CACHE_HASH->{name}'"
                    );
                    next;
                }

                if( $bind_count == 0 && !exists( $where_expressions->{''} ) )
                {
                    _log( $LOG_LEVEL_ERROR, "Made no substitutions into query for $CACHE_HASH->{name} with the following changes:" );
                    _log( $LOG_LEVEL_ERROR, Dumper( $changes ) );
                    _log( $LOG_LEVEL_ERROR, "This is likely a bogus update or a bug, please fix filter_tables. pg_ctblmgr will continue with the full update to maintain data integrity." );
                }

                $query_parse_time = tv_interval( $query_parse_start, [ gettimeofday() ] );
                _log( $LOG_LEVEL_DEBUG, "Query parse took $query_parse_time seconds" );

                # This is an attempt to correlate how many output rows change per base table change
                # When we buildup the BLOWOUT_FACTORS lookup table, we can approximate how many
                # actual output rows change and can make a better decision whether to use
                # temp tables or not in our DML statements
                my $total_blowout        = 0;
                my $unique_ft            = '';
                my $force_average_update = 0;

                if( $CONFIG_MANAGER->get_config_value( 'enable_blowout_approximate' ) )
                {
                    foreach my $filter_table( keys( %$change_metadata ) )
                    {
                        $unique_ft = $filter_table; # only gets used iff scalar( keys ) == 1
                        if( !defined( $BLOWOUT_FACTORS->{$filter_table} ) )
                        {
                            $total_blowout = -1;
                            last;
                        }

                        $total_blowout +=
                            $change_metadata->{$filter_table}
                          * ( $BLOWOUT_FACTORS->{$filter_table}->{approx} / $BLOWOUT_FACTORS->{$filter_table}->{count} );
                        $BLOWOUT_FACTORS->{$filter_table}->{updates} = $BLOWOUT_FACTORS->{$filter_table}->{updates} + 1;

                        if( $BLOWOUT_FACTORS->{$filter_table}->{updates} >= $CONFIG_MANAGER->get_config_value( 'changes_between_reavg' ) )
                        {
                            $force_average_update = 1 if( scalar( keys %$change_metadata ) == 1 );
                        }
                    }

                    if( $total_blowout < 0 || $force_average_update )
                    {
                        my $c_start = [ gettimeofday() ];
                        my $actual_change_count = get_change_volume( $handle, $query, $CACHE_HASH );
                        $NO_TEMP_TABLES = 1 if( $actual_change_count <= $CONFIG_MANAGER->get_config_value( 'temp_table_cutoff' ) );
                        my $c_dur = tv_interval( $c_start, [ gettimeofday() ] );
                        _log(
                            $LOG_LEVEL_DEBUG,
                            "Actual change Count: $actual_change_count, NTT: $NO_TEMP_TABLES, C_DUR: $c_dur for $CACHE_HASH->{name}"
                        );
                        if( scalar( keys( %$change_metadata ) ) == 1 )
                        {
                            if( $change_metadata->{$unique_ft} > 0 )
                            {
                                my $new_elem = ( $actual_change_count / $change_metadata->{$unique_ft} );

                                if( !defined( $BLOWOUT_FACTORS->{$unique_ft} ) )
                                {
                                    $BLOWOUT_FACTORS->{$unique_ft}->{approx}  = $new_elem;
                                    $BLOWOUT_FACTORS->{$unique_ft}->{count}   = 1;
                                }
                                else
                                {
                                    $BLOWOUT_FACTORS->{$unique_ft}->{approx} = $BLOWOUT_FACTORS->{$unique_ft}->{approx} + $new_elem;
                                    $BLOWOUT_FACTORS->{$unique_ft}->{count}  = $BLOWOUT_FACTORS->{$unique_ft}->{count} + 1;

                                    # Prevent any kind of rollover
                                    if( $BLOWOUT_FACTORS->{$unique_ft}->{approx} > $INT_MAX )
                                    {
                                        $BLOWOUT_FACTORS->{$unique_ft}->{approx} = (
                                            $BLOWOUT_FACTORS->{$unique_ft}->{approx}
                                          / $BLOWOUT_FACTORS->{$unique_ft}->{count}
                                        );
                                        $BLOWOUT_FACTORS->{$unique_ft}->{count} = 1;
                                    }
                                }

                                $BLOWOUT_FACTORS->{$unique_ft}->{updates} = 1;
                                #print Dumper( $BLOWOUT_FACTORS );
                            }
                        }
                    }
                    else
                    {
                        # We have enough approximate data to not run the above count query
                        $NO_TEMP_TABLES = 1 if( $total_blowout <= $CONFIG_MANAGER->get_config_value( 'temp_table_cutoff' ) );
                        _log( $LOG_LEVEL_DEBUG, "Approx change count: $total_blowout, NTT: $NO_TEMP_TABLES for $CACHE_HASH->{name}" );
                    }
                }

                if( $ENABLE_FAST_DELETE )
                {
                    my $xid_client = connect_to_xid_service( $handle, undef );

                    if( defined( $xid_client ) )
                    {
                        $xid_client->send( $oldest_xid );
                        my $buffer;
                        $xid_client->recv( $buffer, 1024 );

                        if(
                                defined( $buffer )
                             && length( $buffer ) > 0
                          )
                        {
                            if( $buffer =~ m/^[[:alnum:]]{8}-[[:alnum:]]{8}-[[:alnum:]]{1}$/ )
                            {
                                $aged_snapshot = $buffer;
                                $can_fast_delete = 1;
                            }
                            else
                            {
                                _log( $LOG_LEVEL_INFO, "No candidate snapshot for xid $oldest_xid" );
                            }
                        }
                        else
                        {
                            _log( $LOG_LEVEL_ERROR, 'No response using XID service' );
                        }

                        $xid_client->shutdown( SHUT_RDWR );
                        $xid_client->close();
                    }
                    else
                    {
                        _log( $LOG_LEVEL_ERROR, "No XID service running, defaulting to slow delete\n" );
                    }
                }

                # Generate temp table containing state of rows relevent to the keys that have changed
                update_status( { status => $WORKER_STATUS_TEMP_TABLE } );
                &set_program_name( $handle, "Temp table: $CACHE_HASH->{name}" );
                my $temp_table_start = [ gettimeofday() ];
                my $temp_table = {};
                #print "===================== QUERY =================================\n";
                #print "$query\n";
                #print "=============================================================\n";

                if( $NO_TEMP_TABLES )
                {
                    # Instead of passing around the temp table name, let's use a nested from clause select
                    $temp_table->{name}    = "( $query )";
                    $temp_table->{count}   = 0;
                    $temp_table->{virtual} = 1;
                }
                else
                {
                    $temp_table = &generate_temp_table( $handle, $query, $CACHE_HASH );

                    if( !defined( $temp_table ) )
                    {
                        _log(
                            $LOG_LEVEL_ERROR,
                            'Failed to generate temp table for updating cache '
                          . "table '$CACHE_HASH->{name}'"
                        );
                        next;
                    }
                }


                $temp_table_time = tv_interval( $temp_table_start, [ gettimeofday() ] );
                _log( $LOG_LEVEL_DEBUG, "Temp table generation took $temp_table_time seconds" );

                # Setup aged handle and lock-in snapshot for looking back in time to see
                # the state of the output relative to the changed keys.
                if( $can_fast_delete )
                {
                    _log( $LOG_LEVEL_DEBUG, "Using fast delete" );
                    # TODO, create aged_handle and SET TRANSACTION to aged_snapshot
                    $aged_handle = &db_connect( undef, 1 );

                    $tried_fast_delete = 1;
                    unless( $aged_handle )
                    {
                        $can_fast_delete = 0;
                        _log( $LOG_LEVEL_ERROR, 'Fast delete failed - could not connect aged handle' );
                        goto FD_FALLBACK;
                    }

                    $aged_handle->do( "SET application_name = '$EXTENSION_NAME historic $CACHE_HASH->{name}'" );

                    unless( $aged_handle->do( 'BEGIN TRANSACTION ISOLATION LEVEL REPEATABLE READ' ) )
                    {
                        $can_fast_delete = 0;
                        _log( $LOG_LEVEL_ERROR, 'Fast delete failed - could not begin repeatable read transaction' );
                        goto FD_FALLBACK;
                    }

                    unless( $aged_handle->do( "SET idle_session_timeout = ?", undef, $xid_idle_timeout ) )
                    {
                        $can_fast_delete = 0;
                        _log( $LOG_LEVEL_ERROR, 'Fast delete failed - could not set idle session timeout' );
                        goto FD_FALLBACK;
                    }

                    unless( $aged_handle->do( "SET TRANSACTION SNAPSHOT '$aged_snapshot'" ) )
                    {
                        $can_fast_delete = 0;
                        _log( $LOG_LEVEL_ERROR, 'Fast delete failed - could not import aged snapshot' );
                        goto FD_FALLBACK;
                    }


                    unless( $aged_handle->do( "SET idle_in_transaction_session_timeout = ?", undef, $xid_idle_timeout ) )
                    {
                        $can_fast_delete = 0;
                        _log( $LOG_LEVEL_ERROR, 'Fast delete failed - could not set idle session timeout' );
                        goto FD_FALLBACK;
                    }

                    _log(
                        $LOG_LEVEL_DEBUG,
                        "Established aged handle at snapshot $aged_snapshot "
                      . "with XID target $oldest_xid"
                    );
                }

FD_FALLBACK:
                if( !$can_fast_delete && $tried_fast_delete )
                {
                    $SKIP_LOCK_CHECK = 0;
                    if( defined $aged_handle && $aged_handle->ping() > 0 )
                    {
                        $aged_handle->do( 'ROLLBACK' );
                        $aged_handle->disconnect();
                        undef( $aged_handle );
                    }
                }

                my $aged_temp_table;
                my $aged_data = [];

                if( $can_fast_delete && $tried_fast_delete && defined( $aged_handle ) )
                {
                    $SKIP_LOCK_CHECK = 1;
                    update_status( { status => $WORKER_STATUS_FAST_DELETE } );
                    &set_program_name( $handle, "Fast delete: $CACHE_HASH->{name}" );
                    &set_program_name( $aged_handle, "Lookback: $CACHE_HASH->{name}" );
                    _log( $LOG_LEVEL_DEBUG, "Using fast delete" );
                    # Create temp table in aged handle && perform fast delete
                    if( $NO_TEMP_TABLES )
                    {
                        $aged_temp_table->{name} = "( $alternate_query )";
                    }
                    else
                    {
                        $aged_temp_table = generate_temp_table( $aged_handle, $alternate_query, $CACHE_HASH );
                    }

                    unless( $aged_temp_table )
                    {
                        _log( $LOG_LEVEL_ERROR, "Fast delete failed - could not create aged temp table" );
                        $can_fast_delete   = 0;
                        $tried_fast_delete = 1;
                        $aged_handle->do( 'ROLLBACK' );
                        $aged_handle->disconnect();
                        $SKIP_LOCK_CHECK = 0;
                        goto FD_FALLBACK;
                    }

                    my $fast_delete_start = [ gettimeofday() ];
                    $aged_data = &fast_forward_aged_data(
                        $aged_handle,
                        $handle,
                        $aged_temp_table,
                        $temp_table,
                        $CACHE_HASH
                    );

                    unless( defined $aged_data )
                    {
                        _log( $LOG_LEVEL_ERROR, "Fast delete failed, falling back to slow delete" );
                        $can_fast_delete   = 0;
                        $tried_fast_delete = 1;

                        if( $aged_handle->ping() > 0 )
                        {
                            $aged_handle->do( 'ROLLBACK' );
                            $aged_handle->disconnect();
                        }

                        undef( $aged_handle );
                        goto FD_FALLBACK;
                    }

                    # delete finished, free resources
                    if( $aged_handle && $aged_handle->ping > 0 )
                    {
                        $aged_handle->do( 'ROLLBACK' );
                        $aged_handle->disconnect();
                        undef( $aged_handle );
                        $SKIP_LOCK_CHECK = 0;
                    }

                    $fast_delete_time = tv_interval( $fast_delete_start, [ gettimeofday() ] );
                    _log( $LOG_LEVEL_DEBUG, "Fast delete ($CACHE_HASH->{name}) took $fast_delete_time seconds" );
                    _log( $LOG_LEVEL_DEBUG, "Worker released snapshot $aged_snapshot" );
                }

                if( defined( $aged_snapshot ) )
                {
                    if( $aged_handle && $aged_handle->ping() > 0 )
                    {
                        $aged_handle->disconnect();
                        undef( $aged_handle );
                    }
                }

                $aged_temp_table->{name} = "( $alternate_query )" if( $NO_TEMP_TABLES );
                if( $can_fast_delete && $tried_fast_delete )
                {
                    $SKIP_LOCK_CHECK = 1;
                    unless(
                        &generate_aged_delete_statement(
                            $handle,
                            $aged_temp_table,
                            $temp_table,
                            $CACHE_HASH,
                            $aged_data
                        )
                          )
                    {
                        _log( $LOG_LEVEL_ERROR, "Fast delete failed, falling back to slow delete" );
                        $can_fast_delete   = 0;
                        $tried_fast_delete = 1;
                    }
                }

                if( !$can_fast_delete )
                {
                    update_status( { status => $WORKER_STATUS_SLOW_DELETE } );

                    &set_program_name( $handle, "Slow delete: $CACHE_HASH->{name}" );
                    _log( $LOG_LEVEL_DEBUG, "Using slow delete" );
                    my $slow_delete_start = [ gettimeofday() ];
                    my $delete_result = generate_delete_statement(
                        $handle,
                        $CACHE_HASH
                    );

                    unless( $delete_result )
                    {
                        _log(
                            $LOG_LEVEL_ERROR,
                            "Deleting entries from $CACHE_HASH->{schema}."
                          . "$CACHE_HASH->{name} failed"
                        );
                        next;
                    }
                    $slow_delete_time = tv_interval( $slow_delete_start, [ gettimeofday() ] );
                    _log( $LOG_LEVEL_DEBUG, "Slow delete ($CACHE_HASH->{name}) took $slow_delete_time seconds" );
                }

                $SKIP_LOCK_CHECK = 0;
                update_status( { status => $WORKER_STATUS_UPDATE } );
                &set_program_name( $handle, "Update: $CACHE_HASH->{name}" );
                my $update_start = [ gettimeofday() ];
                my $update_result = generate_update_statement(
                    $handle,
                    $temp_table,
                    $query,
                    $CACHE_HASH,
                    $CONFIG_MANAGER->get_config_value( 'bulk_action_cutoff' ),
                );

                unless( $update_result )
                {
                    _log(
                        $LOG_LEVEL_ERROR,
                        "Updating entries in $CACHE_HASH->{schema}."
                      . "$CACHE_HASH->{name} failed"
                    );
                    next;
                }
                $update_time = tv_interval( $update_start, [ gettimeofday() ] );
                _log( $LOG_LEVEL_DEBUG, "Update ($CACHE_HASH->{name}) took $update_time seconds" );

                if( $temp_table->{count} <= $CONFIG_MANAGER->get_config_value( 'bulk_action_cutoff' ) )
                {
                    # We perform insert/update action with one fell swoop in generage_update_statement iff
                    # the above condition is met.
                    update_status( { status => $WORKER_STATUS_INSERT } );
                    &set_program_name( $handle, "Insert: $CACHE_HASH->{name}" );
                    my $insert_start = [ gettimeofday() ];
                    my $insert_result = generate_insert_statement(
                        $handle,
                        $temp_table,
                        $query,
                        $CACHE_HASH
                    );

                    unless( $insert_result )
                    {
                        _log(
                            $LOG_LEVEL_ERROR,
                            "Inserting entries into $CACHE_HASH->{schema}."
                          . "$CACHE_HASH->{name} failed"
                        );
                        next;
                    }
                    $insert_time = tv_interval( $insert_start, [ gettimeofday() ] );
                    _log( $LOG_LEVEL_DEBUG, "Insert ($CACHE_HASH->{name}) took $insert_time seconds" );
                }
                else
                {
                    _log( $LOG_LEVEL_DEBUG, "Fast update skipped INSERT" );
                }

                unless( $NO_TEMP_TABLES )
                {
                    unless( &drop_temp_table( $handle, $temp_table ) )
                    {
                        _log(
                            $LOG_LEVEL_ERROR,
                            'Failed to drop temporary table used to maintain cache '
                          . "table $CACHE_HASH->{schema}.$CACHE_HASH->{name}"
                        );
                        next;
                    }
                }

                last unless( $CONFIG_MANAGER->get_config_value( 'conservative_table_filtering' ) );
            }

            &set_program_name( $handle, "Idle: $CACHE_HASH->{name}" );
            update_status( { status => $WORKER_STATUS_IDLE } );

            select( undef, undef, undef, $CONFIG_MANAGER->get_config_value( 'sleep_timer' ) );
        } # postgres driver main loop
    }
    else
    {
        _log(
            $LOG_LEVEL_FATAL,
            "Worker cannot proceed. Driver $CACHE_HASH->{driver} not implemented"
        );
    }

    return;
}

## MAIN PROGRAM
# Parse and validate arguments
our( $opt_D, $opt_d, $opt_U, $opt_h, $opt_p, $opt_c );
our @ORIGINAL_ARGV = @ARGV;

usage( 'Invalid arguments' ) unless( getopts( 'd:U:h:p:c:D' ) );

my $dbname      = $opt_d;
my $host        = $opt_h;
my $port        = $opt_p;
my $user        = $opt_U;
my $config_file = $opt_c;
$DAEMONIZE = $opt_D;

$port = 5432 unless( defined( $port ) );

usage( 'Invalid port' ) if( !defined( $port ) || $port !~ /^\d+$/ );
usage( 'Port number out of rang' ) if( $port < 1 || $port > 65535 );
usage( 'Invalid database name' ) if( !defined( $dbname ) || length( $dbname ) == 0 );
usage( 'Invalid username' ) if( !defined( $user ) || length( $user ) == 0 );
usage( 'Invalid host name' ) if( !defined( $host ) || length( $host ) == 0 );

$CONFIG_MANAGER = ConfigManager->new( config_file => $config_file );

# These configs that cannot be reloaded and only take effect on restart
$ENABLE_FAST_DELETE = $CONFIG_MANAGER->get_config_value( 'enable_fast_delete' );

my $conn_string = "dbi:Pg:dbname=${dbname};host=${host};port=${port}";
my $pg_conn_string = "dbi:Pg:dbname=postgres;host=${host};port=${port}";
$CONNECTION_MAP->{connection_string}    = $conn_string;
$CONNECTION_MAP->{pg_connection_string} = $pg_conn_string;
$CONNECTION_MAP->{user_name}            = $user;
$CONNECTION_MAP->{dbname}               = $dbname;

unless( defined( $DAEMONIZE ) && $DAEMONIZE )
{
    daemonize();
    $PARENT_PID = $PROCESS_ID;
}

# Pre-flight checks
my $handle = &db_connect();

croak( 'Could not connect to the database' ) unless( $handle );


unless( check_extension( $handle ) )
{
    croak( "$EXTENSION_NAME doesn't seem to be installed" );
}

if( !check_extension_running( $handle ) )
{
    croak(
        'There appears to be another instance of '
      . "$EXTENSION_NAME running on this database\n"
    );
}

unless( shm_pre_cleanup() )
{
    _log( $LOG_LEVEL_ERROR, "Failed to prune shared memory on startup" );
}
shminit( $$ );

my $worker_data = get_worker_list( $handle );

$handle->disconnect();
undef( $handle );

## GLOBAL SHM VARIABLES
my $WORKER_STATUSES      = {};
my $shm_init_err         = 0;

unless( get_or_create_shm( $WS_KEY ) )
{
    do_lock( $WS_KEY, $WRITE_LOCK );
    unless( writemem( $WS_KEY, $WORKER_STATUSES ) )
    {
        warn "Failed to initialize worker statuses\n";
        $shm_init_err = 1;
    }
    do_lock( $WS_KEY, $WRITE_UNLOCK );
}

# Wipe and start fresh if we crashed previously
my $worker_mapping = {};
$WORKER_STATUSES   = {};
# Time to fork workers
# Lock status struct to pause workers while we wait to start everything

if( !defined( $worker_data ) || scalar( @{$worker_data} ) == 0 )
{
    _log( $LOG_LEVEL_INFO, "No workers to start, please populate pgctblmgr.tb_maintenance_object" );
}
else
{
    do_lock( $WS_KEY, $WRITE_LOCK );
    foreach my $worker_entry( @{$worker_data} )
    {
        my $filter_tables         = $worker_entry->{filter_tables};
        my $pk_maintenance_object = $worker_entry->{maintenance_object};
        my $ct_name               = $worker_entry->{name};
        my $child_pid             = fork();

        if( defined( $child_pid ) and $child_pid == 0 )
        {
            &worker_entrypoint(
                $filter_tables,
                $pk_maintenance_object
            );
            exit( 0 );
        }
        elsif( defined( $child_pid ) and $child_pid > 0 )
        {
            $worker_mapping->{$pk_maintenance_object} = $child_pid;
            $WORKER_STATUSES->{$child_pid}->{status}             = $WORKER_STATUS_STARTUP;
            $WORKER_STATUSES->{$child_pid}->{shutdown}           = 0;
            $WORKER_STATUSES->{$child_pid}->{replace}            = 0;
            $WORKER_STATUSES->{$child_pid}->{maintenance_object} = $pk_maintenance_object;
            $WORKER_STATUSES->{$child_pid}->{name}               = $ct_name;
            $WORKER_STATUSES->{$child_pid}->{backend_pid}        = 0;
            _log( $LOG_LEVEL_DEBUG, "Parent created child $child_pid" );
        }
        else
        {
            _log( $LOG_LEVEL_FATAL, "Failed to fork worker process" );
        }
    }

    # We've started workers, lets start processing WAL
    _log( $LOG_LEVEL_INFO, "All workers started" );
    writemem( $WS_KEY, $WORKER_STATUSES );
    do_lock( $WS_KEY, $WRITE_UNLOCK );
}

&set_program_name( undef, "parent process" );
parent_loop(
    $worker_mapping
);
_log( $LOG_LEVEL_ERROR, "Parent exited main loop" );
if( defined $SKIP_SHM_CLEANUP && $SKIP_SHM_CLEANUP )
{
    do_shm_cleanup();
}

exit( 0 );

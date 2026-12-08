#!/usr/bin/perl

use strict;
use warnings;

use DBI;
use Params::Validate qw( :all );
use Carp;
use Readonly;
use English qw( -no_match_vars );
use Perl6::Export::Attrs;

use Getopt::Std;
use Time::HiRes qw( gettimeofday tv_interval );
use IO::Socket;
use IO::Select;
use Net::Ping;
use Errno;
use Data::Dumper;
use Socket;

use constant SIOCGIFADDR => 0x8915;
#require 'sys/ioctl.ph';

use FindBin;
use lib "$FindBin::Bin/lib";

use Util;
use ConfigManager;
use DB;

our $OUTPUT_AUTOFLUSH = 1;
our $|                = 1;

my $got_sighup      = 0;
my $LOG_FILE        = '';
my $LOG_FH          = undef;
my $handle;
my $DAEOMONIZE      = 0;
our $PARENT_PID      = getppid() || $PROCESS_ID;
our $XID_SERVICE_PID;
my $XID_SERVICE_PORT;
my $MAX_RESERVATION_TIME;
my $CACHE_AGE_DEFAULT = 5;
my $CLIENT_READ_TIMEOUT = 1;

# DB lib globals
our $CONFIG_MANAGER;
our $CONNECTION_MAP              = {};
our $SKIP_LOCK_CHECK             = 0;
our $LOCAL_PK_MAINTENANCE_OBJECT = -1;

# There are some commented out sections that should stay in-place
# related to the XID service in DB.pm and parts of this file.
# They relate to global snapshotting and lock detection.
# Once PostgreSQL supports importing snapshots across databases.
Readonly my $XID_REGISTER_LOCATION => <<"END_SQL";
INSERT INTO ${SCHEMA_NAME}.tb_location
            (
                location,
                hostname,
                port,
                namespace
            )
     VALUES
            (
                0,
                ?,
                ?,
                'XID_SERVICE'
            )
ON CONFLICT ( location )
         DO UPDATE
        SET hostname  = EXCLUDED.hostname,
            port      = EXCLUDED.port,
            namespace = EXCLUDED.namespace;
END_SQL

sub get_interface_address($)
{
    my( $interface ) = validate_pos(
        @_,
        { type => SCALAR },
    );

    my $socket;

    socket(
        $socket,
        PF_INET,
        SOCK_STREAM,
        ( getprotobyname('tcp') )[2]
    ) || return undef;

    my $buf = pack( 'a256', $interface );

	if( ioctl( $socket, SIOCGIFADDR(), $buf ) )
	{
        my @address = unpack( 'x20 C4', $buf );

        if( scalar( @address ) > 0 )
        {
		    return join( '.', @address );
        }
	}

    return undef;
}

sub determine_local_host()
{
    # Determine a reachable host for this service. We'll try to use localhost first
    # from the perspective of the regular pg_ctblmgr service, but in the case that
    # this service is not running locally, we find a backup address
    if( defined( $CONFIG_MANAGER ) )
    {
        my $potential_host = $CONFIG_MANAGER->get_config_value( 'xid_service_host' );
        if( defined $potential_host )
        {
            return $potential_host;
        }
    }

    my @interfaces;
    # fetch using ip addr
    my $result = `ip addr show | grep "^[0-9]:" | grep -e "state UP" | cut -d ':' -f2`;
    chomp( $result );

    my @prepruned = split( "\n", $result );

    foreach my $if( @prepruned )
    {
        $if =~ s/^\s+//;
        $if =~ s/\s+$//;
        push( @interfaces, $if );
    }

    if( scalar( @interfaces ) == 0 )
    {
        # try with ifconfig
        $result = `ifconfig | grep "^[[:alnum:]]" | grep -e "UP" | cut -d ':' -f1`;
        chomp( $result );

        @prepruned = split( "\n", $result );

        foreach my $interface( @prepruned )
        {
            $interface =~ s/^\s+//;
            $interface =~ s/\s+$//;
            next if( $interface eq 'lo' );
            push( @interfaces, $interface );
        }
    }

    return if( scalar( @interfaces ) == 0 );
    my @routable_ips;

    my $p = Net::Ping->new( 'syn' );

    return unless( $p );
    foreach my $interface( @interfaces )
    {
        my $interface_ip = get_interface_address( $interface );
        next unless( $interface_ip );
        next unless( $p );
        $p->bind( $interface_ip );
        if( $p->ping( '8.8.8.8', 2 ) )
        {
            push( @routable_ips, $interface_ip );
        }
        elsif( $p->ping( '1.1.1.1', 2 ) )
        {
            push( @routable_ips, $interface_ip );
        }
    }

    return if( scalar( @routable_ips ) == 0 );

    return $routable_ips[0];
}

sub xid_service_register()
{
    return 0 unless( xid_service_lock( $handle ) );
    # Determine routable ip
    my $host = determine_local_host();
    $host    = 'localhost' if( !defined( $host ) );

    my $reg_sth = $handle->prepare( $XID_REGISTER_LOCATION );

    return 0 unless( defined( $reg_sth ) );
    $reg_sth->bind_param( 1, $host );
    $reg_sth->bind_param( 2, $XID_SERVICE_PORT );

    return 0 unless( $reg_sth->execute() );
    return 1;
}

sub _rollback_and_disconnect($)
{
    my( $handle ) = validate_pos(
        @_,
        { type => OBJECT },
    );

    $handle->do( 'ROLLBACK' );
    $handle->disconnect();
    return;
}

sub _release_slot_handle($)
{
    my( $handle ) = validate_pos(
        @_,
        { type => OBJECT }
    );

    return unless( $handle->ping() );

    my $released = eval { $handle->do( 'ROLLBACK' ) };
    unless( $released )
    {
        _log(
            $LOG_LEVEL_WARNING,
            'Failed to ROLLBACK placeholder transaction: '
          . ( $EVAL_ERROR || $handle->errstr || 'unknown error' )
          . ' - terminating bad connection.'
        );

        eval { $handle->disconnect(); 1 };
    }

    return;
}

sub _slot_age($$)
{
    my( $slot, $now ) = @_;

    return undef unless( defined( $slot ) && defined( $slot->{created} ) );
    return tv_interval( $slot->{created}, $now );
}

sub _should_retire_slot($$$$)
{
    my( $slot, $max_age_sec, $max_reservation_sec, $now ) = @_;

    my $age = _slot_age( $slot, $now );

    return 0 unless( defined( $age ) );
    return 1 if( $age >= $max_reservation_sec );
    return 0 if( defined( $slot->{reserved} ) );
    return 1 if( $age >= $max_age_sec );

    return 0;
}

sub _bucket_time($$)
{
    my( $bucket_times, $bucket_id ) = @_;

    return $bucket_times->[$bucket_id] if( defined( $bucket_times->[$bucket_id] ) );

    for( my $i = $#$bucket_times; $i >= 0; $i-- )
    {
        return $bucket_times->[$i] if( defined( $bucket_times->[$i] ) );
    }

    return 0;
}

sub _empty_slot()
{
    return {
        xid      => undef,
        handle   => undef,
        created  => undef,
        snapshot => undef,
        reserved => undef,
        next     => {
            xid      => undef,
            handle   => undef,
            created  => undef,
            snapshot => undef,
            reserved => undef,
        },
    };
}

sub _retire_slot($$$)
{
    my( $slot, $bucket_id, $message ) = @_;

    _log(
        $LOG_LEVEL_DEBUG,
        "Retiring snapshot $slot->{snapshot} (XID " . ( $slot->{xid} // 'none' )
      . " for bucket id $bucket_id: $message"
    );

    _release_slot_handle( $slot->{handle} ) if( defined( $slot->{handle} ) );

    $slot->{handle}   = undef;
    $slot->{xid}      = undef;
    $slot->{snapshot} = undef;
    $slot->{created}  = undef;
    $slot->{reserved} = undef;

    return;
}

sub _promote_next($)
{
    my( $slot ) = @_;

    $slot->{handle}   = $slot->{next}->{handle};
    $slot->{xid}      = $slot->{next}->{xid};
    $slot->{snapshot} = $slot->{next}->{snapshot};
    $slot->{created}  = $slot->{next}->{created};
    $slot->{reserved} = $slot->{next}->{reserved};

    $slot->{next} = {
        xid      => undef,
        handle   => undef,
        snapshot => undef,
        created  => undef,
        reserved => undef,
    };

    return;
}

sub _cache_age_limit()
{
    if( defined( $MAX_RESERVATION_TIME ) && $MAX_RESERVATION_TIME < $CACHE_AGE_DEFAULT )
    {
        return $MAX_RESERVATION_TIME;
    }

    return $CACHE_AGE_DEFAULT;
}

sub _open_listener($)
{
    my( $port ) = @_;
    my $listen = IO::Socket::INET->new(
        LocalPort => $port,
        Proto     => 'tcp',
        LocalAddr => '0.0.0.0',
        Listen    => 10,
        ReuseAddr => 1,
    );

    return unless( defined( $listen ) );

    $listen->autoflush( 1 );

    return( $listen, IO::Select->new( $listen ) );
}

sub _resize_buckets($$)
{
    my( $local_xid_map, $bucket_count ) = @_;

    foreach my $bucket_id( sort { $a <=> $b } keys %$local_xid_map )
    {
        next if( $bucket_id < $bucket_count );

        my $slot = $local_xid_map->{$bucket_id};

        _release_slot_handle( $slot->{handle} ) if( defined( $slot->{handle} ) );
        _release_slot_handle( $slot->{next}->{handle} ) if( defined( $slot->{next}->{handle} ) );

        _log( $LOG_LEVEL_INFO, "Removing XID bucket $bucket_id after config reload" );

        delete( $local_xid_map->{$bucket_id} );
    }

    for( my $bucket_id = 0; $bucket_id < $bucket_count; $bucket_id++ )
    {
        next if( defined( $local_xid_map->{$bucket_id} ) );

        $local_xid_map->{$bucket_id} = _empty_slot();

        _log( $LOG_LEVEL_INFO, "Adding XID bucket $bucket_id after reload" );
    }

    return;
}

sub _client_send($$)
{
    my( $client, $payload ) = @_;
    my $sent = $client->send( $payload );

    _log( $LOG_LEVEL_ERROR, "Failed to send snapshot response to client: $OS_ERROR" ) unless( defined( $sent ) );

    return;
}

sub _client_read_request($)
{
    my( $client ) = @_;

    my $selector = IO::Select->new( $client );

    return unless( $selector->can_read( $CLIENT_READ_TIMEOUT ) );
    my $data = '';
    my $read = $client->recv( $data, 1024 );
    return unless( defined( $read ) );

    return $data;
}

sub _serve_snapshot($$$)
{
    my( $client, $local_xid_map, $snap_cache ) = @_;

    my $client_id   = $client->peerhost() || 'unknown';
    my $client_port = $client->peerport() || 'unknown';
    my $data        = _client_read_request( $client );

    if( !defined( $data ) )
    {
        _log( $LOG_LEVEL_ERROR, "Timeout or bad read request from $client_id:$client_port" );
        return;
    }

    if( length( $data ) == 0 )
    {
        _log( $LOG_LEVEL_WARNING, "Empty snapshot request from $client_id:$client_port" );
        return;
    }

    my $xid = 0 + $data; # int coersion

    if( $xid <= 0 )
    {
        _log( $LOG_LEVEL_ERROR, "Invalid XID request ($xid) from $client_id:$client_port" );
        return;
    }

    if( defined( $snap_cache->{$xid} ) )
    {
        my $cached = $snap_cache->{$xid};
        my $slot   = defined( $cached->{bucket} ) ? $local_xid_map->{$cached->{bucket}} : undef;

        if(
             defined( $slot )
             && defined( $slot->{snapshot} )
             && $slot->{snapshot} eq $cached->{snapshot}
          )
        {
            $slot->{reserved} = [gettimeofday()];
            _client_send( $client, $cached->{snapshot} );
            return;
        }

        delete( $snap_cache->{$xid} );
    }

    my $candidates = {};

    foreach my $bucket_id( sort { $a <=> $b } keys %$local_xid_map )
    {
        my $current_slot  = $local_xid_map->{$bucket_id};
        my $candidate_xid = $current_slot->{xid};

        if( defined( $candidate_xid ) && $candidate_xid < $xid )
        {
            $candidates->{$candidate_xid} = $bucket_id;
        }
    }

    if( scalar( keys %$candidates ) == 0 )
    {
        _client_send( $client, '-1' );
        _log( $LOG_LEVEL_DEBUG, "No good candidate for XID $xid" );
        return;
    }

    my @sorted_candidates  = sort { $a <=> $b } keys %$candidates;
    my $best_candidate     = $sorted_candidates[-1];
    my $best_candidate_ind = $candidates->{$best_candidate};
    my $slot               = $local_xid_map->{$best_candidate_ind};
    my $snapshot           = $slot->{snapshot};

    _log(
        $LOG_LEVEL_DEBUG,
        "Received request for Snapshot of '$xid' or older, sent '$snapshot', ($best_candidate)"
    );
    _client_send( $client, $snapshot );

    $slot->{reserved} = [ gettimeofday() ];

    $snap_cache->{$xid} = {
        snapshot => $snapshot,
        bucket   => $best_candidate_ind,
        age      => $slot->{reserved},
    };

    return;
}

sub new_xid_placeholder($$$$)
{
    my( $new_handle, $new_xid, $new_snapshot, $xid_idle_timeout ) = validate_pos(
        @_,
        { type => SCALARREF },
        { type => SCALARREF },
        { type => SCALARREF },
        { type => SCALAR },
    );

    if( !defined( $$new_handle ) )
    {
        $$new_handle = &db_connect( $$new_handle );
        return 0 unless( $$new_handle );
    }

    unless(
            $$new_handle->do( "SET idle_session_timeout = ?", undef, $xid_idle_timeout )
         && $$new_handle->do( "SET idle_in_transaction_session_timeout = ?", undef, $xid_idle_timeout )
          )
    {
        _log(
            $LOG_LEVEL_ERROR,
            'Failed to set timeouts on placeholder connection: ' . ( $$new_handle->errstr // 'unknown error' )
        );
    }

    $$new_handle->do( 'BEGIN' );

    my $sth = $$new_handle->prepare( 'SELECT txid_current() AS xid' );

    unless( $sth )
    {
        _rollback_and_disconnect( $$new_handle );
        return 0;
    }

    unless( $sth->execute() )
    {
        $sth->finish();
        _rollback_and_disconnect( $$new_handle );
        return 0;
    }

    my $row = $sth->fetchrow_hashref();
    $$new_xid = $row->{xid};
    $sth->finish();

    if( $$new_xid =~ m/^\d+$/ )
    {
        $sth = $$new_handle->prepare(
            'SELECT pg_export_snapshot() AS snapshot'
        );

        unless( $sth )
        {
            _rollback_and_disconnect( $$new_handle );
            return 0;
        }

        unless( $sth->execute() )
        {
            $sth->finish();
            _rollback_and_disconnect( $$new_handle );
            return 0;
        }

        $row = $sth->fetchrow_hashref();
        $$new_snapshot = $row->{snapshot};
        $sth->finish();
        $$new_handle->do(
            "SET application_name = '$EXTENSION_NAME snapshot for $$new_xid ($$new_snapshot)'"
        );

        $$new_handle->do( 'SELECT 1' );
        return 1;
    }

    $$new_handle->do( 'ROLLBACK' );
    $$new_handle->disconnect();
    return 0;
}

sub xid_service_entry() :Export( :MANDATORY )
{
    my $ENABLE_FAST_DELETE   = $CONFIG_MANAGER->get_config_value( 'enable_fast_delete' );
    my $XID_BUCKET_TIMES     = $CONFIG_MANAGER->get_config_value( 'xid_bucket_times' );
    my $XID_BUCKET_COUNT     = $CONFIG_MANAGER->get_config_value( 'xid_bucket_count' );
    my $XID_IDLE_TIMEOUT     = $CONFIG_MANAGER->get_config_value( 'xid_idle_timeout' );
    $XID_SERVICE_PORT        = $CONFIG_MANAGER->get_config_value( 'xid_service_port' );
    $MAX_RESERVATION_TIME    = $CONFIG_MANAGER->get_config_value( 'xid_max_reservation_time' );
    my $local_xid_map        = {};
    my $bucket_id            = 0;

    unless( defined( $XID_BUCKET_COUNT ) && $XID_BUCKET_COUNT > 0 )
    {
        _log( $LOG_LEVEL_ERROR, 'xid_bucket_count is not a positive integer, no snapshots will be produced' );
        $XID_BUCKET_COUNT = 0;
    }

    for( $bucket_id = 0; $bucket_id < $XID_BUCKET_COUNT; $bucket_id++ )
    {
        $local_xid_map->{$bucket_id} = _empty_slot();
    }

    unless( $ENABLE_FAST_DELETE )
    {
        print( 'Fast delete is not enabled!' );
        exit( 0 );
    }

    set_xid_service_pid( $PROCESS_ID );
    $SIG{HUP} = sub { $got_sighup = 1; };
    $handle = &db_connect();

    unless( xid_service_register() )
    {
        print "Could not register!\n";
    }

    set_program_name( $handle, 'pg_ctblmgr XID Reservation Service' );

    my( $listen, $select ) = _open_listener( $XID_SERVICE_PORT );

    if( !defined $listen )
    {
        croak( "Failed to listen on TCP port $XID_SERVICE_PORT: $OS_ERROR by $PROCESS_ID" );
    }

    my $snap_cache = {};
    my $bound_port = $XID_SERVICE_PORT;
    my $cache_age  = _cache_age_limit();
# Main loop
    while( 1 )
    {
        if( $got_sighup )
        {
            $CONFIG_MANAGER->load_configs( 1 );
            $got_sighup           = 0;
            $ENABLE_FAST_DELETE   = $CONFIG_MANAGER->get_config_value( 'enable_fast_delete' );
            $XID_BUCKET_TIMES     = $CONFIG_MANAGER->get_config_value( 'xid_bucket_times' );
            $XID_BUCKET_COUNT     = $CONFIG_MANAGER->get_config_value( 'xid_bucket_count' );
            $XID_IDLE_TIMEOUT     = $CONFIG_MANAGER->get_config_value( 'xid_idle_timeout' );
            $XID_SERVICE_PORT     = $CONFIG_MANAGER->get_config_value( 'xid_service_port' );
            $MAX_RESERVATION_TIME = $CONFIG_MANAGER->get_config_value( 'xid_max_reservation_time' );

            unless( $ENABLE_FAST_DELETE )
            {
                _log( $LOG_LEVEL_INFO, 'Fast delete has been disabled, XID service is exiting' );
                exit( 0 );
            }
            
            $cache_age = _cache_age_limit();

            if( !defined( $XID_BUCKET_COUNT ) || $XID_BUCKET_COUNT < 1 )
            {
                _log(
                    $LOG_LEVEL_ERROR,
                    'Invalid xid_bucket_count after reload, keeping '
                  . scalar( keys %$local_xid_map ) . ' buckets'
                );

                $XID_BUCKET_COUNT = scalar( keys %$local_xid_map );
            }
            elsif( $XID_BUCKET_COUNT != scalar( keys %$local_xid_map ) )
            {
                _resize_buckets( $local_xid_map, $XID_BUCKET_COUNT );
            }

            if( !defined( $XID_SERVICE_PORT ) || $XID_SERVICE_PORT != $bound_port )
            {
                my( $new_listen, $new_select ) = _open_listener( $XID_SERVICE_PORT );

                if( defined( $new_listen ) )
                {
                    $listen->close();
                    $listen     = $new_listen;
                    $select     = $new_select;
                    $bound_port = $XID_SERVICE_PORT;

                    _log( $LOG_LEVEL_INFO, "XID Service is now listening on port $bound_port" );
                }
                else
                {
                    _log(
                        $LOG_LEVEL_ERROR,
                        "Failed to listen on port $XID_SERVICE_PORT: $OS_ERROR. Staying on $bound_port"
                    );

                    $XID_SERVICE_PORT = $bound_port;
                }

                xid_service_register();
            }
        }

        ## Bucket management logic
        foreach my $bucket_id( sort { $a <=> $b } keys %$local_xid_map )
        {
            my $current_slot = $local_xid_map->{$bucket_id};
            my $now          = [gettimeofday()];
            my $bucket_time  = _bucket_time( $XID_BUCKET_TIMES, $bucket_id );
            my $max_age_sec  = ( $bucket_time * 2 );
            my $slot_age     = _slot_age( $current_slot, $now );
            
            if(
                    defined( $current_slot->{reserved} )
                 && tv_interval( $current_slot->{reserved}, $now ) >= $MAX_RESERVATION_TIME
              )
            {
                $current_slot->{reserved} = undef;
            }

            if( defined( $current_slot->{handle} ) && !$current_slot->{handle}->ping() )
            {
                _retire_slot( $current_slot, $bucket_id, 'placeholder connection died' );
                $slot_age = undef;
            }

            if( !$current_slot->{next}->{handle} )
            {
                if(
                        !defined( $current_slot->{reserved} )
                     && defined( $current_slot->{handle} )
                     && defined( $slot_age )
                     && $slot_age < $bucket_time
                  )
                {
                    next;
                }

                my $retirement = _should_retire_slot(
                    $current_slot,
                    $max_age_sec,
                    $MAX_RESERVATION_TIME,
                    $now
                );

                if( defined( $current_slot->{handle} ) && $retirement )
                {
                    _retire_slot(
                        $current_slot,
                        $bucket_id,
                        'maximum lifetime reached'
                    );
                }

                my $new_handle;
                my $new_xid;
                my $new_snapshot;

                if( !new_xid_placeholder( \$new_handle, \$new_xid, \$new_snapshot, $XID_IDLE_TIMEOUT ) )
                {
                    _log( $LOG_LEVEL_ERROR, "Failed to create new XID snapshot" );
                }
                else
                {
                    $current_slot->{next} = {
                        handle   => $new_handle,
                        xid      => $new_xid,
                        snapshot => $new_snapshot,
                        created  => [ gettimeofday() ],
                        reserved => undef,
                    };
                }
            }
            else
            {
                if( !$current_slot->{handle} )
                {
                    _promote_next( $current_slot );
                }
                else
                {
                    if(
                        _should_retire_slot(
                            $current_slot,
                            $max_age_sec,
                            $MAX_RESERVATION_TIME,
                            $now
                        )
                      )
                    {
                        my $old_handle = $current_slot->{handle};
                        my $new_xid;
                        my $new_snapshot;

                        _release_slot_handle( $old_handle );
                        _promote_next( $current_slot );

                        if( !new_xid_placeholder( \$old_handle, \$new_xid, \$new_snapshot, $XID_IDLE_TIMEOUT ) )
                        {
                            _log( $LOG_LEVEL_ERROR, "Failed to create new XID snapshot" );
                        }
                        else
                        {
                            $current_slot->{next} = {
                                handle   => $old_handle,
                                xid      => $new_xid,
                                snapshot => $new_snapshot,
                                created  => [ gettimeofday() ],
                                reserved => undef,
                            };
                        }
                    }
                }
            }
        }

        foreach my $xid( keys %$snap_cache )
        {
            my $age = tv_interval( $snap_cache->{$xid}->{age}, [ gettimeofday() ] );
            delete( $snap_cache->{$xid} ) if( $age > $cache_age );
        }

        check_parent_is_running();

        my @ready = $select->can_read( 1 );
        if( @ready )
        {
            my $client = $listen->accept();
            if( defined( $client ) )
            {
                $client->autoflush( 1 );
                eval { _serve_snapshot( $client, $local_xid_map, $snap_cache ); 1 }
                    or _log( $LOG_LEVEL_ERROR, "Error handling snapshot request: $EVAL_ERROR" );
                eval { $client->shutdown( SHUT_RDWR ); $client->close(); 1 }
                    or _log( $LOG_LEVEL_ERROR, "Failed to close client connection: $EVAL_ERROR" );
            }
            else
            {
                _log( $LOG_LEVEL_ERROR, "Failed to accept connection on port $bound_port: $EVAL_ERROR" );
            }
        }

        if( defined( $handle ) && $handle->pg_ping < 0 )
        {
            _log( $LOG_LEVEL_ERROR, 'DB handle died, reconnecting' );
            $handle = &db_connect( $handle );
            xid_service_register();
        }
    }

    return;
}

1;

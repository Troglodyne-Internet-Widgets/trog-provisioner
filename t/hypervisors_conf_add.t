#!/usr/bin/env perl
use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';

=head1 NAME

t/hypervisors_conf_add.t - scripts/hypervisors_conf_add: a key that a block of
the hypervisors.conf of the operator lacks comes from the rendered block, and
nothing else in the file changes

=cut

use Test::More;
use Test::NoWarnings;
use File::Temp qw{tempdir};
use File::Slurper();
use File::Slurper::Temp();
use IPC::Run3();
use FindBin;
use FindBin::libs;
use Trog::Hypervisors();

my $script = "$FindBin::Bin/../scripts/hypervisors_conf_add";

my $RENDERED = <<'CONF';
[hv1]
libvirt_uri    = qemu+ssh://runner@hv1.test.test/system
dhcp_nics      = virbr0
ip_db          = /var/lib/trog-provisioner/ips.db
ip_perl        = /opt/perl5/current/bin/perl

[hv2]
libvirt_uri    = qemu+ssh://runner@hv2.test.test/system
ip_db          = /srv/hv2/ips.db

[new]
libvirt_uri    = qemu+ssh://runner@new.test.test/system
ip_db          = /srv/new/ips.db
CONF

# Runs the script on a hypervisors.conf of $text, with the rendered copy above,
# for @keys.  Returns the file after, what the script printed, and its exit
# status.
sub added ( $text, @keys ) {
    my $dir = tempdir( CLEANUP => 1 );
    File::Slurper::Temp::write_text( "$dir/hypervisors.conf", $text );
    File::Slurper::Temp::write_text( "$dir/rendered",         $RENDERED );
    chmod 0640, "$dir/hypervisors.conf";

    IPC::Run3::run3( [ $^X, $script, "$dir/hypervisors.conf", "$dir/rendered", @keys ], \undef, \my $out, \my $err );
    diag $err if $err;
    return ( File::Slurper::read_text("$dir/hypervisors.conf"), $out // q{}, $? >> 8, "$dir/hypervisors.conf" );
}

subtest 'a key that a block lacks goes at the end of that block' => sub {
    my ( $after, $out, $rc, $path ) = added( <<'CONF', qw{ip_db ip_perl} );
; the fleet, by hand
[hv1]
libvirt_uri    = qemu+ssh://runner@hv1.test.test/system
dhcp_nics      = virbr0
; the end of hv1

[hv2]
libvirt_uri    = qemu+ssh://runner@hv2.test.test/system
ip_db          = /somewhere/else/ips.db

[mine]
libvirt_uri    = qemu+ssh://me@mine.test.test/system
CONF

    is( $rc,    0,        'it exits 0' );
    is( $after, <<'CONF', 'each key of hv1 after its last key, and the rest of the file as it was' );
; the fleet, by hand
[hv1]
libvirt_uri    = qemu+ssh://runner@hv1.test.test/system
dhcp_nics      = virbr0
ip_db          = /var/lib/trog-provisioner/ips.db
ip_perl        = /opt/perl5/current/bin/perl
; the end of hv1

[hv2]
libvirt_uri    = qemu+ssh://runner@hv2.test.test/system
ip_db          = /somewhere/else/ips.db

[mine]
libvirt_uri    = qemu+ssh://me@mine.test.test/system
CONF
    is( $out,                                                     "hypervisors_conf_add: added ip_db to [hv1] of $path\nhypervisors_conf_add: added ip_perl to [hv1] of $path\n", 'and it says what it added' );
    is( ( stat $path )[2] & oct(7777),                            oct(640),                                                                                                       'with the mode that the file had' );
    is( Trog::Hypervisors->load($path)->hypervisor('hv1')->ip_db, '/var/lib/trog-provisioner/ips.db',                                                                             'which the runner reads back' );
};

subtest 'only the keys that it is named, and only for a block that is there' => sub {
    my ( $after, $out ) = added( "[hv1]\nlibvirt_uri = qemu+ssh://runner\@hv1.test.test/system\n", 'ip_db' );
    is( $after, "[hv1]\nlibvirt_uri = qemu+ssh://runner\@hv1.test.test/system\nip_db          = /var/lib/trog-provisioner/ips.db\n", 'ip_perl is not named, and the block that only the render has stays out' );
    like( $out, qr/added[ ]ip_db[ ]to[ ]\[hv1\]/, 'one line for the one key' );
};

subtest 'a file with nothing to add is not written' => sub {
    my $text = "[hv2]\nlibvirt_uri = qemu+ssh://runner\@hv2.test.test/system\nip_db = /kept/ips.db\n";
    my ( $after, $out, $rc ) = added( $text, qw{ip_db ip_perl} );
    is( $rc,    0,     'it exits 0' );
    is( $after, $text, 'the value of the operator stays' );
    is( $out,   q{},   'and it says nothing' );
};

subtest 'a block with no key, and a file with no newline at its end' => sub {
    my ($after) = added( "[mine]\nlibvirt_uri = x\n[hv1]", 'ip_db' );
    is( $after, "[mine]\nlibvirt_uri = x\n[hv1]\nip_db          = /var/lib/trog-provisioner/ips.db\n", 'the key goes after the header, on a line of its own' );
};

Test::NoWarnings::had_no_warnings();
done_testing();

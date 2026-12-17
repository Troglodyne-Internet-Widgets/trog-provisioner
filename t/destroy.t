#!/usr/bin/env perl

use 5.041;

use strict;
use warnings FATAL => 'all';

use re '/aasx';
no autovivification;

=head1 NAME

t/destroy.t - bin/destroy: tearing a guest down without taking its neighbors

=cut

use Test::More;
use Test::Fatal   qw{exception};
use Capture::Tiny qw{capture capture_stdout};
use IPC::Run3();
use Test::MockModule qw{strict};
use File::Temp       qw{tempdir};
use File::Path       qw{make_path};
use File::Slurper();
use File::Slurper::Temp();
use Pod::Usage();

use FindBin;
use FindBin::libs;

# Never the installation's real /etc/trog-provisioner: what these assert on
# should not depend on which machine they run on, or on what is deployed there.
## no critic (CompileTime) -- setting it at compile time is the point:
## anything that reads it must be loaded after, not before.
BEGIN { require File::Temp; $ENV{TROG_PROVISIONER_CONFIG} = File::Temp::tempdir( CLEANUP => 1 ) }    ## no critic (Variables::RequireLocalizedPunctuationVars) -- read after BEGIN returns, so it cannot be local to it
use Provisioner::Cookbook();
use Trog::HV();

# Loaded so Test::MockModule has a package to attach to: Trog::HV requires its
# backend lazily, and it is named only as a string below.
use Trog::HV::Libvirt();      ## no critic (ProhibitUnusedImports)
use Trog::HV::OpenStack();    ## no critic (ProhibitUnusedImports)

# These patterns quotemeta a literal on purpose: a fixture string this test
# wrote itself, full of dots and slashes that would otherwise need escaping one
# at a time.  The policy is about production code, where a \Q...\E round
# anything but an interpolated value is usually an accident.
## no critic (RegularExpressions::PreventUselessMetacharacterEscapes)

require_ok("$FindBin::Bin/../bin/destroy")
  or BAIL_OUT('bin/destroy does not load; the install is incomplete');

# Point the hypervisor's domain dir at a temp tree.  Everything else in the
# script picks this same object back up with Trog::HV->new().
my $tmpdir = tempdir( CLEANUP => 1 );
Trog::HV->forget();
Trog::HV->new( domain_dir => $tmpdir );

sub make_domain_dir {
    my ($domain) = @_;
    my $dir = "$tmpdir/$domain";
    make_path($dir);

    # Write a fake pubkey
    File::Slurper::Temp::write_text( "$dir/key.rsa.pub", "ssh-rsa AAAA fake-key-$domain comment\n" );
    return $dir;
}

# --- destroy_disks ---

subtest 'destroy_disks removes the guest disks and nothing shared' => sub {
    my $domain = 'test.example';

    my ( @deleted, %exists );
    %exists = map { $_ => 1 } ( "$domain-qcow2", "$domain-cloudinit.iso", 'baseimage-qcow2' );

    my $hv_mock = Test::MockModule->new('Trog::HV::Libvirt');
    $hv_mock->redefine( volume        => sub { $exists{ $_[1] } } );
    $hv_mock->redefine( delete_volume => sub { push @deleted, $_[1]; return 1 } );

    my $pruned = 0;
    $hv_mock->redefine( prune_base_images => sub { $pruned++; return () } );

    Trog::Bin::Destroy::destroy_disks( $domain, 1 );
    is_deeply( \@deleted, [], 'dryrun removes nothing' );
    is( $pruned, 0, 'and not an old base image either' );

    Trog::Bin::Destroy::destroy_disks( $domain, 0 );
    is( $pruned, 1, 'once the disk is gone, an old base image that nothing uses goes' );
    is_deeply(
        [ sort @deleted ], [ "$domain-cloudinit.iso", "$domain-qcow2" ],
        'the guest disk and its seed go'
    );
    ok(
        !( grep { index( $_, 'baseimage' ) >= 0 } @deleted ),
        'and the base image, which every other guest is layered on, does not'
    );
};

# --- remove_guest_key ---
subtest 'remove_guest_key stops only the key of the domain fetching' => sub {
    my $keys  = tempdir( CLEANUP => 1 );
    my $local = Test::MockModule->new('Trog::Local');
    $local->redefine( guest_keys => sub { return $keys } );
    for my $item (qw{gone.test.test kept.test.test}) { File::Slurper::Temp::write_text( "$keys/$item", "/bogus/$item\nssh-rsa AAAA $item\n" ); }

    my $said = capture_stdout { Trog::Bin::Destroy::remove_guest_key( 'gone.test.test', 1 ) };
    ok( -e "$keys/gone.test.test", 'a dry run leaves the key' );

    $said = capture_stdout { Trog::Bin::Destroy::remove_guest_key( 'gone.test.test', 0 ) };
    ok( !-e "$keys/gone.test.test", 'the key of the domain goes from the directory of guest keys that the installation names' );
    ok( -e "$keys/kept.test.test",  'and the key of another stays' );
    like( $said, qr/Removed[ ].*[ ]from[ ]\Q$keys\E/, 'saying so, and where from' );

    $said = capture_stdout { Trog::Bin::Destroy::remove_guest_key( 'gone.test.test', 0 ) };
    like( $said, qr/not[ ]found/, 'a key that is not there is skipped' );
};

# --- remove_rsync_modules ---
# A tenant's part is in the directory of its host, whose key would otherwise
# go on reaching the files of a domain that is gone.
subtest 'remove_rsync_modules takes the part of the domain out of every guest that served it' => sub {
    my $domain = 'tenant-gone.test';
    my %part   = map {
        my $host = $_;
        map { ( "$host $_" => "$tmpdir/$host/rsyncd.d/$domain.$_" ) } qw{conf binds}
    } qw{host-a.test host-b.test};
    my @kept = map { "$tmpdir/host-a.test/rsyncd.d/host-a.test.$_" } qw{conf binds};
    foreach my $file ( values %part, @kept ) {
        make_path( $file =~ s{/[^/]+\z}{}r );
        File::Slurper::Temp::write_text( $file, "[payload]\n" );
    }

    Trog::Bin::Destroy::remove_rsync_modules( $domain, 1 );
    for my $key ( sort keys %part ) { ok( -e $part{$key}, "a dry run removes nothing: $key" ); }

    Trog::Bin::Destroy::remove_rsync_modules( $domain, 0 );
    for my $key  ( sort keys %part ) { ok( !-e $part{$key}, "the part in $key is gone" ); }
    for my $item (@kept)             { ok( -e $item,        'and the part of the host itself stays' ); }
};

# --- revoke_grants: the authority ---
subtest 'the zone and the token of a domain come off the guest that its registrar names' => sub {
    my $domain   = 'web.lab.test.test';                              ## no critic (RegularExpressions::ProhibitRegexInStrings) -- a literal, which every match that uses it quotes with \Q
    my $cookbook = Test::MockModule->new('Provisioner::Cookbook');
    $cookbook->redefine( domain_config => sub { my ( undef, $asked ) = @_; return $asked eq $domain ? { registrar => { authority => 'NS.test.test.' } } : {} } );
    $cookbook->redefine( host_of       => sub { return } );

    my ( @ran, $rc, @asked );
    no warnings 'once';
    local *AuthorityProbe::run_cmd = sub { my ( undef, $cmd ) = @_; push( @ran, $cmd ); return $rc };
    use warnings;
    my $fleet = Test::MockModule->new('Trog::Hypervisors');
    $fleet->redefine( guest_of => sub { push( @asked, $_[1] ); return bless {}, 'AuthorityProbe' } );

    $rc = 0;
    my $removed;
    capture { $removed = Trog::Bin::Destroy::revoke_grants( $domain, 0 ) };
    is( $removed, 1, 'they are removed' );
    is_deeply( \@asked, ['ns.test.test'], 'on the authority, in the form that DNS compares' );
    like( $ran[0], qr/\Asudo[ ]-n[ ]sh[ ]-c[ ]'/,                        'as root' );
    like( $ran[0], qr{/root/bin/pdns_client[ ]release[ ]\Q$domain\E'\z}, 'which runs pdns_client release, for the domain' );

    @ran = ();
    capture { Trog::Bin::Destroy::revoke_grants( $domain, 1 ) };
    is( scalar @ran, 0, 'a dry run sends nothing' );

    $rc = 1;
    my ( undef, $warned ) = capture { $removed = Trog::Bin::Destroy::revoke_grants( $domain, 0 ) };
    is( $removed, 0, 'a command that failed removed nothing' );
    like( $warned, qr/Could[ ]not[ ]remove/, 'and says so' );

    $fleet->redefine( guest_of => sub { return } );
    ( undef, $warned ) = capture { $removed = Trog::Bin::Destroy::revoke_grants( $domain, 0 ) };
    like( $warned, qr/ns[.]test[.]test[ ]is[ ]not[ ]up/, 'an authority that is not up is named, and the destroy goes on' );

    # An authority that is up, with its key in a store that nothing opened.
    $fleet->redefine( guest_of => sub { die "No key for ns.test.test, in the store\n" } );
    ( undef, $warned ) = capture { $removed = Trog::Bin::Destroy::revoke_grants( $domain, 0 ) };
    is( $removed, 0, 'an authority that this cannot log in to removes nothing' );
    like( $warned, qr/\ACould[ ]not[ ]log[ ]in[ ]to[ ]ns[.]test[.]test,/, 'the warning says that it could not log in' );
    like( $warned, qr/\QNo key for ns.test.test, in the store\E/,         'and why' );

    is( Trog::Bin::Destroy::revoke_grants( 'other.test.test', 0 ), 0, 'a domain that names no authority has nothing to remove' );
};

# --- undelegate: the NS and the glue in the zone above ---
subtest 'the delegation of a domain comes out of the zone above, through the shortcut on its guest' => sub {
    my $domain = 'web.lab.test.test';    ## no critic (RegularExpressions::ProhibitRegexInStrings) -- a literal, which every match that uses it quotes with \Q

    # .test is reserved, and a reserved TLD has no zone above to write to.  Here
    # it stands for a public name, so that no real one is written down.
    local @Provisioner::Utils::RESERVED_TLDS = qw{invalid};

    my $cookbook = Test::MockModule->new('Provisioner::Cookbook');
    $cookbook->redefine( domain_config => sub { my ( undef, $asked ) = @_; return $asked eq $domain ? { pdns => {}, registrar => { authority => $domain } } : {} } );
    $cookbook->redefine( host_of       => sub { return } );
    my $pool = Test::MockModule->new('Provisioner::IPPool');
    $pool->redefine( assignments => sub { return { $domain => '192.0.2.6' } } );

    my ( @ran, $rc, @asked );
    no warnings 'once';
    local *UpstreamProbe::run_cmd = sub { my ( undef, $cmd ) = @_; push( @ran, $cmd ); return $rc };
    use warnings;
    my $fleet = Test::MockModule->new('Trog::Hypervisors');
    $fleet->redefine( guest_of => sub { push( @asked, $_[1] ); return bless {}, 'UpstreamProbe' } );

    $rc = 0;
    my ( $out, $removed );
    ($out) = capture { $removed = Trog::Bin::Destroy::undelegate( $domain, 0 ) };
    is( $removed, 1, 'it is removed' );
    is_deeply( \@asked, [$domain], 'on the guest of the domain, which holds the credentials of the zone above' );
    is( $ran[0], "sudo -n sh -c '/root/bin/publish_dns_records --undelegate --shortcut /opt/lexicon/upstream/$domain $domain ns1.$domain 192.0.2.6'", 'as root, by the script that wrote it, naming its nameserver and glue' );
    like( $out, qr/\QRemoved the delegation of $domain from the zone above on $domain\E/, 'and says so' );

    @ran = ();
    capture { Trog::Bin::Destroy::undelegate( $domain, 1 ) };
    is( scalar @ran, 0, 'a dry run sends nothing' );

    $fleet->redefine( guest_of => sub { return } );
    my ( undef, $warned ) = capture { $removed = Trog::Bin::Destroy::undelegate( $domain, 0 ) };
    is( $removed, 0, 'a guest that is not up removes nothing' );
    like( $warned, qr/\Q$domain is not up\E .* \Qpublish_dns_records --undelegate\E/, 'and the warning says what to run, and the destroy goes on' );

    @asked = ();
    {
        local @Provisioner::Utils::RESERVED_TLDS = qw{test};
        is( Trog::Bin::Destroy::undelegate( $domain, 0 ), 0, 'a domain under a reserved TLD has no delegation to remove' );
    }
    is( Trog::Bin::Destroy::undelegate( 'other.test.test', 0 ), 0, 'nor has a domain with no authority' );
    is_deeply( \@asked, [], 'and no guest is asked' );

    my $broken = Test::MockModule->new('Provisioner::Recipe::registrar');
    $broken->redefine( undelegation => sub { die "a configuration that the registrar refuses\n" } );
    ( undef, $warned ) = capture { $removed = Trog::Bin::Destroy::undelegate( $domain, 0 ) };
    is( $removed, 0, 'a configuration that the registrar dies on removes nothing' );
    like( $warned, qr/\Q$domain\E.*refuses/, 'and says why, and the destroy goes on' );
};

# --- revoke_grants: the zone tokens ---
subtest 'the token of a domain comes off the pdns guest that holds its zone for an account, and the zone stays' => sub {
    my $domain   = 'web.one.example.org';                            ## no critic (RegularExpressions::ProhibitRegexInStrings) -- a literal, which every match that uses it quotes with \Q
    my $cookbook = Test::MockModule->new('Provisioner::Cookbook');
    $cookbook->redefine( host_of => sub { return } );
    $cookbook->redefine(
        domain_config => sub {
            return {
                registrar => {
                    accounts => {
                        ours   => { authority => 'NS.test.test.', zones => [qw{one.example.org two.test}] },
                        hosted => { type      => 'easydns',       zones => ['three.test'] },
                    },
                },
            };
        }
    );

    my ( @ran, @asked );
    no warnings 'once';
    local *AuthorityProbe::run_cmd = sub { my ( undef, $cmd ) = @_; push( @ran, $cmd ); return 0 };
    use warnings;
    my $fleet = Test::MockModule->new('Trog::Hypervisors');
    $fleet->redefine( guest_of => sub { push( @asked, $_[1] ); return bless {}, 'AuthorityProbe' } );

    my $revoked;
    capture { $revoked = Trog::Bin::Destroy::revoke_grants( $domain, 0 ) };
    is( $revoked, 1, 'one guest is asked once' );
    is_deeply( \@asked, ['ns.test.test'], 'the authority of the account, in the form that DNS compares' );
    like( $ran[0], qr{pdns_client[ ]revoke[ ]one[.]example[.]org[ ]\Q$domain\E'\z}, 'for the zone that holds the domain, with the domain as the client' );

    @ran = ();
    capture { Trog::Bin::Destroy::revoke_grants( $domain, 1 ) };
    is( scalar @ran, 0, 'a dry run sends nothing' );
};

# --- revoke_grants: a configuration that a recipe refuses ---
subtest 'a recipe that dies on the configuration is named, and the rest are still asked' => sub {
    my $domain   = 'web.example.org';                                ## no critic (RegularExpressions::ProhibitRegexInStrings) -- a literal, which every match that uses it quotes with \Q
    my $cookbook = Test::MockModule->new('Provisioner::Cookbook');
    $cookbook->redefine( host_of => sub { return } );
    $cookbook->redefine(
        domain_config => sub {
            my ( undef, $asked ) = @_;
            return {} unless $asked eq $domain;
            return {
                registrar     => { accounts   => { one => { zones => ['dup.test'] }, two => { zones => ['dup.test'] } } },
                openvpnclient => { issue_from => 'vpn.test.test' },
            };
        }
    );

    my @asked;
    no warnings 'once';
    local *RefusedProbe::run_cmd = sub { return 0 };
    use warnings;
    my $fleet = Test::MockModule->new('Trog::Hypervisors');
    $fleet->redefine( guest_of => sub { push( @asked, $_[1] ); return bless {}, 'RefusedProbe' } );

    my ( $revoked, $warned );
    is(
        exception {
            ( undef, $warned ) = capture { $revoked = Trog::Bin::Destroy::revoke_grants( $domain, 0 ) }
        },
        undef,
        'the teardown goes on'
    );
    my $who = qr/registrar[ ]could[ ]not[ ]say[ ]what[ ]\S+/;
    $who = qr/$who.*[ ]granted[ ]\Q$domain\E/;
    my $why = qr/both[ ]list[ ]the[ ]zone/;
    like( $warned, qr/$who.*$why/s, 'and the recipe and its reason are named' );
    is_deeply( \@asked, ['vpn.test.test'], 'and what another recipe holds is still taken back' );
    is( $revoked, 1, 'which is the one revocation that ran' );
};

# --- revoke_grants: the VPN ---
subtest 'a VPN client is revoked on the server that issued it, which frees its address there' => sub {
    my $domain   = 'relay.test.test';                                ## no critic (RegularExpressions::ProhibitRegexInStrings) -- a literal, which every match that uses it quotes with \Q
    my $cookbook = Test::MockModule->new('Provisioner::Cookbook');
    $cookbook->redefine( domain_config => sub { my ( undef, $asked ) = @_; return $asked eq $domain ? { openvpnclient => { issue_from => 'vpn.test.test' } } : {} } );

    my ( @ran, $rc, @asked );
    no warnings 'once';
    local *VpnProbe::run_cmd = sub { my ( undef, $cmd ) = @_; push( @ran, $cmd ); return $rc };
    use warnings;
    my $fleet = Test::MockModule->new('Trog::Hypervisors');
    $fleet->redefine( guest_of => sub { push( @asked, $_[1] ); return bless {}, 'VpnProbe' } );

    $rc = 0;
    my ( $out, $revoked );
    ($out) = capture { $revoked = Trog::Bin::Destroy::revoke_grants( $domain, 0 ) };
    is( $revoked, 1, 'it is revoked' );
    is_deeply( \@asked, ['vpn.test.test'], 'on the server of its issue_from' );
    is( $ran[0], "sudo -n sh -c '/usr/local/sbin/openvpn-revoke-client $domain'", 'as root, by the script that also takes away its address' );
    like( $out, qr/\QRevoked the VPN certificate of $domain on vpn.test.test\E/, 'and says so' );

    @ran = ();
    capture { Trog::Bin::Destroy::revoke_grants( $domain, 1 ) };
    is( scalar @ran, 0, 'a dry run sends nothing' );

    $fleet->redefine( guest_of => sub { return } );
    my ( undef, $warned ) = capture { $revoked = Trog::Bin::Destroy::revoke_grants( $domain, 0 ) };
    is( $revoked, 0, 'a server that is not up revokes nothing' );
    like( $warned, qr/\Qvpn.test.test is not up\E .* \Qopenvpn-revoke-client $domain\E/, 'and the warning says what to run there' );

    is( Trog::Bin::Destroy::revoke_grants( 'other.test.test', 0 ), 0, 'a domain with no issue_from has nothing to revoke' );
};

# --- revoke_grants: the web relay ---
subtest 'the public names of a domain are released on its relay, which would send them to a freed address' => sub {
    my $domain   = 'web.test.test';                                                                                             ## no critic (RegularExpressions::ProhibitRegexInStrings) -- a literal, which every match that uses it quotes with \Q
    my %config   = ( nginx => { relay => 'relay.test.test', public_names => { 'shop.test.test' => { vhost => $domain } } } );
    my $cookbook = Test::MockModule->new('Provisioner::Cookbook');
    $cookbook->redefine( domain_config => sub { my ( undef, $asked ) = @_; return $asked eq $domain ? {%config} : {} } );

    my ( @ran, $rc, @asked );
    no warnings 'once';
    local *RelayProbe::run_cmd = sub { my ( undef, $cmd ) = @_; push( @ran, $cmd ); return $rc };
    use warnings;
    my $fleet = Test::MockModule->new('Trog::Hypervisors');
    $fleet->redefine( guest_of => sub { push( @asked, $_[1] ); return bless {}, 'RelayProbe' } );

    $rc = 0;
    my ( $out, $released );
    ($out) = capture { $released = Trog::Bin::Destroy::revoke_grants( $domain, 0 ) };
    is( $released, 1, 'they are released' );
    is_deeply( \@asked, ['relay.test.test'], 'on the relay of its nginx' );
    is( $ran[0], "sudo -n sh -c '/root/bin/relay_client nginx release $domain'", 'as root, by the script that registered them' );
    like( $out, qr/\QReleased the public names of $domain on relay.test.test\E/, 'and says so' );

    @ran = ();
    capture { Trog::Bin::Destroy::revoke_grants( $domain, 1 ) };
    is( scalar @ran, 0, 'a dry run sends nothing' );

    is( Trog::Bin::Destroy::revoke_grants( 'other.test.test', 0 ), 0, 'a domain with no relay has nothing to release' );
    my %public = %{ $config{nginx}{public_names} };
    $config{nginx}{public_names} = {};
    capture { $released = Trog::Bin::Destroy::revoke_grants( $domain, 0 ) };
    is( $released, 1,                                                              'a domain with a relay and no public name written releases too, because a recipe such as roundcube can add one' );
    is( $ran[0],   "sudo -n sh -c '/root/bin/relay_client nginx release $domain'", 'by the same script' );
    @ran = ();
    $config{nginx}{public_names} = \%public;

    $fleet->redefine( guest_of => sub { return } );
    my ( undef, $warned ) = capture { $released = Trog::Bin::Destroy::revoke_grants( $domain, 0 ) };
    is( $released, 0, 'a relay that is not up releases nothing' );
    like( $warned, qr/\Qrelay.test.test is not up\E .* \Qrelay_client nginx release $domain\E/, 'and the warning says what to run there' );
};

# --- The key of a runner, through Trog::Steps->revert ---
#
# The revert of the steps of trogrunner.  It reads the public half beside the
# domain rather than the store, so a destroy never stops to ask for a
# passphrase -- one that did is one nobody would run.
subtest 'a runner key comes off every hypervisor it was let in to' => sub {
    my $domain = 'runner.example';
    my $dir    = make_domain_dir($domain);

    my $pubkey = 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAINOTAREALKEYbutlongenough runner-key';
    File::Slurper::Temp::write_text( "$dir/hypervisor-key.pub", "$pubkey\n" );

    my $cookbook = Test::MockModule->new('Provisioner::Cookbook');
    $cookbook->redefine(
        domain_config => sub {
            return {
                trogrunner => {
                    hypervisor_access => 'least',
                    hypervisors       => {
                        one => { libvirt_uri => 'qemu+ssh://runner@one.test.test/system' },
                        two => { libvirt_uri => 'qemu+ssh://runner@two.test.test/system' },
                    },
                },
            };
        }
    );

    my %files = map { +( "$_.test.test" => "ssh-rsa BBBB somebody-else\n$pubkey\n" ) } qw{one two};
    my $hv    = Test::MockModule->new('Trog::HV');
    $hv->redefine( authorized_keys => sub { $_[0]->ssh_host } );
    $hv->redefine( file_exists     => sub { exists $files{ $_[1] } } );
    $hv->redefine( read_text       => sub { $files{ $_[1] } } );
    $hv->redefine( write_text      => sub { $files{ $_[1] } = $_[2]; return 1 } );

    says( sub { Trog::Steps->revert( $domain, dryrun => 0 ) } );

    foreach my $host (qw{one.test.test two.test.test}) {
        unlike( $files{$host}, qr/\Qrunner-key\E/, "taken off $host" );
        like( $files{$host}, qr/somebody-else/, "and the other line on $host is still there" );
    }
};

subtest 'the key material goes, however the line around it was written' => sub {
    my $domain = 'runner-edited.example';
    my $dir    = make_domain_dir($domain);

    # Measured on a hypervisor: the same key had been authorized twice, once
    # bare and once with a from= restriction and a comment, because the line
    # bin/provision writes changed between two provisions.  Matching the whole
    # line takes one of them and leaves the other standing for a guest that no
    # longer exists.
    my $material = 'AAAAC3NzaC1lZDI1NTE5AAAAIJtNOTAREALKEYbutlongenough';    ## no critic (RegularExpressions::ProhibitRegexInStrings) -- a literal, which every match that uses it quotes with \Q
    File::Slurper::Temp::write_text( "$dir/hypervisor-key.pub", "ssh-ed25519 $material trog-provisioner runner $domain\n" );

    # The default hypervisor_access of none, as if the configuration changed
    # after the provision.  The key that the provision let in still goes.
    my $cookbook = Test::MockModule->new('Provisioner::Cookbook');
    $cookbook->redefine( domain_config => sub { { trogrunner => { hypervisors => { one => { libvirt_uri => 'qemu+ssh://r@one.test.test/system' } } } } } );

    my %files = ( 'one.test.test' => qq{ssh-rsa BBBB somebody-else\nssh-ed25519 $material\nfrom="10.0.0.1" ssh-ed25519 $material trog-provisioner runner $domain\n} );
    my $hv    = Test::MockModule->new('Trog::HV');
    $hv->redefine( authorized_keys => sub { $_[0]->ssh_host } );
    $hv->redefine( file_exists     => sub { exists $files{ $_[1] } } );
    $hv->redefine( read_text       => sub { $files{ $_[1] } } );
    $hv->redefine( write_text      => sub { $files{ $_[1] } = $_[2]; return 1 } );

    says( sub { Trog::Steps->revert( $domain, dryrun => 0 ) } );

    unlike( $files{'one.test.test'}, qr/\Q$material\E/, 'both of them are gone' );
    like( $files{'one.test.test'}, qr/somebody-else/, 'and nobody else lost theirs' );
};

subtest 'a public key that is not one matches nothing, and says so' => sub {
    my $domain = 'runner-bogus.example';
    my $dir    = make_domain_dir($domain);

    # An empty or truncated key would be a substring of half the file, which is
    # the one way this can lock somebody out of their own hypervisor.
    File::Slurper::Temp::write_text( "$dir/hypervisor-key.pub", "ssh-ed25519 short\n" );

    my $cookbook = Test::MockModule->new('Provisioner::Cookbook');
    $cookbook->redefine( domain_config => sub { { trogrunner => { hypervisors => { one => { libvirt_uri => 'qemu+ssh://r@one.test.test/system' } } } } } );

    my $touched = 0;
    my $hv      = Test::MockModule->new('Trog::HV');
    $hv->redefine( write_text => sub { $touched++; return 1 } );

    my ( undef, $warned ) = capture { Trog::Steps->revert( $domain, dryrun => 0 ) };
    like( $warned, qr/does[ ]not[ ]look[ ]like[ ]one;[ ]refusing/, 'refused rather than matched, with a warning, because the rest of the teardown goes on' );
    is( $touched, 0, 'and nothing was rewritten' );
};

subtest 'a domain that is not a runner is nothing to do' => sub {
    my $domain = 'plain.example';
    make_domain_dir($domain);

    my $cookbook = Test::MockModule->new('Provisioner::Cookbook');
    $cookbook->redefine( domain_config => sub { return { nginx => {} } } );

    is( Trog::Steps->revert( $domain, dryrun => 0 ), 0, 'nothing to undo' );
};

# --- purge_domain_dir ---
subtest 'purge_domain_dir removes domain directory' => sub {
    my $domain = 'purge.example';
    my $dir    = make_domain_dir($domain);

    ok( -d $dir, 'domain dir exists before purge' );
    Trog::Bin::Destroy::purge_domain_dir( $domain, 0 );
    ok( !-d $dir, 'domain dir removed after purge' );
};

subtest 'purge_domain_dir dryrun leaves directory intact' => sub {
    my $domain = 'purge-dryrun.example';
    my $dir    = make_domain_dir($domain);

    ok( -d $dir, 'domain dir exists before dryrun purge' );
    Trog::Bin::Destroy::purge_domain_dir( $domain, 1 );
    ok( -d $dir, 'domain dir still exists after dryrun purge' );
};

# --- main: missing domain ---
# pod2usage exits, so this has to be a real run.
subtest 'a cloud keeps its own volumes' => sub {
    Trog::HV->forget();

    # Called for what it leaves behind: the instance that the code under test gets.
    Trog::HV->new( cloud => 'testcloud' );

    # volume and delete_volume are libvirt nouns the cloud backend refuses to
    # pretend to; the volumes a cloud guest had went with the server, which is
    # where the decision about which of them were ours to delete lives.
    ok !defined Trog::Bin::Destroy::destroy_disks( 'vm.example.com', 0 ),
      'no volumes are looked for on a hypervisor that has none of that shape';

    Trog::HV->forget();
};

subtest 'main exits with the usage when given no domain' => sub {
    my $out = q{};
    IPC::Run3::run3( [ $^X, "$FindBin::Bin/../bin/destroy", '--dryrun' ], \undef, \$out, \$out );
    isnt( $?, 0, 'exits non-zero' );
    like( $out, qr/No[ ]domain[ ]passed/, 'saying what was missing' );
    like( $out, qr/Usage:/,               'and printing the usage out of the POD' );
};

subtest 'the POD documents the interface' => sub {
    open( my $fh, '>', \my $text ) or die $!;
    Pod::Usage::pod2usage(
        -input    => "$FindBin::Bin/../bin/destroy",
        -output   => $fh,
        -exitval  => 'NOEXIT',
        -verbose  => 99,
        -sections => 'SYNOPSIS|OPTIONS',
    );
    close($fh) or die "Could not close the POD capture: $!";

    like( $text, qr/--purge/,            'POD documents --purge' );
    like( $text, qr/--dryrun/,           'POD documents --dryrun' );
    like( $text, qr/--hypervisor/,       'POD documents --hypervisor' );
    like( $text, qr/DOMAIN/,             'POD documents the DOMAIN argument' );
    like( $text, qr/--purge-data/,       'POD documents --purge-data' );
    like( $text, qr/--orphans/,          'POD documents --orphans' );
    like( $text, qr/--backups/,          'POD documents --backups' );
    like( $text, qr/--undelegate-zones/, 'POD documents --undelegate-zones' );
};

# --- the data directory, and the sweep for what runs left behind ---

# Enough of Sys::Virt to answer the one question the sweep asks of it.
{

    package Test::Libvirt;
    our @DOMAINS;

    sub list_all_domains {
        return map { bless { name => $_ }, 'Test::Libvirt::Domain' } @DOMAINS;
    }

    package Test::Libvirt::Domain;
    sub get_name ($self) { return $self->{name} }
}

# The pool a backup sweep reads; the domain fake above answers the other sweep.
{

    package Test::Pool;
    our @VOLUMES;
    our $REFUSE = 0;

    sub list_all_volumes {
        die "cannot read the pool\n" if $REFUSE;
        return map { bless { name => $_ }, 'Test::Pool::Volume' } @VOLUMES;
    }

    package Test::Pool::Volume;
    sub get_name ($self) { return $self->{name} }
}

# The data source these act on.  No hypervisors.conf is written into the
# configuration directory, so the fleet is empty unless a subtest names one.
my $data = tempdir( CLEANUP => 1 );

sub write_config {
    my (%domains) = @_;

    my $yaml = "_base:\n    _global:\n        data_source: $data\n        install_dir: /opt/domains\n";
    $yaml .= "$_:\n    ntp:\n" for sort keys %domains;

    File::Slurper::Temp::write_text( "$ENV{TROG_PROVISIONER_CONFIG}/recipes.yaml", $yaml );
    Provisioner::Cookbook->forget();
    return;
}

# Both streams, because half of what the sweep has to say about refusing to do
# something is said on stderr.
sub says {
    my ($code) = @_;
    my ( $out, $err, @returned ) = capture { $code->() };
    return ( "$out$err", @returned );
}

subtest 'purge_data_dir takes the domain data directory, and dryrun does not' => sub {
    write_config( map { $_ => 1 } qw{gone.test kept.test never-was.test} );
    for my $item (qw{gone.test kept.test}) { make_path("$data/$item"); }

    says( sub { Trog::Bin::Destroy::purge_data_dir( 'kept.test', undef, 1 ) } );
    ok( -d "$data/kept.test", 'a dry run leaves it where it is' );

    says( sub { Trog::Bin::Destroy::purge_data_dir( 'gone.test', undef, 0 ) } );
    ok( !-e "$data/gone.test", 'and a real one takes it' );

    # Asked of a domain whose provision died before it made one.
    my ($said) = says( sub { Trog::Bin::Destroy::purge_data_dir( 'never-was.test', undef, 0 ) } );
    like( $said, qr/never-was\.test/, 'a directory that was never there is not an error' );

    File::Slurper::Temp::write_text( "$ENV{TROG_PROVISIONER_CONFIG}/recipes.yaml", "_base:\n    ntp:\n" );
    Provisioner::Cookbook->forget();
    ($said) = says( sub { Trog::Bin::Destroy::purge_data_dir( 'kept.test', undef, 0 ) } );
    like( $said, qr/says[ ]where[ ]the[ ]data[ ]source[ ]is/, 'with no data source it says there is nothing to remove' );
    ok( -d "$data/kept.test", 'rather than guessing where one is' );
    File::Path::remove_tree("$data/kept.test");
};

# A fleet with one hypervisor in it, for the sweeps: they take the name of one,
# and the file is where a name is looked up.
sub one_hypervisor {
    my $dir = tempdir( CLEANUP => 1 );
    File::Slurper::Temp::write_text( "$dir/hypervisors.conf", "[hv1]\nlibvirt_uri=qemu:///system\n" );
    return "$dir/hypervisors.conf";
}

subtest 'a hypervisor named by a name the fleet does not have stops the destroy' => sub {
    my $fleet = one_hypervisor();
    my $dir   = tempdir( CLEANUP => 1 );
    make_path("$dir/vm.test");

    # Nothing is mocked to say the guest is somewhere, because nothing should
    # get that far: the name is wrong, and a wrong name is not a guest that
    # nobody holds.
    my @args = ( '--hvconf', $fleet, qw{--hypervisor nope --domaindir}, $dir, 'vm.test' );
    my $err  = exception {
        says( sub { Trog::Bin::Destroy::main(@args) } )
    };
    like( $err, qr/No[ ]hypervisor[ ]named[ ]'nope'/, 'it stops, naming what was asked for' );
    like( $err, qr/it[ ]has:[ ]hv1/,                  'and which names there are' );
    ok( -d "$dir/vm.test", 'and the domain directory is still there' );
};

subtest 'the backup sweep takes the copies, which nothing else ever will' => sub {
    my $fleet = one_hypervisor();
    Trog::HV->forget();

    my @deleted;
    my $hv = Test::MockModule->new('Trog::HV::Libvirt');
    $hv->redefine( pool => sub { bless {}, 'Test::Pool' } );
    $hv->redefine( delete_volume => sub { push @deleted, $_[1]; return 1 } );

    local @Test::Pool::VOLUMES = qw{live.test-qcow2 live.test-cloudinit.iso gone.test.bak-qcow2 live.test.bak-qcow2};

    my ($said) = says( sub { Trog::Bin::Destroy::sweep_backups( 'hv1', $fleet, 1 ) } );
    like( $said, qr/gone\.test\.bak-qcow2/,      'the dry run names a copy' );
    like( $said, qr/2[ ]disks[ ]copied[ ]aside/, 'and counts them in a sentence that agrees with itself' );
    like( $said, qr/live\.test\.bak-qcow2/,      'and the copy of a guest that is still here, since both are copies' );
    unlike( $said, qr/live\.test-qcow2/, 'and not the disk a guest is running on' );
    is_deeply( \@deleted, [], 'removing none of it' );

    says( sub { Trog::Bin::Destroy::sweep_backups( 'hv1', $fleet, 0 ) } );
    is_deeply( \@deleted, [qw{gone.test.bak-qcow2 live.test.bak-qcow2}], 'and the sweep takes the copies, and only the copies' );

    @deleted = ();
    local @Test::Pool::VOLUMES = qw{only.test.bak-qcow2};
    my ($alone) = says( sub { Trog::Bin::Destroy::sweep_backups( 'hv1', $fleet, 1 ) } );
    like( $alone, qr/1[ ]disk[ ]copied[ ]aside/, 'and a single copy is counted in the singular' );
    unlike( $alone, qr/1[ ]disks/, 'rather than agreeing with nothing' );

    # EPERM on a pool is not a pool with nothing in it.
    @deleted = ();
    local $Test::Pool::REFUSE = 1;
    my $refused = exception {
        says( sub { Trog::Bin::Destroy::sweep_backups( 'hv1', $fleet, 0 ) } )
    };
    like( $refused, qr/cannot[ ]read[ ]the[ ]pool/, 'a pool it could not read takes the run down with it' );
    is_deeply( \@deleted, [], 'and nothing is removed on the strength of it' );

    Trog::HV->forget();
};

# A copy is one volume on one machine.  Two hypervisors can each hold a copy of
# the same name, and each is a disk to count.
subtest 'the backup sweep counts a copy on each machine that holds it' => sub {
    Trog::HV->forget();
    my $dir = tempdir( CLEANUP => 1 );
    File::Slurper::Temp::write_text( "$dir/hypervisors.conf", "[hv1]\nlibvirt_uri=qemu+ssh://root\@hv1.test.test/system\n\n[hv2]\nlibvirt_uri=qemu+ssh://root\@hv2.test.test/system\n" );

    my %refuses;
    my $hv = Test::MockModule->new('Trog::HV::Libvirt');
    $hv->redefine( pool          => sub { bless {}, 'Test::Pool' } );
    $hv->redefine( delete_volume => sub { return $refuses{ $_[0]->name } ? 0 : 1 } );
    local @Test::Pool::VOLUMES = qw{both.test.bak-qcow2};

    my ( $said, $rc ) = says( sub { Trog::Bin::Destroy::sweep_backups( undef, "$dir/hypervisors.conf", 0 ) } );
    like( $said, qr/2[ ]disks[ ]copied[ ]aside/,    'two copies, one on each machine' );
    like( $said, qr/Removed[ ]2[ ]of[ ]2[ ]copies/, 'and both removed, out of two' );
    is( $rc, 0, 'which is success' );

    %refuses = ( hv1 => 1 );
    ( $said, $rc ) = says( sub { Trog::Bin::Destroy::sweep_backups( undef, "$dir/hypervisors.conf", 0 ) } );
    like( $said, qr/Removed[ ]1[ ]of[ ]2[ ]copies/, 'a copy one machine kept is counted as kept' );
    is( $rc, 1, 'and the sweep fails for it' );

    Trog::HV->forget();
};

subtest 'the sweep takes what belongs to no guest, and nothing else' => sub {
    write_config( 'named.test' => 1 );

    # real.example is not .test on purpose, and must not be "corrected" to it:
    # it stands for a domain somebody actually runs, and the assertion at the
    # end of this subtest is that the sweep never looks at one.  Under .test it
    # would be an orphan by definition and the sweep would be right to take it.
    # (.example is reserved by RFC 2606 just as .test is, so it resolves
    # nowhere either.)
    for my $item (qw{orphan.test named.test real.example}) { make_path("$data/$item"); }

    my ($said) = says( sub { Trog::Bin::Destroy::sweep_orphans( undef, undef, 1 ) } );
    like( $said, qr/orphan\.test/, 'the dry run names the orphan' );
    unlike( $said, qr/named\.test/, 'and not the one the configuration carries' );
    ok( -d "$data/orphan.test", 'and removes nothing' );

    says( sub { Trog::Bin::Destroy::sweep_orphans( undef, undef, 0 ) } );
    ok( !-e "$data/orphan.test", 'the sweep takes the orphan' );
    ok( -d "$data/named.test",   'leaves the one a recipe configuration names' );

    # Every real domain's data lives in the same directory, and the whole reason
    # this is safe to run is that it is only ever looking at .test.
    ok( -d "$data/real.example", 'and does not so much as consider a real domain' );
    for my $item (qw{named.test real.example}) { File::Path::remove_tree("$data/$item"); }
};

subtest 'the sweep covers the domain directory as well as the data source' => sub {
    my $fleet   = one_hypervisor();
    my $domains = tempdir( CLEANUP => 1 );
    write_config( 'named.test' => 1 );
    for my $item (qw{orphan.test live.test})            { make_path("$data/$item"); }
    for my $item (qw{orphan.test live.test named.test}) { make_path("$domains/$item"); }

    # A hypervisor to have a domain directory and a list of guests.  Both of the
    # sweep's exclusions come from somewhere real: the configuration above, and
    # this.
    Trog::HV->forget();
    my $hv = Test::MockModule->new('Trog::HV::Libvirt');
    $hv->redefine( domain_dir => sub { $domains } );
    $hv->redefine( vmm        => sub { bless {}, 'Test::Libvirt' } );
    local @Test::Libvirt::DOMAINS = ('live.test');

    my ($said) = says( sub { Trog::Bin::Destroy::sweep_orphans( 'hv1', $fleet, 0 ) } );
    like( $said, qr/\Q$domains\E/, 'the domain directory is one of the places it looks' );

    ok( !-e "$data/orphan.test",    'the orphan goes from the data source' );
    ok( !-e "$domains/orphan.test", 'and from the domain directory' );

    ok( -d "$data/live.test",     'a guest the hypervisor still has is not an orphan' );
    ok( -d "$domains/live.test",  'in either place' );
    ok( -d "$domains/named.test", 'and neither is one the configuration names' );

    Trog::HV->forget();

    # It is only live while this subtest says it is.
    File::Path::remove_tree("$data/live.test");
};

subtest 'a hypervisor that will not say what it has takes the run down' => sub {
    my $fleet = one_hypervisor();
    write_config();
    make_path("$data/orphan.test");

    Trog::HV->forget();
    my $hv = Test::MockModule->new('Trog::HV::Libvirt');
    $hv->redefine( domain_dir => sub { tempdir( CLEANUP => 1 ) } );
    $hv->redefine( vmm        => sub { die "connection refused\n" } );

    # libvirt's own words rather than ours, nothing catching this to reword it.
    my $refused = exception {
        says( sub { Trog::Bin::Destroy::sweep_orphans( 'hv1', $fleet, 0 ) } )
    };
    like( $refused, qr/connection[ ]refused/, 'the sweep dies rather than carrying on' );

    # The guests it holds are exactly the ones that would look like orphans.
    ok( -d "$data/orphan.test", 'nothing was removed on the strength of a list it could not get' );

    Trog::HV->forget();
    rmdir "$data/orphan.test";
};

subtest 'a sweep with nothing to do says so' => sub {
    write_config( 'named.test' => 1 );

    my ( $said, $rc ) = says( sub { Trog::Bin::Destroy::sweep_orphans( undef, undef, 0 ) } );
    like( $said, qr/belongs[ ]to[ ]a[ ]guest[ ]that[ ]is[ ]gone/, 'says there is nothing' );
    is( $rc, 0, 'and is not a failure' );
};

subtest 'with no data source, the domain directories are still swept' => sub {
    my $fleet   = one_hypervisor();
    my $domains = tempdir( CLEANUP => 1 );
    File::Slurper::Temp::write_text( "$ENV{TROG_PROVISIONER_CONFIG}/recipes.yaml", "_base:\n    ntp:\n" );
    Provisioner::Cookbook->forget();
    make_path("$domains/orphan.test");

    Trog::HV->forget();
    my $hv = Test::MockModule->new('Trog::HV::Libvirt');
    $hv->redefine( domain_dir => sub { $domains } );
    $hv->redefine( vmm        => sub { bless {}, 'Test::Libvirt' } );
    local @Test::Libvirt::DOMAINS = ();

    my ( $said, $rc ) = says( sub { Trog::Bin::Destroy::sweep_orphans( 'hv1', $fleet, 0 ) } );
    like( $said, qr/only[ ]the[ ]domain[ ]directories[ ]are[ ]swept/, 'saying there is no data source' );
    ok( !-e "$domains/orphan.test", 'and sweeping where guests are built all the same' );
    is( $rc, 0, 'which is not a failure' );

    Trog::HV->forget();
};

# pod2usage exits, so these have to be real runs.
subtest '--orphans takes no domain, and a name of only dots is not one' => sub {
    write_config();

    my $out = q{};
    IPC::Run3::run3( [ $^X, "$FindBin::Bin/../bin/destroy", qw{--orphans --dryrun} ], \undef, \$out, \$out );
    is( $?, 0, '--orphans runs without one' );
    unlike( $out, qr/No[ ]domain[ ]passed/, 'rather than asking for a domain' );

    IPC::Run3::run3( [ $^X, "$FindBin::Bin/../bin/destroy", qw{--dryrun --purge-data ..} ], \undef, \$out, \$out );
    isnt( $?, 0, 'a domain that is only dots is refused' );
    like( $out, qr/not[ ]a[ ]domain/, 'saying so, before it names anything to remove' );
};

subtest '--purge-data is asked for, and never implied by --purge' => sub {
    my $dir = tempdir( CLEANUP => 1 );
    make_path("$dir/tenant.test");

    my $fleet = Test::MockModule->new('Trog::Hypervisors');
    $fleet->redefine( find => sub { return undef } );    # every hypervisor answered no

    my @purged;
    my $bin = Test::MockModule->new( 'Trog::Bin::Destroy', no_auto => 1 );
    for my $item (qw{remove_guest_key purge_domain_dir release_ip}) {
        $bin->redefine( $item => sub { 1 } );
    }
    $bin->redefine( purge_data_dir => sub { push @purged, [@_]; 1 } );

    Trog::HV->forget();
    says( sub { Trog::Bin::Destroy::main( '--domaindir', $dir, '--purge', 'tenant.test' ) } );
    is_deeply( \@purged, [], '--purge alone leaves the data directory' );

    says( sub { Trog::Bin::Destroy::main( '--domaindir', $dir, '--purge-data', 'tenant.test' ) } );
    is( scalar @purged, 1,             '--purge-data takes it' );
    is( $purged[0][0],  'tenant.test', 'for that domain' );
    is( $purged[0][1],  undef,         'on this side alone, when no hypervisor held the guest' );

    Trog::HV->forget();
};

subtest 'a guest that will not stop still gives its address back' => sub {
    my $dir = tempdir( CLEANUP => 1 );
    make_path("$dir/tenant.test");

    # The live failure upstream of step five: annihilate_domain dies when a
    # guest will not stop or will not undefine, and destroy_vm does not catch
    # it.  Unguarded the run ended there, and the address stayed reserved
    # against a domain that had just been taken away.
    Trog::HV->forget();
    my $machine = Trog::HV->new( domain_dir => $dir );

    my $fleet = Test::MockModule->new('Trog::Hypervisors');
    $fleet->redefine( find => sub { return $machine } );

    my $bin = Test::MockModule->new( 'Trog::Bin::Destroy', no_auto => 1 );
    $bin->redefine( destroy_vm => sub { die "Could not undefine tenant.test: still running\n" } );
    for my $item (qw{destroy_disks remove_guest_key purge_domain_dir}) {
        $bin->redefine( $item => sub { 1 } );
    }

    my $released;
    my $pool = Test::MockModule->new('Provisioner::IPPool');
    $pool->redefine( main_addresses => sub { { guests => '203.0.113.9' } } );
    $pool->redefine( release        => sub { $released = $_[0]; 1 } );

    # Caught rather than left to escape: unguarded, main() dies in destroy_vm,
    # the die goes straight through capture, and the file ends on "No plan
    # found in TAP output" -- taking the subtests after it down and saying
    # nothing about the address, which is the thing being asserted.
    my ( $out, $err, $rc );
    my $aborted = exception {
        ( $out, $err, $rc ) = capture { Trog::Bin::Destroy::main( '--domaindir', $dir, 'tenant.test' ) }
    };

    is( $aborted,  undef,         'the run finishes rather than aborting when the guest will not stop' );
    is( $released, 'tenant.test', 'and the address goes back even though it would not stop' );

    # The exact status, not merely "not zero": an aborted run leaves this undef,
    # and undef is already "not zero", so isnt() here would pass in precisely
    # the case this subtest exists to catch.
    is( $rc, 1, 'with a failing status rather than a claim of success' );
    like( $err, qr/Could \s+ not \s+ undefine/, 'having said what went wrong' );
    unlike( $out, qr/Done[.] \s* \z/, 'and not signing off as though nothing had' );

    Trog::HV->forget();
};

subtest 'a hypervisor that cannot be asked stops the destroy' => sub {
    my $dir = tempdir( CLEANUP => 1 );
    make_path("$dir/vm.test");

    # A hypervisor that could not be asked may be the one that has the guest.
    # Carrying on removes this side of a guest that is still running: its key,
    # its directory, its address -- and on a cloud it goes on billing, with
    # nothing left here that can reach it.  Found tearing down a Linode guest
    # whose token the run could not open the store for.
    my %asked;
    my $fleet = Test::MockModule->new('Trog::Hypervisors');
    $fleet->redefine( find => sub { my ( undef, undef, %o ) = @_; %asked = %o; die "Could not ask every hypervisor whether it has vm.test, and one of these may:\n  linode1: locked\n" } );

    my $err = exception {
        says( sub { Trog::Bin::Destroy::main( '--domaindir', $dir, 'vm.test' ) } )
    };
    like( $err, qr/Could[ ]not[ ]ask[ ]every[ ]hypervisor/, 'it stops, saying why' );
    ok( $asked{must_answer} && $asked{missing_ok}, 'having asked that every hypervisor answer, and that nowhere be an answer' );
    ok( -d "$dir/vm.test",                         'and the domain directory is still there' );
};

subtest 'a domain no hypervisor holds still gives its address back' => sub {
    my $dir = tempdir( CLEANUP => 1 );
    make_path("$dir/tenant.test");

    # A guest sharing another domain's machine never had a VM of its own, so the
    # fleet has nothing to find.  That used to stop the run before step five --
    # measured on a shared host, where tearing the tenant down left its address
    # reserved against a domain that no longer existed.
    my $fleet = Test::MockModule->new('Trog::Hypervisors');
    $fleet->redefine( find => sub { return undef } );    # every hypervisor answered no

    my ( @asked, @order );
    my $bin = Test::MockModule->new( 'Trog::Bin::Destroy', no_auto => 1 );
    for my $item (qw{remove_guest_key}) {
        $bin->redefine( $item => sub { 1 } );
    }
    for my $item (qw{destroy_vm destroy_disks}) {
        $bin->redefine( $item => sub { push( @asked, $_[0] ); 1 } );
    }
    $bin->redefine( revoke_grants => sub { push( @order, 'revoke' ); 1 } );

    my $released;
    my $pool = Test::MockModule->new('Provisioner::IPPool');
    $pool->redefine( main_addresses => sub { { guests => '203.0.113.9' } } );
    $pool->redefine( release        => sub { $released = $_[0]; push( @order, 'release' ); 1 } );

    Trog::HV->forget();
    my ( $out, $rc ) = capture_stdout { Trog::Bin::Destroy::main( '--domaindir', $dir, 'tenant.test' ) };

    is( $rc, 0, 'the run finishes rather than stopping on the lookup' );
    is_deeply( \@order, [qw{revoke release}], 'a VPN client is revoked on its server before its address goes back, so no other client gets it while it still has it' );

    # Nothing hosts it, so there is no VM and no disk to ask about -- and the
    # machine this falls back to is not a hypervisor on a fleet that keeps them
    # elsewhere, so asking dies on the libvirt socket before the address is back.
    is_deeply( \@asked, [], 'no hypervisor is asked to destroy anything' );
    is( $released, 'tenant.test', 'and the address goes back to the pool' );
    like( $out, qr/only[ ]what[ ]is[ ]on[ ]this[ ]side[ ]goes/, 'saying it is cleaning up this side alone' );

    # This replaces the class-wide hypervisor, which is why the subtest sits at
    # the end of the file: the ones above it resolve their paths through
    # Trog::HV->new() and do not survive having it swapped out from under them.
    Trog::HV->forget();
};

# --- the authority of an account ---
subtest 'an authority that holds the zone of an account names each domain that writes in it' => sub {
    local @Provisioner::Utils::RESERVED_TLDS = qw{invalid};

    my %accounts = ( ours => { authority => 'ns.ours.example', zones => ['customer.example'] } );
    my %config   = (
        'ns.ours.example'      => { pdns      => {}, registrar => { type => 'easydns', accounts => \%accounts } },
        'web.sub.ours.example' => { registrar => { authority => 'ns.ours.example', accounts => \%accounts } },
        'www.customer.example' => { registrar => { accounts  => \%accounts } },
    );
    my $cookbook = Test::MockModule->new('Provisioner::Cookbook');
    $cookbook->redefine( domain_config => sub { my ( undef, $asked ) = @_; return $config{$asked} // {} } );
    $cookbook->redefine( host_of       => sub { return } );
    $cookbook->redefine( domains       => sub { my @domains = sort keys %config; return @domains } );

    my $refused = exception {
        capture_stdout { Trog::Bin::Destroy::held_zones( 'ns.ours.example', 0 ) }
    };
    my $zone   = qr/the[ ]zone[ ]customer[.]example/;
    my $writes = qr/writes[ ]its[ ]records[ ]in[ ]$zone/;
    like( $refused, qr/^[ ]+www[.]customer[.]example[ ]$writes/m, 'it refuses, and names the domain in the zone of the account, and why' );
    like( $refused, qr/^[ ]+web[.]sub[.]ours[.]example[ ]names/m, 'as it names the domain whose own authority it is' );

    my ( $said, @held ) = capture_stdout { Trog::Bin::Destroy::held_zones( 'ns.ours.example', 1 ) };
    is_deeply( \@held, [qw{web.sub.ours.example www.customer.example}], 'with --undelegate-zones it goes on, with both' );
    like( $said, qr/delegation[ ]stays/, 'and says that the delegation of the zone of an account stays' );

    # Two accounts that list one zone: account_zones dies on them, and
    # destroy reads every reliance before it changes anything.
    $accounts{theirs} = { type => 'easydns', zones => ['customer.example'] };
    my @warned;
    local $SIG{__WARN__} = sub { push( @warned, @_ ) };
    $refused = exception {
        capture_stdout { Trog::Bin::Destroy::held_zones( 'ns.ours.example', 0 ) }
    };
    like( $refused, qr/web[.]sub[.]ours[.]example/, 'accounts that the registrar refuses do not stop it from naming the rest' );
    unlike( $refused, qr/www[.]customer/, 'and the domain that only the accounts name is left out' );
    is(
        exception {
            capture_stdout { Trog::Bin::Destroy::held_zones( 'web.sub.ours.example', 0 ) }
        },
        undef,
        'and the destroy of another guest goes on'
    );
    like( join( q{}, @warned ), qr/both[ ]list[ ]the[ ]zone/, 'with a warning that says why' );
};

# --- the authority itself ---
# A run of main too, so it sits at the end for the same reason.
subtest 'an authority that still holds the zones of other domains is not destroyed unless asked to undelegate them' => sub {
    my $dir = tempdir( CLEANUP => 1 );
    local @Provisioner::Utils::RESERVED_TLDS = qw{invalid};

    my %config = (
        'ns.test.test'      => { pdns      => {}, registrar => { authority => 'ns.test.test' } },
        'web.lab.test.test' => { registrar => { authority => 'ns.test.test' } },
        'app.lab.test.test' => { registrar => { authority => 'ns.test.test' } },
        'own.lab.test.test' => { registrar => { type      => 'easydns' } },
    );
    my $cookbook = Test::MockModule->new('Provisioner::Cookbook');
    $cookbook->redefine( domain_config => sub { my ( undef, $asked ) = @_; return $config{$asked} // {} } );
    $cookbook->redefine( host_of       => sub { return } );
    $cookbook->redefine( domains       => sub { my @domains = sort keys %config; return @domains } );

    my $fleet = Test::MockModule->new('Trog::Hypervisors');
    $fleet->redefine( find => sub { return undef } );    # every hypervisor answered no

    my @order;
    my $bin = Test::MockModule->new( 'Trog::Bin::Destroy', no_auto => 1 );
    $bin->redefine( undelegate => sub { push( @order, "undelegate $_[0]" ); 1 } );
    for my $item (qw{remove_guest_key remove_rsync_modules revoke_grants release_ip}) {
        $bin->redefine( $item => sub { push( @order, $item ); 1 } );
    }
    my $steps = Test::MockModule->new('Trog::Steps');
    $steps->redefine( revert => sub { return } );

    Trog::HV->forget();
    my $refused = exception {
        says( sub { Trog::Bin::Destroy::main( '--domaindir', $dir, 'ns.test.test' ) } )
    };
    like( $refused, qr/ns[.]test[.]test[ ]holds[ ]the[ ]zones/,            'it refuses' );
    like( $refused, qr/app[.]lab[.]test[.]test.*web[.]lab[.]test[.]test/s, 'naming each domain whose zone it holds' );
    unlike( $refused, qr/own[.]lab/, 'and not one that it does not hold' );
    like( $refused, qr/--undelegate-zones/, 'and the option that goes on' );
    is_deeply( \@order, [], 'before it changes anything' );

    $refused = exception {
        says( sub { Trog::Bin::Destroy::main( '--domaindir', $dir, '--dryrun', 'ns.test.test' ) } )
    };
    like( $refused, qr/holds[ ]the[ ]zones/, 'a dry run is refused the same way, which is what it is for' );

    my ( $said, $rc ) = says( sub { Trog::Bin::Destroy::main( '--domaindir', $dir, '--undelegate-zones', 'ns.test.test' ) } );
    is( $rc, 0, 'with the option it goes on' );
    is_deeply(
        [ @order[ 0 .. 2 ] ],
        [ 'undelegate app.lab.test.test', 'undelegate web.lab.test.test', 'undelegate ns.test.test' ],
        'each zone that it holds comes out of the zone above first, then its own'
    ) or diag explain \@order;
    ok( ( grep { $_ eq 'release_ip' } @order ), 'and the rest of the destroy runs' );

    @order = ();
    ( $said, $rc ) = says( sub { Trog::Bin::Destroy::main( '--domaindir', $dir, 'web.lab.test.test' ) } );
    is( $rc,       0,                              'a domain that holds no zone of another is destroyed without the option' );
    is( $order[0], 'undelegate web.lab.test.test', 'its own delegation coming out first, while its guest is up' );

    Trog::HV->forget();
};

# A run of main too, so it sits at the end for the same reason.
subtest 'a guest that others use for a service is destroyed, and destroy names them' => sub {
    my $dir    = tempdir( CLEANUP => 1 );
    my %config = (
        'git.test.test'  => { cron          => {} },
        'web.test.test'  => { logshipper    => { host   => 'git.test.test' } },
        'mail.test.test' => { mail          => { relay  => { host => 'git.test.test' } } },
        'vpn.test.test'  => { openvpnclient => { server => 'web.test.test' } },
    );
    my $cookbook = Test::MockModule->new('Provisioner::Cookbook');
    $cookbook->redefine( domain_config => sub { my ( undef, $asked ) = @_; return $config{$asked} // {} } );
    $cookbook->redefine( host_of       => sub { return } );
    $cookbook->redefine( domains       => sub { my @domains = sort keys %config; return @domains } );

    my $fleet = Test::MockModule->new('Trog::Hypervisors');
    $fleet->redefine( find => sub { return undef } );

    my @order;
    my $bin = Test::MockModule->new( 'Trog::Bin::Destroy', no_auto => 1 );
    for my $item (qw{undelegate remove_guest_key remove_rsync_modules revoke_grants release_ip}) {
        $bin->redefine( $item => sub { push( @order, $item ); 1 } );
    }
    my $steps = Test::MockModule->new('Trog::Steps');
    $steps->redefine( revert => sub { return } );

    Trog::HV->forget();
    my ( $said, $rc ) = says( sub { Trog::Bin::Destroy::main( '--domaindir', $dir, 'git.test.test' ) } );
    is( $rc, 0, 'a guest that holds no zone of another is destroyed, whatever else uses it' );
    ok( ( grep { $_ eq 'release_ip' } @order ), 'all the way' );
    like( $said, qr/These[ ]guests[ ]use[ ]git[.]test[.]test/, 'it says that other guests use it' );
    my $line = sub ($text) { return qr/^[ ]+\Q$text\E$/m };
    like( $said, $line->(q{web.test.test names git.test.test in logshipper.host}),  q{naming one that uses it weakly} );
    like( $said, $line->(q{mail.test.test names git.test.test in mail.relay.host}), q{and one that needs it to build} );
    unlike( $said, qr/vpn[.]test[.]test/, 'but not one that only wrote its address down, which no longer matters' );

    Trog::HV->forget();
};

done_testing;

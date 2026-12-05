#!/usr/bin/env perl
use 5.041;

use strict;
use warnings FATAL => 'all';

use re '/aasx';

=head1 NAME

t/Provisioner-Recipe-sssd.t - the keys and the sudo that the sssd recipe gives
a user of the directory

=cut

use Test::More;
use Test::Fatal qw{exception};
use File::Temp  qw{tempdir};

use FindBin::libs;

use Provisioner::Cookbook();
use Trog::Local();

my %PROV = (
    template_dirs   => Provisioner::Cookbook->template_dirs('ubuntu'),
    output_dir      => tempdir( CLEANUP => 1 ),
    distro          => 'ubuntu',
    target_packager => 'deb',
);
my %G = (
    domain      => 'client.test.test',
    install_dir => '/opt/domains',
    script_dir  => '/root/bin',
    admin_user  => 'admin',
    ldap_uri    => 'ldaps://dir.test.test',
    base_dn     => 'dc=dir,dc=test,dc=test',
);

sub recipe {
    return Provisioner::Cookbook->load( 'sssd', distro => 'ubuntu' )->new(%PROV);
}

subtest 'sudo_groups' => sub {
    my $sudoers = recipe()->render_file( 'files/sssd.sudoers.tt', %G, sudo_groups => [qw{github-admins ops}] );
    like( $sudoers, qr/^%github-admins[ ]ALL=\(ALL:ALL\)[ ]NOPASSWD:[ ]ALL$/m, 'a group gets sudo without a password' );
    like( $sudoers, qr/^%ops[ ]/m,                                             'each group' );

    unlike( recipe()->render_file( 'files/sssd.sudoers.tt', %G ), qr/^%/m, 'and none gets none' );

    like( exception { recipe()->validate( %G, sudo_groups => ['ALL, root'] ) }, qr{/sudo_groups/0:}, 'a name that would be more of a sudoers line is refused' );
};

subtest 'keys' => sub {
    my $conf = recipe()->render_file( 'files/sssd.conf.tt', %G );
    like( $conf, qr/^services[ ]=[ ].*\bssh\b/m,                     'sssd answers sshd' );
    like( $conf, qr/^ldap_user_ssh_public_key[ ]=[ ]sshPublicKey$/m, 'from the attribute the ldap recipe writes' );

    like( recipe()->render_file( 'files/sssd.sshd.tt', %G ), qr{^AuthorizedKeysCommand[ ]/usr/bin/sss_ssh_authorizedkeys$}m, 'and sshd asks it' );
};

subtest 'required_recipes: ufw lets the guest out to each server of ldap_uri, on its port' => sub {
    my %domain_conf = ( sssd => { ldap_uri => 'ldaps://dir.test.test, ldap://backup.test.test:3389,ldap://192.0.2.7', base_dn => $G{base_dn} } );
    Provisioner::Cookbook->resolve_dependencies(
        modules       => ['sssd'],
        domain_conf   => \%domain_conf,
        global_config => {%G},
        distro        => 'ubuntu',
        provisioner   => { %PROV, hv => Trog::Local->new() },
        domain        => $G{domain},
    );
    is_deeply(
        $domain_conf{ufw}{egress},
        { 'dir.test.test' => { 636 => 1 }, 'backup.test.test' => { 3389 => 1 }, '192.0.2.7' => { 389 => 1 } },
        'ldaps on 636 and ldap on 389 unless the URI names a port, for each server of a list'
    ) or diag explain $domain_conf{ufw};

    is_deeply( { recipe()->required_recipes( ldap_uri => 'ldapi:///' ) }, {}, 'and for nothing over a local socket' );
};

done_testing();

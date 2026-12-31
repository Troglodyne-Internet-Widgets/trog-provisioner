package Provisioner::Recipe::pyroscopeagent;

#ABSTRACT: Sample every process of this guest with eBPF, perl too, and push the profiles to Pyroscope.

use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';

use parent qw{Provisioner::Recipe};

use Provisioner::Cookbook();
use Provisioner::Utils();

# An interval as Alloy reads one in collect_interval: a number of seconds or
# minutes.
my $INTERVAL = qr/\A [1-9] [[:digit:]]* [sm] \z/;

=head1 NAME

Provisioner::Recipe::pyroscopeagent - profile this guest, with nothing in the programs.

=head1 CONFIGURATION

    _base:
        pyroscopeagent:
            host: logs.example.test

=head1 DESCRIPTION

Runs Grafana Alloy with its C<pyroscope.ebpf> component.  A timer of the kernel
interrupts each CPU C<sample_rate> times a second, and an eBPF program records
the stack of the process that was on it.  For a perl process it also reads the
stack of the interpreter out of the memory of the process: the file, the line
and the sub of each frame.  So the profile shows the subs of the perl program,
and not only the C functions of perl.  Every C<collect_interval>, Alloy pushes
what it collected to the Pyroscope at C<host>.
L<Provisioner::Recipe::pyroscope> configures that end.

=head2 What it costs the programs

Nothing runs in the program that is profiled, and nothing in it changes.  This
is the difference from Devel::NYTProf, which takes a time at each statement,
and so makes cheap statements look slower than expensive ones.  Measured on a
guest with four CPUs and perl 5.44.0, with a workload of about 2.8 seconds of
method calls, hashes, sorts and regular expressions, twelve runs each way: the median run
was 0.25% slower with the agent sampling at 97, and the runs varied by 2% each
way.  The same workload under Devel::NYTProf was 244% slower.  The agent itself
took 0.36% of one CPU and about 290 MB of memory.

The price is precision: a profile counts samples, so it estimates where the
time goes, and it does not count calls.  A short run gets few samples.  Raise
C<sample_rate> for more detail, or profile it with Devel::NYTProf.

=head2 Which perl it reads

The unwinder of perl in Alloy 1.23 reads perl 5.28 up to 5.44, threaded or not.
A perl outside that range is still sampled, but its profile shows only the C
functions of the interpreter.  The L<Provisioner::Recipe::perl> recipe builds
the latest stable perl when it names no C<version>.  So when a new perl is
released, a guest that is rebuilt with it can lose the perl frames, until Alloy
supports that perl.  The guest test of this recipe fails then.

The unwinder names a sub through its glob.  Since perl 5.22, a sub that nothing
has asked the glob of can live in its package as a bare code value, which holds
its own name and has no glob.  The unwinder skips such a frame, and the profile
shows the frame around it.  This is the usual case for a sub of a one-liner in
C<main>.  The subs of a module that are called as methods or through an import
have globs, so the profile of an application names them.  Measured on a guest
with perl 5.44.0: C<Probe::Worker::spin>, called as a method, is in the
profile, and the same sub in C<main> of C<perl -e> is not.

=head2 It needs the addresses of the kernel

The eBPF tracer reads the addresses of the symbols of the kernel from
F</proc/kallsyms> when it starts.  L<Provisioner::Recipe::hardening> sets
C<kernel.kptr_restrict> to 2, which shows every address as zero, also to root,
and then the tracer does not start:

    failed to load eBPF tracer: failed to read kernel symbols: unable to read
    kallsyms addresses - check capabilities

So this recipe asks C<hardening> for 1, which shows the addresses to a process
with C<CAP_SYSLOG> only.  Root has it, and nothing else on a guest does.  That
is the default of Ubuntu.  A value written for the domain under C<hardening>
still wins.

=head2 Each process is named after its unit

The agent labels each profile with C<service_name>, the systemd unit of the
process without C<.service>, from the cgroup of the process.  So the profiles
of an application that L<Provisioner::Recipe::tpsgi> runs are under the name
of its domain, which is the name of its unit.  A process outside a service,
such as a login shell, has no unit, and Pyroscope files it under
C<unspecified>.  Each profile also carries C<hostname>, the name of the guest.

=head2 It runs as root

Loading an eBPF program and reading the memory of every process both need root.
The package runs Alloy as the account C<alloy>, so the recipe gives the unit a
drop-in that runs it as root, with a configuration of its own,
F</etc/alloy/pyroscopeagent.alloy>.  Alloy serves its own UI and metrics on
loopback only, on port 12345.

=head2 How C<host> is resolved

As for L<Provisioner::Recipe::logshipper>: if the ip pool has an address for
the name, the recipe uses that address, and it uses any other value as written.
The recipe refuses a URL, because it builds the URL from C<host> and C<port>.
The guest that runs Pyroscope can run this recipe as well, and then it pushes
over loopback.

=head2 It needs the firewall opened outwards

A guest that this tool builds denies outgoing traffic by default.  So the
recipe installs a ufw profile for C<port>, and an empty file of the profile in
F</etc/ufw/ingress.d>, so that ufw lets nothing in on it.

=cut

=head1 METHODS

=head2 $recipe->is_multi_tenant()

True.  The agent samples the whole machine, every domain on it too.  So it is
the global half, and a tenant leaves it as its host has it.

Returns 1.

    my $multi = $recipe->is_multi_tenant();

=cut

sub is_multi_tenant { return 1 }

=head2 $recipe->required_recipes(%opts)

L<Provisioner::Recipe::hardening>, with C<kernel.kptr_restrict> at 1, so that
the eBPF tracer can start.  See L</It needs the addresses of the kernel>.

Returns the pair of C<hardening> and a sub that returns its C<sysctl>.

    my %required = $recipe->required_recipes();

=cut

sub required_recipes {
    return ( hardening => sub { ( sysctl => { 'kernel.kptr_restrict' => 1 } ) } );
}

=head2 $recipe->machine_wide(%opts)

Every setting, with its default, because each of them goes into the one
configuration of Alloy on the machine.

Returns a list of pairs, from each of C<host>, C<port>, C<sample_rate> and
C<collect_interval> to its value in C<%opts>, or else its default.

    my %settings = $recipe->machine_wide( host => 'logs.test.test' );

=cut

sub machine_wide {
    my ( $self, %opts ) = @_;

    my %default = Provisioner::Cookbook->defaults('pyroscopeagent');
    return map { $_ => $opts{$_} // $default{$_} } qw{host port sample_rate collect_interval};
}

=head2 $recipe->listens(%opts)

The UI and the metrics of Alloy, on loopback.

Returns a list of Str, the claims.

    my @claims = $recipe->listens();

=cut

sub listens {
    return ('127.0.0.1:12345');
}

=head2 $recipe->args()

=over 4

=item * C<host> -- B<required>, no default.  The guest that runs
L<Provisioner::Recipe::pyroscope>.  See L</How C<host> is resolved>.

=item * C<port> -- the HTTP port of Pyroscope on C<host>.

=item * C<sample_rate> -- how many samples a second, on each CPU.  See L</What
it costs the programs>.

=item * C<collect_interval> -- how often Alloy pushes what it sampled.

=back

Returns the schema as a list of pairs, for C<args()> of L<Provisioner::Recipe>.

    my %args = $recipe->args();

=cut

sub args {
    return (
        type       => 'object',
        required   => ['host'],
        properties => {
            host => {
                type        => 'string',
                'x-weak'    => 1,
                'x-uses'    => ['address'],
                minLength   => 1,
                description => 'The guest that runs pyroscope.  A name the ip pool knows is resolved to its address; anything else is used as written.  A host, not a URL.',
            },
            port => {
                type        => 'integer',
                default     => 4040,
                minimum     => 1,
                maximum     => 65535,
                description => 'The HTTP port of Pyroscope on host.  Must match the pyroscope port at the other end.',
            },
            sample_rate => {
                type        => 'integer',
                default     => 97,
                minimum     => 1,
                maximum     => 1000,
                description => 'Samples a second on each CPU.  97 rather than 100, so that the samples do not keep step with a timer of the programs.  Each sample costs the CPU a few microseconds.',
            },
            collect_interval => {
                type        => 'string',
                default     => '15s',
                pattern     => "$INTERVAL",
                description => 'How often Alloy pushes the profiles, as a number of s or m.',
            },
        },
    );
}

=head2 $recipe->template_files()

The configuration of Alloy, the drop-in of its unit, and the ufw profile.

Returns a list of pairs, from each template to the name of the file that it
renders in the configuration directory.

    my %files = $recipe->template_files();

=cut

sub template_files {
    return (
        'pyroscopeagent.alloy.tt'    => 'pyroscopeagent.alloy',
        'pyroscopeagent.unit.tt'     => 'pyroscopeagent_unit.conf',
        'pyroscopeagent.ufw.conf.tt' => 'pyroscopeagent_ufw.conf',
    );
}

=head2 $recipe->tests()

Returns a list of the test templates that run on the guest:
F<pyroscopeagent.tt>.

    my @tests = $recipe->tests();

=cut

sub tests { return ('pyroscopeagent.tt') }

=head2 $recipe->enrich(%opts)

Returns C<%opts> with C<target> added, the address or the name that Alloy
pushes to, as C<push_address> returns it.  Dies when C<push_address> dies.

    my %enriched = $recipe->enrich( host => 'logs.test.test', domain => 'test.test', ipmap => {} );

=cut

sub enrich {
    my ( $self, %opts ) = @_;

    $opts{target} = $self->push_address(%opts);
    return %opts;
}

=head2 $recipe->push_address(%opts)

Takes C<host>, C<domain> and C<ipmap> (domain name to address).  Returns the
address or the name of the Pyroscope, as L</How C<host> is resolved> says.  For
the guest that is C<host> itself, returns C<127.0.0.1>.

Returns Str, the address or the name.

Dies when C<host> is a URL.

    my $target = $recipe->push_address( host => 'logs.test.test', domain => 'test.test', ipmap => {} );

=cut

sub push_address {
    my ( $self, %opts ) = @_;

    my $domain = $opts{domain} // q{};
    my ( $kind, $value ) = Provisioner::Utils::fleet_address( $opts{host}, domain => $domain, ipmap => $opts{ipmap} );

    return '127.0.0.1' if $kind eq 'self';

    die <<"NOPE" if $kind eq 'url';
'$opts{host}' is a URL, and $domain pushes its profiles to a host.  The recipe
builds the URL from the host and the port:

    pyroscopeagent:
        host: logs.example.test
        port: 4040
NOPE

    return $value;
}

1;

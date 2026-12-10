package Trog::HV::SolusVM;

#ABSTRACT: the SolusVM backend: a management node's servers, plans and snapshots.

use 5.041;

use strict;
use warnings FATAL => 'all';

use re '/aasx';
no autovivification;
use parent 'Trog::HV::Cloud';

use List::Util qw{first};
use Net::CIDR();
use Socket();
use Time::HiRes qw{sleep time};
use Provisioner::Vars();

=head1 NAME

Trog::HV::SolusVM - the SolusVM backend: a management node's servers, plans and
snapshots

=head1 SYNOPSIS

=for test_synopsis
my ( $cloud_config, $config );

    # Not built directly.  A hypervisors.conf block naming a node gets you one.
    my $hv = Trog::HV->new( solusvm => 'solus.example.test' );

    $hv->create_guest( name => 'vm.example.test', image => 28, size => 2375, user_data => $cloud_config );
    print $hv->guest_ssh_ip($config), "\n";
    $hv->annihilate_domain('vm.example.test');

=head1 DESCRIPTION

A SolusVM management node we ask for guests.  L<Trog::HV::Cloud> holds
everything this answers the same way as any other backend that builds by API;
what is here is what SolusVM does differently.

L<SolusVM::Client> speaks to the node.  L<Trog::HV::Linode> and
L<Trog::HV::OpenStack> are the other two backends that build by API.

=over 4

=item * A guest is sized by a B<plan>, which is SolusVM's word for a flavor:
cores, memory and disk together, priced.  The guest names one in its C<_global>
as C<solusvm_plan>, and what plans exist is the node's to say.

=item * It is installed from an B<OS image version>, not an image.  C<Debian> is
the image and C<Debian 13> is the version, and only the version has the id the
API takes.  L</image_for_distro($distro)> is what turns a distro recipe into
one.

=item * B<Placement is the node's.>  It has compute resources and locations, and
it decides which one a plan lands on.  We name a location; we never name a host.

=item * B<Half the API exists twice.>  C</servers> and C</plans> are the whole
node; C</projects/{id}/servers> and C</projects/{id}/plans> are one project's
view of it.  An account with the C<CLIENT> role gets C<403 This action is
unauthorized> from the node-wide half.  This backend uses the project half
throughout, because a token that can administer the node can also see its own
project, and the converse is not true.

=back

=head1 CLASS METHODS

=cut

# How long to wait for a server to be built or reinstalled, and for a deleted
# one to stop being listed.
our $BUILD_TIMEOUT  = 900;
our $DELETE_TIMEOUT = 300;

# How often to ask again while waiting.  A build took about thirty seconds on
# the node this was written against, so this is a handful of requests.
our $POLL = 5;

=head2 block_keys

Returns the F<hypervisors.conf> keys that this backend reads, each with its
schema, as pairs: see L<Trog::HV/block_schema($backend)>.  Each is a string.
C<solusvm> marks a block as one of ours: it names the management node.

    my %spec_of = Trog::HV::SolusVM->block_keys;

=head2 marker

Returns Str, C<solusvm>.  See L<Trog::HV/backend_for(%opts)>.

    my $marker = Trog::HV::SolusVM->marker;

=head2 size_key

Returns Str, C<solusvm_plan>.  A guest names the plan it is built as in its own
C<_global>, not the block: one node sells many sizes, and which one a guest
wants is the guest's business.

    my $key = Trog::HV::SolusVM->size_key;

=head2 client_module

Returns a list of Str: L<SolusVM::Client> and the version this backend needs,
which C<require_client()> of L<Trog::HV> loads when the client is first built.

    my ( $module, $version ) = Trog::HV::SolusVM->client_module;


=cut

sub block_keys {
    return ( map { $_ => { type => q{string} } } qw{solusvm solusvm_token solusvm_project solusvm_location domain_dir} );
}
sub marker        { return 'solusvm' }
sub size_key      { return 'solusvm_plan' }
sub client_module { return ( 'SolusVM::Client', '0.001' ) }

=head2 build(%given)

=over 4

=item given - HashRef - the keys of the block in F<hypervisors.conf>, of L</block_keys>

=back

Returns Trog::HV::SolusVM, a new backend object.  Nothing is contacted and the secret store is not
opened, so a script that builds one merely to read a path off it needs neither a
token nor a network.

Dies unless C<solusvm> names a node, and unless C<solusvm_token> is a C<secret:>
reference.  A SolusVM token does not expire and is the whole credential -- a
node with an identity provider in front of it has no password to offer instead
-- so a literal one in the file is refused rather than used.

    my $hv = Trog::HV::SolusVM->build( solusvm => 'solus.example.test', solusvm_token => 'secret:solusvm/api/password' );


=cut

sub build {
    my ( $class, %given ) = @_;

    die "A SolusVM hypervisor needs 'solusvm', the hostname of the management node\n"
      unless $given{solusvm};

    die "A SolusVM hypervisor needs solusvm_token, a secret: reference to an API token\n"
      unless $given{solusvm_token};

    die "solusvm_token has to be a secret: reference, not the token itself.  Put the token in the store:\n\n" . "    bin/add_secret --group solusvm --title api\n\n" . "and set solusvm_token = secret:solusvm/api/password\n"
      unless index( $given{solusvm_token}, 'secret:' ) == 0;

    return bless {%given}, $class;
}

=head1 IDENTITY

=head2 describe

Returns Str, what to call this node in a message.

    my $name = $hv->describe;

=head2 uri

Returns Str, the address of the API of the node.

    my $uri = $hv->uri;


=cut

# The block's own value rather than setting's, so that a message can never print
# what a secret: reference resolved to.
sub describe ($self) { return 'the SolusVM node ' . $self->{solusvm} }
sub uri      ($self) { return 'https://' . $self->{solusvm} . '/api/v1' }

=head2 guest_disks

Returns Str, C<vd*>, the name that KVM gives a virtio-blk disk, which is its usual bus.  No
guest of SolusVM has checked it here.  If its guests name their disks
otherwise, the guest test of L<Provisioner::Recipe::diskqueue> fails and says
so.

    my @globs = $hv->guest_disks;


=cut

sub guest_disks { return ('vd*') }

# Every page of a listing.  The project's plans run to three pages on a node of
# any size, and a plan missed because it was on page two is a build that fails
# saying the plan does not exist.
my sub list_all ( $self, $operation, %params ) {
    return grep { ref $_ } $self->api->paginate( $operation, %params );
}

# Whether a thing the node listed is the one named, by id or by name.  Both,
# because a configuration may say either and the name is the readable one.
my sub is_named ( $thing, $wanted ) {
    return 1 if defined $thing->{id}   && "$thing->{id}" eq "$wanted";
    return 1 if defined $thing->{name} && $thing->{name} eq $wanted;
    return 0;
}

=head2 location

Returns Str, the location new guests are built in, as F<hypervisors.conf>
named it, or undef when it names none.  It may be a name or an id.

    my $location = $hv->location;

=head2 location_id

Returns Str, the same as the id the API takes, looking it up by name where that
is what the file said.  Dies when the block names no location, and when the
node has no such location, naming what the node does have, since an id is not
something to guess at.

    my $id = $hv->location_id;


=cut

sub location ($self) { return $self->setting('solusvm_location') }

sub location_id {
    my ($self) = @_;

    my $wanted = $self->location;
    die 'Building on ' . $self->describe . " needs a location.\nSet solusvm_location in its block in hypervisors.conf.\n"
      unless $wanted;

    my @locations = list_all( $self, 'get_list_of_locations' );
    my $found     = first { is_named( $_, $wanted ) } @locations;

    die "There is no location '$wanted' on " . $self->describe . ".\nIt has: " . join( ', ', map { "$_->{name} ($_->{id})" } @locations ) . "\n"
      unless $found;

    return $found->{id};
}

=head1 THE API

=head2 api

Returns the L<SolusVM::Client>, and keeps it for later calls.  Built at first
use, so an object that never asks the node anything never opens the store.
Dies as C<require_client()> of L<Trog::HV> does when the client is not installed.

    my $client = $hv->api;


=cut

sub api {
    my ($self) = @_;
    return $self->{_api} //= do {
        $self->require_client;
        SolusVM::Client->new( host => $self->{solusvm}, token => $self->setting('solusvm_token') );
    };
}

=head2 project

Returns Str, the project guests are built in: what F<hypervisors.conf> named,
or the id of the only one the account has.

Making somebody write down the only possible answer is how a configuration file
grows keys nobody understands, so an account with one project needs no key.  An
account with several is asked, by name and id.

Dies when the account has no project, and when it has several and the block
names none of them.

    my $project = $hv->project;


=cut

sub project {
    my ($self) = @_;

    my $named = $self->setting('solusvm_project');
    return $named            if $named;
    return $self->{_project} if $self->{_project};

    my @projects = list_all( $self, 'get_list_of_projects' );

    die 'The account on ' . $self->describe . " has no projects, so there is nowhere to build.\n"
      unless @projects;

    die 'The account on ' . $self->describe . ' has ' . scalar(@projects) . " projects, so one has to be named.\n" . 'Set solusvm_project in its block in hypervisors.conf to one of: ' . join( ', ', map { "$_->{name} ($_->{id})" } @projects ) . "\n"
      if @projects > 1;

    return $self->{_project} = $projects[0]{id};
}

my sub account ($self) {
    return $self->{_account} //= $self->api->get_user_info()->{data} // {};
}

=head2 roles

Returns a list of Str, what the token's account may do, as the node names it.  C<CLIENT> is an
account that uses the node; anything else administers some part of it.  Dies
as the client does when the node cannot be asked.

    my @roles = $hv->roles;


=cut

sub roles {
    my ($self) = @_;
    return map { $_->{name} // () } @{ account($self)->{roles} // [] };
}

=head1 WHAT THE NODE SELLS

=head2 plans

Returns a list of HashRef, every plan the project may build with, as the node
describes it.  Dies as L</project> does.

    my @plans = $hv->plans;

=head2 plan($wanted)

=over 4

=item wanted - Str - the id or the name of the plan

=back

Returns HashRef, one of them, by id or by name -- F<provision.conf> may say either, and a
plan is called something like C<c8.d80.r1024 - Shared LVM>, which nobody wants
to type twice.

Dies when the project has no such plan.

    my $plan = $hv->plan('plan-small');

=cut

sub plans {
    my ($self) = @_;
    return @{ $self->{_plans} //= [ list_all( $self, 'get_list_of_project_plans', id => $self->project ) ] };
}

sub plan {
    my ( $self, $wanted ) = @_;

    my $found = first { is_named( $_, $wanted ) } $self->plans;

    die "There is no plan '$wanted' on " . $self->describe . ".\n" . 'The project has ' . scalar( $self->plans ) . " to choose from.\n"
      unless $found;

    return $found;
}

=head2 image_for_distro($distro)

=over 4

=item distro - Provisioner::DistroRecipe - the distro recipe of the guest

=back

Returns Int, the id of the OS image version that installs this distro recipe's
release.

Unlike the other backends' answers this one is a number the node issued, so it
has to be asked for rather than spelled out: C<Debian> is an image and
C<Debian 13> is a version under it, and the id belongs to the version.

Dies when the node has no such image and version, naming those it has.

    my $image = $hv->image_for_distro($distro);


=cut

sub image_for_distro {
    my ( $self, $distro ) = @_;

    my $wanted  = lc $distro->distribution;
    my $release = $distro->release_version;

    foreach my $image ( list_all( $self, 'get_list_of_os_images' ) ) {
        next unless lc( $image->{name} // q{} ) eq $wanted;

        my $version = first { ( $_->{version} // q{} ) eq $release } @{ $image->{versions} // [] };
        return $version->{id} if $version;
    }

    # Labelled the way somebody reading it would recognise: the image's name and
    # the version's, together.
    my @offered = map {
        my $image = $_;
        map { "$image->{name} $_->{version}" } @{ $image->{versions} // [] }
    } list_all( $self, 'get_list_of_os_images' );

    die 'There is no ' . $distro->distribution . " $release on " . $self->describe . ".\n" . "It has: " . join( ', ', @offered ) . "\n";
}

# A plan says what it costs a month, or only what it costs an hour.  An hourly
# one is reported at a month of hours, so that two plans can be compared at all.
my sub monthly ($plan) {
    return $plan->{tokens_per_month} if $plan->{tokens_per_month};
    return ( $plan->{tokens_per_hour} // 0 ) * $Provisioner::Vars::HOURS_A_MONTH;
}

=head2 cheapest_for(%needs)

=over 4

=item needs - HashRef - C<memory_mb>, C<cpus>, C<disk_bytes> and C<solusvm_plan>, the plan that the guest names

=back

Returns HashRef or undef: the cheapest plan the project sells that holds a guest wanting
C<memory_mb>, C<cpus> and C<disk_bytes>, as L<Trog::HV/cheapest_for(%needs)>
returns one.  Undef when no plan holds it, or when the node cannot be asked.

A plan priced at nothing sorts as nothing, which is the truth on a node that
bills elsewhere: every plan on the one this was written against costs zero
tokens, so the cheapest that fits is simply the smallest.

    my $plan = $hv->cheapest_for( memory_mb => 2048, cpus => 2, disk_bytes => 20 * 1024**3 );


=cut

sub cheapest_for {
    my ( $self, %needs ) = @_;

    my @fit = eval {
        grep {
            my $params = $_->{params} // {};
            ( $params->{ram} // 0 ) >= ( $needs{memory_mb} // 0 ) * $Provisioner::Vars::MB
              && ( $params->{vcpu} // $params->{cores} // 0 ) >= ( $needs{cpus} // 0 )
              && ( $params->{disk} // 0 ) * $Provisioner::Vars::GB >=
              ( $needs{disk_bytes} // 0 )
        } $self->plans;
    };
    return undef unless @fit;

    my @priced = sort { $a->{monthly_cost} <=> $b->{monthly_cost} || $a->{params}{ram} <=> $b->{params}{ram} } map { +{ %{$_}, monthly_cost => monthly($_) } } @fit;

    return {
        key          => $self->size_key,
        value        => $priced[0]{id},
        monthly_cost => $priced[0]{monthly_cost},
    };
}

=head2 monthly_cost(%needs)

=over 4

=item needs - HashRef - C<memory_mb>, C<cpus>, C<disk_bytes> and C<solusvm_plan>, the plan that the guest names

=back

Returns Num, what the plan the guest names costs a month, or 0 when it names
none.  Dies as L</plan($wanted)> does.

    my $cost = $hv->monthly_cost( solusvm_plan => 'plan-small' );


=cut

sub monthly_cost {
    my ( $self, %needs ) = @_;

    my $named = $needs{ $self->size_key } or return 0;
    return monthly( $self->plan($named) );
}

=head1 CAPACITY

=head2 capacity(%needs)

=over 4

=item needs - HashRef - C<memory_mb>, C<cpus>, C<disk_bytes> and C<solusvm_plan>, the plan that the guest names

=back

Returns HashRef, what the guest would get, in the shape L<Trog::HV/shortfalls(%needs)>
reads: the plan it names, and how many servers the project already holds.

The size figures are one guest's rather than a fleet's, and deliberately.  The
node runs its own placement, so there is no free-memory figure here that means
what it means on a machine, and inventing one would put this tool in the
business of second-guessing a scheduler it cannot see.  What the shape then says
is the true thing: a guest asking for more than its plan provides does not fit.

Dies when the guest names no plan, and as L</plan($wanted)> does.

    my $capacity = $hv->capacity( solusvm_plan => 'plan-small' );


=head2 reserve_memory, reserve_cpus, reserve_disk

Returns 0, whatever F<hypervisors.conf> says.  A reserve is what is left
for a host we share; we do not share this node's hosts and cannot see them, and
holding back a slice of a plan that is sold whole would only refuse guests the
node would have built.

    my $memory = $hv->reserve_memory;
    my $cpus   = $hv->reserve_cpus;
    my $disk   = $hv->reserve_disk;

=cut

sub capacity {
    my ( $self, %needs ) = @_;

    my $named = $needs{ $self->size_key };
    die 'A guest is built on ' . $self->describe . " as the plan it names in solusvm_plan, and this one names none\n"
      unless $named;

    my $params = $self->plan($named)->{params} // {};

    my $memory_mb = int( ( $params->{ram} // 0 ) / $Provisioner::Vars::MB );
    my $cpus      = $params->{vcpu} // $params->{cores} // 0;

    return {
        memory_mb        => $memory_mb,
        memory_committed => 0,
        memory_free      => $memory_mb,
        cpus             => $cpus,
        cpus_allocatable => $cpus,
        cpus_committed   => 0,
        cpus_free        => $cpus,
        disk_free        => ( $params->{disk} // 0 ) * $Provisioner::Vars::GB,
        guests           => scalar $self->servers,
    };
}

sub reserve_memory { return 0 }
sub reserve_cpus   { return 0 }
sub reserve_disk   { return 0 }

=head2 max_guests

Returns Int, the account's own limit on how many servers it may hold, unless
F<hypervisors.conf> set something lower.  An account in no limit group has none
that this tool can read, and 0 is how that is spelled.  Dies as the client does
when the node cannot be asked.

    my $max = $hv->max_guests;


=cut

sub max_guests {
    my ($self) = @_;
    return $self->{max_guests} if $self->{max_guests};
    return ( account($self)->{limit_usage} // {} )->{servers} // 0;
}

=head2 shortfalls(%needs)

=over 4

=item needs - HashRef - C<memory_mb>, C<cpus>, C<disk_bytes> and C<solusvm_plan>, the plan that the guest names

=back

Returns a list of Str, every reason this node cannot take the guest.  A guest that names no
plan is not built here at all, which is the first of them.

    my @reasons = $hv->shortfalls( solusvm_plan => 'plan-small', memory_mb => 2048 );


=cut

sub shortfalls {
    my ( $self, %needs ) = @_;

    return 'names no solusvm_plan, so it is not built on a SolusVM node' unless $needs{ $self->size_key };
    return $self->SUPER::shortfalls(%needs);
}

=head1 GUESTS

A guest is a server whose name is the domain name, which is the identity every
other backend uses too.

=head2 servers

Returns a list of HashRef, every server in the project, as the node describes
it.  Dies as L</project> does.

    my @servers = $hv->servers;

=head2 server($name)

=over 4

=item name - Str - the name of the guest

=back

Returns HashRef, the server called C<$name>, or undef when there is none.

Dies where two share the name rather than picking one: the next thing done with
the answer rebuilds it or deletes it.

    my $server = $hv->server('vm.example.test');


=cut

sub servers {
    my ($self) = @_;
    return list_all( $self, 'get_list_of_project_servers', id => $self->project );
}

sub server {
    my ( $self, $name ) = @_;

    my @found = grep { ( $_->{name} // q{} ) eq $name } $self->servers;

    die 'There are ' . scalar(@found) . " servers called '$name' on " . $self->describe . ".\n" . "A name is how this tool identifies a guest, so it will not guess which you meant.\n"
      if @found > 1;

    return $found[0];
}

=head2 guest_names

Returns a list of Str, the name of every server in the project, whatever built
it.  Not only ours: an
orphan sweep asks whether anything is still using a name, and one somebody
else created is.  Dies as L</servers> does.

    my @names = $hv->guest_names;


=cut

sub guest_names ($self) {
    return map { $_->{name} // () } $self->servers;
}

# One server as the node records it, asked for by id.
my sub detail ( $self, $name ) {
    my $server = $self->server($name) or return undef;
    return $self->api->get_an_existing_server( id => $server->{id} )->{data};
}

=head2 guest_ssh_ip($config, $_lease)

=over 4

=item config - Config::Simple|Str - the F<provision.conf> of the guest, or the name of the guest

=item _lease - Str - libvirt's lease, which is ignored

=back

Returns Str, the address to reach a guest at: its primary IPv4, which is the
one the node's own panel and DNS show.  The lease is libvirt's and is ignored,
so that F<bin/provision> can ask either kind of backend the same way.

Dies when there is no such guest, and when the guest has no IPv4 address yet.

    my $ip = $hv->guest_ssh_ip($config);


=cut

sub guest_ssh_ip {
    my ( $self, $config, undef ) = @_;

    my $name = ref $config ? $config->param('domain') : $config;

    my $server = detail( $self, $name )
      or die "There is no guest called '$name' on " . $self->describe . "\n";

    my @addresses = @{ $server->{ip_addresses}{ipv4} // [] };

    my $primary = first { $_->{is_primary} } @addresses;
    return $primary->{ip}    if $primary   && $primary->{ip};
    return $addresses[0]{ip} if @addresses && $addresses[0]{ip};

    die "The guest '$name' has no IPv4 address to reach it at.\n" . 'It is ' . ( $server->{status} // 'in no state the node would name' ) . "; a server still being built has none yet.\n";
}

=head2 guest_network_of($address)

=over 4

=item address - Str - an IPv4 address

=back

Returns Str, the network, as a CIDR, of a server in the project whose own IPv4
address and netmask put C<$address> on the same network, or undef when none
does.  The listing of the project's servers carries the netmask of every
address the node issued, so this asks nothing else.  Dies as L</servers> does.

    my $cidr = $hv->guest_network_of('192.0.2.20');


=cut

sub guest_network_of {
    my ( $self, $address ) = @_;

    # inet_pton rather than inet_aton, which would resolve a name.
    Socket::inet_pton( Socket::AF_INET(), $address // q{} ) or return;

    foreach my $issued ( map { @{ $_->{ip_addresses}{ipv4} // [] } } $self->servers ) {
        my $network = eval { Net::CIDR::addrandmask2cidr( @{$issued}{qw(ip netmask)} ) } or next;
        next if $network =~ m{/0\z};

        return $network if Net::CIDR::cidrlookup( $address, $network );
    }

    return;
}

my sub snapshots ( $self, $domain ) {
    my $server = $self->server($domain)
      or die "There is no guest called '$domain' to ask about snapshots\n";

    my @newest_last = sort { ( $a->{created_at} // q{} ) cmp ( $b->{created_at} // q{} ) } list_all( $self, 'get_list_of_server_snapshots', id => $server->{id} );
    return reverse @newest_last;
}

=head1 SNAPSHOTS

A SolusVM snapshot belongs to its server, so unlike an image of a whole project
it needs no prefix to say whose it is.

=head2 snapshot_names($domain)

=over 4

=item domain - Str - the name of the guest

=back

Returns a list of Str, the names of the snapshots of the guest, newest first.
Dies when there is no such guest.

    my @names = $hv->snapshot_names('vm.example.test');


=cut

sub snapshot_names {
    my ( $self, $domain ) = @_;
    return map { $_->{name} // () } snapshots( $self, $domain );
}

=head2 rollback_possible($domain, %opts)

=over 4

=item domain - Str - the name of the guest

=item opts - HashRef - C<capacity>, which is ignored

=back

Returns 1 if the guest exists and its plan allows snapshots, and 0 otherwise.
A plan decides whether its servers can be snapshotted at all, and the node
refuses a snapshot of a server on a plan that does not allow them.

C<capacity> is accepted and ignored, as in L<Trog::HV::Cloud>.  Dies when the
node cannot be asked, since that is not an answer about the guest.

    my $ok = $hv->rollback_possible('vm.example.test');


=cut

sub rollback_possible {
    my ( $self, $domain, undef ) = @_;

    my $server = detail( $self, $domain ) or return 0;
    return $server->{plan}{is_snapshots_enabled} ? 1 : 0;
}

=head2 create_snapshot($domain, $name)

=over 4

=item domain - Str - the name of the guest

=item name - Str - the name of the snapshot

=back

Takes one.

Returns 1, or 0 when the node will not take it.  C<disk_only> and C<leave_down> are accepted and
ignored, because the node's endpoint takes nothing but a name.

Warns and returns 0 when the node will not take it, for example on a plan that
does not allow snapshots.  Dies when there is no such guest.

    $hv->create_snapshot( 'vm.example.test', 'before-upgrade' );


=head2 revert_snapshot($domain, $name)

=over 4

=item domain - Str - the name of the guest

=item name - Str - the name of the snapshot

=back

Puts the guest back on one.  Reverting is by the snapshot's own id, which is
what the node's endpoint takes, so the snapshot is found first.

Returns 1.  Dies when there is no such guest or no such snapshot, and as the
client does when the node refuses.

    $hv->revert_snapshot( 'vm.example.test', 'before-upgrade' );


=cut

sub create_snapshot {
    my ( $self, $domain, $name ) = @_;

    my $server = $self->server($domain)
      or die "There is no guest called '$domain' to snapshot\n";

    return 1 if eval { $self->api->create_a_new_server_snapshot( id => $server->{id}, name => $name ); 1 };

    warn "Could not snapshot $domain: $@";
    return 0;
}

sub revert_snapshot {
    my ( $self, $domain, $name ) = @_;

    my $snapshot = first { ( $_->{name} // q{} ) eq $name } snapshots( $self, $domain );
    die "The guest '$domain' has no snapshot called '$name'\n" unless $snapshot;

    $self->api->revert_snapshot( id => $snapshot->{id} );
    return 1;
}

# Poll until the node has finished with the server.
#
# Waits for 'started' rather than watching the states in between, because the
# states in between are not all documented: the API reference gives status five
# values, and a server part way through a reinstall reports a sixth,
# 'reinstalling', seen on a live one.  Treating anything that is not 'started'
# as still working is what makes that a non-event, and only 'unavailable' is
# worth giving up on, because it is the one the node will not leave by itself.
my sub wait_for_started ( $self, $id, $name ) {
    my $deadline = time + $BUILD_TIMEOUT;

    while (1) {
        my $detail = $self->api->get_an_existing_server( id => $id )->{data} // {};
        my $status = $detail->{status}                                       // q{};

        return $detail if $status eq 'started' && !$detail->{is_processing};

        die "Building '$name' left it unavailable, which it will not come out of on its own.\n"
          if $status eq 'unavailable';

        last if time >= $deadline;
        sleep $POLL;
    }

    die "The guest '$name' had not started ${BUILD_TIMEOUT}s after being asked for.\n" . "Look at it in the panel: a task that failed stays failed.\n";
}

=head1 BUILDING AND TEARING DOWN

=head2 create_guest(%spec)

=over 4

=item spec - HashRef - C<name>, C<size>, C<image>, C<location> and C<user_data>, as\nbelow

=back

Builds a guest and waits until the node reports it started.

C<name> is required, as are C<size>, the plan the guest names in
C<solusvm_plan>, and C<image>, the OS image version id that
L</image_for_distro($distro)> answered when F<bin/new_config> wrote the guest's
F<provision.conf>.  C<location> defaults to the block's.  C<user_data> is the
cloud-init payload, which the node hands the guest itself.

Returns HashRef, the server, as the node describes it once it has started.

Dies when C<name>, C<image> or C<size> is missing, when the node has no such
plan, when the build leaves the server unavailable, and when the server has not
started after C<$BUILD_TIMEOUT> seconds.

    my $server = $hv->create_guest( name => 'vm.example.test', image => 28, size => 'plan-small', user_data => $payload );


=cut

sub create_guest {
    my ( $self, %spec ) = @_;

    my $name = $spec{name};
    die "create_guest needs a name\n" unless $name;

    die "Building '$name' on " . $self->describe . " needs an image, which the distro recipe decides\n"     unless $spec{image};
    die "Building '$name' on " . $self->describe . " needs a size, which the guest names in solusvm_plan\n" unless $spec{size};

    my %optional;
    $optional{user_data} = $spec{user_data} if $spec{user_data};

    # The project endpoint's body is not the node-wide one's: plan_id rather
    # than plan, and so on down.  They are separate operations with separate
    # schemas, and only one of them answers for an account with the CLIENT role.
    my $made = $self->api->create_a_new_project_server(
        id                  => $self->project,
        name                => $name,
        plan_id             => $self->plan( $spec{size} )->{id},
        location_id         => $spec{location} // $self->location_id,
        os_image_version_id => $spec{image},
        %optional,
    );

    return wait_for_started( $self, $made->{data}{id}, $name );
}

=head2 rebuild_guest($name, %spec)

=over 4

=item name - Str - the name of the guest

=item spec - HashRef - C<image>, the OS image version id, and C<user_data>, the new\ncloud-init payload

=back

Puts the OS back on a guest that exists, with a fresh cloud-init payload, and
waits for it to come back.

The server survives, and so does its address, which is the whole reason to
prefer this to deleting and building again.  The payload is the point: it
carries the key F<bin/provision> has just generated, and a reinstall that kept
the old one would bring the guest up locked against us.

Returns HashRef, the server, as the node describes it once it has started
again.

Dies when there is no such guest, when C<image> is missing, when the node never
starts the reinstall, and as L</create_guest(%spec)> does while it waits.

    my $server = $hv->rebuild_guest( 'vm.example.test', image => 28, user_data => $payload );


=cut

sub rebuild_guest {
    my ( $self, $name, %spec ) = @_;

    my $server = $self->server($name)
      or die "There is no guest called '$name' to rebuild\n";

    my $image = $spec{image};
    die "Rebuilding '$name' on " . $self->describe . " needs an image, which the distro recipe decides\n" unless $image;

    my %optional;
    $optional{user_data} = $spec{user_data} if $spec{user_data};

    # 'os' here, where creating one says 'os_image_version_id'.  The two
    # operations name the same thing differently, which catalog() in
    # SolusVM::Client is where to see.
    $self->api->reinstall_server( id => $server->{id}, os => $image, %optional );

    # The node says started for a moment after it takes the request, so waiting
    # for started alone returns before the reinstall has begun.  This waits for
    # it to stop saying so first, so that the wait for started is waiting for
    # this reinstall rather than seeing the state the last one left.
    my $deadline = time + $BUILD_TIMEOUT;
    while (1) {
        my $detail = $self->api->get_an_existing_server( id => $server->{id} )->{data} // {};
        last if ( $detail->{status} // q{} ) ne 'started' || $detail->{is_processing};

        die "The node never started reinstalling '$name'; it still says the guest is up.\n" if time >= $deadline;
        sleep $POLL;
    }

    return wait_for_started( $self, $server->{id}, $name );
}

=head2 annihilate_domain($name)

=over 4

=item name - Str - the name of the guest

=back

Takes the guest away.

Returns 1, or 0 when there was no such guest, which makes it safe to call on a
name that may already be gone.

Dies when the server is still listed C<$DELETE_TIMEOUT> seconds after the
delete.

    $hv->annihilate_domain('vm.example.test');


=cut

sub annihilate_domain {
    my ( $self, $name ) = @_;

    my $server = $self->server($name);
    return 0 unless $server;

    $self->api->delete_server( id => $server->{id} );

    # The node's delete is a task rather than an act, so the server is listed
    # for a while after it is accepted.  A task that failed looks exactly like
    # a slow one until the wait runs out.
    my $deadline = time + $DELETE_TIMEOUT;
    sleep $POLL while $self->server($name) && time < $deadline;

    die "The guest '$name' was still listed ${DELETE_TIMEOUT}s after being deleted.\n" . "Look at the task in the panel: one that failed will not retry itself.\n"
      if $self->server($name);

    return 1;
}

=head1 PREFLIGHT

=head2 $hv->preflight_checks()

Returns a list of Str, the names of the checks that C<bin/preflight> runs on
this backend, in order.  See L<Trog::HV/PREFLIGHT>.

    my @checks = $hv->preflight_checks();

=head2 $hv->preflight_notes()

Returns a list of Str, the names of the notes that C<bin/preflight> prints for
this backend, in order.

    my @notes = $hv->preflight_notes();


=cut

sub preflight_checks { return qw{check_client check_reachable check_solusvm_resources check_solusvm_quota check_rsync check_sandbox check_transfer_reach check_gpg check_transfer_ip check_transfer_route check_fetch_sources check_config} }
sub preflight_notes  { return qw{note_stale_image note_apt_mirror note_plaintext_secrets} }

=head2 $hv->check_reachable()

Returns HashRef, the answer of C<verdict>: whether the token works, which
account it belongs to and what that account may do.  Everything below needs this
to have worked.

    my $result = $hv->check_reachable();


=cut

sub check_reachable {
    my ($self) = @_;

    my $account = eval { account($self) };
    return $self->verdict( 0, 'Could not reach ' . $self->describe . ' with that token', <<"FIX" ) unless $account && $account->{email};
$@
A SolusVM token is made in the panel under Account and does not expire, so one
that has stopped working has been revoked, or belongs to an account that has.
FIX

    return $self->verdict( 1, "Authenticated as $account->{email} (" . join( ', ', $self->roles ) . ')', q{} );
}

=head2 $hv->check_solusvm_resources()

Returns HashRef, the answer of C<verdict>: whether the project and location this
block names are things the node has.  One wrong fails a provision minutes in, with an error from the API rather
than from us.

What plan a guest is built as is not checked here, because it is not the
block's: a guest names it, and L</shortfalls(%needs)> is where a guest that
names one the node does not sell is refused.

    my $result = $hv->check_solusvm_resources();


=cut

sub check_solusvm_resources {
    my ($self) = @_;

    my $project = eval { $self->project };
    return $self->verdict( 0, 'No project to build in on ' . $self->describe, "$@" ) unless $project;

    my $location = eval { $self->location_id };
    return $self->verdict( 0, 'Not configured, or not a location this node has: solusvm_location', "$@" ) unless $location;

    my $plans = scalar $self->plans;
    return $self->verdict( 1, "Builds in project $project at location $location, from $plans plans", q{} );
}

=head2 $hv->check_solusvm_quota()

Returns HashRef, the answer of C<verdict>: whether there is room for one more
guest.  How many servers it may hold
is the only limit on a SolusVM account that this tool can read.  Dies as
L</max_guests> does.

    my $result = $hv->check_solusvm_quota();


=cut

sub check_solusvm_quota {
    my ($self) = @_;

    my $held = eval { scalar $self->servers };
    return $self->verdict( 0, 'Could not count what the account holds on ' . $self->describe, "$@" ) unless defined $held;

    my $cap = $self->max_guests;
    return $self->verdict( 0, "The account holds $held servers, and its limit is $cap", <<'FIX' ) if $cap && $held >= $cap;
Destroy a guest you have finished with, or have the limit raised.  max_guests in
hypervisors.conf can lower this but not raise it: the node enforces its own.
FIX

    return $self->verdict( 1, 'Room to build: ' . ( $cap ? "$held of $cap servers used" : "$held servers, and no limit the node will tell us about" ), q{} );
}

=head1 SEE ALSO

L<Trog::HV::Cloud>
L<SolusVM::Client>
L<Trog::HV::Linode>
L<Trog::HV::OpenStack>

=cut

1;

package Provisioner::Recipe::lexicon;

#ABSTRACT: dns-lexicon itself: the client, its patches, and the per-domain shortcut.

use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';

use parent qw{Provisioner::Recipe};

use Provisioner::Cookbook();

=head1 Provisioner::Recipe::lexicon

=head2 CONFIGURATION

    somedomain:
        lexicon:

=head2 DESCRIPTION

This recipe installs lexicon, the client that every recipe here uses to write a
DNS record.  It also applies six patches to lexicon and installs a shortcut
for the domain.  One of the patches lets a C<CNAME> in a pdns zone name a
target outside that zone, as the names in a zone of a registrar account need.
Another lets the easydns provider take an C<MX> or C<SRV> record as the
powerdns provider does, with its whole RDATA in the content, such as
C<10 mail.example.com.>.  The provider sends the priority to easyDNS in a
field of its own, and the RDATA in the form that the easyDNS console writes.  And one lets the powerdns provider delete and update a
record whose content holds a slash, as the base64 of a DKIM key does.  The
easydns provider sends a C<CNAME> target with its trailing dot, because easyDNS
reads one without it as a name inside the zone.  It also lists such a target as
the name that easyDNS serves, so that a wrong one shows.

You do not usually configure it yourself.  Each recipe that runs lexicon requires
it.  L<Provisioner::Recipe::pdns> and L<Provisioner::Recipe::registrar> hold
zones.  The dehydrated hook of L<Provisioner::Recipe::letsencrypt> answers a
dns-01 challenge through lexicon.

=head2 What it takes to reach a zone is not its business

C<credentials_for()> of L<Provisioner::Recipe::registrar> says which server holds the
zone of a domain, and which credentials lexicon uses for it.  This recipe
renders that answer.

=head2 The shortcut

The shortcut is F</opt/lexicon/E<lt>domainE<gt>>, and it contains the
credentials:

    /opt/lexicon/my.domain.name list TXT

It is a file, not a directory with one file for each provider.  A domain has one
zone and one provider, so the path does not name the provider.

=head1 METHODS

=head2 $recipe->enrich(%opts)

Returns C<%opts> with C<lexicon> added: the credentials that
C<credentials_for()> of L<Provisioner::Recipe::registrar> returns for the domain.  It
dies when C<credentials_for> dies, for example when no server of this
installation holds the zone and the registrar names no provider.

It also adds C<unmanaged>, as C<unmanaged()> of L<Provisioner::Recipe::registrar>
answers it.  Where that is true, C<lexicon> is empty, and the guest gets no
shortcut for the domain.

    my %enriched = $recipe->enrich( domain => 'test.test' );

=cut

sub enrich {
    my ( $self, %opts ) = @_;

    my $registrar = Provisioner::Cookbook->load('registrar');
    $opts{unmanaged} = $registrar->unmanaged( $opts{domain} );
    $opts{lexicon}   = $opts{unmanaged} ? {} : { $registrar->credentials_for(%opts) };

    return %opts;
}

=head2 $recipe->template_files()

Returns the shortcut template, the six patches, and the list of the files that
the patches change, each mapped to the name of the file that it becomes.  The
list goes into F</etc/changed_packaged_files.d>, so that the scan of the cron
recipe does not report a patched file.

    my %files = $recipe->template_files();

=cut

sub template_files {
    return (
        'lexicon.shortcut.sh.tt'                       => 'lexicon.sh',
        'patches/lexicon-pdns-af-unix.patch'           => 'lexicon-pdns-af-unix.patch',
        'patches/lexicon-arbitrary-record-types.patch' => 'lexicon-arbitrary-record-types.patch',
        'patches/lexicon-pdns-absolute-cname.patch'    => 'lexicon-pdns-absolute-cname.patch',
        'patches/lexicon-easydns-priority.patch'       => 'lexicon-easydns-priority.patch',
        'patches/lexicon-pdns-identifier.patch'        => 'lexicon-pdns-identifier.patch',
        'patches/lexicon-easydns-absolute-cname.patch' => 'lexicon-easydns-absolute-cname.patch',
        'lexicon.changed_packaged_files.tt'            => 'lexicon.changed_packaged_files',
    );
}

=head2 $recipe->tests()

Returns the guest test F<lexicon.tt>.

    my @tests = $recipe->tests();

=cut

sub tests {
    return qw{lexicon.tt};
}

1;

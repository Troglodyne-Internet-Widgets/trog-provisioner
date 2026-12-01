#!/usr/bin/env perl
use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';

=head1 NAME

t/pod-see-also.t - nothing but links, one to a line, under a SEE ALSO

=head1 DESCRIPTION

Pod::Weaver::Section::SeeAlso, which F<weaver.ini> uses, dies on anything under
C<=head1 SEE ALSO> that is not an ordinary paragraph.  And Pod::Elemental nests
every C<=head2> under the C<=head1> above it, whatever code lies between -- so a
sub documented anywhere below a SEE ALSO is inside it, and stops C<dzil
listdeps>, which is how a trogrunner guest learns what its checkout needs.

It also makes each line of those paragraphs an item of a list, and wraps a
line that is not a whole C<< LE<lt>...E<gt> >> in a link of its own.  So a line
of prose there comes out as a link to a module named after its words, and a
line that holds a link and then prose comes out as a link nested in a link,
which no POD reader accepts.  What a link is for goes in the DESCRIPTION.

=cut

use Test::More;
use File::Find ();

use FindBin;
use FindBin::libs;
use Trog::Test::Checkout();
Trog::Test::Checkout::only_in_checkout('The POD as it is written, before Pod::Weaver,');

my $root = "$FindBin::Bin/..";    ## no critic (RegularExpressions::ProhibitRegexInStrings) -- a literal, which every match that uses it quotes with \Q

my @files;
File::Find::find( sub { push @files, $File::Find::name if !-d && ( /\.pm\z/ || $File::Find::dir =~ m{/bin\z} ) }, "$root/lib", "$root/bin" );
ok( scalar( grep { m{/lib/\N+\.pm\z} } @files ), "found the modules under $root/lib to read" ) or BAIL_OUT('there is nothing to check');

foreach my $file ( sort @files ) {
    open( my $fh, '<', $file ) or die "$file: $!";
    my ( $has, $nested, $prose ) = see_also($fh);
    close($fh) or die "Could not close $file: $!";
    next unless $has;

    ( my $name = $file ) =~ s{\A\Q$root\E/}{};
    is_deeply( $nested, [], "$name has only paragraphs under its SEE ALSO, which is all dzil's SeeAlso section will read" )
      or diag( 'Move SEE ALSO below these, or give them a =head1 of their own:', "\n", @$nested );
    is_deeply( $prose, [], "$name has one link and nothing else on each line under its SEE ALSO, which is how dzil's SeeAlso section makes an item of it" )
      or diag( 'Put what these say in the DESCRIPTION, and leave the bare link:', "\n", @$prose );
}

done_testing();

# Whether the POD has a SEE ALSO, every command paragraph nested inside one,
# and every line of POD in one that is not a single link.
sub see_also {
    my ($fh) = @_;
    my ( $has, $under, $pod, @nested, @prose );
    while ( my $line = <$fh> ) {
        if ( $line =~ /^=(\w+)/ ) {
            $pod = $1 ne 'cut';
        }
        if ( $line =~ /^=head1\s+(\N*)/ ) {
            $under = $1 =~ /^SEE\s+ALSO/;
            $has ||= $under;
            next;
        }
        next unless $under;
        push @nested, "line $.: $line" if $line =~ /^=(?!cut\b|pod\b)\w/;
        push @prose, "line $.: $line" if $pod && $line !~ /^=/ && $line =~ /\S/ && $line !~ /\A L<[^<>]+> \s* \z/;
    }
    return ( $has, \@nested, \@prose );
}

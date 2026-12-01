package Trog::Test::Checkout;

use 5.041;

use strict;
use warnings FATAL => 'all';

use re '/aasx';

use Test::More;
use FindBin;

=head1 NAME

Trog::Test::Checkout - skip a test of the checkout when it runs in a build

=head1 SYNOPSIS

    use Trog::Test::Checkout();
    Trog::Test::Checkout::only_in_checkout('clod.json');

=head1 DESCRIPTION

Some tests read what only the checkout has: F<clod.json>, F<git-hooks/>, the
skills under F<.claude/>, F<.tests-covering-map.pl>, or the POD as it is
written rather than as Pod::Weaver writes it into the build.  F<MANIFEST.SKIP>
leaves these out of the tarball, and so out of the directory that C<dzil test>
runs the tests in.  F<dist.ini> is left out with them, and every checkout has
it, so it tells the two apart.

=head1 FUNCTIONS

=head2 in_checkout()

Whether the tests run in the checkout, which has F<dist.ini> at the root
above F<t/>.

Returns Bool.

    my $here = in_checkout();

=cut

sub in_checkout {
    return -e "$FindBin::Bin/../dist.ini";
}

=head2 only_in_checkout($what)

Ends the test with a skip of the whole plan unless it runs in the checkout.

=over 4

=item what - Str - what the test reads that the build does not have, for the reason of the skip

=back

Returns nothing in the checkout.  Elsewhere it does not return.

    only_in_checkout('the hooks in git-hooks/');

=cut

sub only_in_checkout ($what) {
    return if in_checkout();
    plan skip_all => "$what is only in the checkout, not in a build";
    return;
}

1;

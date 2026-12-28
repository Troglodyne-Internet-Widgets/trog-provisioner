#!/usr/bin/env perl
use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';

=head1 NAME

t/Provisioner-Xslate.t - a Text::Xslate whose render dies on a field of a list

=cut

use FindBin::libs;
use File::Temp qw{tempdir};
use Test::More;
use Test::Fatal qw{exception};

use_ok('Provisioner::Xslate');

my $tdir = tempdir( CLEANUP => 1 );
my %body = (
    'bare.tt'     => "[% FOR x IN list %][% IF list.size %]full[% END %][% x %][% END %]\n",
    'optional.tt' => "[[% absent %]][% IF absent.size() %]full[% END %][[% list.0 %]][[% list.size() %]]\n",
    'unknown.tt'  => "[% no_such_function(1) %]\n",
);
foreach my $name ( keys %body ) {
    open my $fh, '>', "$tdir/$name" or die $!;
    print {$fh} $body{$name};
    close($fh) or die "Could not close $tdir/$name: $!";
}

subtest 'render: a field of a list stops it, and an optional value does not' => sub {
    my $tt = Provisioner::Xslate->new( { path => [$tdir], syntax => 'TTerse', cache => 0 } );
    my @warnings;
    local $SIG{__WARN__} = sub { push @warnings, @_ };

    my $error   = exception { $tt->render( 'bare.tt', { list => [ 1, 2 ] } ) };
    my $class   = qr/\AProvisioner::Xslate:[ ]/;
    my $warning = qr/${class}Use[ ]of[ ]'size'[ ]as[ ]an[ ]array[ ]index/;
    like( $error, qr/$warning[ ][(][^)]*bare[.]tt:1[)]/, 'list.size dies with the warning of Xslate, which names the template and its line' );
    is( scalar( () = $error =~ m/as[ ]an[ ]array[ ]index/g ), 2, 'with each lookup that the render made, here one for each pass of the loop' );

    is( $tt->render( 'optional.tt', { list => [7] } ), "[][7][1]\n", 'an absent value prints nothing, a number indexes the list, and size() counts it' );
    is_deeply( \@warnings, [], 'the render after a failed one neither dies nor warns, so nothing of the earlier render is left over' );

    $tt->render( 'unknown.tt', {} );
    like( join( q{}, @warnings ), qr/no_such_function/, 'any other warning of Xslate still reaches the caller' );
};

subtest 'new: takes its arguments as a list too' => sub {
    my $tt = Provisioner::Xslate->new( path => [$tdir], syntax => 'TTerse', cache => 0 );
    isa_ok( $tt, 'Text::Xslate' );
    like( exception { $tt->render( 'bare.tt', { list => [1] } ) }, qr/as[ ]an[ ]array[ ]index/, 'and its render dies the same way' );
};

done_testing();

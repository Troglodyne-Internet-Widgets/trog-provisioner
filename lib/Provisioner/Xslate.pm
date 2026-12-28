package Provisioner::Xslate;

#ABSTRACT: A Text::Xslate whose render dies on a field of a list.

use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';

use parent qw{Text::Xslate};

=head1 NAME

Provisioner::Xslate - a Text::Xslate whose render dies on a field of a list.

=head1 SYNOPSIS

    use Provisioner::Xslate();

    my $tt   = Provisioner::Xslate->new( path => \@dirs, syntax => 'TTerse' );
    my $text = $tt->render( 'ubuntu/mailrelay.tt', \%vars );    # dies on list.size

=head1 DESCRIPTION

In a directive, a method of a list or a hash is called only with parentheses.
Without them, as in C<list.size>, the directive looks up a field of that name.
A list has no fields, so the value is undef, and an C<IF> on it is always false.
Xslate says so only at C<verbose> 2, as a warning: "Use of 'size' as an array
index".

This class turns that warning into an error of the render.  The warning
handler only records it, because a C<die> inside the handler unwinds through
the XS of Xslate, and a later render in the same process can then crash.  So
C<render> dies after Xslate returns, with each such warning.

C<verbose> 2 also warns on each use of an undefined value, which a template
does on purpose for an optional value, as in C<[% IF dns.size() %]>.  The
handler drops those.  It passes every other warning to C<warn>, as Xslate does
by default.

A bare method of a hash, as in C<hash.keys>, is a lookup of the key C<keys>, and
Xslate gives no warning of it at any level.  C<t/recipes.t> refuses one by its
name.

=head1 METHODS

=head2 Provisioner::Xslate->new(%args)

Takes the arguments of C<< Text::Xslate->new >>, as a list or as one hash, and
sets C<verbose> and C<warn_handler>, which a caller does not give.

Returns a Provisioner::Xslate.

=cut

sub new ( $class, @args ) {
    my %args = ( @args == 1 ? %{ $args[0] } : @args );
    my @fields_of_lists;
    my $self = $class->SUPER::new(
        %args,
        verbose      => 2,
        warn_handler => sub ($message) {
            if ( $message =~ m/\A[\w:]+:[ ]Use[ ]of[ ]'[^']*'[ ]as[ ]an[ ]array[ ]index/ ) {
                push( @fields_of_lists, $message );
                return;
            }
            return if $message =~ m/\A[\w:]+:[ ]Use[ ]of[ ]nil[ ]/;
            warn $message;
            return;
        },
    );
    $self->{fields_of_lists} = \@fields_of_lists;
    return $self;
}

=head2 $tt->render($file, $vars)

Renders the template C<$file> with C<$vars>, as C<render> of Text::Xslate does.

Returns Str, the rendered text.  Dies with each warning of a field of a list
that the render gave, and dies as Text::Xslate does.

=cut

sub render ( $self, @args ) {
    my $fields = $self->{fields_of_lists};
    @{$fields} = ();
    my $text = $self->SUPER::render(@args);
    die join( q{}, splice( @{$fields} ) ) if @{$fields};
    return $text;
}

1;

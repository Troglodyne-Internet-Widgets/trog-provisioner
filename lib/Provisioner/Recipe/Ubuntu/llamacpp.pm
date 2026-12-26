package Provisioner::Recipe::Ubuntu::llamacpp;

#ABSTRACT: What the build of llama.cpp needs installed on Ubuntu.

use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';

use parent qw{Provisioner::Recipe::llamacpp};

=head1 NAME

Provisioner::Recipe::Ubuntu::llamacpp - Ubuntu's C<deps> for L<Provisioner::Recipe::llamacpp>.

=head2 $recipe->deps()

git, CMake and a compiler for the build, the headers of OpenSSL, with which the
server of llama.cpp speaks TLS to fetch a model by itself, and curl for the
downloads of the fragment.  The CUDA toolkit comes from
L<Provisioner::Recipe::nvidia>.

Returns a list of Str, the names of the packages.

    my @pkgs = $recipe->deps();

=cut

sub deps {
    return qw{git cmake build-essential libssl-dev curl};
}

1;

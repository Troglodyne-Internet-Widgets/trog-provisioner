#!/usr/bin/env perl
use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';

=head1 NAME

t/sendmail_wrapper.t - scripts/sendmail_wrapper: a body line over 998 bytes
is encoded before postfix signs the message, and everything else reaches
postfix unchanged

=cut

use Test::More;
use Test::NoWarnings;
use Test::MockModule qw{strict};
use Capture::Tiny    qw{capture};
use MIME::QuotedPrint();
use FindBin;
use FindBin::libs;

my $script = "$FindBin::Bin/../scripts/sendmail_wrapper";
require_ok($script) or BAIL_OUT("$script does not load; there is nothing to test");

my $LONG = 'x' x 2365;
my $HEAD = "From: cron\@test.test\nTo: root\@test.test\nSubject: Output from your job";    ## no critic (RegularExpressions::ProhibitRegexInStrings) -- a literal, which the match that uses it quotes with \Q

subtest 'a body line over 998 bytes is encoded as quoted-printable, and decodes back to the same body' => sub {
    my $body = "first\n$LONG\nlast\n";
    my $got  = Trog::SendmailWrapper::encoded("$HEAD\n\n$body");
    my ( $head, $encoded ) = $got =~ m/\A(.*?)\n\n(.*)\z/s or return fail("no header and body in: $got");

    like( $head, qr/^MIME-Version:[ ]1[.]0$/m,                         'the header says that it is MIME' );
    like( $head, qr/^Content-Transfer-Encoding:[ ]quoted-printable$/m, 'and how the body is encoded' );
    like( $head, qr/^Content-Type:[ ]text\/plain;[ ]charset=utf-8$/m,  'and that it is text' );
    like( $head, qr/\A\Q$HEAD\E\n/,                                    'and keeps the header that it had' );
    is( scalar( grep { length > 998 } split( m/\n/, $encoded ) ), 0,     'no line of the body is over 998 bytes' );
    is( MIME::QuotedPrint::decode_qp($encoded),                   $body, 'and the body decodes to what was sent' );

    $got = Trog::SendmailWrapper::encoded("$HEAD\r\n\r\nfirst\r\n$LONG\r\n");
    ($encoded) = $got =~ m/\n\n(.*)\z/s;
    is( MIME::QuotedPrint::decode_qp( $encoded // q{} ), "first\n$LONG\n", 'a body with CRLF decodes to the same lines' );

    $got = Trog::SendmailWrapper::encoded("$HEAD\nContent-Type: text/plain; charset=iso-8859-1\n\n$LONG\n");
    is( scalar( () = $got =~ m/^Content-Type:/mg ), 1, 'a message that names its charset keeps it, and gets no second one' );
};

subtest 'every other message reaches postfix byte for byte' => sub {
    my $longest = 'y' x 998;
    is( Trog::SendmailWrapper::encoded("$HEAD\n\n$longest\n"), "$HEAD\n\n$longest\n", 'a line of 998 bytes is not encoded' );
    my $over = 'y' x 999;
    isnt( Trog::SendmailWrapper::encoded("$HEAD\n\n$over\n"), "$HEAD\n\n$over\n", 'and one of 999 bytes is' );

    my $mime = "$HEAD\nMIME-Version: 1.0\nContent-Type: text/plain\n\n$LONG\n";
    is( Trog::SendmailWrapper::encoded($mime), $mime, 'a MIME message is left to the program that wrote it' );
    my $cte = "$HEAD\nContent-Transfer-Encoding: 8bit\n\n$LONG\n";
    is( Trog::SendmailWrapper::encoded($cte),  $cte,  'and so is one that says how it is encoded' );
    is( Trog::SendmailWrapper::encoded($LONG), $LONG, 'and input with no header and body apart' );
};

subtest 'only a delivery reads the message' => sub {
    ok( Trog::SendmailWrapper::delivers(qw{-oi -t}),                     'sendmail -oi -t delivers' );
    ok( Trog::SendmailWrapper::delivers(qw{-bm -f cron@test.test root}), 'and so does -bm with a sender' );
    ok( Trog::SendmailWrapper::delivers(qw{-oi -- -bs}),                 'and a recipient after -- is no option' );
    foreach my $arg (qw{-bs -bi -bp -bv -q -q1h -I}) {
        ok( !Trog::SendmailWrapper::delivers($arg), "$arg does not deliver" );
    }
};

subtest 'postfix runs under the name that the wrapper was run with' => sub {
    my $wrapper = Test::MockModule->new( 'Trog::SendmailWrapper', no_auto => 1 );
    my @ran;
    $wrapper->redefine( run_real => sub { push( @ran, [ $0, @_ ] ); return 0 } );

    my $message = "$HEAD\n\n$LONG\n";
    {
        local $0 = '/usr/sbin/sendmail';
        local *STDIN;
        open( STDIN, '<', \$message ) or die "in-memory STDIN: $!";
        is( Trog::SendmailWrapper::main(qw{-oi -t}), 0, 'sendmail exits as postfix did' );
    }
    is( $ran[0][0], '/usr/sbin/sendmail', 'under its own name' );
    like( $ran[0][1], qr/^Content-Transfer-Encoding:[ ]quoted-printable$/m, 'with the message encoded' );
    is_deeply( [ @{ $ran[0] }[ 2 .. 3 ] ], [qw{-oi -t}], 'and the same arguments' );

    @ran = ();
    {
        local $0 = '/usr/bin/newaliases';
        Trog::SendmailWrapper::main();
    }
    is_deeply( $ran[0], [ '/usr/bin/newaliases', undef ], 'newaliases reaches postfix with no message, under its own name' );
};

subtest 'postfix gets the message on its standard input, and its exit status is the answer' => sub {
    local $Trog::SendmailWrapper::REAL = '/bin/cat';
    my $message = "$HEAD\n\nbody\n";
    my ( $out, undef, $rc ) = capture { Trog::SendmailWrapper::run_real($message) };
    is( $out, $message, 'the message reaches it whole' );
    is( $rc,  0,        'and its status comes back' );

    local $Trog::SendmailWrapper::REAL = '/bin/sh';
    ( undef, undef, $rc ) = capture { Trog::SendmailWrapper::run_real( "exit 75\n", '-s' ) };
    is( $rc, 75, 'also when it fails' );
};

Test::NoWarnings::had_no_warnings();

done_testing;

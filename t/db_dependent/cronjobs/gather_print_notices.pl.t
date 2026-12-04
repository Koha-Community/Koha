#!/usr/bin/perl

# This file is part of Koha.
#
# Koha is free software; you can redistribute it and/or modify it under the
# terms of the GNU General Public License as published by the Free Software
# Foundation; either version 3 of the License, or (at your option) any later
# version.
#
# Koha is distributed in the hope that it will be useful, but WITHOUT ANY
# WARRANTY; without even the implied warranty of MERCHANTABILITY or FITNESS FOR
# A PARTICULAR PURPOSE.  See the GNU General Public License for more details.
#
# You should have received a copy of the GNU General Public License along
# with Koha; if not, see <https://www.gnu.org/licenses>.

use Modern::Perl;

use FindBin    qw($Bin);
use File::Temp qw( tempdir );
use Test::More tests => 7;
use Test::NoWarnings;

use Koha::Notice::Messages;
use t::lib::TestBuilder;

# The script runs as a separate process, so it cannot see rows inside a test
# transaction. The rows are created for real, tagged with a letter code no other
# message uses, and removed again at the end.

my $script      = "$Bin/../../../misc/cronjobs/gather_print_notices.pl";
my $builder     = t::lib::TestBuilder->new;
my $letter_code = 'GPNLIBTEST';

my @libraries = map { $builder->build_object( { class => 'Koha::Libraries' } ) } 1 .. 3;
my @patrons = map { $builder->build_object( { class => 'Koha::Patrons', value => { branchcode => $_->branchcode } } ) }
    @libraries;
my @messages = map {
    my $i = $_;
    $builder->build_object(
        {
            class => 'Koha::Notice::Messages',
            value => {
                borrowernumber         => $patrons[$i]->borrowernumber,
                letter_code            => $letter_code,
                message_transport_type => 'print',
                status                 => 'pending',
                subject                => 'Test notice',
                content                => 'NOTICE-FOR-LIBRARY-' . $libraries[$i]->branchcode,
                content_type           => 'text/plain',
            }
        }
    );
} 0 .. 2;

END {
    $_->delete for grep { defined } @messages, @patrons, @libraries;
}

sub run_script {
    my (@options) = @_;

    my $dir    = tempdir( CLEANUP => 1 );
    my $output = `$^X $script $dir --letter_code $letter_code @options 2>&1`;
    my $exit   = $? >> 8;

    my ($file) = glob("$dir/*.html");
    my $html = '';
    if ($file) {
        open my $fh, '<:encoding(UTF-8)', $file or die "Cannot read $file: $!";
        local $/;
        $html = <$fh>;
    }
    return { output => $output, exit => $exit, html => $html, file => $file };
}

sub notices_in {
    my ($result) = @_;
    return [
        map  { $_->branchcode }
        grep { $result->{html} =~ /NOTICE-FOR-LIBRARY-\Q@{[ $_->branchcode ]}\E/ } @libraries
    ];
}

sub codes {
    return [ sort map { $_->branchcode } @_ ];
}

subtest 'without --library every pending notice is included' => sub {
    plan tests => 2;
    my $r = run_script('--nosend');
    is( $r->{exit}, 0, 'script succeeds' ) or diag $r->{output};
    is_deeply( [ sort @{ notices_in($r) } ], codes(@libraries), 'notices for all three libraries' );
};

subtest '--library limits the notices to that borrower home library' => sub {
    plan tests => 3;
    my $r = run_script( '--nosend', '--library', $libraries[1]->branchcode );
    is( $r->{exit}, 0, 'script succeeds' ) or diag $r->{output};
    is_deeply( notices_in($r), [ $libraries[1]->branchcode ], 'only that library\'s notice is in the output' );
    unlike( $r->{html}, qr/NOTICE-FOR-LIBRARY-\Q@{[ $libraries[0]->branchcode ]}\E/, 'the others are left out' );
};

subtest '--library can be repeated' => sub {
    plan tests => 2;
    my $r = run_script( '--nosend', '--library', $libraries[0]->branchcode, '--library', $libraries[2]->branchcode );
    is( $r->{exit}, 0, 'script succeeds' ) or diag $r->{output};
    is_deeply(
        [ sort @{ notices_in($r) } ], codes( $libraries[0], $libraries[2] ),
        'notices for both libraries, not the third'
    );
};

subtest 'an unknown library code is an error, not a silent empty run' => sub {
    plan tests => 4;
    my $r = run_script( '--nosend', '--library', 'NO_SUCH_LIBRARY' );
    isnt( $r->{exit}, 0, 'script fails' );
    like( $r->{output}, qr/NO_SUCH_LIBRARY/,     'the message names the bad code' );
    like( $r->{output}, qr/not a valid library/, 'and says why' );
    ok( !$r->{file}, 'no file is written' );
};

subtest 'a bare --library does not filter (and is not an error)' => sub {
    plan tests => 2;
    my $r = run_script( '--nosend', '--library' );
    is( $r->{exit}, 0, 'script succeeds' ) or diag $r->{output};
    is_deeply( [ sort @{ notices_in($r) } ], codes(@libraries), 'all notices are included' );
};

subtest 'only the selected library\'s notices are marked as printed' => sub {
    plan tests => 4;
    my $r = run_script( '--library', $libraries[2]->branchcode );    # no --nosend: the default marks them printed
    is( $r->{exit}, 0, 'script succeeds' ) or diag $r->{output};

    $_->discard_changes for @messages;
    is( $messages[2]->status, 'printed', 'the selected library\'s notice is marked printed' );
    is( $messages[0]->status, 'pending', 'another library\'s notice is still pending' );
    is( $messages[1]->status, 'pending', 'and so is the third' );
};

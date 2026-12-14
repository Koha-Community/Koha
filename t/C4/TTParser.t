#!/usr/bin/perl

# This file is part of Koha.
#
# Koha is free software; you can redistribute it and/or modify it
# under the terms of the GNU General Public License as published by
# the Free Software Foundation; either version 3 of the License, or
# (at your option) any later version.
#
# Koha is distributed in the hope that it will be useful, but
# WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See the
# GNU General Public License for more details.
#
# You should have received a copy of the GNU General Public License
# along with Koha; if not, see <https://www.gnu.org/licenses>.

use Modern::Perl;
use File::Temp qw(tempfile);
use Test::More tests => 2;
use Test::NoWarnings;

use C4::TTParser;

# The translator rebuilds templates from these tokens, so nothing can be lost.
# "0" is false in Perl, which makes it easy to lose.
subtest 'build_tokens() keeps a standalone zero' => sub {
    my %templates = (
        'as the content of an element'     => '<td>0</td>',
        'as the whole template'            => '0',
        'after a directive'                => '<p>[% a %]0</p>',
        'before a directive'               => '<p>0[% a %]</p>',
        'between two directives'           => '<p>[% a %]0[% b %]</p>',
        'between directives in a script'   => '<script>var a = [% IF b %]1[% ELSE %]0[% END %];</script>',
        'after a directive containing tag' => q{<p>[% a _ '<br />' %]0</p>},
    );

    plan tests => scalar keys %templates;

    for my $description ( sort keys %templates ) {
        my $template = $templates{$description};
        is( tokenized($template), $template, "Zero is kept $description" );
    }
};

sub tokenized {
    my ($template) = @_;

    my ( $fh, $filename ) = tempfile( SUFFIX => '.tt', UNLINK => 1 );
    print {$fh} $template;
    close $fh or die "Cannot close $filename: $!";

    my $parser = C4::TTParser->new;
    $parser->build_tokens($filename);

    my $output = q{};
    while ( my $token = $parser->next_token ) {
        $output .= $token->string;
    }
    return $output;
}

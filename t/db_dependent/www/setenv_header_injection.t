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

use Test::More tests => 7;
use Test::NoWarnings;
use HTTP::Tiny;

# Plack converts header names to HTTP_<UPPERCASE_WITH_UNDERSCORES>, so
# X-Koha-SetEnv can be sent in 4 different spellings. Apache must strip all
# of them from client requests, otherwise anybody can override system
# preferences (see Koha::Middleware::SetEnv).

my $opac_url = $ENV{KOHA_OPAC_URL} or die 'KOHA_OPAC_URL is not set';
my $marker   = 'SetEnvInjectionMarker';

# NOTE: HTTP::Tiny sends header names as given. LWP/HTTP::Headers (and thus
# Test::WWW::Mechanize) would rewrite "_" to "-" and hide the problem.
sub get_opac_main {
    my ($header_name) = @_;
    my $response = HTTP::Tiny->new->get(
        "$opac_url/cgi-bin/koha/opac-main.pl",
        { headers => $header_name ? { $header_name => "OVERRIDE_SYSPREF_LibraryName $marker" } : {} }
    );
    die "Request failed: $response->{status} $response->{reason}" unless $response->{success};
    return $response->{content};
}

ok( index( get_opac_main(), $marker ) == -1, 'No header, nothing injected' );

for my $header_name (qw( X-Koha-SetEnv X_Koha-SetEnv X-Koha_SetEnv X_Koha_SetEnv x_koha_setenv )) {
    ok(
        index( get_opac_main($header_name), $marker ) == -1,
        "$header_name sent by the client must not override sysprefs"
    );
}

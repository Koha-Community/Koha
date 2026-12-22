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
use Test::Exception;

use IO::Socket::INET;
use Search::Elasticsearch;
use Search::Elasticsearch::Role::Cxn;

use_ok('Koha::SearchEngine::Elasticsearch');

my $es  = Search::Elasticsearch->new( nodes => ['127.0.0.1:9'] );
my $cxn = $es->transport->cxn_pool->cxns->[0];

my $params       = { method                                => 'GET' };
my $json_headers = { 'content-type'                        => 'application/json' };
my $es_headers   = { %{$json_headers}, 'x-elastic-product' => 'Elasticsearch' };

subtest 'response with the product header' => sub {
    plan tests => 2;

    my ( $code, $body ) = $cxn->process_response( $params, 200, 'OK', '{"ok":1}', $es_headers );
    is( $code,       200, 'Response accepted' );
    is( $body->{ok}, 1,   'Body decoded' );
};

subtest 'response without the product header (OpenSearch, client side failure)' => sub {
    plan tests => 2;

    lives_ok {
        $cxn->process_response( $params, 200, 'OK', '{"ok":1}', $json_headers )
    }
    'Product check is skipped for a response without the header';

    is(
        $Search::Elasticsearch::Role::Cxn::PRODUCT_CHECK_VALUE, 'Elasticsearch',
        'The product check is not disabled for the rest of the process'
    );
};

subtest 'a healthy response after one without the product header' => sub {
    plan tests => 2;

    lives_ok {
        $cxn->process_response( $params, 200, 'OK', '{"ok":1}', $json_headers )
    }
    'Headerless response accepted';

    my ( $code, $body );
    lives_ok {
        ( $code, $body ) = $cxn->process_response( $params, 200, 'OK', '{"ok":1}', $es_headers )
    }
    'Response with the product header is still accepted afterwards';
};

subtest 'repeated headerless responses do not accumulate state' => sub {
    plan tests => 1;

    $cxn->process_response( $params, 200, 'OK', '{"ok":1}', $json_headers ) for 1 .. 3;
    my ( $code, undef ) = $cxn->process_response( $params, 200, 'OK', '{"ok":1}', $es_headers );
    is( $code, 200, 'Still accepted' );
};

subtest 'a request that really failed does not break the client for later healthy responses' => sub {
    plan tests => 3;

    # A port nothing listens on: the connection is refused. HTTP::Tiny reports that as a synthetic 599 response
    # without headers, which is what used to switch the product check off for the rest of the process.
    my $closed_port = do {
        my $listener = IO::Socket::INET->new( Listen => 1, LocalAddr => '127.0.0.1', LocalPort => 0 );
        $listener->sockport;
    };
    my $dead = Search::Elasticsearch->new( nodes => ["127.0.0.1:$closed_port"] );

    throws_ok { $dead->info } 'Search::Elasticsearch::Error::NoNodes', 'The request to the dead node fails';

    is(
        $Search::Elasticsearch::Role::Cxn::PRODUCT_CHECK_VALUE, 'Elasticsearch',
        'The failed request did not change the product check'
    );

    lives_ok {
        $cxn->process_response( $params, 200, 'OK', '{"ok":1}', $es_headers )
    }
    'A response from a healthy Elasticsearch is still accepted afterwards';
};

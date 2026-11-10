#!/usr/bin/env perl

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

# Bug 43023: one undecodable record must not abort rendering of search results.

use Modern::Perl;

use Test::MockModule;
use Test::More tests => 12;
use Test::NoWarnings;
use Test::Warn;

use C4::Context;
use C4::Search qw( new_record_from_zebra searchResults );
use Koha::SearchEngine::Elasticsearch::Search;
use MARC::Record;

# Select the search engine for the code under test without touching
# the shared preference cache used by other tests.
my $search_engine   = 'Zebra';
my $orig_preference = C4::Context->can('preference');
my $context_mock    = Test::MockModule->new('C4::Context');
$context_mock->mock(
    'preference',
    sub {
        my ( $self, $pref ) = @_;
        return $search_engine if $pref eq 'SearchEngine';
        return $self->$orig_preference($pref);
    }
);

# Records are logged through Koha::Logger, collect them here.
my @logged;
my $logger_mock = Test::MockModule->new('Koha::Logger');
$logger_mock->mock(
    'warn',
    sub {
        shift;
        push @logged, "@_";
    }
);

my $good = MARC::Record->new();
$good->add_fields(
    [ '001', '43023' ],
    [ '245', ' ', ' ', a => 'Good record for Bug 43023' ],
    [ '999', ' ', ' ', c => '43023', d => '43023' ],
);
my $good_xml    = $good->as_xml_record('UTF-8');
my $good_usmarc = $good->as_usmarc;
my $bad_xml     = '<record><leader>truncated';

# Zebra (DOM) render path: the bad record is logged and skipped, the good one still renders.
my @results;
warnings_like {
    @results = searchResults( { interface => 'intranet' }, 'test query', 2, 10, 0, 0, [ $bad_xml, $good_xml ] );
}
[qr/ERROR DECODING RECORD/], 'Zebra: undecodable record is logged';
is( scalar @results,              1, 'Zebra: only the decodable record is returned' );
is( $results[0]->{result_number}, 2, 'Zebra: good record keeps its position in the page' );

# Scan render path: a decode failure on one USMARC record must not die.
my $orig_usmarc = MARC::Record->can('new_from_usmarc');
my $marc_mock   = Test::MockModule->new('MARC::Record');
$marc_mock->mock(
    'new_from_usmarc',
    sub {
        my ( $class, $data, @rest ) = @_;
        die "Malformed USMARC\n" if $data eq 'BAD';
        return $orig_usmarc->( $class, $data, @rest );
    }
);
@results = ();
@logged  = ();
@results = searchResults( { interface => 'opac' }, 'scan', 2, 10, 0, 1, [ 'BAD', $good_usmarc ] );
ok( ( grep { /ERROR DECODING SCAN RECORD/ } @logged ), 'Scan: undecodable record is logged' );
is( scalar @results, 1, 'Scan: only the decodable record is returned' );
$marc_mock->unmock_all;

# Elasticsearch fast path in new_record_from_zebra must not die either.
$search_engine = 'Elasticsearch';
is(
    new_record_from_zebra( 'biblioserver', $bad_xml ), undef,
    'ES: new_record_from_zebra returns undef for bad MARCXML'
);
isa_ok( new_record_from_zebra( 'biblioserver', $good ), 'MARC::Record', 'ES: a MARC::Record is passed through' );

# Elasticsearch search_compat: one undecodable hit leaves a hole, the others decode.
my $es_mock = Test::MockModule->new('Koha::SearchEngine::Elasticsearch::Search');
$es_mock->mock(
    'search',
    sub {
        return {
            hits => {
                total => 2,
                hits  => [
                    { _score => 1, _source => { marc_format => 'MARCXML', marc_data => $bad_xml } },
                    { _score => 1, _source => { marc_format => 'MARCXML', marc_data => $good_xml } },
                ],
            },
        };
    }
);
my $searcher = Koha::SearchEngine::Elasticsearch::Search->new( { index => 'biblios' } );
@logged = ();
my ( undef, $es_result ) = $searcher->search_compat('test query');
ok( ( grep { /ERROR DECODING ELASTICSEARCH RECORD/ } @logged ), 'ES: undecodable hit is logged' );
ok( !defined $es_result->{biblioserver}{RECORDS}[0],            'ES: undecodable hit is left undefined' );
isa_ok( $es_result->{biblioserver}{RECORDS}[1], 'MARC::Record', 'ES: decodable hit is still returned' );

# searchResults then renders the good record and skips the hole.
@results = searchResults( { interface => 'opac' }, 'test query', 2, 10, 0, 0, $es_result->{biblioserver}{RECORDS} );
is( scalar @results, 1, 'ES: searchResults skips the undecodable hit' );
$es_mock->unmock_all;

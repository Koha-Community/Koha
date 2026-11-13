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

use Modern::Perl;
use utf8;

use Test::More tests => 3;
use Test::Mojo;
use Test::NoWarnings;

use Mojo::JSON qw( encode_json to_json );
use Mojo::Parameters;

use t::lib::TestBuilder;
use t::lib::Mocks;

use Koha::Database;
use Koha::Library::Group;

my $schema  = Koha::Database->new->schema;
my $builder = t::lib::TestBuilder->new;

t::lib::Mocks::mock_preference( 'RESTBasicAuth', 1 );

my $t = Test::Mojo->new('Koha::REST::V1');

subtest 'list() tests' => sub {
    plan tests => 39;

    $schema->storage->txn_begin;

    my $password = 'thePassword123';

    my $build_patron = sub {
        my ( $flags, $permission ) = @_;
        my $patron = $builder->build_object( { class => 'Koha::Patrons', value => { flags => $flags } } );
        $patron->set_password( { password => $password, skip_validation => 1 } );
        if ($permission) {
            $builder->build(
                {
                    source => 'UserPermission',
                    value  => {
                        borrowernumber => $patron->borrowernumber,
                        module_bit     => 3,
                        code           => $permission,
                    },
                }
            );
        }
        return $patron->userid;
    };

    my $manager_userid   = $build_patron->( 0, 'manage_record_sources' );
    my $libraries_userid = $build_patron->( 0, 'manage_libraries' );
    my $catalogue_userid = $build_patron->( 4, undef );

    # Clean slate so counts are predictable
    Koha::Library::Groups->search->delete;

    Koha::Library::Group->new(
        {
            title                    => 'Alpha consortium',
            description              => 'First',
            ft_record_source_editing => 1,
            ft_hide_patron_info      => 1,
        }
    )->store;
    Koha::Library::Group->new(
        {
            title                    => 'Beta consortium',
            description              => 'Second',
            ft_record_source_editing => 1,
            ft_hide_patron_info      => 0,
        }
    )->store;
    Koha::Library::Group->new(
        {
            title                    => 'Gamma not flagged',
            description              => 'Third',
            ft_record_source_editing => 0,
            ft_hide_patron_info      => 1,
        }
    )->store;

    my $url = sub {
        my ( $user, $query ) = @_;
        my $url = "//$user:$password\@/api/v1/record_source_editing_groups";
        $url .= '?' . Mojo::Parameters->new( %{$query} )->to_string if $query;
        return $url;
    };

    # Permissions: neither catalogue nor manage_libraries is enough
    $t->get_ok( $url->($catalogue_userid) )->status_is(403);
    $t->get_ok( $url->($libraries_userid) )->status_is(403);

    # Authorized user gets only flagged groups, with only the narrow fields
    $t->get_ok( $url->($manager_userid) )->status_is(200);
    my $groups = $t->tx->res->json;
    is( scalar @{$groups}, 2, 'Only record source editing groups are returned' );
    is_deeply(
        [ sort keys %{ $groups->[0] } ],
        [qw( description library_group_id title )],
        'Only the narrow set of fields is exposed'
    );
    is_deeply(
        [ sort map { $_->{title} } @{$groups} ],
        [ 'Alpha consortium', 'Beta consortium' ],
        'Flagged groups returned, unflagged one excluded'
    );

    # q is usable on allowed fields (select search)
    $t->get_ok( $url->( $manager_userid, { q => encode_json( { title => { -like => '%Alp%' } } ) } ) )->status_is(200);
    is( scalar @{ $t->tx->res->json }, 1, 'q on title narrows the list' );

    # Pagination works
    $t->get_ok( $url->( $manager_userid, { _per_page => 1 } ) )->status_is(200);
    is( scalar @{ $t->tx->res->json }, 1, '_per_page is honoured' );
    $t->header_is( 'x-total-count' => 2, 'Total count reflects only flagged groups' );

    # Sorting on an allowed field works
    $t->get_ok( $url->( $manager_userid, { _order_by => '-title' } ) )->status_is(200);
    is( $t->tx->res->json->[0]->{title}, 'Beta consortium', 'Sorting on title is honoured' );

    # Policy fields must not be usable to filter or sort, however they are spelled
    my @rejected_queries = (
        [ 'q on DB column name'         => { q => encode_json( { ft_hide_patron_info      => 1 } ) } ],
        [ 'q on me. prefixed DB column' => { q => encode_json( { 'me.ft_hide_patron_info' => 1 } ) } ],
        [ 'q on API attribute name'     => { q => encode_json( { hide_patron_info         => 1 } ) } ],
        [ 'q nested in -or' => { q => encode_json( { -or => [ { title => 'x' }, { hide_patron_info => 1 } ] } ) } ],
        [ 'q on relationship traversal' => { q => encode_json( { 'parent.ft_hide_patron_info' => 1 } ) } ],
        [ '_order_by on DB column name' => { _order_by           => 'ft_hide_patron_info' } ],
        [ '_order_by on API name'       => { _order_by           => 'hide_patron_info' } ],
        [ 'plain param on API name'     => { hide_patron_info    => 1 } ],
        [ 'plain param on DB column'    => { ft_hide_patron_info => 1 } ],
    );
    foreach my $case (@rejected_queries) {
        my ( $name, $query ) = @{$case};
        $t->get_ok( $url->( $manager_userid, $query ) )->status_is( 400, "Rejected: $name" );
    }

    # Same through the JSON request body
    $t->get_ok( $url->($manager_userid) => json => { hide_patron_info => 1 } )
        ->status_is( 400, 'Rejected: q in request body' );

    $schema->storage->txn_rollback;
};

subtest 'list() non-ASCII q tests' => sub {
    plan tests => 9;

    $schema->storage->txn_begin;

    my $password = 'thePassword123';
    my $patron   = $builder->build_object( { class => 'Koha::Patrons', value => { flags => 0 } } );
    $patron->set_password( { password => $password, skip_validation => 1 } );
    $builder->build(
        {
            source => 'UserPermission',
            value  => {
                borrowernumber => $patron->borrowernumber,
                module_bit     => 3,
                code           => 'manage_record_sources',
            },
        }
    );
    my $userid = $patron->userid;

    Koha::Library::Groups->search->delete;
    Koha::Library::Group->new( { title => 'Bibliothèque municipale', ft_record_source_editing => 1 } )->store;
    Koha::Library::Group->new( { title => 'Town library',            ft_record_source_editing => 1 } )->store;

    # to_json gives characters, which Mojo::Parameters encodes as UTF-8 on the wire
    my $url = sub {
        my ($query) = @_;
        return "//$userid:$password\@/api/v1/record_source_editing_groups?"
            . Mojo::Parameters->new( q => to_json($query) )->to_string;
    };

    $t->get_ok( $url->( { title => { -like => '%Bibliothèque%' } } ) )
        ->status_is( 200, 'A non-ASCII search is accepted' );
    is( scalar @{ $t->tx->res->json },   1,                         '... and narrows the list' );
    is( $t->tx->res->json->[0]->{title}, 'Bibliothèque municipale', '... to the matching group' );

    $t->get_ok( $url->( { title => 'Bibliothèque municipale' } ) )->status_is(200);
    is( scalar @{ $t->tx->res->json }, 1, 'An exact non-ASCII match works too' );

    # A non-ASCII field name is still rejected as not allowed, not as invalid JSON
    $t->get_ok( $url->( { 'tïtle' => 'x' } ) )->status_is(400);

    $schema->storage->txn_rollback;
};

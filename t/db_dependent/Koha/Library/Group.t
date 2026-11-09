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

use Test::NoWarnings;
use Test::More tests => 2;

use t::lib::TestBuilder;

use Koha::Database;
use Koha::Library::Group;
use Koha::Library::Groups;

my $schema  = Koha::Database->new->schema;
my $builder = t::lib::TestBuilder->new;

subtest 'is_accessible() and to_api() tests' => sub {
    plan tests => 11;

    $schema->storage->txn_begin;

    my $group = Koha::Library::Group->new(
        {
            title               => 'Consortium',
            description         => 'All the libraries',
            ft_hide_patron_info => 1,
            ft_reports          => 1,
        }
    )->store;
    $group = Koha::Library::Groups->find( $group->id );

    my $with_permission = sub {
        my ($code) = @_;
        my $patron = $builder->build_object( { class => 'Koha::Patrons', value => { flags => 0 } } );
        $builder->build(
            {
                source => 'UserPermission',
                value  => { borrowernumber => $patron->borrowernumber, module_bit => 3, code => $code },
            }
        );
        return $patron;
    };
    my $manager       = $with_permission->('manage_libraries');
    my $record_source = $with_permission->('manage_record_sources');
    my $superlibrar   = $builder->build_object( { class => 'Koha::Patrons', value => { flags => 1 } } );

    # Without a user, as when the object is rendered by the code and not by a request
    my $json = $group->to_api;
    ok( $group->is_accessible, 'Accessible when there is no user' );
    is( $json->{hide_patron_info}, 1, 'The settings are returned when there is no user' );

    # Users allowed to manage libraries see the library group settings
    ok( $group->is_accessible( { user => $manager } ), 'Accessible to a user with manage_libraries' );
    is(
        $group->to_api( { user => $manager } )->{hide_patron_info},
        1, 'The settings are returned to a user with manage_libraries'
    );

    ok( $group->is_accessible( { user => $superlibrar } ), 'Accessible to a superlibrarian' );
    is(
        $group->to_api( { user => $superlibrar } )->{limit_report_access},
        1, 'The settings are returned to a superlibrarian'
    );

    # Anybody else only gets the minimal representation: the settings are not returned,
    # not even as null, which could be read as false
    ok( !$group->is_accessible( { user => $record_source } ), 'Not accessible without manage_libraries' );

    is_deeply(
        $group->to_api( { user => $record_source } ),
        {
            library_group_id => $group->id,
            title            => 'Consortium',
            description      => 'All the libraries',
        },
        'Only the identifier, the title and the description are returned'
    );

    # The same goes for a set of library groups
    is_deeply(
        [
            sort keys
                %{ Koha::Library::Groups->search( { id => $group->id } )->to_api( { user => $record_source } )->[0] }
        ],
        [qw( description library_group_id title )],
        'Same through Koha::Library::Groups->to_api'
    );

    my $embedded =
        Koha::Library::Groups->search( { id => $group->id } )->to_api( { user => $manager } )->[0];
    ok( exists $embedded->{is_local_hold_group}, 'The full representation includes every setting' );
    is(
        scalar( grep { !defined $embedded->{$_} } qw( hide_patron_info limit_report_access ) ),
        0, 'The settings that are set have a value'
    );

    $schema->storage->txn_rollback;
};

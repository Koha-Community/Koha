#!/usr/bin/env perl

# Copyright 2023 Theke Solutions
#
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
use Test::More tests => 8;
use Test::Mojo;

use t::lib::TestBuilder;
use t::lib::Mocks;

use Koha::RecordSources;
use Koha::Database;

my $schema  = Koha::Database->new->schema;
my $builder = t::lib::TestBuilder->new;

t::lib::Mocks::mock_preference( 'RESTBasicAuth', 1 );

my $t = Test::Mojo->new('Koha::REST::V1');

subtest 'list() tests' => sub {

    plan tests => 12;

    $schema->storage->txn_begin;

    # set is_system = 0 so delete does not throw an error
    my $source = $builder->build_object( { class => 'Koha::RecordSources', value => { is_system => 0 } } );
    my $patron = $builder->build_object(
        {
            class => 'Koha::Patrons',
            value => { flags => 3 }
        }
    );

    for ( 1 .. 10 ) {
        $builder->build_object( { class => 'Koha::RecordSources' } );
    }

    my $nonprivilegedpatron = $builder->build_object(
        {
            class => 'Koha::Patrons',
            value => { flags => 0 }
        }
    );

    my $password = 'thePassword123';

    $nonprivilegedpatron->set_password( { password => $password, skip_validation => 1 } );
    my $userid = $nonprivilegedpatron->userid;

    $t->get_ok("//$userid:$password@/api/v1/record_sources")
        ->status_is(403)
        ->json_is( '/error' => 'Authorization failure. Missing required permission(s).' );

    $patron->set_password( { password => $password, skip_validation => 1 } );
    $userid = $patron->userid;

    $t->get_ok("//$userid:$password@/api/v1/record_sources?_per_page=10")->status_is( 200, 'REST3.2.2' );

    my $response_count = scalar @{ $t->tx->res->json };

    is( $response_count, 10, 'The API returns 10 sources' );

    my $id = $source->record_source_id;
    $t->get_ok("//$userid:$password@/api/v1/record_sources?q={\"record_source_id\": $id}")
        ->status_is(200)
        ->json_is( '' => [ $source->to_api ], 'REST3.3.2' );

    $source->delete;

    $t->get_ok("//$userid:$password@/api/v1/record_sources?q={\"record_source_id\": $id}")
        ->status_is(200)
        ->json_is( '' => [] );

    $schema->storage->txn_rollback;
};

subtest 'get() tests' => sub {

    plan tests => 9;

    $schema->storage->txn_begin;

    my $source = $builder->build_object( { class => 'Koha::RecordSources', value => { is_system => 0 } } );
    my $patron = $builder->build_object(
        {
            class => 'Koha::Patrons',
            value => { flags => 3 }
        }
    );

    my $nonprivilegedpatron = $builder->build_object(
        {
            class => 'Koha::Patrons',
            value => { flags => 0 }
        }
    );

    my $password = 'thePassword123';

    $nonprivilegedpatron->set_password( { password => $password, skip_validation => 1 } );
    my $userid = $nonprivilegedpatron->userid;

    my $id = $source->record_source_id;

    $t->get_ok("//$userid:$password@/api/v1/record_sources/$id")
        ->status_is(403)
        ->json_is( '/error' => 'Authorization failure. Missing required permission(s).' );

    $patron->set_password( { password => $password, skip_validation => 1 } );
    $userid = $patron->userid;

    $t->get_ok("//$userid:$password@/api/v1/record_sources/$id")
        ->status_is( 200, 'REST3.2.2' )
        ->json_is( '' => $source->to_api, 'REST3.3.2' );

    $source->delete;

    $t->get_ok("//$userid:$password@/api/v1/record_sources/$id")
        ->status_is(404)
        ->json_is( '/error' => 'Record source not found' );

    $schema->storage->txn_rollback;
};

subtest 'delete() tests' => sub {

    plan tests => 15;

    $schema->storage->txn_begin;

    my $source = $builder->build_object( { class => 'Koha::RecordSources', value => { is_system => 0 } } );
    my $patron = $builder->build_object(
        {
            class => 'Koha::Patrons',
            value => { flags => 3 }
        }
    );

    my $nonprivilegedpatron = $builder->build_object(
        {
            class => 'Koha::Patrons',
            value => { flags => 0 }
        }
    );

    my $password = 'thePassword123';

    $nonprivilegedpatron->set_password( { password => $password, skip_validation => 1 } );
    my $userid = $nonprivilegedpatron->userid;

    my $id = $source->record_source_id;

    $t->delete_ok("//$userid:$password@/api/v1/record_sources/$id")
        ->status_is(403)
        ->json_is( '/error' => 'Authorization failure. Missing required permission(s).' );

    $patron->set_password( { password => $password, skip_validation => 1 } );
    $userid = $patron->userid;

    $source->delete();
    $t->delete_ok("//$userid:$password@/api/v1/record_sources/$id")
        ->status_is( 404, 'REST4.3' )
        ->json_is( { error => q{Record source not found}, error_code => q{not_found} } );

    $source = $builder->build_object( { class => 'Koha::RecordSources', value => { is_system => 0 } } );
    $id     = $source->id;

    my $biblio   = $builder->build_sample_biblio();
    my $metadata = $biblio->metadata;
    $metadata->record_source_id( $source->id )->store();

    $t->delete_ok("//$userid:$password@/api/v1/record_sources/$id")->status_is( 409, 'REST3.2.4.1' );

    $biblio->delete();

    $t->delete_ok("//$userid:$password@/api/v1/record_sources/$id")
        ->status_is( 204, 'REST3.2.4' )
        ->content_is( q{}, 'REST3.3.4' );

    my $deleted_source = Koha::RecordSources->search( { record_source_id => $id } );

    is( $deleted_source->count, 0, 'No record source found' );

    $source = $builder->build_object( { class => 'Koha::RecordSources', value => { is_system => 1 } } );
    $id     = $source->id;
    $t->delete_ok("//$userid:$password@/api/v1/record_sources/$id")
        ->status_is( 409, 'REST3.2.4' )
        ->json_is( '/error_code' => 'cannot_delete_is_system', 'REST3.3.4' );

    $schema->storage->txn_rollback;
};

subtest 'add() tests' => sub {

    plan tests => 8;

    $schema->storage->txn_begin;

    my $patron = $builder->build_object(
        {
            class => 'Koha::Patrons',
            value => { flags => 3 }
        }
    );

    my $nonprivilegedpatron = $builder->build_object(
        {
            class => 'Koha::Patrons',
            value => { flags => 0 }
        }
    );

    my $password = 'thePassword123';

    $nonprivilegedpatron->set_password( { password => $password, skip_validation => 1 } );
    my $userid    = $nonprivilegedpatron->userid;
    my $patron_id = $nonprivilegedpatron->borrowernumber;

    $t->post_ok( "//$userid:$password@/api/v1/record_sources" => json => { name => 'test1' } )
        ->status_is(403)
        ->json_is( '/error' => 'Authorization failure. Missing required permission(s).' );

    $patron->set_password( { password => $password, skip_validation => 1 } );
    $userid = $patron->userid;

    my $source_id =
        $t->post_ok( "//$userid:$password@/api/v1/record_sources" => json => { name => 'test1' } )
        ->status_is( 201, 'REST3.2.2' )
        ->json_is( '/name',          'test1' )
        ->json_is( '/can_be_edited', 0 )
        ->tx->res->json->{record_source_id};

    my $created_source = Koha::RecordSources->find($source_id);

    is( $created_source->name, 'test1', 'Record source found' );

    $schema->storage->txn_rollback;
};

subtest 'update() tests' => sub {

    plan tests => 15;

    $schema->storage->txn_begin;

    my $librarian = $builder->build_object(
        {
            class => 'Koha::Patrons',
            value => { flags => 2**3 }    # parameters flag = 2
        }
    );
    my $password = 'thePassword123';
    $librarian->set_password( { password => $password, skip_validation => 1 } );
    my $userid = $librarian->userid;

    my $patron = $builder->build_object(
        {
            class => 'Koha::Patrons',
            value => { flags => 0 }
        }
    );

    $patron->set_password( { password => $password, skip_validation => 1 } );
    my $unauth_userid = $patron->userid;

    my $source    = Koha::RecordSource->new( { name => 'old_name' } )->store;
    my $source_id = $source->id;

    # Unauthorized attempt to update
    $t->put_ok( "//$unauth_userid:$password@/api/v1/record_sources/$source_id" => json =>
            { name => 'New unauthorized name change' } )->status_is(403);

    # Attempt partial update on a PUT
    my $source_with_missing_field = {};

    $t->put_ok( "//$userid:$password@/api/v1/record_sources/$source_id" => json => $source_with_missing_field )
        ->status_is(400)
        ->json_is( "/errors" => [ { message => "Missing property.", path => "/body/name" } ] );

    # Full object update on PUT
    my $source_with_updated_field = {
        name => "new_name",
    };

    $t->put_ok( "//$userid:$password@/api/v1/record_sources/$source_id" => json => $source_with_updated_field )
        ->status_is(200)
        ->json_is( '/name' => $source_with_updated_field->{name} );

    # Authorized attempt to write invalid data
    my $source_with_invalid_field = {
        name   => "blah",
        potato => "yeah",
    };

    $t->put_ok( "//$userid:$password@/api/v1/record_sources/$source_id" => json => $source_with_invalid_field )
        ->status_is(400)
        ->json_is(
        "/errors" => [
            {
                message => "Properties not allowed: potato.",
                path    => "/body"
            }
        ]
        );

    my $source_to_delete = $builder->build_object( { class => 'Koha::RecordSources', value => { is_system => 0 } } );
    my $non_existent_id  = $source_to_delete->id;
    $source_to_delete->delete;

    $t->put_ok( "//$userid:$password@/api/v1/record_sources/$non_existent_id" => json => $source_with_updated_field )
        ->status_is(404);

    # Wrong method (POST)
    $source_with_updated_field->{record_source_id} = 2;

    $t->post_ok( "//$userid:$password@/api/v1/record_sources/$source_id" => json => $source_with_updated_field )
        ->status_is(404);

    $schema->storage->txn_rollback;
};

subtest 'library_groups handling tests' => sub {

    plan tests => 20;

    $schema->storage->txn_begin;

    my $librarian = $builder->build_object(
        {
            class => 'Koha::Patrons',
            value => { flags => 2**3 }
        }
    );
    my $password = 'thePassword123';
    $librarian->set_password( { password => $password, skip_validation => 1 } );
    my $userid = $librarian->userid;

    my $group = $builder->build_object(
        {
            class => 'Koha::Library::Groups',
            value => { parent_id => undef, branchcode => undef, ft_record_source_editing => 1 }
        }
    );
    my $unflagged_group = $builder->build_object(
        {
            class => 'Koha::Library::Groups',
            value => { parent_id => undef, branchcode => undef, ft_record_source_editing => 0 }
        }
    );

    my $source_id = $t->post_ok(
        "//$userid:$password@/api/v1/record_sources" => json => {
            name           => 'linked',
            library_groups => [ { library_group_id => $group->id } ]
        }
    )->status_is(201)->tx->res->json->{record_source_id};

    is(
        Koha::RecordSources->find($source_id)->library_groups->next->id,
        $group->id, 'POST links the given library groups'
    );

    $t->get_ok( "//$userid:$password@/api/v1/record_sources/$source_id" => { 'x-koha-embed' => 'library_groups' } )
        ->status_is(200)
        ->json_is( '/library_groups/0/library_group_id' => $group->id )
        ->json_is( '/library_groups/0/title'            => $group->title );

    $t->post_ok(
        "//$userid:$password@/api/v1/record_sources" => json => {
            name           => 'bad link',
            library_groups => [ { library_group_id => $unflagged_group->id } ]
        }
    )->status_is(400)->json_is( '/error_code' => 'invalid_parameter_value' );

    $t->put_ok(
        "//$userid:$password@/api/v1/record_sources/$source_id" => json => {
            name           => 'linked',
            library_groups => [ { library_group_id => $unflagged_group->id } ]
        }
    )->status_is(400)->json_is( '/error_code' => 'invalid_parameter_value' );

    is(
        Koha::RecordSources->find($source_id)->library_groups->count,
        1, 'Failed update leaves the links untouched'
    );

    $t->put_ok( "//$userid:$password@/api/v1/record_sources/$source_id" => json => { name => 'linked' } )
        ->status_is(200);

    is(
        Koha::RecordSources->find($source_id)->library_groups->count,
        1, 'PUT without library_groups keeps the links'
    );

    $t->put_ok(
        "//$userid:$password@/api/v1/record_sources/$source_id" => json => { name => 'linked', library_groups => [] } )
        ->status_is(200);

    is(
        Koha::RecordSources->find($source_id)->library_groups->count,
        0, 'PUT with an empty library_groups clears the links'
    );

    $schema->storage->txn_rollback;
};

subtest 'library_groups embed permission tests' => sub {

    plan tests => 9;

    $schema->storage->txn_begin;

    my $password = 'thePassword123';

    my $with_permissions = sub {
        my @codes  = @_;
        my $patron = $builder->build_object( { class => 'Koha::Patrons', value => { flags => 0 } } );
        $patron->set_password( { password => $password, skip_validation => 1 } );
        foreach my $code (@codes) {
            $builder->build(
                {
                    source => 'UserPermission',
                    value  => { borrowernumber => $patron->borrowernumber, module_bit => 3, code => $code },
                }
            );
        }
        return $patron->userid;
    };

    # Can manage record sources, but not libraries
    my $restricted_userid = $with_permissions->('manage_record_sources');
    my $manager_userid    = $with_permissions->( 'manage_record_sources', 'manage_libraries' );

    my $group = $builder->build_object(
        {
            class => 'Koha::Library::Groups',
            value => {
                parent_id                => undef,
                branchcode               => undef,
                title                    => 'Editors',
                description              => 'Who can edit',
                ft_record_source_editing => 1,
                ft_hide_patron_info      => 1,
            }
        }
    );
    my $source = $builder->build_object( { class => 'Koha::RecordSources', value => { is_system => 0 } } );
    $source->library_groups( [ { library_group_id => $group->id } ] );
    my $source_id = $source->id;

    my $minimal = {
        library_group_id => $group->id,
        title            => 'Editors',
        description      => 'Who can edit',
    };

    # Users that cannot manage libraries only get the minimal library group
    $t->get_ok(
        "//$restricted_userid:$password@/api/v1/record_sources/$source_id" => { 'x-koha-embed' => 'library_groups' } )
        ->status_is(200)
        ->json_is( '/library_groups/0' => $minimal, 'The settings of the library group are not exposed' );

    $t->get_ok(
        "//$restricted_userid:$password@/api/v1/record_sources?_per_page=-1" => { 'x-koha-embed' => 'library_groups' } )
        ->status_is(200);
    my ($listed) = grep { $_->{record_source_id} == $source_id } @{ $t->tx->res->json };
    is_deeply( $listed->{library_groups}, [$minimal], 'Same when listing the record sources' );

    # Users that can manage libraries get all of it
    $t->get_ok(
        "//$manager_userid:$password@/api/v1/record_sources/$source_id" => { 'x-koha-embed' => 'library_groups' } )
        ->status_is(200)
        ->json_is(
        '/library_groups/0/hide_patron_info' => Mojo::JSON::true,
        'Users who can manage libraries get the settings'
        );

    $schema->storage->txn_rollback;
};

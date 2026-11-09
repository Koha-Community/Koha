package Koha::Library::Group;

# Copyright ByWater Solutions 2016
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

use Koha::Database;
use Koha::DateUtils qw( dt_from_string );
use Koha::Libraries;

use base qw(Koha::Object);

=head1 NAME

Koha::Library::Group - Koha Library::Group object class

=head1 API

=head2 Class methods

=cut

=head3 my @parent = $self->parent()

=cut

sub parent {
    my ($self) = @_;
    my $rs = $self->_result->parent;
    return unless $rs;
    return Koha::Library::Group->_new_from_dbic($rs);
}

=head3 my @children = $self->children()

=cut

sub children {
    my ($self) = @_;

    my $children =
        Koha::Library::Groups->search( { parent_id => $self->id }, { order_by => [ 'title', 'branchcode' ] } );

    return wantarray ? $children->as_list : $children;
}

=head3 has_child

my $has_child = $group->has_child( $branchcode );

Return true if the given branchcode library is a child of this group.

=cut

sub has_child {
    my ( $self, $branchcode ) = @_;
    return unless $branchcode;    # Does not support group of libraries.
    return ( grep { $_ and $_ eq $branchcode } $self->children->get_column('branchcode') ) ? 1 : 0;
}

=head3 library

my $library = $group->library();

Returns the library for this group if one exists

=cut

sub library {
    my ($self) = @_;
    my $rs = $self->_result->branchcode;
    return unless $rs;
    return Koha::Library->_new_from_dbic($rs);
}

=head3 libraries

my $libraries = $group->libraries( { [invert => 1] } );

Returns the libraries set as direct children of this group.

If invert param is true, the returned list will be libraries
that are *not* direct children of this group.

=cut

sub libraries {
    my ( $self, $params ) = @_;
    my $invert = $params->{invert};

    my $in_or_not = $invert ? '-not_in' : '-in';

    my @branchcodes = Koha::Library::Groups->search(
        {
            parent_id  => $self->id,
            branchcode => { '!=' => undef },
        },
        { order_by => 'branchcode' }
    )->get_column('branchcode');

    return Koha::Libraries->search(
        { branchcode => { $in_or_not => \@branchcodes } },
        { order_by   => 'branchname' }
    );
}

=head3 all_libraries

my @libraries = $group->all_libraries( { [invert => 1] } );

Returns the libraries set as children of this group or any subgroup.

=cut

sub all_libraries {
    my ( $self, $params ) = @_;

    my @libraries;

    push( @libraries, $self->libraries->as_list );
    my @children = $self->children->search( { branchcode => undef } )->as_list;
    foreach my $c (@children) {
        push( @libraries, $c->all_libraries );
    }

    my %seen;
    @libraries =
        grep { !$seen{ $_->id }++ } @libraries;

    return @libraries;
}

=head3 libraries_not_direct_children

my $libraries = $group->libraries_not_direct_children();

Returns the libraries *not* set as direct children of this group

=cut

sub libraries_not_direct_children {
    my ($self) = @_;

    return $self->libraries( { invert => 1 } );
}

=head3 store

Overloaded store method. Removes any record source links when the group
is stored without the C<ft_record_source_editing> flag.

=cut

sub store {
    my ( $self, @args ) = @_;

    $self->created_on( dt_from_string() ) unless $self->in_storage();

    my $schema = $self->_result->result_source->schema;

    return $schema->txn_do(
        sub {
            my $result = $self->SUPER::store(@args);

            $self->_result->record_sources_library_groups->delete
                unless $self->ft_record_source_editing;

            return $result;
        }
    );
}

=head3 to_api_mapping

This method returns the mapping for representing a Koha::Library::Group object
on the API.

=cut

sub to_api_mapping {
    return {
        id                       => 'library_group_id',
        branchcode               => 'library_id',
        ft_hide_patron_info      => 'hide_patron_info',
        ft_limit_item_editing    => 'limit_item_editing',
        ft_reports               => 'limit_report_access',
        ft_search_groups_opac    => 'is_opac_search_group',
        ft_search_groups_staff   => 'is_staff_search_group',
        ft_local_hold_group      => 'is_local_hold_group',
        ft_local_float_group     => 'is_local_float_group',
        ft_record_source_editing => 'is_record_source_editing_group',
    };
}

=head3 is_accessible

    if ( $group->is_accessible( { user => $logged_in_user } ) ) { ... }

Whether the settings of the library group can be shown to I<user>: the attributes
that govern other features (hiding patron information, limiting item editing...)
are only for those allowed to manage libraries, as in the library groups
administration page.

Without a I<user>, for the code that renders the object by itself and not for a
request, it is accessible.

=cut

sub is_accessible {
    my ( $self, $params ) = @_;

    my $user = $params ? $params->{user} : undef;
    return 1 unless defined $user;

    return $user->has_permission( { parameters => 'manage_libraries' } ) ? 1 : 0;
}

=head3 unredact_list

Returns the database columns that are shown to those who cannot see the settings
of the library group, see I<is_accessible>.

=cut

sub unredact_list {
    return [ 'id', 'title', 'description' ];
}

=head3 to_api

    my $json = $group->to_api( { user => $logged_in_user } );

Overloaded method. When the library group is not accessible to the user, only the
attributes in I<unredact_list> are returned. The others are left out, and not
returned as null, as null could be read as false.

=cut

sub to_api {
    my ( $self, $params ) = @_;

    my $json = $self->SUPER::to_api($params);

    return $json if $self->is_accessible($params);

    my $mapping = $self->to_api_mapping;
    my %visible = map { ( $mapping->{$_} // $_ ) => 1 } @{ $self->unredact_list };

    return { map { $_ => $json->{$_} } grep { $visible{$_} } keys %{$json} };
}

=head2 Internal methods

=head3 _type

=cut

sub _type {
    return 'LibraryGroup';
}

=head1 AUTHOR

Kyle M Hall <kyle@bywatersolutions.com>

=cut

1;

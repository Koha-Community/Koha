package Koha::REST::V1::LibraryGroupFeatures;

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

use Mojo::Base 'Mojolicious::Controller';
use Mojo::JSON qw( from_json );

use Scalar::Util qw( blessed );
use Try::Tiny    qw( catch try );

use Koha::Library::Groups;

=head1 NAME

Koha::REST::V1::LibraryGroupFeatures - Koha REST API for the library groups used by a given feature (V1)

=head1 DESCRIPTION

Koha::REST::V1::LibraryGroups exposes the full library group configuration to
those allowed to manage libraries. The routes in this controller are the
I<consuming> side: each one lists only the groups flagged for a given feature,
exposes only the fields that feature needs, and refuses to filter or sort on
anything else, so the group policy settings (hide patron info, limit item
editing...) cannot be read or probed by users who only need to pick a group.

To add a feature, add an entry to C<%FEATURES>, a thin action calling
C<_list_feature>, and a path in C<api/v1/swagger/paths/>. Each path carries its
own C<x-koha-authorization>, as the permission differs per feature.

=head1 API

=head2 Methods

=cut

# column: flag selecting the groups that belong to the feature
# fields: API attributes that may be returned, filtered on, and sorted on
my %FEATURES = (
    record_source_editing => {
        column => 'ft_record_source_editing',
        fields => [qw( library_group_id title description )],
    },
);

# Structural operators of a q query. Anything else at field position is a field name
my %LOGICAL_OPERATORS = map { $_ => 1 } qw( -and -or -not );

# Operators accepted on an allowed field
my %COMPARISON_OPERATORS = map { $_ => 1 } (
    '=',       '!=',          '<>',          '<',        '>', '<=', '>=',
    'like',    'not like',    'not_like',    '-like',    '-not_like',
    'in',      'not in',      'not_in',      '-in',      '-not_in',
    'between', 'not between', 'not_between', '-between', '-not_between',
);

=head3 list_record_source_editing

Controller function that lists the library groups that can be used for record
source editing

=cut

sub list_record_source_editing {
    my $c = shift->openapi->valid_input or return;

    return _list_feature( $c, 'record_source_editing' );
}

=head3 _list_feature

    return _list_feature( $c, $feature );

Lists the groups flagged for I<$feature>. Searching, sorting and paging work as
in any other list route, but restricted to the fields the feature allows.

=cut

sub _list_feature {
    my ( $c, $feature ) = @_;

    my $config = $FEATURES{$feature};

    return try {
        my $violation = _query_violation( $c, $config->{fields} );
        return $c->render(
            status  => 400,
            openapi => { error => $violation, error_code => 'invalid_query' }
        ) if $violation;

        # Chained searches are ANDed: whatever the caller asks for, the
        # results stay within the groups flagged for the feature
        my $groups = Koha::Library::Groups->new->search( { $config->{column} => 1 } );
        my $rs     = $c->objects->search_rs($groups);
        $c->add_pagination_headers();

        return $c->render(
            status  => 200,
            openapi => [ map { _narrow( $_->to_api, $config->{fields} ) } $rs->as_list ]
        );
    } catch {
        $c->unhandled_exception($_);
    };
}

=head3 _narrow

Returns a hashref with only the allowed fields of the API representation

=cut

sub _narrow {
    my ( $api, $fields ) = @_;
    return { map { $_ => $api->{$_} } @{$fields} };
}

=head3 _query_violation

    my $message = _query_violation( $c, $fields );

Returns a message describing the first part of the request that refers to
something other than I<$fields>, or undef if the request is acceptable.

Checks every way of filtering or sorting: plain query parameters, C<_order_by>,
C<q> (as a query parameter or in the request body). Deny by default: a field
name has to match the allowlist, whichever way it is spelled, and q structures
we do not understand are rejected rather than ignored.

=cut

sub _query_violation {
    my ( $c, $fields ) = @_;

    my %allowed = map { $_ => 1 } @{$fields};

    my ( $filtered, $reserved ) = $c->extract_reserved_params( $c->req->params->to_hash );
    $filtered //= {};
    $reserved //= {};

    foreach my $name ( sort keys %{$filtered} ) {
        return "Filtering on '$name' is not allowed" unless _field_allowed( $name, \%allowed );
    }

    foreach my $style (qw( _order_by _order_by[] )) {
        my $value = $reserved->{$style};
        next unless defined $value;

        foreach my $param ( ref $value eq 'ARRAY' ? @{$value} : ($value) ) {
            foreach my $atom ( split /,/, $param ) {
                $atom =~ s/^[\s+-]+//;
                return "Sorting on '$atom' is not allowed" unless _field_allowed( $atom, \%allowed );
            }
        }
    }

    my @queries;
    if ( defined $reserved->{q} ) {
        foreach my $raw ( ref $reserved->{q} eq 'ARRAY' ? @{ $reserved->{q} } : ( $reserved->{q} ) ) {
            next unless length $raw;
            my $decoded = eval { from_json($raw) };    # $raw is already decoded characters, not bytes
            return 'The q parameter is not valid JSON' if $@;
            push @queries, $decoded;
        }
    }
    push @queries, $c->req->json if defined $c->req->json;

    foreach my $query (@queries) {
        my $violation = _logical_violation( $query, \%allowed );
        return $violation if $violation;
    }

    return;
}

=head3 _logical_violation

Checks a q node where field names (and -and/-or/-not) are expected

=cut

sub _logical_violation {
    my ( $node, $allowed ) = @_;

    if ( ref $node eq 'ARRAY' ) {
        foreach my $item ( @{$node} ) {
            my $violation = _logical_violation( $item, $allowed );
            return $violation if $violation;
        }
        return;
    }

    return 'Unsupported query structure' unless ref $node eq 'HASH';

    foreach my $key ( sort keys %{$node} ) {
        my $violation;
        if ( $LOGICAL_OPERATORS{ lc $key } ) {
            $violation = _logical_violation( $node->{$key}, $allowed );
        } elsif ( !_field_allowed( $key, $allowed ) ) {
            $violation = "Filtering on '$key' is not allowed";
        } else {
            $violation = _condition_violation( $node->{$key} );
        }
        return $violation if $violation;
    }

    return;
}

=head3 _condition_violation

Checks what is compared against an allowed field: plain values, lists of them,
or comparison operators applied to plain values. No nested expressions, so a
condition cannot smuggle in a reference to another column.

=cut

sub _condition_violation {
    my ($condition) = @_;

    return if !ref $condition || blessed $condition;    # plain value, or a JSON boolean

    if ( ref $condition eq 'ARRAY' ) {
        foreach my $item ( @{$condition} ) {
            my $violation = _condition_violation($item);
            return $violation if $violation;
        }
        return;
    }

    return 'Unsupported query structure' unless ref $condition eq 'HASH';

    foreach my $operator ( sort keys %{$condition} ) {
        return "Operator '$operator' is not allowed" unless $COMPARISON_OPERATORS{ lc $operator };

        my $operand = $condition->{$operator};
        foreach my $value ( ref $operand eq 'ARRAY' ? @{$operand} : ($operand) ) {
            return "Unsupported operand for '$operator'" if ref $value && !blessed $value;
        }
    }

    return;
}

=head3 _field_allowed

Whether I<$name>, optionally prefixed with C<me.>, is in the I<$allowed> set

=cut

sub _field_allowed {
    my ( $name, $allowed ) = @_;

    $name =~ s/^me\.//;

    return $allowed->{$name};
}

1;

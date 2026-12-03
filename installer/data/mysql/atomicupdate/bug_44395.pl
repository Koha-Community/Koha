use Modern::Perl;

return {
    bug_number  => "44395",
    description => "Correct misleading Checked out label for items.onloan",
    up          => sub {
        my ($args) = @_;
        my ( $dbh, $out ) = @$args{qw(dbh out)};

        $dbh->do(
            q{
                UPDATE marc_subfield_structure
                SET liblibrarian = 'Date due'
                WHERE kohafield = 'items.onloan'
                AND BINARY liblibrarian = 'Checked out'
            }
        );

        $dbh->do(
            q{
                UPDATE marc_subfield_structure
                SET libopac = 'Date due'
                WHERE kohafield = 'items.onloan'
                AND BINARY libopac = 'Checked out'
            }
        );

        say $out "Updated misleading Checked out labels for items.onloan";
    },
};

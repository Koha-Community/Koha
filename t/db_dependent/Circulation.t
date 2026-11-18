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
use utf8;

use Test::NoWarnings;
use Test::More tests => 86;
use Test::Exception;
use Test::MockModule;
use Test::MockObject;
use Test::Deep qw( cmp_deeply );
use Test::Warn;

use Data::Dumper;
use DateTime;
use Time::Fake;
use JSON  qw( from_json );
use POSIX qw( floor );
use t::lib::Mocks;
use t::lib::TestBuilder;

use C4::Accounts;
use C4::Calendar;
use C4::Circulation
    qw( AddIssue AddReturn CanBookBeRenewed GetIssuingCharges AddRenewal GetSoonestRenewDate GetLatestAutoRenewDate LostItem GetUpcomingDueIssues CanBookBeIssued AddIssuingCharge MarkIssueReturned ProcessOfflinePayment transferbook );
use C4::Biblio;
use C4::Items qw( ModItemTransfer );
use C4::Log;
use C4::Reserves           qw( AddReserve ModReserve ModReserveCancelAll ModReserveAffect CheckReserves );
use C4::Overdues           qw( CalcFine UpdateFine get_chargeable_units );
use C4::Members::Messaging qw( SetMessagingPreference );
use Koha::DateUtils        qw( dt_from_string output_pref );
use Koha::Database;
use Koha::Bookings;
use Koha::Checkins;
use Koha::Items;
use Koha::Item::Transfers;
use Koha::Checkouts;
use Koha::Patrons;
use Koha::Patron::Debarments qw( AddDebarment DelUniqueDebarment );
use Koha::Holds;
use Koha::CirculationRules;
use Koha::Subscriptions;
use Koha::Account::Lines;
use Koha::Account::Offsets;
use Koha::ActionLogs;
use Koha::Notice::Messages;
use Koha::Cache::Memory::Lite;
use Koha::Statistics;

my $builder = t::lib::TestBuilder->new;

sub set_userenv {
    my ($library) = @_;
    my $staff = $builder->build_object( { class => "Koha::Patrons" } );
    t::lib::Mocks::mock_userenv( { patron => $staff, branchcode => $library->{branchcode} } );
}

sub str {
    my ( $error, $question, $alert ) = @_;
    my $s;
    $s = %$error ? ' (error: ' . join( ' ', keys %$error ) . ')' : '';
    $s .= %$question ? ' (question: ' . join( ' ', keys %$question ) . ')' : '';
    $s .= %$alert ? ' (alert: ' . join( ' ', keys %$alert ) . ')' : '';
    return $s;
}

sub test_debarment_on_checkout {
    my ($params)                 = @_;
    my $item                     = $params->{item};
    my $library                  = $params->{library};
    my $patron                   = $params->{patron};
    my $due_date                 = $params->{due_date}    || dt_from_string;
    my $return_date              = $params->{return_date} || dt_from_string;
    my $expected_expiration_date = $params->{expiration_date};

    $expected_expiration_date = output_pref(
        {
            dt         => $expected_expiration_date,
            dateformat => 'sql',
            dateonly   => 1,
        }
    );
    my @caller      = caller;
    my $line_number = $caller[2];
    AddIssue( $patron, $item->barcode, $due_date );

    my ( undef, $message ) = AddReturn( $item->barcode, $library->{branchcode}, undef, $return_date );
    is( $message->{WasReturned} && exists $message->{Debarred}, 1, 'AddReturn must have debarred the patron' )
        or diag( 'AddReturn returned message ' . Dumper $message );
    my $suspensions = $patron->restrictions->search( { type => 'SUSPENSION' } );
    is( $suspensions->count, 1, 'Test at line ' . $line_number );

    my $THE_suspension = $suspensions->next;
    is(
        $THE_suspension->expiration,
        $expected_expiration_date, 'Test at line ' . $line_number
    );
    Koha::Patron::Debarments::DelUniqueDebarment( { borrowernumber => $patron->borrowernumber, type => 'SUSPENSION' } );
}

my $schema = Koha::Database->schema;
$schema->storage->txn_begin;
my $dbh = C4::Context->dbh;

# Prevent random failures by mocking ->now
my $now_value       = dt_from_string;
my $mocked_datetime = Test::MockModule->new('DateTime');
$mocked_datetime->mock( 'now', sub { return $now_value->clone; } );

my $cache = Koha::Caches->get_instance();
$dbh->do(q|DELETE FROM library_single_closures|);
$dbh->do(q|DELETE FROM library_closure_exceptions|);
$dbh->do(q|DELETE FROM library_weekly_closures|);
$dbh->do(q|DELETE FROM library_repeating_closures|);
my $branches = Koha::Libraries->search();
for my $branch ( $branches->next ) {
    my $key = $branch->branchcode . "_holidays";
    $cache->clear_from_cache($key);
}

# Start with a clean slate
$dbh->do('DELETE FROM issues');
$dbh->do('DELETE FROM borrowers');

# Disable recording of the staff who checked out an item until we're ready for it
t::lib::Mocks::mock_preference( 'RecordStaffUserOnCheckout', 0 );

my $module = Test::MockModule->new('C4::Context');

my $library = $builder->build(
    {
        source => 'Branch',
    }
);
my $library2 = $builder->build(
    {
        source => 'Branch',
    }
);
my $itemtype = $builder->build(
    {
        source => 'Itemtype',
        value  => {
            notforloan         => 0,
            rentalcharge       => 0,
            rentalcharge_daily => 0,
            defaultreplacecost => undef,
        }
    }
)->{itemtype};
my $patron_category = $builder->build(
    {
        source => 'Category',
        value  => {
            category_type                 => 'P',
            enrolmentfee                  => 0,
            BlockExpiredPatronOpacActions => 'follow_syspref_BlockExpiredPatronOpacActions',
        }
    }
);

my $CircControl         = C4::Context->preference('CircControl');
my $HomeOrHoldingBranch = C4::Context->preference('HomeOrHoldingBranch');

my $item = $builder->build_object(
    {
        class => 'Koha::Items',
        value => {
            homebranch    => $library2->{branchcode},
            holdingbranch => $library2->{branchcode}
        }
    }
);

my $borrower = $builder->build_object(
    {
        class => 'Koha::Patrons',
        value => { branchcode => $library2->{branchcode} }
    }
);

t::lib::Mocks::mock_preference( 'AutoReturnCheckedOutItems', 0 );

# Reset initial configuration
t::lib::Mocks::mock_preference( 'CircControl', $CircControl );
is(
    C4::Context->preference('CircControl'),
    $CircControl,
    'CircControl reset to its initial value'
);

# Set a simple circ policy
$dbh->do('DELETE FROM circulation_rules');
Koha::CirculationRules->set_rules(
    {
        categorycode => undef,
        branchcode   => undef,
        itemtype     => undef,
        rules        => {
            reservesallowed     => 25,
            issuelength         => 14,
            lengthunit          => 'days',
            renewalsallowed     => 1,
            renewalperiod       => 7,
            norenewalbefore     => undef,
            noautorenewalbefore => undef,
            auto_renew          => 0,
            fine                => .10,
            chargeperiod        => 1,
        }
    }
);

subtest 'AddIssue | renewal when adding issue to same borrower' => sub {
    plan tests => 2;

    my $item = $builder->build_sample_item();

    # Set a simple circ policy
    Koha::CirculationRules->set_rules(
        {
            categorycode => undef,
            branchcode   => undef,
            itemtype     => $item->itype,
            rules        => {
                maxissueqty     => 1,
                reservesallowed => 25,
                issuelength     => 7,
                lengthunit      => 'days',
                renewalsallowed => 5,
                renewalperiod   => 7,
                norenewalbefore => undef,
                auto_renew      => 0,
                fine            => .10,
                chargeperiod    => 1,
            }
        }
    );

    my $now           = dt_from_string()->truncate( to => 'day' );
    my $seven_days    = $now->clone->add( days => 7 )->truncate( to => 'day' );
    my $fourteen_days = $now->clone->add( days => 14 )->truncate( to => 'day' );
    my $patron        = $builder->build_object( { class => 'Koha::Patrons' } );
    my $staff         = $builder->build_object( { class => "Koha::Patrons" } );
    t::lib::Mocks::mock_userenv( { patron => $staff } );

    t::lib::Mocks::mock_preference( 'ManualRenewalPeriodBase', 'date_due' );

    my $issue = AddIssue( $patron, $item->barcode );
    is( dt_from_string( $issue->date_due )->truncate( to => 'day' ), $seven_days, "Item issued for correct term" );
    $issue = AddIssue( $patron, $item->barcode );
    is(
        dt_from_string( $issue->date_due )->truncate( to => 'day' ), $fourteen_days,
        "Second issue renews item for correct term"
    );

};

subtest "CanBookBeRenewed AllowRenewalIfOtherItemsAvailable multiple borrowers and items tests" => sub {
    plan tests => 7;

    #Can only reserve from home branch
    Koha::CirculationRules->set_rule(
        {
            branchcode => undef,
            itemtype   => undef,
            rule_name  => 'holdallowed',
            rule_value => 1
        }
    );
    Koha::CirculationRules->set_rule(
        {
            branchcode   => undef,
            categorycode => undef,
            itemtype     => undef,
            rule_name    => 'onshelfholds',
            rule_value   => 1
        }
    );

    # Patrons from three different branches
    my $patron        = $builder->build_object( { class => 'Koha::Patrons' } );
    my $patron_hold_1 = $builder->build_object( { class => 'Koha::Patrons' } );
    my $patron_hold_2 = $builder->build_object( { class => 'Koha::Patrons' } );
    my $biblio        = $builder->build_sample_biblio();

    # Item at each patron branch
    my $item_1 = $builder->build_sample_item(
        {
            biblionumber => $biblio->biblionumber,
            homebranch   => $patron->branchcode
        }
    );
    my $item_2 = $builder->build_sample_item(
        {
            biblionumber => $biblio->biblionumber,
            homebranch   => $patron_hold_2->branchcode
        }
    );
    my $item_3 = $builder->build_sample_item(
        {
            biblionumber => $biblio->biblionumber,
            homebranch   => $patron_hold_1->branchcode
        }
    );

    my $issue   = AddIssue( $patron, $item_1->barcode );
    my $datedue = dt_from_string( $issue->date_due() );
    is( defined $issue->date_due(), 1, "Item 1 checked out, due date: " . $issue->date_due() );

    # Biblio-level holds
    my $reserve_1 = AddReserve(
        {
            branchcode       => $patron_hold_1->branchcode,
            borrowernumber   => $patron_hold_1->borrowernumber,
            biblionumber     => $biblio->biblionumber,
            priority         => 1,
            reservation_date => dt_from_string(),
            expiration_date  => undef,
            itemnumber       => undef,
            found            => undef,
        }
    );
    AddReserve(
        {
            branchcode       => $patron_hold_2->branchcode,
            borrowernumber   => $patron_hold_2->borrowernumber,
            biblionumber     => $biblio->biblionumber,
            priority         => 2,
            reservation_date => dt_from_string(),
            expiration_date  => undef,
            itemnumber       => undef,
            found            => undef,
        }
    );
    t::lib::Mocks::mock_preference( 'AllowRenewalIfOtherItemsAvailable', 0 );

    my ( $renewokay, $error ) = CanBookBeRenewed( $patron, $issue );
    is( $renewokay, 0,            'Cannot renew, reserved' );
    is( $error,     'on_reserve', 'Cannot renew, reserved (returned error is on_reserve)' );

    t::lib::Mocks::mock_preference( 'AllowRenewalIfOtherItemsAvailable', 1 );

    ( $renewokay, $error ) = CanBookBeRenewed( $patron, $issue );
    is( $renewokay, 1,     'Can renew, two items available for two holds' );
    is( $error,     undef, 'Can renew, each reserve has an item' );

    # Item level hold
    my $hold = Koha::Holds->find($reserve_1);
    $hold->itemnumber( $item_1->itemnumber )->store;

    ( $renewokay, $error ) = CanBookBeRenewed( $patron, $issue );
    is( $renewokay, 0,            'Cannot renew when there is an item specific hold' );
    is( $error,     'on_reserve', 'Cannot renew, only this item can fill the reserve' );
};

subtest "GetIssuingCharges tests" => sub {
    plan tests => 5;
    my $branch_discount    = $builder->build_object( { class => 'Koha::Libraries' } );
    my $branch_no_discount = $builder->build_object( { class => 'Koha::Libraries' } );
    Koha::CirculationRules->set_rule(
        {
            categorycode => undef,
            branchcode   => $branch_discount->branchcode,
            itemtype     => undef,
            rule_name    => 'rentaldiscount',
            rule_value   => 15
        }
    );
    my $itype_charge = $builder->build_object(
        {
            class => 'Koha::ItemTypes',
            value => { rentalcharge => 10 }
        }
    );
    my $itype_no_charge = $builder->build_object(
        {
            class => 'Koha::ItemTypes',
            value => { rentalcharge => 0 }
        }
    );
    my $itype_null_charge = $builder->build_object(
        {
            class => 'Koha::ItemTypes',
            value => { rentalcharge => undef }
        }
    );
    my $patron = $builder->build_object( { class => 'Koha::Patrons' } );
    my $item_1 = $builder->build_sample_item( { itype => $itype_charge->itemtype } );
    my $item_2 = $builder->build_sample_item( { itype => $itype_no_charge->itemtype } );
    my $item_3 = $builder->build_sample_item( { itype => $itype_null_charge->itemtype } );

    t::lib::Mocks::mock_userenv( { patron => $patron, branchcode => $branch_no_discount->branchcode } );

    # For now the sub always uses the env branch, this should follow CircControl instead
    my ( $charge, $itemtype ) = GetIssuingCharges( $item_1->itemnumber, $patron->borrowernumber );
    is( $charge + 0, 10.00, "Charge fetched correctly when no discount exists" );
    ( $charge, $itemtype ) = GetIssuingCharges( $item_2->itemnumber, $patron->borrowernumber );
    is( $charge + 0, 0.00, "Charge fetched correctly when no discount exists and no charge" );
    ( $charge, $itemtype ) = GetIssuingCharges( $item_3->itemnumber, $patron->borrowernumber );
    is( $charge, 0, "NULL rentalcharge returns 0, not undef" );

    t::lib::Mocks::mock_userenv( { patron => $patron, branchcode => $branch_discount->branchcode } );

    # For now the sub always uses the env branch, this should follow CircControl instead
    ( $charge, $itemtype ) = GetIssuingCharges( $item_1->itemnumber, $patron->borrowernumber );
    is( $charge + 0, 8.50, "Charge fetched correctly when discount exists" );
    ( $charge, $itemtype ) = GetIssuingCharges( $item_2->itemnumber, $patron->borrowernumber );
    is( $charge + 0, 0.00, "Charge fetched correctly when discount exists and no charge" );

};

my ( $reused_itemnumber_1, $reused_itemnumber_2 );
subtest "CanBookBeRenewed tests" => sub {
    plan tests => 124;

    C4::Context->set_preference( 'ItemsDeniedRenewal', '' );

    # Generate test biblio
    my $biblio = $builder->build_sample_biblio();

    my $branch = $library2->{branchcode};

    my $item_1 = $builder->build_sample_item(
        {
            biblionumber     => $biblio->biblionumber,
            library          => $branch,
            replacementprice => 12.00,
            itype            => $itemtype
        }
    );
    $reused_itemnumber_1 = $item_1->itemnumber;

    my $item_2 = $builder->build_sample_item(
        {
            biblionumber     => $biblio->biblionumber,
            library          => $branch,
            replacementprice => 23.00,
            itype            => $itemtype
        }
    );
    $reused_itemnumber_2 = $item_2->itemnumber;

    my $item_3 = $builder->build_sample_item(
        {
            biblionumber     => $biblio->biblionumber,
            library          => $branch,
            replacementprice => 23.00,
            itype            => $itemtype
        }
    );

    # Create borrowers

    my $renewing_borrower_obj = $builder->build_object(
        {
            class => 'Koha::Patrons',
            value => {
                firstname           => 'John',
                surname             => 'Renewal',
                categorycode        => $patron_category->{categorycode},
                branchcode          => $branch,
                autorenew_checkouts => 1,
            }
        }
    )->store;
    my $renewing_borrowernumber = $renewing_borrower_obj->borrowernumber;

    my $reserving_borrowernumber = $builder->build_object(
        {
            class => 'Koha::Patrons',
            value => {
                firstname    => 'Katrin',
                surname      => 'Reservation',
                categorycode => $patron_category->{categorycode},
                branchcode   => $branch,
            }
        }
    )->store->borrowernumber;

    my $hold_waiting_borrowernumber = $builder->build_object(
        {
            class => 'Koha::Patrons',
            value => {
                firstname    => 'Kyle',
                surname      => 'Reservation',
                categorycode => $patron_category->{categorycode},
                branchcode   => $branch,
            }
        }
    )->store->borrowernumber;

    my $restricted_borrower_obj = $builder->build_object(
        {
            class => 'Koha::Patrons',
            value => {
                firstname    => 'Alice',
                surname      => 'Reservation',
                categorycode => $patron_category->{categorycode},
                debarred     => '3228-01-01',
                branchcode   => $branch,
            }
        }
    )->store;

    my $expired_borrower_obj = $builder->build_object(
        {
            class => 'Koha::Patrons',
            value => {
                firstname           => 'Ça',
                surname             => 'Glisse',
                categorycode        => $patron_category->{categorycode},
                branchcode          => $branch,
                dateexpiry          => dt_from_string->subtract( months => 1 ),
                autorenew_checkouts => 1,
            }
        }
    );

    my $bibitems  = '';
    my $priority  = '1';
    my $resdate   = undef;
    my $expdate   = undef;
    my $notes     = '';
    my $checkitem = undef;
    my $found     = undef;

    my $issue_1 = AddIssue( $renewing_borrower_obj, $item_1->barcode );
    my $datedue = dt_from_string( $issue_1->date_due() );
    is( defined $issue_1->date_due(), 1, "Item 1 checked out, due date: " . $issue_1->date_due() );

    my $issue_2 = AddIssue( $renewing_borrower_obj, $item_2->barcode );
    is( defined $issue_2, 1, "Item 2 checked out, due date: " . $issue_2->date_due() );

    my $borrowing_borrowernumber = Koha::Checkouts->find( { itemnumber => $item_1->itemnumber } )->borrowernumber;
    is(
        $borrowing_borrowernumber, $renewing_borrowernumber,
        "Item checked out to " . $renewing_borrower_obj->firstname . " " . $renewing_borrower_obj->surname
    );

    my ( $renewokay, $error ) = CanBookBeRenewed( $renewing_borrower_obj, $issue_1, 1 );
    is( $renewokay, 1, 'Can renew, no holds for this title or item' );

    # Biblio-level hold, renewal test
    AddReserve(
        {
            branchcode       => $branch,
            borrowernumber   => $reserving_borrowernumber,
            biblionumber     => $biblio->biblionumber,
            priority         => $priority,
            reservation_date => $resdate,
            expiration_date  => $expdate,
            notes            => $notes,
            itemnumber       => $checkitem,
            found            => $found,
        }
    );

    # Testing of feature to allow the renewal of reserved items if other items on the record can fill all needed holds
    Koha::CirculationRules->set_rule(
        {
            categorycode => undef,
            branchcode   => undef,
            itemtype     => undef,
            rule_name    => 'onshelfholds',
            rule_value   => '1',
        }
    );
    Koha::CirculationRules->set_rule(
        {
            categorycode => undef,
            branchcode   => undef,
            itemtype     => undef,
            rule_name    => 'renewalsallowed',
            rule_value   => '5',
        }
    );
    t::lib::Mocks::mock_preference( 'AllowRenewalIfOtherItemsAvailable', 1 );
    ( $renewokay, $error ) = CanBookBeRenewed( $renewing_borrower_obj, $issue_1 );
    is(
        $renewokay, 1,
        'Bug 11634 - Allow renewal of item with unfilled holds if other available items can fill those holds'
    );
    ( $renewokay, $error ) = CanBookBeRenewed( $renewing_borrower_obj, $issue_2 );
    is(
        $renewokay, 1,
        'Bug 11634 - Allow renewal of item with unfilled holds if other available items can fill those holds'
    );

    # Second biblio-level hold
    my $reserve_id = AddReserve(
        {
            branchcode       => $branch,
            borrowernumber   => $reserving_borrowernumber,
            biblionumber     => $biblio->biblionumber,
            priority         => $priority,
            reservation_date => $resdate,
            expiration_date  => $expdate,
            notes            => $notes,
            itemnumber       => $checkitem,
            found            => $found,
        }
    );
    ( $renewokay, $error ) = CanBookBeRenewed( $renewing_borrower_obj, $issue_1 );
    is( $renewokay, 0, 'Renewal not possible when single patron\'s holds exceed the number of available items' );
    Koha::Holds->find($reserve_id)->delete;

    # Now let's add an item level hold, we should no longer be able to renew the item
    my $hold = Koha::Database->new()->schema()->resultset('Reserve')->create(
        {
            borrowernumber => $hold_waiting_borrowernumber,
            biblionumber   => $biblio->biblionumber,
            itemnumber     => $item_1->itemnumber,
            branchcode     => $branch,
            priority       => 3,
            reservedate    => '1999-01-01',
        }
    );
    ( $renewokay, $error ) = CanBookBeRenewed( $renewing_borrower_obj, $issue_1 );
    is( $renewokay, 0, 'Bug 13919 - Renewal possible with item level hold on item' );
    $hold->delete();

    # Now let's add a waiting hold on the 3rd item, it's no longer available tp check out by just anyone, so we should no longer
    # be able to renew these items
    $hold = Koha::Database->new()->schema()->resultset('Reserve')->create(
        {
            borrowernumber => $hold_waiting_borrowernumber,
            biblionumber   => $biblio->biblionumber,
            itemnumber     => $item_3->itemnumber,
            branchcode     => $branch,
            priority       => 0,
            found          => 'W'
        }
    );
    ( $renewokay, $error ) = CanBookBeRenewed( $renewing_borrower_obj, $issue_1 );
    is(
        $renewokay, 0,
        'Bug 11634 - Allow renewal of item with unfilled holds if other available items can fill those holds'
    );
    ( $renewokay, $error ) = CanBookBeRenewed( $renewing_borrower_obj, $issue_2 );
    is(
        $renewokay, 0,
        'Bug 11634 - Allow renewal of item with unfilled holds if other available items can fill those holds'
    );
    t::lib::Mocks::mock_preference( 'AllowRenewalIfOtherItemsAvailable', 0 );

    ( $renewokay, $error ) = CanBookBeRenewed( $renewing_borrower_obj, $issue_1 );
    is( $renewokay, 0,            '(Bug 10663) Cannot renew, reserved' );
    is( $error,     'on_reserve', '(Bug 10663) Cannot renew, reserved (returned error is on_reserve)' );

    ( $renewokay, $error ) = CanBookBeRenewed( $renewing_borrower_obj, $issue_2 );
    is( $renewokay, 0,            '(Bug 10663) Cannot renew, reserved' );
    is( $error,     'on_reserve', '(Bug 10663) Cannot renew, reserved (returned error is on_reserve)' );

    my $reserveid =
        Koha::Holds->search( { biblionumber => $biblio->biblionumber, borrowernumber => $reserving_borrowernumber } )
        ->next->reserve_id;
    my $reserving_borrower = Koha::Patrons->find($reserving_borrowernumber);
    AddIssue( $reserving_borrower, $item_3->barcode );
    my $reserve = $dbh->selectrow_hashref(
        'SELECT * FROM old_reserves WHERE reserve_id = ?',
        { Slice => {} },
        $reserveid
    );
    is( $reserve->{found}, 'F', 'hold marked completed when checking out item that fills it' );

    # Item-level hold, renewal test
    AddReserve(
        {
            branchcode       => $branch,
            borrowernumber   => $reserving_borrowernumber,
            biblionumber     => $biblio->biblionumber,
            priority         => $priority,
            reservation_date => $resdate,
            expiration_date  => $expdate,
            notes            => $notes,
            itemnumber       => $item_1->itemnumber,
            found            => $found,
        }
    );

    ( $renewokay, $error ) = CanBookBeRenewed( $renewing_borrower_obj, $issue_1, 1 );
    is( $renewokay, 0,            '(Bug 10663) Cannot renew, item reserved' );
    is( $error,     'on_reserve', '(Bug 10663) Cannot renew, item reserved (returned error is on_reserve)' );

    ( $renewokay, $error ) = CanBookBeRenewed( $renewing_borrower_obj, $issue_2, 1 );
    is( $renewokay, 1, 'Can renew item 2, item-level hold is on item 1' );

    # Items can't fill hold for reasons
    $issue_1->item->notforloan(1)->store;
    ( $renewokay, $error ) = CanBookBeRenewed( $renewing_borrower_obj, $issue_1, 1 );
    is( $renewokay, 0, 'Cannot renew, item is marked not for loan, but an item specific hold always blocks' );
    $item_1->set( { notforloan => 0, itype => $itemtype } )->store;

    # FIXME: Add more for itemtype not for loan etc.

    # Restricted users cannot renew when RestrictionBlockRenewing is enabled
    my $item_5 = $builder->build_sample_item(
        {
            biblionumber     => $biblio->biblionumber,
            library          => $branch,
            replacementprice => 23.00,
            itype            => $itemtype,
        }
    );
    my $issue_5 = AddIssue( $restricted_borrower_obj, $item_5->barcode );
    is( defined $issue_5, 1, "Item with date due checked out, due date: " . $issue_5->date_due );

    t::lib::Mocks::mock_preference( 'RestrictionBlockRenewing', '1' );
    ( $renewokay, $error ) = CanBookBeRenewed( $renewing_borrower_obj, $issue_2 );
    is( $renewokay, 1, '(Bug 8236), Can renew, user is not restricted' );
    ( $renewokay, $error ) = CanBookBeRenewed( $restricted_borrower_obj, $issue_5 );
    is( $renewokay, 0,             '(Bug 8236), Cannot renew, user is restricted' );
    is( $error,     'restriction', "Correct error returned" );

    # Users cannot renew an overdue item
    my $item_6 = $builder->build_sample_item(
        {
            biblionumber     => $biblio->biblionumber,
            library          => $branch,
            replacementprice => 23.00,
            itype            => $itemtype,
        }
    );

    my $item_7 = $builder->build_sample_item(
        {
            biblionumber     => $biblio->biblionumber,
            library          => $branch,
            replacementprice => 23.00,
            itype            => $itemtype,
        }
    );

    my $issue_6 = AddIssue( $renewing_borrower_obj, $item_6->barcode );
    is( defined $issue_6, 1, "Item 2 checked out, due date: " . $issue_6->date_due );

    my $now            = dt_from_string();
    my $five_weeks     = DateTime::Duration->new( weeks => 5 );
    my $five_weeks_ago = $now - $five_weeks;
    t::lib::Mocks::mock_preference( 'finesMode', 'production' );

    my $issue_7 = AddIssue( $renewing_borrower_obj, $item_7->barcode, $five_weeks_ago );
    is( defined $issue_7, 1, "Item with passed date due checked out, due date: " . $issue_7->date_due );

    t::lib::Mocks::mock_preference( 'OverduesBlockRenewing', 'allow' );
    ( $renewokay, $error ) = CanBookBeRenewed( $renewing_borrower_obj, $issue_6 );
    is( $renewokay, 1, '(Bug 8236), Can renew, this item is not overdue' );
    ( $renewokay, $error ) = CanBookBeRenewed( $renewing_borrower_obj, $issue_7 );
    is( $renewokay, 1, '(Bug 8236), Can renew, this item is overdue but not pref does not block' );

    t::lib::Mocks::mock_preference( 'OverduesBlockRenewing', 'block' );
    ( $renewokay, $error ) = CanBookBeRenewed( $renewing_borrower_obj, $issue_6 );
    is( $renewokay, 0,         '(Bug 8236), Cannot renew, this item is not overdue but patron has overdues' );
    is( $error,     'overdue', "Correct error returned" );
    ( $renewokay, $error ) = CanBookBeRenewed( $renewing_borrower_obj, $issue_7 );
    is( $renewokay, 0,         '(Bug 8236), Cannot renew, this item is overdue so patron has overdues' );
    is( $error,     'overdue', "Correct error returned" );

    t::lib::Mocks::mock_preference( 'OverduesBlockRenewing', 'blockitem' );
    ( $renewokay, $error ) = CanBookBeRenewed( $renewing_borrower_obj, $issue_6 );
    is( $renewokay, 1, '(Bug 8236), Can renew, this item is not overdue' );
    ( $renewokay, $error ) = CanBookBeRenewed( $renewing_borrower_obj, $issue_7 );
    is( $renewokay, 0,         '(Bug 8236), Cannot renew, this item is overdue' );
    is( $error,     'overdue', "Correct error returned" );

    my ($fine) = CalcFine( $item_7->unblessed, $renewing_borrower_obj->categorycode, $branch, $five_weeks_ago, $now );
    C4::Overdues::UpdateFine(
        {
            issue_id       => $issue_7->id(),
            itemnumber     => $item_7->itemnumber,
            borrowernumber => $renewing_borrower_obj->borrowernumber,
            amount         => $fine,
            due            => Koha::DateUtils::output_pref($five_weeks_ago)
        }
    );

    # Make sure fine calculation isn't skipped when adding renewal
    t::lib::Mocks::mock_preference( 'CalculateFinesOnReturn', 1 );

    # Calculate new due-date based on the present date not to incur
    # multiple fees
    t::lib::Mocks::mock_preference( 'ManualRenewalPeriodBase', 'now' );

    my $staff = $builder->build_object( { class => "Koha::Patrons" } );
    t::lib::Mocks::mock_userenv( { patron => $staff } );

    t::lib::Mocks::mock_preference( 'RenewalLog', 0 );
    my $date           = output_pref( { dt => dt_from_string(), dateonly => 1, dateformat => 'iso' } );
    my %params_renewal = (
        timestamp => { -like => $date . "%" },
        module    => "CIRCULATION",
        action    => "RENEWAL",
    );
    my %params_issue = (
        timestamp => { -like => $date . "%" },
        module    => "CIRCULATION",
        action    => "ISSUE"
    );
    my $old_log_size = Koha::ActionLogs->count( \%params_renewal );
    my $dt           = dt_from_string();
    Time::Fake->offset( $dt->epoch );
    my $datedue1 = AddRenewal(
        {
            borrowernumber => $renewing_borrower_obj->borrowernumber,
            itemnumber     => $item_7->itemnumber,
            branch         => $branch
        }
    );
    my $new_log_size = Koha::ActionLogs->count( \%params_renewal );
    is( $new_log_size, $old_log_size, 'renew log not added because of the syspref RenewalLog' );
    isnt( DateTime->compare( $datedue1, $dt ), 0, "AddRenewal returned a good duedate" );
    Time::Fake->reset;

    t::lib::Mocks::mock_preference( 'RenewalLog', 1 );
    $date         = output_pref( { dt => dt_from_string(), dateonly => 1, dateformat => 'iso' } );
    $old_log_size = Koha::ActionLogs->count( \%params_renewal );
    AddRenewal(
        {
            borrowernumber => $renewing_borrower_obj->borrowernumber,
            itemnumber     => $item_7->itemnumber,
            branch         => $branch
        }
    );
    $new_log_size = Koha::ActionLogs->count( \%params_renewal );
    is( $new_log_size, $old_log_size + 1, 'renew log successfully added' );

    my $fines = Koha::Account::Lines->search(
        { borrowernumber => $renewing_borrower_obj->borrowernumber, itemnumber => $item_7->itemnumber } );
    is( $fines->count,        1,         'AddRenewal left fine' );
    is( $fines->next->status, 'RENEWED', 'Fine on renewed item is closed out properly' );
    $fines->delete();

    my $old_issue_log_size = Koha::ActionLogs->count( \%params_issue );
    my $old_renew_log_size = Koha::ActionLogs->count( \%params_renewal );
    AddIssue(
        $renewing_borrower_obj,
        $item_7->barcode,
        Koha::DateUtils::output_pref( { str => $issue_6->date_due, dateformat => 'iso' } ),
        0,
        $date,
        0,
        undef
    );    # TODO: Already issued???
    $new_log_size = Koha::ActionLogs->count( \%params_renewal );
    is( $new_log_size, $old_renew_log_size + 1, 'renew log successfully added when renewed via issuing' );
    $new_log_size = Koha::ActionLogs->count( \%params_issue );
    is( $new_log_size, $old_issue_log_size, 'renew not logged as issue when renewed via issuing' );

    $hold =
        Koha::Holds->search( { biblionumber => $biblio->biblionumber, borrowernumber => $reserving_borrowernumber } )
        ->next;
    $hold->cancel;

    # Bug 14101
    # Test automatic renewal before value for "norenewalbefore" in policy is set
    # In this case automatic renewal should still be permitted
    my $item_4 = $builder->build_sample_item(
        {
            biblionumber     => $biblio->biblionumber,
            library          => $branch,
            replacementprice => 16.00,
            itype            => $itemtype,
        }
    );

    my $auto_renew_issue =
        AddIssue( $renewing_borrower_obj, $item_4->barcode, undef, undef, undef, undef, { auto_renew => 1 } );
    my $info;
    ( $renewokay, $error, $info ) = CanBookBeRenewed( $renewing_borrower_obj, $auto_renew_issue );
    is( $info->{soonest_renew_date}, undef, "soonest_renew_date is not returned because this issue can be renewed" );
    is( $renewokay, 1, 'Bug 25393: Can do a manual renew, even if renewal is automatic and premature' );
    is(
        $error, 'auto_renew',
        'Bug 25393: Can do a manual renew, even if renewal is automatic and premature, norenewalbefore = undef -> manual renewals are allowed at any time'
    );

    my ( $renewokay_cron, $error_cron, $info_cron ) =
        CanBookBeRenewed( $renewing_borrower_obj, $auto_renew_issue, undef, 1 );
    is(
        $info_cron->{soonest_renew_date}, dt_from_string( $auto_renew_issue->date_due ),
        "Due date is returned as earliest renewal date when the CanBookBeRenewed check is done by cron and error is 'auto_too_soon'"
    );
    AddReserve(
        {
            branchcode       => $branch,
            borrowernumber   => $reserving_borrowernumber,
            biblionumber     => $biblio->biblionumber,
            itemnumber       => $bibitems,
            priority         => $priority,
            reservation_date => $resdate,
            expiration_date  => $expdate,
            notes            => $notes,
            title            => 'a title',
            itemnumber       => $item_4->itemnumber,
            found            => $found
        }
    );
    ( $renewokay, $error ) = CanBookBeRenewed( $renewing_borrower_obj, $auto_renew_issue );
    is( $renewokay, 0,            'Still should not be able to renew' );
    is( $error,     'on_reserve', 'returned code is on_reserve, reserve checked when not checking for cron' );
    ( $renewokay, $error, $info ) = CanBookBeRenewed( $renewing_borrower_obj, $auto_renew_issue, undef, 1 );
    is( $renewokay, 0,               'Still should not be able to renew' );
    is( $error,     'auto_too_soon', 'returned code is auto_too_soon, reserve not checked when checking for cron' );
    is(
        $info->{soonest_renew_date}, dt_from_string( $auto_renew_issue->date_due ),
        "Due date is returned as earliest renewal date when error is 'auto_too_soon'"
    );
    ( $renewokay, $error ) = CanBookBeRenewed( $renewing_borrower_obj, $auto_renew_issue, 1 );
    is( $renewokay, 0,            'Still should not be able to renew' );
    is( $error,     'on_reserve', 'returned code is on_reserve, auto_too_soon limit is overridden' );
    ( $renewokay, $error ) = CanBookBeRenewed( $renewing_borrower_obj, $auto_renew_issue, 1, 1 );
    is( $renewokay, 0,            'Still should not be able to renew' );
    is( $error,     'on_reserve', 'returned code is on_reserve, auto_too_soon limit is overridden' );
    $dbh->do('UPDATE circulation_rules SET rule_value = 0 where rule_name = "norenewalbefore"');
    Koha::Cache::Memory::Lite->flush();
    ( $renewokay, $error ) = CanBookBeRenewed( $renewing_borrower_obj, $auto_renew_issue, 1 );
    is( $renewokay, 0,            'Still should not be able to renew' );
    is( $error,     'on_reserve', 'returned code is on_reserve, auto_renew only happens if not on reserve' );
    ModReserveCancelAll( $item_4->itemnumber, $reserving_borrowernumber );

    $renewing_borrower_obj = Koha::Patrons->find( $renewing_borrower_obj->borrowernumber );
    $renewing_borrower_obj->autorenew_checkouts(0)->store;
    ( $renewokay, $error ) = CanBookBeRenewed( $renewing_borrower_obj, $auto_renew_issue );
    is( $renewokay, 1, 'No renewal before is undef, but patron opted out of auto_renewal' );
    $renewing_borrower_obj->autorenew_checkouts(1)->store;

    # Bug 7413
    # Test premature manual renewal
    Koha::CirculationRules->set_rule(
        {
            categorycode => undef,
            branchcode   => undef,
            itemtype     => undef,
            rule_name    => 'norenewalbefore',
            rule_value   => '7',
        }
    );

    ( $renewokay, $error, $info ) = CanBookBeRenewed( $renewing_borrower_obj, $issue_1 );
    is( $renewokay, 0,          'Bug 7413: Cannot renew, renewal is premature' );
    is( $error,     'too_soon', 'Bug 7413: Cannot renew, renewal is premature (returned code is too_soon)' );
    is(
        $info->{soonest_renew_date}, dt_from_string( $issue_1->date_due )->subtract( days => 7 ),
        "Soonest renew date returned when error is 'too_soon'"
    );

    # Bug 25393
    # Test premature automatic renewal
    Koha::CirculationRules->set_rule(
        {
            categorycode => undef,
            branchcode   => undef,
            itemtype     => undef,
            rule_name    => 'noautorenewalbefore',
            rule_value   => '7',
        }
    );

    ( $renewokay, $error, $info ) = CanBookBeRenewed( $renewing_borrower_obj, $auto_renew_issue );
    is( $renewokay, 0, 'Bug 25393: Cannot renew, renewal is premature' );
    is(
        $error, 'too_soon',
        'Bug 25393: Cannot renew, renewal is premature (returned code is too_soon)'
    );
    is(
        $info->{soonest_renew_date}, dt_from_string( $auto_renew_issue->date_due )->subtract( days => 7 ),
        "Soonest renew date returned when error is 'auto_too_soon'"
    );

    ( $renewokay_cron, $error_cron, $info_cron ) =
        CanBookBeRenewed( $renewing_borrower_obj, $auto_renew_issue, undef, 1 );
    is(
        $error_cron, 'auto_too_soon',
        'Bug 25393: Cannot renew, renewal is automatic and premature (returned code is auto_too_soon)'
    );
    $renewing_borrower_obj->autorenew_checkouts(0)->store;
    ( $renewokay, $error, $info ) = CanBookBeRenewed( $renewing_borrower_obj, $auto_renew_issue );
    is( $renewokay, 0,          'No renewal before is 7, patron opted out of auto_renewal still cannot renew early' );
    is( $error,     'too_soon', 'Error is too_soon, no auto' );
    is(
        $info->{soonest_renew_date}, dt_from_string( $auto_renew_issue->date_due )->subtract( days => 7 ),
        "Soonest renew date returned when error is 'too_soon'"
    );
    $renewing_borrower_obj->autorenew_checkouts(1)->store;

    # Change policy so that loans can only be renewed exactly on due date (0 days prior to due date)
    # and test automatic renewal again
    $dbh->do(q{UPDATE circulation_rules SET rule_value = '0' WHERE rule_name = 'norenewalbefore'});
    Koha::Cache::Memory::Lite->flush();
    ( $renewokay, $error, $info ) = CanBookBeRenewed( $renewing_borrower_obj, $auto_renew_issue );
    is( $renewokay, 0, 'Bug 25393: Cannot manual renew, renewal is too soon' );
    is(
        $error, 'too_soon',
        'Bug 25393: Cannot manual renew, renewal is too soon, even though it\'s also scheduled for auto renewal'
    );
    is(
        $info->{soonest_renew_date}, dt_from_string( $auto_renew_issue->date_due ),
        "Soonest renew date returned when error is 'auto_too_soon'"
    );

    # Now we test for noautorenewalbefore if cron
    $dbh->do(q{UPDATE circulation_rules SET rule_value = '0' WHERE rule_name = 'noautorenewalbefore'});
    Koha::Cache::Memory::Lite->flush();
    ( $renewokay, $error, $info ) = CanBookBeRenewed( $renewing_borrower_obj, $auto_renew_issue, undef, 1 );
    is( $renewokay, 0, 'Bug 25393: Cannot auto renew, renewal is too soon' );
    is(
        $error, 'auto_too_soon',
        'Bug 25393: Cannot auto renew, auto renewal is too soon'
    );
    is(
        $info->{soonest_renew_date}, dt_from_string( $auto_renew_issue->date_due ),
        "Soonest renew date returned when error is 'auto_too_soon'"
    );

    $renewing_borrower_obj->autorenew_checkouts(0)->store;
    ( $renewokay, $error, $info ) = CanBookBeRenewed( $renewing_borrower_obj, $auto_renew_issue );
    is( $renewokay, 0,          'No renewal before is 0, patron opted out of auto_renewal still cannot renew early' );
    is( $error,     'too_soon', 'Error is too_soon, no auto' );
    is(
        $info->{soonest_renew_date}, dt_from_string( $auto_renew_issue->date_due ),
        "Soonest renew date returned when error is 'auto_too_soon'"
    );
    $renewing_borrower_obj->autorenew_checkouts(1)->store;

    # Change policy so that loans can be renewed 99 days prior to the due date
    # and test automatic renewal again
    $dbh->do(q{UPDATE circulation_rules SET rule_value = '99' WHERE rule_name = 'norenewalbefore'});
    Koha::Cache::Memory::Lite->flush();
    ( $renewokay, $error ) = CanBookBeRenewed( $renewing_borrower_obj, $auto_renew_issue );
    is( $renewokay, 1, 'Bug 25393: Can do a manual renew, even if renewal is automatic and premature' );
    is(
        $error, 'auto_renew',
        'Bug 14101: Cannot renew, renewal is automatic (returned code is auto_renew)'
    );

    # Now we test for noautorenewalbefore if cron
    $dbh->do(q{UPDATE circulation_rules SET rule_value = '99' WHERE rule_name = 'noautorenewalbefore'});
    Koha::Cache::Memory::Lite->flush();
    ( $renewokay, $error, $info ) = CanBookBeRenewed( $renewing_borrower_obj, $auto_renew_issue, undef, 1 );
    is( $renewokay,                  1,            'Bug 25393: Can auto renew' );
    is( $error,                      'auto_renew', 'Bug 25393: Can auto renew' );
    is( $info->{soonest_renew_date}, undef, "soonest_renew_date is not returned because this issue can be renewed" );

    $dbh->do(q{UPDATE circulation_rules SET rule_value = '1' WHERE rule_name = 'norenewalbefore'});
    Koha::Cache::Memory::Lite->flush();
    ( $renewokay, $error, $info ) = CanBookBeRenewed( $renewing_borrower_obj, $auto_renew_issue, undef, 1 );
    is( $renewokay,                  1,            'Bug 42298: No autorenew before rule is respected' );
    is( $error,                      'auto_renew', 'Bug 42298: No autorenew before rule is respected' );
    is( $info->{soonest_renew_date}, undef, "soonest_renew_date is not returned because this issue can be renewed" );
    $dbh->do(q{UPDATE circulation_rules SET rule_value = '99' WHERE rule_name = 'norenewalbefore'});

    $renewing_borrower_obj->autorenew_checkouts(0)->store;
    ( $renewokay, $error ) = CanBookBeRenewed( $renewing_borrower_obj, $auto_renew_issue );
    is( $renewokay, 1, 'No renewal before is 99, patron opted out of auto_renewal so can renew' );
    $renewing_borrower_obj->autorenew_checkouts(1)->store;

    # Bug 31427
    # Ensure autorenewal errors always take highest precedence
    subtest "auto_renewal errors first" => sub {
        plan tests => 4;

        my $auto_renew_item = $builder->build_sample_item(
            {
                biblionumber => $biblio->biblionumber,
                library      => $branch,
            }
        );

        my $ten_days_ahead = dt_from_string->add( days => 10 );
        my $issue          = AddIssue(
            $renewing_borrower_obj, $auto_renew_item->barcode, $ten_days_ahead, undef, undef, undef,
            { auto_renew => 1 }
        );

        Koha::CirculationRules->set_rules(
            {
                categorycode => undef,
                branchcode   => undef,
                itemtype     => undef,
                rules        => {
                    noautorenewalbefore => 7,
                    renewalsallowed     => 2,
                }
            }
        );
        my ( $renewokay, $error ) = CanBookBeRenewed( $renewing_borrower_obj, $issue, undef, 'cron' );
        is( $renewokay, 0,               'Do not renew, renewal is automatic' );
        is( $error,     'auto_too_soon', 'Cannot auto renew, too soon - returned code is auto_too_soon' );

        $issue->renewals_count(2)->store;
        ( $renewokay, $error ) = CanBookBeRenewed( $renewing_borrower_obj, $issue, undef, 'cron' );
        is( $renewokay, 0, 'Do not renew, renewal is automatic' );
        is(
            $error, 'auto_too_soon',
            'Cannot auto renew, too soon - auto renewal error takes precedence over non-autorenewal error too_many'
        );
    };

    subtest "too_late_renewal / no_auto_renewal_after" => sub {
        plan tests => 16;
        my $item_to_auto_renew = $builder->build_sample_item(
            {
                biblionumber => $biblio->biblionumber,
                library      => $branch,
            }
        );

        my $ten_days_before = dt_from_string->add( days => -10 );
        my $ten_days_ahead  = dt_from_string->add( days =>  10 );
        my $issue           = AddIssue(
            $renewing_borrower_obj, $item_to_auto_renew->barcode, $ten_days_ahead, undef, $ten_days_before,
            undef, { auto_renew => 1 }
        );

        Koha::CirculationRules->set_rules(
            {
                categorycode => undef,
                branchcode   => undef,
                itemtype     => undef,
                rules        => {
                    norenewalbefore       => '7',
                    no_auto_renewal_after => '9',
                }
            }
        );
        ( $renewokay, $error ) = CanBookBeRenewed( $renewing_borrower_obj, $issue );
        is( $renewokay, 0,               'Do not renew, renewal is automatic' );
        is( $error,     'auto_too_late', 'Cannot renew, too late(returned code is auto_too_late)' );

        Koha::CirculationRules->set_rules(
            {
                categorycode => undef,
                branchcode   => undef,
                itemtype     => undef,
                rules        => {
                    norenewalbefore       => '7',
                    no_auto_renewal_after => '10',
                }
            }
        );
        ( $renewokay, $error ) = CanBookBeRenewed( $renewing_borrower_obj, $issue );
        is( $renewokay, 0, 'Do not renew, renewal is automatic' );
        is(
            $error, 'auto_too_late',
            'Cannot auto renew, too late - no_auto_renewal_after is inclusive(returned code is auto_too_late)'
        );

        Koha::CirculationRules->set_rules(
            {
                categorycode => undef,
                branchcode   => undef,
                itemtype     => undef,
                rules        => {
                    norenewalbefore       => '7',
                    no_auto_renewal_after => '11',
                }
            }
        );
        ( $renewokay, $error ) = CanBookBeRenewed( $renewing_borrower_obj, $issue );
        is( $renewokay, 0, 'Do not renew, too_soon' );
        is(
            $error, 'too_soon',
            'Cannot renew, too_soon - no_auto_renewal_after is defined(returned code is too_soon)'
        );

        # Now check for cron
        Koha::CirculationRules->set_rules(
            {
                categorycode => undef,
                branchcode   => undef,
                itemtype     => undef,
                rules        => {
                    noautorenewalbefore   => '9',
                    no_auto_renewal_after => '11',
                }
            }
        );
        ( $renewokay, $error ) = CanBookBeRenewed( $renewing_borrower_obj, $issue, undef, 1 );
        is( $renewokay, 0, 'Do not renew, too_soon' );
        is(
            $error, 'auto_too_soon',
            'Cannot renew, too_soon - no_auto_renewal_after is defined(returned code is too_soon)'
        );

        Koha::CirculationRules->set_rules(
            {
                categorycode => undef,
                branchcode   => undef,
                itemtype     => undef,
                rules        => {
                    norenewalbefore       => '10',
                    no_auto_renewal_after => '11',
                }
            }
        );
        ( $renewokay, $error ) = CanBookBeRenewed( $renewing_borrower_obj, $issue );
        is( $renewokay, 1,            'Renew, even if renewal is automatic' );
        is( $error,     'auto_renew', 'Cannot renew, renew is automatic' );

        Koha::CirculationRules->set_rules(
            {
                categorycode => undef,
                branchcode   => undef,
                itemtype     => undef,
                rules        => {
                    norenewalbefore                  => '10',
                    no_auto_renewal_after            => undef,
                    no_auto_renewal_after_hard_limit => dt_from_string->add( days => -1 ),
                }
            }
        );
        ( $renewokay, $error ) = CanBookBeRenewed( $renewing_borrower_obj, $issue );
        is( $renewokay, 0,               'Do not renew, renewal is automatic' );
        is( $error,     'auto_too_late', 'Cannot renew, too late(returned code is auto_too_late)' );

        Koha::CirculationRules->set_rules(
            {
                categorycode => undef,
                branchcode   => undef,
                itemtype     => undef,
                rules        => {
                    norenewalbefore                  => '7',
                    no_auto_renewal_after            => '15',
                    no_auto_renewal_after_hard_limit => dt_from_string->add( days => -1 ),
                }
            }
        );
        ( $renewokay, $error ) = CanBookBeRenewed( $renewing_borrower_obj, $issue );
        is( $renewokay, 0,               'Do not renew, renewal is automatic' );
        is( $error,     'auto_too_late', 'Cannot renew, too late(returned code is auto_too_late)' );

        Koha::CirculationRules->set_rules(
            {
                categorycode => undef,
                branchcode   => undef,
                itemtype     => undef,
                rules        => {
                    norenewalbefore                  => '10',
                    no_auto_renewal_after            => undef,
                    no_auto_renewal_after_hard_limit => dt_from_string->add( days => 1 ),
                }
            }
        );
        ( $renewokay, $error ) = CanBookBeRenewed( $renewing_borrower_obj, $issue );
        is( $renewokay, 1,            'Renew, even if renewal is automatic' );
        is( $error,     'auto_renew', 'Cannot renew, renew is automatic' );
    };

    subtest "auto_too_much_owing | FineNoRenewalsBlockAutoRenew & FineNoRenewalsIncludeCredits" => sub {
        plan tests => 14;
        my $item_to_auto_renew = $builder->build_sample_item(
            {
                biblionumber => $biblio->biblionumber,
                library      => $branch,
            }
        );

        my $ten_days_before = dt_from_string->add( days => -10 );
        my $ten_days_ahead  = dt_from_string->add( days =>  10 );
        my $issue           = AddIssue(
            $renewing_borrower_obj, $item_to_auto_renew->barcode, $ten_days_ahead, undef, $ten_days_before,
            undef, { auto_renew => 1 }
        );

        Koha::CirculationRules->set_rules(
            {
                categorycode => undef,
                branchcode   => undef,
                itemtype     => undef,
                rules        => {
                    norenewalbefore       => '10',
                    no_auto_renewal_after => '11',
                }
            }
        );
        C4::Context->set_preference( 'FineNoRenewalsBlockAutoRenew', '1' );
        C4::Context->set_preference( 'FineNoRenewals',               '10' );
        C4::Context->set_preference( 'FineNoRenewalsIncludeCredits', '1' );
        my $fines_amount = 5;
        my $account      = Koha::Account->new( { patron_id => $renewing_borrowernumber } );
        $account->add_debit(
            {
                amount      => $fines_amount,
                interface   => 'test',
                type        => 'OVERDUE',
                item_id     => $item_to_auto_renew->itemnumber,
                description => "Some fines"
            }
        )->status('RETURNED')->store;
        ( $renewokay, $error ) = CanBookBeRenewed( $renewing_borrower_obj, $issue );
        is( $renewokay, 1,            'Renew, even if renewal is automatic' );
        is( $error,     'auto_renew', 'Can auto renew, FineNoRenewals=10, patron has 5' );

        $account->add_debit(
            {
                amount      => $fines_amount,
                interface   => 'test',
                type        => 'OVERDUE',
                item_id     => $item_to_auto_renew->itemnumber,
                description => "Some fines"
            }
        )->status('RETURNED')->store;
        ( $renewokay, $error ) = CanBookBeRenewed( $renewing_borrower_obj, $issue );
        is( $renewokay, 1,            'Renew, even if renewal is automatic' );
        is( $error,     'auto_renew', 'Can auto renew, FineNoRenewals=10, patron has 10' );

        $account->add_debit(
            {
                amount      => $fines_amount,
                interface   => 'test',
                type        => 'OVERDUE',
                item_id     => $item_to_auto_renew->itemnumber,
                description => "Some fines"
            }
        )->status('RETURNED')->store;
        ( $renewokay, $error ) = CanBookBeRenewed( $renewing_borrower_obj, $issue );
        is( $renewokay, 0,                     'Do not renew, renewal is automatic' );
        is( $error,     'auto_too_much_owing', 'Cannot auto renew, FineNoRenewals=10, patron has 15' );

        $account->add_credit(
            {
                amount      => $fines_amount,
                interface   => 'test',
                type        => 'PAYMENT',
                description => "Some payment"
            }
        )->store;
        ( $renewokay, $error ) = CanBookBeRenewed( $renewing_borrower_obj, $issue );
        is( $renewokay, 1, 'Renew, even if renewal is automatic' );
        is(
            $error, 'auto_renew',
            'Can auto renew, FineNoRenewals=10, FineNoRenewalsIncludeCredits=1, patron has 15 debt, 5 credit'
        );

        C4::Context->set_preference( 'FineNoRenewalsIncludeCredits', '0' );
        ( $renewokay, $error ) = CanBookBeRenewed( $renewing_borrower_obj, $issue );
        is( $renewokay, 0, 'Do not renew, renewal is automatic' );
        is(
            $error, 'auto_too_much_owing',
            'Cannot auto renew, FineNoRenewals=10, FineNoRenewalsIncludeCredits=0, patron has 15 debt, 5 credit'
        );

        C4::Context->set_preference( 'FineNoRenewalsBlockAutoRenew', '0' );

        # Due in 10 days: make sure the cron does not find it too soon
        Koha::CirculationRules->set_rules(
            {
                categorycode => undef,
                branchcode   => undef,
                itemtype     => undef,
                rules        => { noautorenewalbefore => '11' }
            }
        );
        ( $renewokay, $error ) = CanBookBeRenewed( $renewing_borrower_obj, $issue, undef, 1 );
        is( $renewokay, 1,            'FineNoRenewalsBlockAutoRenew=allow: the cron renews' );
        is( $error,     'auto_renew', 'Can auto renew, FineNoRenewalsBlockAutoRenew=allow, patron has 15 debt' );
        ( $renewokay, $error ) = CanBookBeRenewed( $renewing_borrower_obj, $issue );
        is( $renewokay, 0,                'A renewal that is not the cron is still checked against FineNoRenewals' );
        is( $error,     'too_much_owing', 'Cannot renew by hand, FineNoRenewals=10, patron has 15 debt' );
        C4::Context->set_preference( 'FineNoRenewalsBlockAutoRenew', '1' );
        Koha::CirculationRules->set_rules(
            {
                categorycode => undef,
                branchcode   => undef,
                itemtype     => undef,
                rules        => { noautorenewalbefore => undef }
            }
        );

        $dbh->do( 'DELETE FROM accountlines WHERE borrowernumber=?', undef, $renewing_borrowernumber );
        C4::Context->set_preference( 'FineNoRenewalsIncludeCredits', '1' );
    };

    subtest "auto_account_expired | BlockExpiredPatronOpacActions" => sub {
        plan tests => 6;
        my $item_to_auto_renew = $builder->build_sample_item(
            {
                biblionumber => $biblio->biblionumber,
                library      => $branch,
            }
        );

        Koha::CirculationRules->set_rules(
            {
                categorycode => undef,
                branchcode   => undef,
                itemtype     => undef,
                rules        => {
                    norenewalbefore       => 10,
                    no_auto_renewal_after => 11,
                }
            }
        );

        my $ten_days_before = dt_from_string->add( days => -10 );
        my $ten_days_ahead  = dt_from_string->add( days =>  10 );

        # Patron is expired and BlockExpiredPatronOpacActions=''
        # => auto renew is allowed
        t::lib::Mocks::mock_preference( 'BlockExpiredPatronOpacActions', '' );
        my $issue = AddIssue(
            $expired_borrower_obj, $item_to_auto_renew->barcode, $ten_days_ahead, undef, $ten_days_before,
            undef, { auto_renew => 1 }
        );
        ( $renewokay, $error ) = CanBookBeRenewed( $expired_borrower_obj, $issue );
        is( $renewokay, 1,            'Renew, even if renewal is automatic' );
        is( $error,     'auto_renew', 'Can auto renew, patron is expired but BlockExpiredPatronOpacActions=\'\'' );
        Koha::Checkouts->find( $issue->issue_id )->delete;

        # Patron is expired and BlockExpiredPatronOpacActions='renew'
        # => auto renew is not allowed
        t::lib::Mocks::mock_preference( 'BlockExpiredPatronOpacActions', 'renew' );
        $issue = AddIssue(
            $expired_borrower_obj, $item_to_auto_renew->barcode, $ten_days_ahead, undef, $ten_days_before,
            undef, { auto_renew => 1 }
        );
        ( $renewokay, $error ) = CanBookBeRenewed( $expired_borrower_obj, $issue );
        is( $renewokay, 0, 'Do not renew, renewal is automatic' );
        is(
            $error, 'auto_account_expired',
            'Can not auto renew, lockExpiredPatronOpacActions=1 and patron is expired'
        );
        $issue->delete;

        # Patron is not expired and BlockExpiredPatronOpacActions=1
        # => auto renew is allowed
        t::lib::Mocks::mock_preference( 'BlockExpiredPatronOpacActions', 'renew' );
        $issue = AddIssue(
            $renewing_borrower_obj, $item_to_auto_renew->barcode, $ten_days_ahead, undef, $ten_days_before,
            undef, { auto_renew => 1 }
        );
        ( $renewokay, $error ) = CanBookBeRenewed( $renewing_borrower_obj, $issue );
        is( $renewokay, 1,        'Renew, even if renewal is automatic' );
        is( $error, 'auto_renew', 'Can auto renew, BlockExpiredPatronOpacActions=\'renew\' but patron is not expired' );
        $issue->delete;
    };

    subtest "GetLatestAutoRenewDate" => sub {
        plan tests => 5;
        my $item_to_auto_renew = $builder->build_sample_item(
            {
                biblionumber => $biblio->biblionumber,
                library      => $branch,
            }
        );

        my $ten_days_before = dt_from_string->add( days => -10 );
        my $ten_days_ahead  = dt_from_string->add( days =>  10 );
        my $issue           = AddIssue(
            $renewing_borrower_obj, $item_to_auto_renew->barcode, $ten_days_ahead, undef, $ten_days_before,
            undef, { auto_renew => 1 }
        );
        Koha::CirculationRules->set_rules(
            {
                categorycode => undef,
                branchcode   => undef,
                itemtype     => undef,
                rules        => {
                    norenewalbefore                  => '7',
                    no_auto_renewal_after            => '',
                    no_auto_renewal_after_hard_limit => undef,
                }
            }
        );
        my $latest_auto_renew_date = GetLatestAutoRenewDate( $renewing_borrower_obj, $issue );
        is(
            $latest_auto_renew_date, undef,
            'GetLatestAutoRenewDate should return undef if no_auto_renewal_after or no_auto_renewal_after_hard_limit are not defined'
        );
        my $five_days_before = dt_from_string->add( days => -5 );
        Koha::CirculationRules->set_rules(
            {
                categorycode => undef,
                branchcode   => undef,
                itemtype     => undef,
                rules        => {
                    norenewalbefore                  => '10',
                    no_auto_renewal_after            => '5',
                    no_auto_renewal_after_hard_limit => undef,
                }
            }
        );
        $latest_auto_renew_date = GetLatestAutoRenewDate( $renewing_borrower_obj, $issue );
        is(
            $latest_auto_renew_date->truncate( to => 'minute' ),
            $five_days_before->truncate( to => 'minute' ),
            'GetLatestAutoRenewDate should return -5 days if no_auto_renewal_after = 5 and date_due is 10 days before'
        );
        my $five_days_ahead = dt_from_string->add( days => 5 );
        $dbh->do(q{UPDATE circulation_rules SET rule_value = '10' WHERE rule_name = 'norenewalbefore'});
        $dbh->do(q{UPDATE circulation_rules SET rule_value = '15' WHERE rule_name = 'no_auto_renewal_after'});
        $dbh->do(
            q{UPDATE circulation_rules SET rule_value = NULL WHERE rule_name = 'no_auto_renewal_after_hard_limit'});
        Koha::Cache::Memory::Lite->flush();
        Koha::CirculationRules->set_rules(
            {
                categorycode => undef,
                branchcode   => undef,
                itemtype     => undef,
                rules        => {
                    norenewalbefore                  => '10',
                    no_auto_renewal_after            => '15',
                    no_auto_renewal_after_hard_limit => undef,
                }
            }
        );
        $latest_auto_renew_date = GetLatestAutoRenewDate( $renewing_borrower_obj, $issue );
        is(
            $latest_auto_renew_date->truncate( to => 'minute' ),
            $five_days_ahead->truncate( to => 'minute' ),
            'GetLatestAutoRenewDate should return +5 days if no_auto_renewal_after = 15 and date_due is 10 days before'
        );
        my $two_days_ahead = dt_from_string->add( days => 2 );
        Koha::CirculationRules->set_rules(
            {
                categorycode => undef,
                branchcode   => undef,
                itemtype     => undef,
                rules        => {
                    norenewalbefore                  => '10',
                    no_auto_renewal_after            => '',
                    no_auto_renewal_after_hard_limit => dt_from_string->add( days => 2 ),
                }
            }
        );
        $latest_auto_renew_date = GetLatestAutoRenewDate( $renewing_borrower_obj, $issue );
        is(
            $latest_auto_renew_date->truncate( to => 'day' ),
            $two_days_ahead->truncate( to => 'day' ),
            'GetLatestAutoRenewDate should return +2 days if no_auto_renewal_after_hard_limit is defined and not no_auto_renewal_after'
        );
        Koha::CirculationRules->set_rules(
            {
                categorycode => undef,
                branchcode   => undef,
                itemtype     => undef,
                rules        => {
                    norenewalbefore                  => '10',
                    no_auto_renewal_after            => '15',
                    no_auto_renewal_after_hard_limit => dt_from_string->add( days => 2 ),
                }
            }
        );
        $latest_auto_renew_date = GetLatestAutoRenewDate( $renewing_borrower_obj, $issue );
        is(
            $latest_auto_renew_date->truncate( to => 'day' ),
            $two_days_ahead->truncate( to => 'day' ),
            'GetLatestAutoRenewDate should return +2 days if no_auto_renewal_after_hard_limit is < no_auto_renewal_after'
        );

    };

    subtest "auto_renew_final" => sub {
        plan tests => 6;
        my $item_to_auto_renew = $builder->build_sample_item();
        Koha::CirculationRules->set_rules(
            {
                categorycode => undef,
                branchcode   => undef,
                itemtype     => $item_to_auto_renew->itype,
                rules        => {
                    norenewalbefore => undef,
                    renewalsallowed => 1,
                }
            }
        );

        my $ten_days_before = dt_from_string->add( days => -10 );
        my $ten_days_ahead  = dt_from_string->add( days =>  10 );
        my $issue           = AddIssue(
            $renewing_borrower_obj, $item_to_auto_renew->barcode, $ten_days_ahead, undef, $ten_days_before,
            undef, { auto_renew => 1 }
        );
        $issue->renewals_count(0)->store;

        ( $renewokay, $error ) = CanBookBeRenewed( $renewing_borrower_obj, $issue );
        is( $renewokay, 1,                  'Success for auto_renewal' );
        is( $error,     'auto_renew_final', 'Auto renewal allowed, but it is the last one' );

        # Final unseen renewal
        Koha::CirculationRules->set_rules(
            {
                categorycode => undef,
                branchcode   => undef,
                itemtype     => $item_to_auto_renew->itype,
                rules        => {
                    unseen_renewals_allowed => 2,
                    renewalsallowed         => 10,
                }
            }
        );
        t::lib::Mocks::mock_preference( 'UnseenRenewals', 1 );
        $issue->unseen_renewals(1)->renewals_count(1)->store;

        ( $renewokay, $error ) = CanBookBeRenewed( $renewing_borrower_obj, $issue );
        is( $renewokay, 1,                   'Success for auto_renewal' );
        is( $error,     'auto_unseen_final', 'Final unseen renewal reported, not final overall' );

        # Final unseen renewal
        Koha::CirculationRules->set_rules(
            {
                categorycode => undef,
                branchcode   => undef,
                itemtype     => $item_to_auto_renew->itype,
                rules        => {
                    unseen_renewals_allowed => 2,
                    renewalsallowed         => 2,
                }
            }
        );
        ( $renewokay, $error ) = CanBookBeRenewed( $renewing_borrower_obj, $issue );
        is( $renewokay, 1,                  'Success for auto_renewal' );
        is( $error,     'auto_renew_final', 'Final auto renewal reported' );

    };

    # Too many renewals
    # set policy to forbid renewals
    Koha::CirculationRules->set_rules(
        {
            categorycode => undef,
            branchcode   => undef,
            itemtype     => undef,
            rules        => {
                norenewalbefore => undef,
                renewalsallowed => 0,
            }
        }
    );

    ( $renewokay, $error ) = CanBookBeRenewed( $renewing_borrower_obj, $issue_1 );
    is( $renewokay, 0,          'Cannot renew, 0 renewals allowed' );
    is( $error,     'too_many', 'Cannot renew, 0 renewals allowed (returned code is too_many)' );

    # Too many unseen renewals
    Koha::CirculationRules->set_rules(
        {
            categorycode => undef,
            branchcode   => undef,
            itemtype     => undef,
            rules        => {
                unseen_renewals_allowed => 2,
                renewalsallowed         => 10,
            }
        }
    );
    t::lib::Mocks::mock_preference( 'UnseenRenewals', 1 );

    $issue_1->unseen_renewals(2)->store;

    ( $renewokay, $error ) = CanBookBeRenewed( $renewing_borrower_obj, $issue_1 );
    is( $renewokay, 0,            'Cannot renew, 0 unseen renewals allowed' );
    is( $error,     'too_unseen', 'Cannot renew, returned code is too_unseen' );
    Koha::CirculationRules->set_rules(
        {
            categorycode => undef,
            branchcode   => undef,
            itemtype     => undef,
            rules        => {
                norenewalbefore => undef,
                renewalsallowed => 0,
            }
        }
    );
    t::lib::Mocks::mock_preference( 'UnseenRenewals', 0 );

    subtest 'Bug 35612: fee branch context' => sub {
        plan tests => 8;

        my $lib_home   = $builder->build_object( { class => 'Koha::Libraries' } );
        my $lib_hold   = $builder->build_object( { class => 'Koha::Libraries' } );
        my $lib_issue  = $builder->build_object( { class => 'Koha::Libraries' } );
        my $lib_patron = $builder->build_object( { class => 'Koha::Libraries' } );

        my $patron =
            $builder->build_object( { class => 'Koha::Patrons', value => { branchcode => $lib_patron->branchcode } } );

        my $assert_fee_branchcode = sub {
            my ( $fee_type, $circ_control, $lost_control, $hoh, $expected, $label ) = @_;

            t::lib::Mocks::mock_preference( 'CircControl',         $circ_control ) if defined $circ_control;
            t::lib::Mocks::mock_preference( 'HomeOrHoldingBranch', $hoh // 'homebranch' );

            my $item = $builder->build_sample_item();
            $item->homebranch( $lib_home->branchcode )->holdingbranch( $lib_hold->branchcode )->store;

            my $checkout = $builder->build_object(
                {
                    class => 'Koha::Checkouts',
                    value => {
                        itemnumber     => $item->itemnumber,
                        borrowernumber => $patron->borrowernumber,
                        branchcode     => $lib_issue->branchcode,
                        date_due       => dt_from_string()->subtract( days => 1 ),
                    }
                }
            );

            C4::Overdues::UpdateFine(
                {
                    issue_id       => $checkout->issue_id,
                    itemnumber     => $item->itemnumber,
                    borrowernumber => $patron->borrowernumber,
                    amount         => 1,
                    due            => $checkout->date_due,
                }
            );

            my $fine = Koha::Account::Lines->search(
                { issue_id => $checkout->issue_id, debit_type_code => 'OVERDUE' },
                { order_by => { -desc => 'accountlines_id' } }
            )->next;

            ok( $fine, "$label: fine created" );
            is( $fine->branchcode, $expected, "$label: branchcode recorded correctly" );
        };

        $assert_fee_branchcode->(
            'OVERDUE', 'PatronLibrary', undef, undef, $lib_patron->branchcode,
            'OVERDUE CircControl=PatronLibrary'
        );
        $assert_fee_branchcode->(
            'OVERDUE', 'PickupLibrary', undef, undef, $lib_issue->branchcode,
            'OVERDUE CircControl=PickupLibrary'
        );
        $assert_fee_branchcode->(
            'OVERDUE', 'ItemHomeLibrary', undef, 'homebranch', $lib_home->branchcode,
            'OVERDUE ItemHomeLibrary + homebranch'
        );
        $assert_fee_branchcode->(
            'OVERDUE', 'ItemHomeLibrary', undef, 'holdingbranch', $lib_hold->branchcode,
            'OVERDUE ItemHomeLibrary + holdingbranch'
        );

    };

    # Test WhenLostForgiveFine and WhenLostChargeReplacementFee
    t::lib::Mocks::mock_preference( 'WhenLostForgiveFine',          '1' );
    t::lib::Mocks::mock_preference( 'WhenLostChargeReplacementFee', '1' );

    C4::Overdues::UpdateFine(
        {
            issue_id       => $issue_1->id(),
            itemnumber     => $item_1->itemnumber,
            borrowernumber => $renewing_borrower_obj->borrowernumber,
            amount         => 15.00,
            type           => q{},
            due            => Koha::DateUtils::output_pref($datedue)
        }
    );

    my $line = Koha::Account::Lines->search( { borrowernumber => $renewing_borrower_obj->borrowernumber } )->next();
    is( $line->debit_type_code,       'OVERDUE',    'Account line type is OVERDUE' );
    is( $line->status,                'UNRETURNED', 'Account line status is UNRETURNED' );
    is( $line->amountoutstanding + 0, 15,           'Account line amount outstanding is 15.00' );
    is( $line->amount + 0,            15,           'Account line amount is 15.00' );
    is( $line->issue_id,              $issue_1->id, 'Account line issue id matches' );

    my $offset = Koha::Account::Offsets->search( { debit_id => $line->id } )->next();
    is( $offset->type,       'CREATE', 'Account offset type is CREATE' );
    is( $offset->amount + 0, 15,       'Account offset amount is 15.00' );

    t::lib::Mocks::mock_preference( 'WhenLostForgiveFine',          '0' );
    t::lib::Mocks::mock_preference( 'WhenLostChargeReplacementFee', '0' );

    LostItem( $item_1->itemnumber, 'test', 1 );

    $line = Koha::Account::Lines->find( $line->id );
    is( $line->debit_type_code, 'OVERDUE', 'Account type remains as OVERDUE' );
    isnt( $line->status, 'UNRETURNED', 'Account status correctly changed from UNRETURNED to RETURNED' );

    my $item = Koha::Items->find( $item_1->itemnumber );
    ok( !$item->onloan(), "Lost item marked as returned has false onloan value" );
    my $checkout = Koha::Checkouts->find( { itemnumber => $item_1->itemnumber } );
    is( $checkout, undef, 'LostItem called with forced return has checked in the item' );

    my $total_due = $dbh->selectrow_array(
        'SELECT SUM( amountoutstanding ) FROM accountlines WHERE borrowernumber = ?',
        undef, $renewing_borrower_obj->borrowernumber
    );

    is(
        $total_due + 0, 15,
        'Borrower only charged replacement fee with both WhenLostForgiveFine and WhenLostChargeReplacementFee enabled'
    );

    C4::Context->dbh->do("DELETE FROM accountlines");

    C4::Overdues::UpdateFine(
        {
            issue_id       => $issue_2->id(),
            itemnumber     => $item_2->itemnumber,
            borrowernumber => $renewing_borrower_obj->borrowernumber,
            amount         => 15.00,
            type           => q{},
            due            => Koha::DateUtils::output_pref($datedue)
        }
    );

    LostItem( $item_2->itemnumber, 'test', 0 );

    my $item2 = Koha::Items->find( $item_2->itemnumber );
    ok( $item2->onloan(), "Lost item *not* marked as returned has true onloan value" );
    ok(
        Koha::Checkouts->find( { itemnumber => $item_2->itemnumber } ),
        'LostItem called without forced return has checked in the item'
    );

    $total_due = $dbh->selectrow_array(
        'SELECT SUM( amountoutstanding ) FROM accountlines WHERE borrowernumber = ?',
        undef, $renewing_borrower_obj->borrowernumber
    );

    ok(
        $total_due == 15,
        'Borrower only charged fine with both WhenLostForgiveFine and WhenLostChargeReplacementFee disabled'
    );

    my $future = dt_from_string();
    $future->add( days => 7 );
    my $units = C4::Overdues::get_chargeable_units( 'days', $future, $now, $library2->{branchcode} );
    ok( $units == 0, '_get_chargeable_units returns 0 for items not past due date (Bug 12596)' );

    my $manager = $builder->build_object( { class => "Koha::Patrons" } );
    t::lib::Mocks::mock_userenv( { patron => $manager, branchcode => $manager->branchcode } );
    t::lib::Mocks::mock_preference( 'WhenLostChargeReplacementFee', '1' );
    $checkout = Koha::Checkouts->find( { itemnumber => $item_3->itemnumber } );
    LostItem( $item_3->itemnumber, 'test', 0 );
    my $accountline = Koha::Account::Lines->find( { itemnumber => $item_3->itemnumber } );
    is( $accountline->issue_id, $checkout->id, "Issue id added for lost replacement fee charge" );
    is(
        $accountline->description,
        sprintf(
            "%s %s %s",
            $item_3->biblio->title  || '',
            $item_3->barcode        || '',
            $item_3->itemcallnumber || ''
        ),
        "Account line description must not contain 'Lost Items ', but be title, barcode, itemcallnumber"
    );

    t::lib::Mocks::mock_preference( 'FineNoRenewals', 0 );

    # Recalls
    t::lib::Mocks::mock_preference( 'UseRecalls', 'opac' );
    Koha::CirculationRules->set_rules(
        {
            categorycode => undef,
            branchcode   => undef,
            itemtype     => undef,
            rules        => {
                recalls_allowed => 10,
                renewalsallowed => 5,
            },
        }
    );
    my $recall_borrower = $builder->build_object( { class => 'Koha::Patrons' } );
    my $recall_biblio   = $builder->build_sample_biblio();
    my $recall_item1    = $builder->build_sample_item( { biblionumber => $recall_biblio->biblionumber } );
    my $recall_item2    = $builder->build_sample_item( { biblionumber => $recall_biblio->biblionumber } );

    my $recall_issue = AddIssue( $renewing_borrower_obj, $recall_item1->barcode );

    # item-level and this item: renewal not allowed
    my $recall = Koha::Recall->new(
        {
            biblio_id         => $recall_item1->biblionumber,
            item_id           => $recall_item1->itemnumber,
            patron_id         => $recall_borrower->borrowernumber,
            pickup_library_id => $recall_borrower->branchcode,
            item_level        => 1,
        }
    )->store;
    ( $renewokay, $error ) = CanBookBeRenewed( $renewing_borrower_obj, $recall_issue );
    is( $error, 'recalled', 'Cannot renew item that has been recalled' );
    $recall->set_cancelled;

    # biblio-level requested recall: renewal not allowed
    $recall = Koha::Recall->new(
        {
            biblio_id         => $recall_item1->biblionumber,
            item_id           => undef,
            patron_id         => $recall_borrower->borrowernumber,
            pickup_library_id => $recall_borrower->branchcode,
            item_level        => 0,
        }
    )->store;
    ( $renewokay, $error ) = CanBookBeRenewed( $renewing_borrower_obj, $recall_issue );
    is( $error, 'recalled', 'Cannot renew item if biblio is recalled and has no item allocated' );
    $recall->set_cancelled;

    # item-level and not this item: renewal allowed
    $recall = Koha::Recall->new(
        {
            biblio_id         => $recall_item2->biblionumber,
            item_id           => $recall_item2->itemnumber,
            patron_id         => $recall_borrower->borrowernumber,
            pickup_library_id => $recall_borrower->branchcode,
            item_level        => 1,
        }
    )->store;
    ( $renewokay, $error ) = CanBookBeRenewed( $renewing_borrower_obj, $recall_issue );
    is( $renewokay, 1, 'Can renew item if item-level recall on biblio is not on this item' );
    $recall->set_cancelled;

    # biblio-level waiting recall: renewal allowed
    $recall = Koha::Recall->new(
        {
            biblio_id         => $recall_item1->biblionumber,
            item_id           => undef,
            patron_id         => $recall_borrower->borrowernumber,
            pickup_library_id => $recall_borrower->branchcode,
            item_level        => 0,
        }
    )->store;
    $recall->set_waiting( { item => $recall_item1 } );
    ( $renewokay, $error ) = CanBookBeRenewed( $renewing_borrower_obj, $recall_issue );
    is( $renewokay, 1, 'Can renew item if biblio-level recall has already been allocated an item' );
    $recall->set_cancelled;

    # Too much debt
    t::lib::Mocks::mock_preference( 'FineNoRenewals', 1 );
    ( $renewokay, $error ) = CanBookBeRenewed( $renewing_borrower_obj, $issue_1 );
    is( $renewokay, 0,                'Cannot renew, too much debt and FineNoRenewals=1' );
    is( $error,     'too_much_owing', 'Cannot renew, debt not allowed (returned code is too_much_owing)' );

    # AllowFineOverrideRenewing should not affect CanBookBeRenewed behavior
    # The preference only controls whether staff can override in the UI
    t::lib::Mocks::mock_preference( 'AllowFineOverrideRenewing', 1 );
    ( $renewokay, $error ) = CanBookBeRenewed( $renewing_borrower_obj, $issue_1 );
    is( $renewokay, 0,                'Cannot renew, too much debt even with AllowFineOverrideRenewing enabled' );
    is( $error,     'too_much_owing', 'Error code still too_much_owing with AllowFineOverrideRenewing enabled' );

    t::lib::Mocks::mock_preference( 'AllowFineOverrideRenewing', 0 );
    ( $renewokay, $error ) = CanBookBeRenewed( $renewing_borrower_obj, $issue_1 );
    is( $renewokay, 0,                'Cannot renew, too much debt with AllowFineOverrideRenewing disabled' );
    is( $error,     'too_much_owing', 'Error code still too_much_owing with AllowFineOverrideRenewing disabled' );

    C4::Context->dbh->do("DELETE FROM accountlines");
};

subtest "CanBookBeRenewed | bookings" => sub {
    plan tests => 10;

    my $schema = Koha::Database->schema;
    $schema->storage->txn_begin;

    t::lib::Mocks::mock_preference( 'ManualRenewalPeriodBase', 'date_due' );
    t::lib::Mocks::mock_preference( 'ChildNeedsGuarantor',     0 );

    my $renewing_patron = $builder->build_object( { class => 'Koha::Patrons' } );
    my $booked_patron   = $builder->build_object( { class => 'Koha::Patrons' } );
    my $item            = $builder->build_sample_item( { bookable => 1 } );
    my $pickup_library  = $builder->build_object( { class => 'Koha::Libraries' } );

    # issue
    my $issue   = AddIssue( $renewing_patron, $item->barcode );
    my $datedue = dt_from_string( $issue->date_due() );
    is( defined $issue->date_due(), 1, "Item checked out, due date: " . $issue->date_due() );

    # item-level booking
    my $booking = Koha::Booking->new(
        {
            patron_id         => $booked_patron->borrowernumber,
            pickup_library_id => $pickup_library->branchcode,
            item_id           => $item->itemnumber,
            biblio_id         => $item->biblio->biblionumber,
            start_date        => $datedue->clone()->add( days => 2 ),
            end_date          => $datedue->clone()->add( days => 10 ),
        }
    )->store();

    # Proposed renewal would encroach on booking
    my ( $renewok, $error ) = CanBookBeRenewed( $renewing_patron, $issue, 0 );
    is( $renewok, 0,        "Renewal not allowed as it would mean the item was not returned before the next booking" );
    is( $error,   'booked', "Error is 'booked'" );

    # Renewing patron has their own booking satisfied by this checkout;
    # the renewal still must not run into the next booking for the item
    $booking->delete();

    my $own_booking = $builder->build_object(
        {
            class => 'Koha::Bookings',
            value => {
                patron_id         => $renewing_patron->borrowernumber,
                pickup_library_id => $pickup_library->branchcode,
                item_id           => $item->itemnumber,
                biblio_id         => $item->biblio->biblionumber,
                start_date        => dt_from_string()->subtract( days => 1 ),
                end_date          => $datedue->clone(),
                status            => 'issued',
            }
        }
    );
    $issue->booking_id( $own_booking->booking_id )->store();
    $issue->discard_changes;

    my $next_booking = $builder->build_object(
        {
            class => 'Koha::Bookings',
            value => {
                patron_id         => $booked_patron->borrowernumber,
                pickup_library_id => $pickup_library->branchcode,
                item_id           => $item->itemnumber,
                biblio_id         => $item->biblio->biblionumber,
                start_date        => $datedue->clone()->add( days => 2 ),
                end_date          => $datedue->clone()->add( days => 10 ),
                status            => 'new',
            }
        }
    );

    # Calculated renewal due date (date_due + renewal period) runs into the next booking
    ( $renewok, $error ) = CanBookBeRenewed( $renewing_patron, $issue, 0 );
    is( $renewok, 0,        "Renewal with own booking not allowed when it would run into the next booking" );
    is( $error,   'booked', "Error is 'booked'" );

    # An explicitly requested due date is checked instead of the calculated one
    ( $renewok, $error ) = CanBookBeRenewed(
        $renewing_patron, $issue, 0, undef,
        $datedue->clone()->add( days => 3 )
    );
    is( $renewok, 0,        "Requested due date running into the next booking is refused" );
    is( $error,   'booked', "Error is 'booked'" );

    ( $renewok, $error ) = CanBookBeRenewed(
        $renewing_patron, $issue, 0, undef,
        $datedue->clone()->add( days => 1 )
    );
    is( $renewok, 1, "Requested due date clear of the next booking is allowed" );

    # Extending the own booking must leave its trail period clear of the next booking,
    # using the rules of its pickup library
    Koha::CirculationRules->set_rule(
        {
            branchcode => $pickup_library->branchcode,
            itemtype   => $item->effective_itemtype,
            rule_name  => 'bookings_trail_period',
            rule_value => 1,
        }
    );

    ( $renewok, $error ) = CanBookBeRenewed(
        $renewing_patron, $issue, 0, undef,
        $datedue->clone()->add( days => 1 )
    );
    is( $renewok, 0,        "Requested due date whose trail period runs into the next booking is refused" );
    is( $error,   'booked', "Error is 'booked'" );

    $schema->storage->txn_rollback;
};

subtest "CanBookBeRenewed | future holds" => sub {
    plan tests => 6;

    $schema->storage->txn_begin;
    t::lib::Mocks::mock_preference( 'ConfirmFutureHolds',       3 );
    t::lib::Mocks::mock_preference( 'FutureHoldsBlockRenewals', 1 );

    Koha::CirculationRules->set_rules(
        {
            categorycode => undef, branchcode => undef, itemtype => undef,
            rules        => { renewalsallowed => 1, renewalperiod => 7 },
        }
    );

    my $future_date = DateTime->today->add( days => 2 );
    my $patron1     = $builder->build_object( { class => 'Koha::Patrons' } );
    my $patron2     = $builder->build_object( { class => 'Koha::Patrons' } );
    my $item        = $builder->build_sample_item;
    my $library     = $builder->build_object( { class => 'Koha::Libraries' } );
    my $issue       = AddIssue( $patron1, $item->barcode );                       # not mangling userenv here
    my $reserve_id  = AddReserve(
        {
            branchcode   => $library->branchcode, borrowernumber => $patron2->id,
            biblionumber => $item->biblionumber,  itemnumber     => $item->id, reservation_date => $future_date
        }
    );
    my $hold = Koha::Holds->find($reserve_id);

    # Future hold should block renewal
    my ( $renewok, $error ) = CanBookBeRenewed( $patron1, $issue, 0 );
    is( $renewok, 0,            'Cannot be renewed due to future hold' );
    is( $error,   'on_reserve', 'Check error message' );

    # Move hold past 3 days limit so should be renewable
    $hold->reservedate( $future_date->add( days => 2 ) )->store;
    ( $renewok, $error ) = CanBookBeRenewed( $patron1, $issue, 0 );
    is( $renewok, 1,     'Can be renewed when reservedate is too far' );
    is( $error,   undef, 'No error message' );

    # Skip future holds for renewals
    t::lib::Mocks::mock_preference( 'FutureHoldsBlockRenewals', 0 );
    $hold->reservedate( DateTime->today->add( days => 2 ) )->store;
    ( $renewok, $error ) = CanBookBeRenewed( $patron1, $issue, 0 );
    is( $renewok, 1,     'Can be renewed when future holds are skipped' );
    is( $error,   undef, 'No error message 2' );

    t::lib::Mocks::mock_preference( 'ConfirmFutureHolds',       0 );
    t::lib::Mocks::mock_preference( 'FutureHoldsBlockRenewals', 0 );
    $schema->storage->txn_rollback;
};

subtest "GetUpcomingDueIssues" => sub {
    plan tests => 12;

    my $branch = $library2->{branchcode};

    #Create another record
    my $biblio2 = $builder->build_sample_biblio();

    #Create third item
    my $item_1 = Koha::Items->find($reused_itemnumber_1);
    my $item_2 = Koha::Items->find($reused_itemnumber_2);
    my $item_3 = $builder->build_sample_item(
        {
            biblionumber => $biblio2->biblionumber,
            library      => $branch,
            itype        => $itemtype,
        }
    );

    # Create a borrower
    my %a_borrower_data = (
        firstname    => 'Fridolyn',
        surname      => 'SOMERS',
        categorycode => $patron_category->{categorycode},
        branchcode   => $branch,
    );

    my $a_borrower_borrowernumber = Koha::Patron->new( \%a_borrower_data )->store->borrowernumber;
    my $a_borrower                = Koha::Patrons->find($a_borrower_borrowernumber);

    my $yesterday      = DateTime->today( time_zone => C4::Context->tz() )->add( days => -1 );
    my $two_days_ahead = DateTime->today( time_zone => C4::Context->tz() )->add( days =>  2 );
    my $today          = DateTime->today( time_zone => C4::Context->tz() );

    my $issue    = AddIssue( $a_borrower, $item_1->barcode, $yesterday );
    my $datedue  = dt_from_string( $issue->date_due() );
    my $issue_2  = AddIssue( $a_borrower, $item_2->barcode, $two_days_ahead );
    my $datedue2 = dt_from_string( $issue->date_due() );

    my $upcoming_dues;

    # GetUpcomingDueIssues tests
    for my $i ( 0 .. 1 ) {
        $upcoming_dues = C4::Circulation::GetUpcomingDueIssues( { days_in_advance => $i } );
        is( scalar(@$upcoming_dues), 0, "No items due in less than one day ($i days in advance)" );
    }

    #days_in_advance needs to be inclusive, so 1 matches items due tomorrow, 0 items due today etc.
    $upcoming_dues = C4::Circulation::GetUpcomingDueIssues( { days_in_advance => 2 } );
    is( scalar(@$upcoming_dues), 1, "Only one item due in 2 days or less" );

    for my $i ( 3 .. 5 ) {
        $upcoming_dues = C4::Circulation::GetUpcomingDueIssues( { days_in_advance => $i } );
        is(
            scalar(@$upcoming_dues), 1,
            "Bug 9362: Only one item due in more than 2 days ($i days in advance)"
        );
    }

    # Bug 11218 - Due notices not generated - GetUpcomingDueIssues needs to select due today items as well

    my $issue3 = AddIssue( $a_borrower, $item_3->barcode, $today );

    $upcoming_dues = C4::Circulation::GetUpcomingDueIssues( { days_in_advance => -1 } );
    is( scalar(@$upcoming_dues), 0, "Overdues can not be selected" );

    $upcoming_dues = C4::Circulation::GetUpcomingDueIssues( { days_in_advance => 0 } );
    is( scalar(@$upcoming_dues), 1, "1 item is due today" );

    $upcoming_dues = C4::Circulation::GetUpcomingDueIssues( { days_in_advance => 1 } );
    is( scalar(@$upcoming_dues), 1, "1 item is due today, none tomorrow" );

    $upcoming_dues = C4::Circulation::GetUpcomingDueIssues( { days_in_advance => 2 } );
    is( scalar(@$upcoming_dues), 2, "2 items are due within 2 days" );

    $upcoming_dues = C4::Circulation::GetUpcomingDueIssues( { days_in_advance => 3 } );
    is( scalar(@$upcoming_dues), 2, "2 items are due within 2 days" );

    $upcoming_dues = C4::Circulation::GetUpcomingDueIssues();
    is( scalar(@$upcoming_dues), 2, "days_in_advance is 7 in GetUpcomingDueIssues if not provided" );

};

subtest "Bug 13841 - Do not create new 0 amount fines" => sub {
    my $branch = $library2->{branchcode};

    my $biblio = $builder->build_sample_biblio();

    #Create third item
    my $item = $builder->build_sample_item(
        {
            biblionumber => $biblio->biblionumber,
            library      => $branch,
            itype        => $itemtype,
        }
    );

    # Create a borrower
    my %a_borrower_data = (
        firstname    => 'Kyle',
        surname      => 'Hall',
        categorycode => $patron_category->{categorycode},
        branchcode   => $branch,
    );

    my $borrowernumber = Koha::Patron->new( \%a_borrower_data )->store->borrowernumber;

    my $borrower = Koha::Patrons->find($borrowernumber);
    my $issue    = AddIssue( $borrower, $item->barcode );
    UpdateFine(
        {
            issue_id       => $issue->id(),
            itemnumber     => $item->itemnumber,
            borrowernumber => $borrowernumber,
            amount         => 0,
            type           => q{}
        }
    );

    my $hr = $dbh->selectrow_hashref(
        q{SELECT COUNT(*) AS count FROM accountlines WHERE borrowernumber = ? AND itemnumber = ?}, undef,
        $borrowernumber,                                                                           $item->itemnumber
    );
    my $count = $hr->{count};

    is( $count, 0, "Calling UpdateFine on non-existent fine with an amount of 0 does not result in an empty fine" );
};

subtest "AllowRenewalIfOtherItemsAvailable tests" => sub {
    plan tests => 13;
    my $biblio = $builder->build_sample_biblio();
    my $item_1 = $builder->build_sample_item(
        {
            biblionumber => $biblio->biblionumber,
            library      => $library2->{branchcode},
        }
    );
    my $item_2 = $builder->build_sample_item(
        {
            biblionumber => $biblio->biblionumber,
            library      => $library2->{branchcode},
            itype        => $item_1->effective_itemtype,
        }
    );

    Koha::CirculationRules->set_rules(
        {
            categorycode => undef,
            itemtype     => $item_1->effective_itemtype,
            branchcode   => undef,
            rules        => {
                reservesallowed  => 25,
                holds_per_record => 25,
                issuelength      => 14,
                lengthunit       => 'days',
                renewalsallowed  => 1,
                renewalperiod    => 7,
                norenewalbefore  => undef,
                auto_renew       => 0,
                fine             => .10,
                chargeperiod     => 1,
                maxissueqty      => 20
            }
        }
    );

    my $borrower1 = $builder->build_object(
        {
            class => 'Koha::Patrons',
            value => {
                firstname    => 'Kyle',
                surname      => 'Hall',
                categorycode => $patron_category->{categorycode},
                branchcode   => $library2->{branchcode},
            }
        }
    );

    my $borrowernumber2 = $builder->build_object(
        {
            class => 'Koha::Patrons',
            value => {
                firstname    => 'Chelsea',
                surname      => 'Hall',
                categorycode => $patron_category->{categorycode},
                branchcode   => $library2->{branchcode},

            }
        }
    )->borrowernumber;

    my $patron_category_2 = $builder->build(
        {
            source => 'Category',
            value  => {
                category_type                 => 'P',
                enrolmentfee                  => 0,
                BlockExpiredPatronOpacActions => 'follow_syspref_BlockExpiredPatronOpacActions',
            }
        }
    );

    my $borrowernumber3 = $builder->build_object(
        {
            class => 'Koha::Patrons',
            value => {
                firstname    => 'Carnegie',
                surname      => 'Hall',
                categorycode => $patron_category_2->{categorycode},
                branchcode   => $library2->{branchcode},
            }
        }
    )->borrowernumber;

    my $issue = AddIssue( $borrower1, $item_1->barcode );

    my ( $renewokay, $error ) = CanBookBeRenewed( $borrower1, $issue );
    is( $renewokay, 1, 'Bug 14337 - Verify the borrower can renew with no hold on the record' );

    AddReserve(
        {
            branchcode     => $library2->{branchcode},
            borrowernumber => $borrowernumber2,
            biblionumber   => $biblio->biblionumber,
            priority       => 1,
        }
    );

    Koha::CirculationRules->set_rules(
        {
            categorycode => undef,
            itemtype     => $item_1->effective_itemtype,
            branchcode   => undef,
            rules        => {
                onshelfholds => 0,
            }
        }
    );
    t::lib::Mocks::mock_preference( 'AllowRenewalIfOtherItemsAvailable', 0 );
    ( $renewokay, $error ) = CanBookBeRenewed( $borrower1, $issue );
    is(
        $renewokay, 0,
        'Bug 14337 - Verify the borrower cannot renew with a hold on the record if AllowRenewalIfOtherItemsAvailable and onshelfholds are disabled'
    );

    t::lib::Mocks::mock_preference( 'AllowRenewalIfOtherItemsAvailable', 1 );
    ( $renewokay, $error ) = CanBookBeRenewed( $borrower1, $issue );
    is(
        $renewokay, 0,
        'Bug 14337 - Verify the borrower cannot renew with a hold on the record if AllowRenewalIfOtherItemsAvailable is enabled and onshelfholds is disabled'
    );

    Koha::CirculationRules->set_rules(
        {
            categorycode => undef,
            itemtype     => $item_1->effective_itemtype,
            branchcode   => undef,
            rules        => {
                onshelfholds => 1,
            }
        }
    );
    t::lib::Mocks::mock_preference( 'AllowRenewalIfOtherItemsAvailable', 0 );
    ( $renewokay, $error ) = CanBookBeRenewed( $borrower1, $issue );
    is(
        $renewokay, 0,
        'Bug 14337 - Verify the borrower cannot renew with a hold on the record if AllowRenewalIfOtherItemsAvailable is disabled and onshelfhold is enabled'
    );

    t::lib::Mocks::mock_preference( 'AllowRenewalIfOtherItemsAvailable', 1 );
    ( $renewokay, $error ) = CanBookBeRenewed( $borrower1, $issue );
    is(
        $renewokay, 1,
        'Bug 14337 - Verify the borrower can renew with a hold on the record if AllowRenewalIfOtherItemsAvailable and onshelfhold are enabled'
    );

    AddReserve(
        {
            branchcode     => $library2->{branchcode},
            borrowernumber => $borrowernumber3,
            biblionumber   => $biblio->biblionumber,
            priority       => 1,
        }
    );

    ( $renewokay, $error ) = CanBookBeRenewed( $borrower1, $issue );
    is(
        $renewokay, 0,
        'Verify the borrower cannot renew with 2 holds on the record if AllowRenewalIfOtherItemsAvailable and onshelfhold are enabled and one other item on record'
    );

    my $item_3 = $builder->build_sample_item(
        {
            biblionumber => $biblio->biblionumber,
            library      => $library2->{branchcode},
            itype        => $item_1->effective_itemtype,
        }
    );

    ( $renewokay, $error ) = CanBookBeRenewed( $borrower1, $issue );
    is(
        $renewokay, 1,
        'Verify the borrower cannot renew with 2 holds on the record if AllowRenewalIfOtherItemsAvailable and onshelfhold are enabled and two other items on record'
    );

    Koha::CirculationRules->set_rules(
        {
            categorycode => $patron_category_2->{categorycode},
            itemtype     => $item_1->effective_itemtype,
            branchcode   => undef,
            rules        => {
                reservesallowed => 0,
            }
        }
    );

    ( $renewokay, $error ) = CanBookBeRenewed( $borrower1, $issue );
    is(
        $renewokay, 0,
        'Verify the borrower cannot renew with 2 holds on the record, but only one of those holds can be filled when AllowRenewalIfOtherItemsAvailable and onshelfhold are enabled and two other items on record'
    );

    Koha::CirculationRules->set_rules(
        {
            categorycode => $patron_category_2->{categorycode},
            itemtype     => $item_1->effective_itemtype,
            branchcode   => undef,
            rules        => {
                reservesallowed => 25,
            }
        }
    );

    # Setting item not checked out to be not for loan but holdable
    $item_2->notforloan(-1)->store;

    ( $renewokay, $error ) = CanBookBeRenewed( $borrower1, $issue );
    is(
        $renewokay, 0,
        'Bug 14337 - Verify the borrower can not renew with a hold on the record if AllowRenewalIfOtherItemsAvailable is enabled but the only available item is notforloan'
    );

    my $mock_circ = Test::MockModule->new("C4::Circulation");
    $mock_circ->mock(
        CanItemBeReserved => sub {
            warn "Checked";
            return { status => 'no' };
        }
    );

    $item_2->notforloan(0)->store;
    $item_3->notforloan(1)->store;

    # Two items total, one item available, one issued, two holds on record

    warnings_are {
        ( $renewokay, $error ) = CanBookBeRenewed( $borrower1, $issue );
    }
    [], "CanItemBeReserved not called when there are more possible holds than available items";
    is( $renewokay, 0, 'Borrower cannot renew when there are more holds than available items' );

    $item_3 = $builder->build_sample_item(
        {
            biblionumber => $biblio->biblionumber,
            library      => $library2->{branchcode},
            itype        => $item_1->effective_itemtype,
        }
    );

    Koha::CirculationRules->set_rules(
        {
            categorycode => undef,
            itemtype     => $item_1->effective_itemtype,
            branchcode   => undef,
            rules        => {
                reservesallowed => 0,
            }
        }
    );

    warnings_are {
        ( $renewokay, $error ) = CanBookBeRenewed( $borrower1, $issue );
    }
    [ "Checked", "Checked" ],
        "CanItemBeReserved only called once per available item if it returns a negative result for all items for a borrower";
    is( $renewokay, 0, 'Borrower cannot renew when there are more holds than available items' );

};

{
    # Don't allow renewing onsite checkout
    my $branch = $library->{branchcode};

    #Create another record
    my $biblio = $builder->build_sample_biblio();

    my $item = $builder->build_sample_item(
        {
            biblionumber => $biblio->biblionumber,
            library      => $branch,
            itype        => $itemtype,
        }
    );

    my $borrower = $builder->build_object(
        {
            class => 'Koha::Patrons',
            value => {
                firstname    => 'fn',
                surname      => 'dn',
                categorycode => $patron_category->{categorycode},
                branchcode   => $branch,
            }
        }
    );

    my $issue = AddIssue( $borrower, $item->barcode, undef, undef, undef, undef, { onsite_checkout => 1 } );
    my ( $renewed, $error ) = CanBookBeRenewed( $borrower, $issue );
    is( $renewed, 0,               'CanBookBeRenewed should not allow to renew on-site checkout' );
    is( $error, 'onsite_checkout', 'A correct error code should be returned by CanBookBeRenewed for on-site checkout' );
}

{
    my $library = $builder->build( { source => 'Branch' } );

    my $biblio = $builder->build_sample_biblio();

    my $item = $builder->build_sample_item(
        {
            biblionumber => $biblio->biblionumber,
            library      => $library->{branchcode},
            itype        => $itemtype,
        }
    );
    my $patron = $builder->build_object(
        {
            class => 'Koha::Patrons',
            value => { branchcode => $library->{branchcode}, categorycode => $patron_category->{categorycode} }
        }
    );

    my $issue = AddIssue( $patron, $item->barcode );
    UpdateFine(
        {
            issue_id       => $issue->id,
            itemnumber     => $item->itemnumber,
            borrowernumber => $patron->borrowernumber,
            amount         => 1,
            type           => q{}
        }
    );
    UpdateFine(
        {
            issue_id       => $issue->id,
            itemnumber     => $item->itemnumber,
            borrowernumber => $patron->borrowernumber,
            amount         => 2,
            type           => q{}
        }
    );
    is(
        Koha::Account::Lines->search( { issue_id => $issue->id } )->count, 1,
        'UpdateFine should not create a new accountline when updating an existing fine'
    );
}

subtest 'CanBookBeIssued & AllowReturnToBranch' => sub {
    plan tests => 27;

    my $homebranch    = $builder->build( { source => 'Branch' } );
    my $holdingbranch = $builder->build( { source => 'Branch' } );
    my $otherbranch   = $builder->build( { source => 'Branch' } );
    my $patron_1      = $builder->build_object(
        { class => 'Koha::Patrons', value => { categorycode => $patron_category->{categorycode} } } );
    my $patron_2 = $builder->build_object(
        { class => 'Koha::Patrons', value => { categorycode => $patron_category->{categorycode} } } );

    my $item = $builder->build_sample_item(
        {
            homebranch    => $homebranch->{branchcode},
            holdingbranch => $holdingbranch->{branchcode},
        }
    );
    Koha::CirculationRules->set_rules(
        {
            categorycode => undef,
            itemtype     => $item->effective_itemtype,
            branchcode   => undef,
            rules        => {
                reservesallowed => 25,
                issuelength     => 14,
                lengthunit      => 'days',
                renewalsallowed => 1,
                renewalperiod   => 7,
                norenewalbefore => undef,
                auto_renew      => 0,
                fine            => .10,
                chargeperiod    => 1,
                maxissueqty     => 20
            }
        }
    );

    set_userenv($holdingbranch);

    my $issue = AddIssue( $patron_1, $item->barcode );
    is( ref($issue), 'Koha::Checkout', 'AddIssue should return a Koha::Checkout object' );

    my ( $error, $question, $alerts );

    # AllowReturnToBranch == anywhere
    t::lib::Mocks::mock_preference( 'AllowReturnToBranch', 'anywhere' );
    ## Test that unknown barcodes don't generate internal server errors
    set_userenv($homebranch);
    ( $error, $question, $alerts ) = CanBookBeIssued( $patron_2, 'KohaIsAwesome' );
    ok( $error->{UNKNOWN_BARCODE}, '"KohaIsAwesome" is not a valid barcode as expected.' );
    ( $error, $question, $alerts ) = CanBookBeIssued( $patron_2, undef );
    ok( $error->{UNKNOWN_BARCODE}, 'undef is not a valid barcode as expected.' );
    ( $error, $question, $alerts ) = CanBookBeIssued( $patron_2, '' );
    ok( $error->{UNKNOWN_BARCODE}, '"" is not a valid barcode as expected.' );
    ## Can be issued from homebranch
    set_userenv($homebranch);
    ( $error, $question, $alerts ) = CanBookBeIssued( $patron_2, $item->barcode );
    is(
        keys(%$error) + keys(%$alerts), 0,
        'There should not be any errors or alerts (impossible)' . str( $error, $question, $alerts )
    );
    ( $error, $question, $alerts ) = CanBookBeIssued( $patron_2, undef, undef, 0, 0, { item => $item } );
    is(
        keys(%$error) + keys(%$alerts), 0,
        'There should not be any errors or alerts (impossible) when passing a valid item object rather than a barcode'
            . str( $error, $question, $alerts )
    );
    is( exists $question->{ISSUED_TO_ANOTHER}, 1, 'ISSUED_TO_ANOTHER must be set' );
    ## Can be issued from holdingbranch
    set_userenv($holdingbranch);
    ( $error, $question, $alerts ) = CanBookBeIssued( $patron_2, $item->barcode );
    is(
        keys(%$error) + keys(%$alerts), 0,
        'There should not be any errors or alerts (impossible)' . str( $error, $question, $alerts )
    );
    is( exists $question->{ISSUED_TO_ANOTHER}, 1, 'ISSUED_TO_ANOTHER must be set' );
    ## Can be issued from another branch
    ( $error, $question, $alerts ) = CanBookBeIssued( $patron_2, $item->barcode );
    is(
        keys(%$error) + keys(%$alerts), 0,
        'There should not be any errors or alerts (impossible)' . str( $error, $question, $alerts )
    );
    is( exists $question->{ISSUED_TO_ANOTHER}, 1, 'ISSUED_TO_ANOTHER must be set' );

    # AllowReturnToBranch == holdingbranch
    t::lib::Mocks::mock_preference( 'AllowReturnToBranch', 'holdingbranch' );
    ## Cannot be issued from homebranch
    set_userenv($homebranch);
    ( $error, $question, $alerts ) = CanBookBeIssued( $patron_2, $item->barcode );
    is(
        keys(%$question) + keys(%$alerts), 0,
        'There should not be any errors or alerts (impossible)' . str( $error, $question, $alerts )
    );
    is( exists $error->{RETURN_IMPOSSIBLE}, 1,                            'RETURN_IMPOSSIBLE must be set' );
    is( $error->{branch_to_return},         $holdingbranch->{branchcode}, 'branch_to_return matched holdingbranch' );
    ## Can be issued from holdinbranch
    set_userenv($holdingbranch);
    ( $error, $question, $alerts ) = CanBookBeIssued( $patron_2, $item->barcode );
    is(
        keys(%$error) + keys(%$alerts), 0,
        'There should not be any errors or alerts (impossible)' . str( $error, $question, $alerts )
    );
    is( exists $question->{ISSUED_TO_ANOTHER}, 1, 'ISSUED_TO_ANOTHER must be set' );
    ## Cannot be issued from another branch
    set_userenv($otherbranch);
    ( $error, $question, $alerts ) = CanBookBeIssued( $patron_2, $item->barcode );
    is(
        keys(%$question) + keys(%$alerts), 0,
        'There should not be any errors or alerts (impossible)' . str( $error, $question, $alerts )
    );
    is( exists $error->{RETURN_IMPOSSIBLE}, 1,                            'RETURN_IMPOSSIBLE must be set' );
    is( $error->{branch_to_return},         $holdingbranch->{branchcode}, 'branch_to_return matches holdingbranch' );

    # AllowReturnToBranch == homebranch
    t::lib::Mocks::mock_preference( 'AllowReturnToBranch', 'homebranch' );
    ## Can be issued from holdinbranch
    set_userenv($homebranch);
    ( $error, $question, $alerts ) = CanBookBeIssued( $patron_2, $item->barcode );
    is(
        keys(%$error) + keys(%$alerts), 0,
        'There should not be any errors or alerts (impossible)' . str( $error, $question, $alerts )
    );
    is( exists $question->{ISSUED_TO_ANOTHER}, 1, 'ISSUED_TO_ANOTHER must be set' );
    ## Cannot be issued from holdinbranch
    set_userenv($holdingbranch);
    ( $error, $question, $alerts ) = CanBookBeIssued( $patron_2, $item->barcode );
    is(
        keys(%$question) + keys(%$alerts), 0,
        'There should not be any errors or alerts (impossible)' . str( $error, $question, $alerts )
    );
    is( exists $error->{RETURN_IMPOSSIBLE}, 1,                         'RETURN_IMPOSSIBLE must be set' );
    is( $error->{branch_to_return},         $homebranch->{branchcode}, 'branch_to_return matches homebranch' );
    ## Cannot be issued from holdinbranch
    set_userenv($otherbranch);
    ( $error, $question, $alerts ) = CanBookBeIssued( $patron_2, $item->barcode );
    is(
        keys(%$question) + keys(%$alerts), 0,
        'There should not be any errors or alerts (impossible)' . str( $error, $question, $alerts )
    );
    is( exists $error->{RETURN_IMPOSSIBLE}, 1,                         'RETURN_IMPOSSIBLE must be set' );
    is( $error->{branch_to_return},         $homebranch->{branchcode}, 'branch_to_return matches homebranch' );

    # TODO t::lib::Mocks::mock_preference('AllowReturnToBranch', 'homeorholdingbranch');
};

subtest 'AddIssue & AllowReturnToBranch' => sub {
    plan tests => 9;

    my $homebranch    = $builder->build( { source => 'Branch' } );
    my $holdingbranch = $builder->build( { source => 'Branch' } );
    my $otherbranch   = $builder->build( { source => 'Branch' } );

    my $patron_1 = $builder->build_object(
        {
            class => 'Koha::Patrons',
            value => { categorycode => $patron_category->{categorycode} }
        }
    );

    my $patron_2 = $builder->build_object(
        {
            class => 'Koha::Patrons',
            value => { categorycode => $patron_category->{categorycode} }
        }
    );

    my $item = $builder->build_sample_item(
        {
            homebranch    => $homebranch->{branchcode},
            holdingbranch => $holdingbranch->{branchcode},
        }
    );

    set_userenv($holdingbranch);

    my $ref_issue = 'Koha::Checkout';
    my $issue     = AddIssue( $patron_1, $item->barcode );

    my ( $error, $question, $alerts );

    # AllowReturnToBranch == homebranch
    t::lib::Mocks::mock_preference( 'AllowReturnToBranch', 'anywhere' );
    ## Can be issued from homebranch
    set_userenv($homebranch);
    is(
        ref( AddIssue( $patron_2, $item->barcode ) ), $ref_issue,
        'AllowReturnToBranch - anywhere | Can be issued from homebranch'
    );
    set_userenv($holdingbranch);
    AddIssue( $patron_1, $item->barcode );    # Reinsert the original issue
    ## Can be issued from holdinbranch
    set_userenv($holdingbranch);
    is(
        ref( AddIssue( $patron_2, $item->barcode ) ), $ref_issue,
        'AllowReturnToBranch - anywhere | Can be issued from holdingbranch'
    );
    set_userenv($holdingbranch);
    AddIssue( $patron_1, $item->barcode );    # Reinsert the original issue
    ## Can be issued from another branch
    set_userenv($otherbranch);
    is(
        ref( AddIssue( $patron_2, $item->barcode ) ), $ref_issue,
        'AllowReturnToBranch - anywhere | Can be issued from otherbranch'
    );
    set_userenv($holdingbranch);
    AddIssue( $patron_1, $item->barcode );    # Reinsert the original issue

    # AllowReturnToBranch == holdinbranch
    t::lib::Mocks::mock_preference( 'AllowReturnToBranch', 'holdingbranch' );
    ## Cannot be issued from homebranch
    set_userenv($homebranch);
    is(
        ref( AddIssue( $patron_2, $item->barcode ) ), '',
        'AllowReturnToBranch - holdingbranch | Cannot be issued from homebranch'
    );
    ## Can be issued from holdingbranch
    set_userenv($holdingbranch);
    is(
        ref( AddIssue( $patron_2, $item->barcode ) ), $ref_issue,
        'AllowReturnToBranch - holdingbranch | Can be issued from holdingbranch'
    );
    set_userenv($holdingbranch);
    AddIssue( $patron_1, $item->barcode );    # Reinsert the original issue
    ## Cannot be issued from another branch
    set_userenv($otherbranch);
    is(
        ref( AddIssue( $patron_2, $item->barcode ) ), '',
        'AllowReturnToBranch - holdingbranch | Cannot be issued from otherbranch'
    );

    # AllowReturnToBranch == homebranch
    t::lib::Mocks::mock_preference( 'AllowReturnToBranch', 'homebranch' );
    ## Can be issued from homebranch
    set_userenv($homebranch);
    is(
        ref( AddIssue( $patron_2, $item->barcode ) ), $ref_issue,
        'AllowReturnToBranch - homebranch | Can be issued from homebranch'
    );
    AddIssue( $patron_1, $item->barcode );    # Re-issue to patron 1
    ## Cannot be issued from holdinbranch
    set_userenv($holdingbranch);
    is(
        ref( AddIssue( $patron_2, $item->barcode ) ), '',
        'AllowReturnToBranch - homebranch | Cannot be issued from holdingbranch'
    );
    ## Cannot be issued from another branch
    set_userenv($otherbranch);
    is(
        ref( AddIssue( $patron_2, $item->barcode ) ), '',
        'AllowReturnToBranch - homebranch | Cannot be issued from otherbranch'
    );

    # TODO t::lib::Mocks::mock_preference('AllowReturnToBranch', 'homeorholdingbranch');
};

subtest 'AddIssue | recalls' => sub {
    plan tests => 3;

    t::lib::Mocks::mock_preference( "UseRecalls",        'opac' );
    t::lib::Mocks::mock_preference( "item-level_itypes", 1 );
    my $patron1 = $builder->build_object( { class => 'Koha::Patrons' } );
    my $patron2 = $builder->build_object( { class => 'Koha::Patrons' } );
    my $item    = $builder->build_sample_item;
    Koha::CirculationRules->set_rules(
        {
            branchcode   => undef,
            itemtype     => undef,
            categorycode => undef,
            rules        => {
                recalls_allowed => 10,
            },
        }
    );

    # checking out item that they have recalled
    my $recall1 = Koha::Recall->new(
        {
            patron_id         => $patron1->borrowernumber,
            biblio_id         => $item->biblionumber,
            item_id           => $item->itemnumber,
            item_level        => 1,
            pickup_library_id => $patron1->branchcode,
        }
    )->store;
    AddIssue( $patron1, $item->barcode, undef, undef, undef, undef, { recall_id => $recall1->id } );
    $recall1 = Koha::Recalls->find( $recall1->id );
    is( $recall1->fulfilled, 1, 'Recall was fulfilled when patron checked out item' );
    AddReturn( $item->barcode, $item->homebranch );

    # this item is has a recall request. cancel recall
    my $recall2 = Koha::Recall->new(
        {
            patron_id         => $patron2->borrowernumber,
            biblio_id         => $item->biblionumber,
            item_id           => $item->itemnumber,
            item_level        => 1,
            pickup_library_id => $patron2->branchcode,
        }
    )->store;
    AddIssue(
        $patron1, $item->barcode, undef, undef, undef, undef,
        { recall_id => $recall2->id, cancel_recall => 'cancel' }
    );
    $recall2 = Koha::Recalls->find( $recall2->id );
    is( $recall2->cancelled, 1, 'Recall was cancelled when patron checked out item' );
    AddReturn( $item->barcode, $item->homebranch );

    # this item is waiting to fulfill a recall. revert recall
    my $recall3 = Koha::Recall->new(
        {
            patron_id         => $patron2->borrowernumber,
            biblio_id         => $item->biblionumber,
            item_id           => $item->itemnumber,
            item_level        => 1,
            pickup_library_id => $patron2->branchcode,
        }
    )->store;
    $recall3->set_waiting;
    AddIssue(
        $patron1, $item->barcode, undef, undef, undef, undef,
        { recall_id => $recall3->id, cancel_recall => 'revert' }
    );
    $recall3 = Koha::Recalls->find( $recall3->id );
    is( $recall3->requested, 1, 'Recall was reverted from waiting when patron checked out item' );
    AddReturn( $item->barcode, $item->homebranch );
};

subtest 'AddIssue & illrequests.due_date' => sub {
    plan tests => 2;

    t::lib::Mocks::mock_preference( 'ILLModule', 1 );
    my $library = $builder->build( { source => 'Branch' } );
    my $patron  = $builder->build_object( { class => 'Koha::Patrons' } );
    my $item    = $builder->build_sample_item();

    set_userenv($library);

    my $custom_date_due   = '4999-12-18 12:34:56';
    my $expected_date_due = '4999-12-18 23:59:00';
    my $illrequest        = Koha::ILL::Request->new(
        {
            borrowernumber => $patron->borrowernumber,
            biblio_id      => $item->biblionumber,
            branchcode     => $library->{'branchcode'},
            due_date       => $custom_date_due,
        }
    )->store;

    my $issue = AddIssue( $patron, $item->barcode );
    is( $issue->date_due, $expected_date_due, 'Custom illrequest date due has been set for this issue' );

    $patron            = $builder->build_object( { class => 'Koha::Patrons' } );
    $item              = $builder->build_sample_item();
    $custom_date_due   = '4999-12-19';
    $expected_date_due = '4999-12-19 23:59:00';
    $illrequest        = Koha::ILL::Request->new(
        {
            borrowernumber => $patron->borrowernumber,
            biblio_id      => $item->biblionumber,
            branchcode     => $library->{'branchcode'},
            due_date       => $custom_date_due,
        }
    )->store;

    $issue = AddIssue( $patron, $item->barcode );
    is( $issue->date_due, $expected_date_due, 'Custom illrequest date due has been set for this issue' );
};

subtest 'CanBookBeIssued + Koha::Patron->is_debarred|has_overdues' => sub {
    plan tests => 8;

    my $library = $builder->build( { source => 'Branch' } );
    my $patron  = $builder->build_object(
        { class => 'Koha::Patrons', value => { categorycode => $patron_category->{categorycode} } } );
    my $item_1 = $builder->build_sample_item(
        {
            library => $library->{branchcode},
        }
    );
    my $item_2 = $builder->build_sample_item(
        {
            library => $library->{branchcode},
        }
    );
    Koha::CirculationRules->set_rules(
        {
            categorycode => undef,
            itemtype     => undef,
            branchcode   => $library->{branchcode},
            rules        => {
                reservesallowed => 25,
                issuelength     => 14,
                lengthunit      => 'days',
                renewalsallowed => 1,
                renewalperiod   => 7,
                norenewalbefore => undef,
                auto_renew      => 0,
                fine            => .10,
                chargeperiod    => 1,
                maxissueqty     => 20
            }
        }
    );

    my ( $error, $question, $alerts );

    # Patron cannot issue item_1, they have overdues
    my $yesterday = DateTime->today( time_zone => C4::Context->tz() )->add( days => -1 );
    my $issue     = AddIssue( $patron, $item_1->barcode, $yesterday );                      # Add an overdue

    t::lib::Mocks::mock_preference( 'OverduesBlockCirc', 'confirmation' );
    ( $error, $question, $alerts ) = CanBookBeIssued( $patron, $item_2->barcode );
    is( keys(%$error) + keys(%$alerts), 0, 'No key for error and alert' . str( $error, $question, $alerts ) );
    is(
        $question->{USERBLOCKEDOVERDUE}, 1,
        'OverduesBlockCirc=confirmation, USERBLOCKEDOVERDUE should be set for question'
    );

    t::lib::Mocks::mock_preference( 'OverduesBlockCirc', 'block' );
    ( $error, $question, $alerts ) = CanBookBeIssued( $patron, $item_2->barcode );
    is( keys(%$question) + keys(%$alerts), 0, 'No key for question and alert ' . str( $error, $question, $alerts ) );
    is( $error->{USERBLOCKEDOVERDUE},      1, 'OverduesBlockCirc=block, USERBLOCKEDOVERDUE should be set for error' );

    # Patron cannot issue item_1, they are debarred
    my $tomorrow = DateTime->today( time_zone => C4::Context->tz() )->add( days => 1 );
    Koha::Patron::Debarments::AddDebarment( { borrowernumber => $patron->borrowernumber, expiration => $tomorrow } );
    ( $error, $question, $alerts ) = CanBookBeIssued( $patron, $item_2->barcode );
    is( keys(%$question) + keys(%$alerts), 0, 'No key for question and alert ' . str( $error, $question, $alerts ) );
    is(
        $error->{USERBLOCKEDWITHENDDATE}, output_pref( { dt => $tomorrow, dateformat => 'sql', dateonly => 1 } ),
        'USERBLOCKEDWITHENDDATE should be tomorrow'
    );

    Koha::Patron::Debarments::AddDebarment( { borrowernumber => $patron->borrowernumber } );
    ( $error, $question, $alerts ) = CanBookBeIssued( $patron, $item_2->barcode );
    is( keys(%$question) + keys(%$alerts), 0, 'No key for question and alert ' . str( $error, $question, $alerts ) );
    is(
        $error->{USERBLOCKEDNOENDDATE}, '9999-12-31',
        'USERBLOCKEDNOENDDATE should be 9999-12-31 for unlimited debarments'
    );
};

subtest 'CanBookBeReturned + UseBranchTransferLimits + CirculationRules' => sub {
    plan tests => 22;
    t::lib::Mocks::mock_preference( 'UseBranchTransferLimits', '1' );

    my $homebranch    = $builder->build( { source => 'Branch' } );
    my $holdingbranch = $builder->build( { source => 'Branch' } );
    my $returnbranch  = $builder->build( { source => 'Branch' } );
    my $patron        = $builder->build_object(
        { class => 'Koha::Patrons', value => { categorycode => $patron_category->{categorycode} } } );

    my $item = $builder->build_sample_item(
        {
            homebranch    => $homebranch->{branchcode},
            holdingbranch => $holdingbranch->{branchcode},
        }
    );

    # Issue from holdingbranch
    set_userenv($holdingbranch);
    my $issue = AddIssue( $patron, $item->barcode );

    # Attempt returns at returnbranch
    t::lib::Mocks::mock_preference( 'AllowReturnToBranch', 'homebranch' );
    my ( $allowed, $message ) = C4::Circulation::CanBookBeReturned( $item, $returnbranch->{branchcode} );
    is( 0,                         $allowed, 'Prevent return where returnbranch != homebranch' );
    is( $homebranch->{branchcode}, $message, 'Redirect to homebranch' );

    t::lib::Mocks::mock_preference( 'AllowReturnToBranch', 'holdingbranch' );
    ( $allowed, $message ) = C4::Circulation::CanBookBeReturned( $item, $returnbranch->{branchcode} );
    is( 0,                            $allowed, 'Prevent return where returnbranch != holdingbranch' );
    is( $holdingbranch->{branchcode}, $message, 'Redirect to holdingbranch' );

    t::lib::Mocks::mock_preference( 'AllowReturnToBranch', 'homeorholdingbranch' );
    ( $allowed, $message ) = C4::Circulation::CanBookBeReturned( $item, $returnbranch->{branchcode} );
    is( 0,                         $allowed, 'Prevent return where returnbranch != homebranch or holdingbranch' );
    is( $homebranch->{branchcode}, $message, 'Redirect to homebranch' );

    t::lib::Mocks::mock_preference( 'AllowReturnToBranch', 'anywhere' );
    ( $allowed, $message ) = C4::Circulation::CanBookBeReturned( $item, $returnbranch->{branchcode} );
    is( 1,     $allowed, 'with AllowReturnToBranch = anywhere and no limits return to returnbranch is allowed' );
    is( undef, $message, 'without limits provides no message' );

    # Set limit (Holding -> Return denied)
    diag("Transfer limit: Holding -> Return");
    t::lib::Mocks::mock_preference( 'BranchTransferLimitsType', 'itemtype' );
    my $limit = Koha::Item::Transfer::Limit->new(
        {
            toBranch   => $returnbranch->{branchcode},
            fromBranch => $holdingbranch->{branchcode},
            itemtype   => $item->effective_itemtype,
        }
    )->store();

    t::lib::Mocks::mock_preference( 'AllowReturnToBranch', 'anywhere' );
    ( $allowed, $message ) = C4::Circulation::CanBookBeReturned( $item, $returnbranch->{branchcode} );
    is( 1,     $allowed, 'Allow return where transferbranch is not passed' );
    is( undef, $message, 'without limits provides no message' );

    t::lib::Mocks::mock_preference( 'AllowReturnToBranch', 'anywhere' );
    ( $allowed, $message ) =
        C4::Circulation::CanBookBeReturned( $item, $returnbranch->{branchcode}, $homebranch->{branchcode} );
    is( 1,     $allowed, 'Allow return where there is no transfer limit between returnbranch and homebranch' );
    is( undef, $message, 'without limits provides no message' );

    t::lib::Mocks::mock_preference( 'AllowReturnToBranch', 'anywhere' );
    ( $allowed, $message ) =
        C4::Circulation::CanBookBeReturned( $item, $returnbranch->{branchcode}, $holdingbranch->{branchcode} );
    is( 1,     $allowed, 'Allow return where there is no transfer limit between returnbranch and holdingbranch' );
    is( undef, $message, 'without limits provides no message' );

    # Set limit ( Return -> Home denied)
    diag("Transfer limit: Return -> Home");
    $limit->set(
        {
            toBranch   => $homebranch->{branchcode},
            fromBranch => $returnbranch->{branchcode}
        }
    )->store()->discard_changes;

    t::lib::Mocks::mock_preference( 'AllowReturnToBranch', 'anywhere' );
    ( $allowed, $message ) =
        C4::Circulation::CanBookBeReturned( $item, $returnbranch->{branchcode}, $homebranch->{branchcode} );
    is( 0,                         $allowed, 'Prevent return where returnbranch cannot transfer to homebranch' );
    is( $homebranch->{branchcode}, $message, 'Redirect to homebranch' );

    t::lib::Mocks::mock_preference( 'AllowReturnToBranch', 'anywhere' );
    ( $allowed, $message ) =
        C4::Circulation::CanBookBeReturned( $item, $returnbranch->{branchcode}, $holdingbranch->{branchcode} );
    is( 1,     $allowed, 'Allow return where there is no transfer limit between returnbranch and holdingbranch' );
    is( undef, $message, 'without limits provides no message' );

    # Set limit ( Return -> Holding denied)
    diag("Transfer limit: Return -> Holding");

    # Set limit ( Holding -> Home denied)
    $limit->set(
        {
            toBranch   => $holdingbranch->{branchcode},
            fromBranch => $returnbranch->{branchcode}
        }
    )->store()->discard_changes;

    t::lib::Mocks::mock_preference( 'AllowReturnToBranch', 'anywhere' );
    ( $allowed, $message ) =
        C4::Circulation::CanBookBeReturned( $item, $returnbranch->{branchcode}, $homebranch->{branchcode} );
    is( 1,     $allowed, 'Allow return where there is no transfer limit between returnbranch and homebranch' );
    is( undef, $message, 'without limits provides no message' );

    t::lib::Mocks::mock_preference( 'AllowReturnToBranch', 'anywhere' );
    ( $allowed, $message ) =
        C4::Circulation::CanBookBeReturned( $item, $returnbranch->{branchcode}, $holdingbranch->{branchcode} );
    is( 0,                            $allowed, 'Prevent return where returnbranch cannot transfer to holdingbranch' );
    is( $holdingbranch->{branchcode}, $message, 'Redirect to holdingbranch' );
};

subtest 'AddReturn + TransferLimits' => sub {
    plan tests => 3;

    ########################################################################
    #
    # Prepare test
    #
    ########################################################################

    my $patron        = $builder->build_object( { class => 'Koha::Patrons' } );
    my $homebranch    = $builder->build( { source => 'Branch' } );
    my $holdingbranch = $builder->build( { source => 'Branch' } );
    my $returnbranch  = $builder->build( { source => 'Branch' } );
    my $item          = $builder->build_sample_item(
        {
            homebranch    => $homebranch->{branchcode},
            holdingbranch => $holdingbranch->{branchcode},
        }
    );

    # Default circulation rules
    Koha::CirculationRules->set_rules(
        {
            categorycode => undef,
            branchcode   => undef,
            itemtype     => $item->itype,
            rules        => {
                maxissueqty     => 1,
                reservesallowed => 25,
                issuelength     => 7,
                lengthunit      => 'days',
                renewalsallowed => 5,
                renewalperiod   => 7,
                norenewalbefore => undef,
                auto_renew      => 0,
                fine            => .10,
                chargeperiod    => 1,
            }
        }
    );
    t::lib::Mocks::mock_userenv( { patron => $patron, branchcode => $holdingbranch->{branchcode} } );

    # Each transfer from returnbranch is forbidden
    my $limit = Koha::Item::Transfer::Limit->new(
        {
            fromBranch => $returnbranch->{branchcode},
            toBranch   => $holdingbranch->{branchcode},
            itemtype   => $item->effective_itemtype,
        }
    )->store();
    my $limit2 = Koha::Item::Transfer::Limit->new(
        {
            fromBranch => $returnbranch->{branchcode},
            toBranch   => $homebranch->{branchcode},
            itemtype   => $item->effective_itemtype,
        }
    )->store();

    ########################################################################
    #
    # Begin test
    #
    # Each transfer is forbidden by transfer limits
    # Checkin must be forbidden except if there is no transfer to perform
    #
    ########################################################################

    # Case 1: There is a transfer to to do homebranch
    Koha::CirculationRules->set_rules(
        {
            branchcode => undef,
            itemtype   => undef,
            rules      => {
                returnbranch => 'homebranch',
            },
        }
    );
    my $issue = AddIssue( $patron, $item->barcode );
    my ( $doreturn, $messages, $iteminfo, $borrowerinfo ) = AddReturn( $item->barcode, $returnbranch->{branchcode} );
    is( $doreturn, 0, "Item cannot be returned if there is a transfer to do" );

    # Case 2: There is a transfer to do to holdingbranch
    Koha::CirculationRules->set_rules(
        {
            branchcode => undef,
            itemtype   => undef,
            rules      => {
                returnbranch => 'holdingbranch',
            },
        }
    );
    $issue->delete;
    $item->holdingbranch( $holdingbranch->{branchcode} )->store();
    $issue = AddIssue( $patron, $item->barcode );
    ( $doreturn, $messages, $iteminfo, $borrowerinfo ) = AddReturn( $item->barcode, $returnbranch->{branchcode} );
    is( $doreturn, 0, "Item cannot be returned if there is a transfer to do (item is floating)" );

    # Case 3: There is no transfer to do
    Koha::CirculationRules->set_rules(
        {
            branchcode => undef,
            itemtype   => undef,
            rules      => {
                returnbranch => 'noreturn',
            },
        }
    );
    $issue->delete;
    $issue = AddIssue( $patron, $item->barcode );
    ( $doreturn, $messages, $iteminfo, $borrowerinfo ) = AddReturn( $item->barcode, $returnbranch->{branchcode} );
    is( $doreturn, 1, "Item can be returned when there is no transfer to do" );
};

subtest 'Statistic patrons "X"' => sub {
    plan tests => 15;

    my $library           = $builder->build_object( { class => 'Koha::Libraries' } );
    my $patron_category_x = $builder->build_object(
        {
            class => 'Koha::Patron::Categories',
            value => { category_type => 'X' }
        }
    );
    my $patron = $builder->build_object(
        {
            class => 'Koha::Patrons',
            value => {
                categorycode  => $patron_category_x->categorycode,
                gonenoaddress => undef,
                lost          => undef,
                debarred      => undef,
                borrowernotes => ""
            }
        }
    );
    my $item_1 = $builder->build_sample_item(
        {
            library => $library->{branchcode},
        }
    );

    my ( $error, $question, $alerts ) = CanBookBeIssued( $patron, $item_1->barcode );
    is(
        $error->{STATS}, 1,
        '"Error" flag "STATS" must be set if CanBookBeIssued is called with a statistic patron (category_type=X)'
    );

    my $stat = Koha::Statistics->search( { itemnumber => $item_1->itemnumber } )->next;
    is( $stat->branch,         C4::Context->userenv->{'branch'}, 'Recorded a branch' );
    is( $stat->type,           'localuse',                       'Recorded type as localuse' );
    is( $stat->itemnumber,     $item_1->itemnumber,              'Recorded an itemnumber' );
    is( $stat->itemtype,       $item_1->effective_itemtype,      'Recorded an itemtype' );
    is( $stat->borrowernumber, $patron->borrowernumber,          'Recorded a borrower number' );
    is( $stat->ccode,          $item_1->ccode,                   'Recorded a collection code' );
    is( $stat->categorycode,   $patron->categorycode,            'Recorded a categorycode' );
    is( $stat->location,       $item_1->location,                'Recorded a location' );

    my $patron_2 = $builder->build_object(
        { class => 'Koha::Patrons', value => { categorycode => $patron_category->{categorycode} } } );
    t::lib::Mocks::mock_userenv( { patron => $patron_2, branchcode => $library->branchcode } );
    my $item_2 = $builder->build_sample_item( { library => $library->branchcode } );
    my $issue  = AddIssue( $patron_2, $item_2->barcode );
    $item_2->discard_changes;
    ok( $item_2->onloan, "Item is checked out" );

    my $item_3 = $builder->build_sample_item( { library => $library->branchcode } );
    CanBookBeIssued( $patron, $item_3->barcode );
    $item_3->discard_changes;
    is(
        Koha::Statistics->search( { itemnumber => $item_3->itemnumber } )->count, 1,
        'Single entry recorded in the stats table'
    );

    AddReturn( $item_3->barcode, C4::Context->userenv->{'branch'}, undef, undef, 1 );
    $item_3->discard_changes;
    is(
        Koha::Statistics->search( { itemnumber => $item_3->itemnumber } )->count, 1,
        'Stats skipped in AddReturn when there was no checkout and skip_localuse was passed'
    );

    my $item_4 = $builder->build_sample_item( { library => $library->branchcode } );
    AddIssue( $patron_2, $item_4->barcode );
    $item_4->discard_changes;
    is(
        Koha::Statistics->search( { itemnumber => $item_4->itemnumber } )->count, 1,
        'Issue should be recorded in statistics table for item 4.'
    );
    CanBookBeIssued( $patron, $item_4->barcode );
    $item_4->discard_changes;
    is(
        Koha::Statistics->search( { itemnumber => $item_4->itemnumber } )->count, 2,
        'Issue and localuse should be recorded in statistics table for item 4.'
    );

    AddReturn( $item_4->barcode, C4::Context->userenv->{'branch'}, undef, undef, 1 );
    $item_4->discard_changes;
    is(
        Koha::Statistics->search( { itemnumber => $item_4->itemnumber } )->count, 3,
        'Issue, return, and localuse should be recorded in statistics table for item 4.'
    );
};

subtest "Bug 27753 - Add AutoClaimReturnStatusOnCheckin" => sub {
    plan tests => 8;

    t::lib::Mocks::mock_preference( 'AllowReturnToBranch',            'anywhere' );
    t::lib::Mocks::mock_preference( 'ClaimReturnedLostValue',         1 );
    t::lib::Mocks::mock_preference( 'AutoClaimReturnStatusOnCheckin', '' );
    t::lib::Mocks::mock_preference( 'BlockReturnOfLostItems',         1 );
    my $item      = $builder->build_sample_item( { library => $library2->{branchcode} } );
    my $patron    = $builder->build_object( { class => 'Koha::Patrons' } );
    my $librarian = $builder->build_object( { class => 'Koha::Patrons' } );
    t::lib::Mocks::mock_userenv( { patron => $librarian, branchcode => $library2->{branchcode} } );
    my $future   = dt_from_string()->add( days => 7 );
    my $checkout = $builder->build_object(
        {
            class => 'Koha::Checkouts',
            value => {
                returndate      => undef,
                renewals_count  => 0,
                auto_renew      => 0,
                borrowernumber  => $patron->borrowernumber,
                itemnumber      => $item->itemnumber,
                onsite_checkout => 0,
                date_due        => $future,
            }
        }
    );

    # Claim return
    my $claim = $checkout->claim_returned(
        {
            created_by => $patron->id,
            notes      => "Test note",
        }
    );
    is( $claim->issue_id, $checkout->id, "Return claim created for issue" );
    $item->discard_changes;
    is( $item->itemlost, 1, "Item set to lost as 1" );

    # Return tests with feature disabled
    my ( $doreturn, $messages ) = AddReturn( $item->barcode, $library->{branchcode} );
    is(
        ref $messages->{ReturnClaims}, 'Koha::Checkouts::ReturnClaim',
        "AddReturn returns message 'ReturnClaims' containing the ReturnClaim object"
    );
    $item->discard_changes;
    is( $item->itemlost, 1, "Item lost status follows BlockReturnOfLostItems preference when feature is disabled" );

    # Now test with the feature enabled
    t::lib::Mocks::mock_preference( 'AutoClaimReturnStatusOnCheckin', 'RETURNED_ON_CLAIM' );
    ( $doreturn, $messages ) = AddReturn( $item->barcode, $library->{branchcode} );
    is(
        ref $messages->{ClaimAutoResolved}, 'Koha::Checkouts::ReturnClaim',
        "AddReturn returns message 'ClaimAutoResolved' containing the ReturnClaim object"
    );
    $claim->discard_changes;
    is(
        $claim->resolved_by, $librarian->borrowernumber,
        "Claim marked as resolved by librarian calling AddReturn when AutoClaimReturnStatusOnCheckin set"
    );
    is( $claim->resolution, 'RETURNED_ON_CLAIM', "Claim resolution set to match AutoClaimReturnStatusOnCheckin value" );
    $item->discard_changes;
    is( $item->itemlost, 1, "Item lost status follows BlockReturnOfLostItems when feature is enabled" );
};

subtest 'MultipleReserves' => sub {
    plan tests => 3;

    my $biblio = $builder->build_sample_biblio();

    my $branch = $library2->{branchcode};

    my $item_1 = $builder->build_sample_item(
        {
            biblionumber     => $biblio->biblionumber,
            library          => $branch,
            replacementprice => 12.00,
            itype            => $itemtype,
        }
    );

    my $item_2 = $builder->build_sample_item(
        {
            biblionumber     => $biblio->biblionumber,
            library          => $branch,
            replacementprice => 12.00,
            itype            => $itemtype,
        }
    );

    my $bibitems  = '';
    my $priority  = '1';
    my $resdate   = undef;
    my $expdate   = undef;
    my $notes     = '';
    my $checkitem = undef;
    my $found     = undef;

    # Renewing borrower
    my $patron = $builder->build_object(
        {
            class => 'Koha::Patrons',
            value => {
                firstname    => 'John',
                surname      => 'Renewal',
                categorycode => $patron_category->{categorycode},
                branchcode   => $branch,
            }
        }
    );

    my $issue   = AddIssue( $patron, $item_1->barcode );
    my $datedue = dt_from_string( $issue->date_due() );
    is( defined $issue->date_due(), 1, "item 1 checked out" );
    my $borrowing_borrowernumber = Koha::Checkouts->find( { itemnumber => $item_1->itemnumber } )->borrowernumber;

    my $reserving_borrowernumber1 = $builder->build_object(
        {
            class => 'Koha::Patrons',
            value => {
                firstname    => 'Katrin',
                surname      => 'Reservation',
                categorycode => $patron_category->{categorycode},
                branchcode   => $branch,
            }
        }
    )->borrowernumber;

    AddReserve(
        {
            branchcode       => $branch,
            borrowernumber   => $reserving_borrowernumber1,
            biblionumber     => $biblio->biblionumber,
            priority         => $priority,
            reservation_date => $resdate,
            expiration_date  => $expdate,
            notes            => $notes,
            itemnumber       => $checkitem,
            found            => $found,
        }
    );

    my $reserving_borrowernumber2 = $builder->build_object(
        {
            class => 'Koha::Patrons',
            value => {
                firstname    => 'Kirk',
                surname      => 'Reservation',
                categorycode => $patron_category->{categorycode},
                branchcode   => $branch,
            }
        }
    )->borrowernumber;

    AddReserve(
        {
            branchcode       => $branch,
            borrowernumber   => $reserving_borrowernumber2,
            biblionumber     => $biblio->biblionumber,
            priority         => $priority,
            reservation_date => $resdate,
            expiration_date  => $expdate,
            notes            => $notes,
            itemnumber       => $checkitem,
            found            => $found,
        }
    );

    {
        my ( $renewokay, $error ) = CanBookBeRenewed( $patron, $issue, 1 );
        is( $renewokay, 0, 'Bug 17941 - should cover the case where 2 books are both reserved, so failing' );
    }

    my $item_3 = $builder->build_sample_item(
        {
            biblionumber     => $biblio->biblionumber,
            library          => $branch,
            replacementprice => 12.00,
            itype            => $itemtype,
        }
    );

    {
        my ( $renewokay, $error ) = CanBookBeRenewed( $patron, $issue, 1 );
        is(
            $renewokay, 1,
            'Bug 17941 - should cover the case where 2 books are reserved, but a third one is available'
        );
    }
};

subtest 'CanBookBeIssued + AllowMultipleIssuesOnABiblio' => sub {
    plan tests => 5;

    my $library = $builder->build( { source => 'Branch' } );
    my $patron  = $builder->build_object(
        { class => 'Koha::Patrons', value => { categorycode => $patron_category->{categorycode} } } );

    my $biblionumber = $builder->build_sample_biblio(
        {
            branchcode => $library->{branchcode},
        }
    )->biblionumber;
    my $item_1 = $builder->build_sample_item(
        {
            biblionumber => $biblionumber,
            library      => $library->{branchcode},
        }
    );

    my $item_2 = $builder->build_sample_item(
        {
            biblionumber => $biblionumber,
            library      => $library->{branchcode},
        }
    );

    Koha::CirculationRules->set_rules(
        {
            categorycode => undef,
            itemtype     => undef,
            branchcode   => $library->{branchcode},
            rules        => {
                reservesallowed => 25,
                issuelength     => 14,
                lengthunit      => 'days',
                renewalsallowed => 1,
                renewalperiod   => 7,
                norenewalbefore => undef,
                auto_renew      => 0,
                fine            => .10,
                chargeperiod    => 1,
                maxissueqty     => 20
            }
        }
    );

    my ( $error, $question, $alerts );
    my $issue = AddIssue( $patron, $item_1->barcode, dt_from_string->add( days => 1 ) );

    t::lib::Mocks::mock_preference( 'AllowMultipleIssuesOnABiblio', 0 );
    ( $error, $question, $alerts ) = CanBookBeIssued( $patron, $item_2->barcode );
    cmp_deeply(
        { error => $error, alerts => $alerts },
        { error => {},     alerts => {} },
        'No error or alert should be raised'
    );
    is(
        $question->{BIBLIO_ALREADY_ISSUED}, 1,
        'BIBLIO_ALREADY_ISSUED question flag should be set if AllowMultipleIssuesOnABiblio=0 and issue already exists'
    );

    t::lib::Mocks::mock_preference( 'AllowMultipleIssuesOnABiblio', 1 );
    ( $error, $question, $alerts ) = CanBookBeIssued( $patron, $item_2->barcode );
    cmp_deeply(
        { error => $error, question => $question, alerts => $alerts },
        { error => {},     question => {},        alerts => {} },
        'No BIBLIO_ALREADY_ISSUED flag should be set if AllowMultipleIssuesOnABiblio=1'
    );

    # Add a subscription
    Koha::Subscription->new( { biblionumber => $biblionumber } )->store;

    t::lib::Mocks::mock_preference( 'AllowMultipleIssuesOnABiblio', 0 );
    ( $error, $question, $alerts ) = CanBookBeIssued( $patron, $item_2->barcode );
    cmp_deeply(
        { error => $error, question => $question, alerts => $alerts },
        { error => {},     question => {},        alerts => {} },
        'No BIBLIO_ALREADY_ISSUED flag should be set if it is a subscription'
    );

    t::lib::Mocks::mock_preference( 'AllowMultipleIssuesOnABiblio', 1 );
    ( $error, $question, $alerts ) = CanBookBeIssued( $patron, $item_2->barcode );
    cmp_deeply(
        { error => $error, question => $question, alerts => $alerts },
        { error => {},     question => {},        alerts => {} },
        'No BIBLIO_ALREADY_ISSUED flag should be set if it is a subscription'
    );
};

subtest 'AddReturn + CumulativeRestrictionPeriods' => sub {
    plan tests => 8;

    my $library = $builder->build( { source => 'Branch' } );
    my $patron  = $builder->build_object(
        { class => 'Koha::Patrons', value => { categorycode => $patron_category->{categorycode} } } );

    # Add 2 items
    my $biblionumber = $builder->build_sample_biblio(
        {
            branchcode => $library->{branchcode},
        }
    )->biblionumber;
    my $item_1 = $builder->build_sample_item(
        {
            biblionumber => $biblionumber,
            library      => $library->{branchcode},
        }
    );
    my $item_2 = $builder->build_sample_item(
        {
            biblionumber => $biblionumber,
            library      => $library->{branchcode},
        }
    );

    # And the circulation rule
    Koha::CirculationRules->search->delete;
    Koha::CirculationRules->set_rules(
        {
            categorycode => undef,
            itemtype     => undef,
            branchcode   => undef,
            rules        => {
                issuelength => 1,
                firstremind => 1,        # 1 day of grace
                finedays    => 2,        # 2 days of fine per day of overdue
                lengthunit  => 'days',
            }
        }
    );

    # Patron cannot issue item_1, they have overdues
    my $now           = dt_from_string;
    my $five_days_ago = $now->clone->subtract( days => 5 );
    my $ten_days_ago  = $now->clone->subtract( days => 10 );
    AddIssue( $patron, $item_1->barcode, $five_days_ago );    # Add an overdue
    AddIssue( $patron, $item_2->barcode, $ten_days_ago );     # Add another overdue

    t::lib::Mocks::mock_preference( 'CumulativeRestrictionPeriods', '0' );
    AddReturn( $item_1->barcode, $library->{branchcode}, undef, $now );
    my $suspensions = $patron->restrictions->search( { type => 'SUSPENSION' } );
    is( $suspensions->count, 1, "Suspension added" );
    my $THE_suspension = $suspensions->next;

    # FIXME Is it right? I'd have expected 5 * 2 - 1 instead
    # Same for the others
    my $expected_expiration = output_pref(
        {
            dt         => $now->clone->add( days => ( 5 - 1 ) * 2 ),
            dateformat => 'sql',
            dateonly   => 1
        }
    );
    is( $THE_suspension->expiration, $expected_expiration, "Suspesion expiration set" );

    AddReturn( $item_2->barcode, $library->{branchcode}, undef, $now );
    $suspensions = $patron->restrictions->search( { type => 'SUSPENSION' } );
    is( $suspensions->count, 1, "Only one suspension" );
    $THE_suspension = $suspensions->next;

    $expected_expiration = output_pref(
        {
            dt         => $now->clone->add( days => ( 10 - 1 ) * 2 ),
            dateformat => 'sql',
            dateonly   => 1
        }
    );
    is( $THE_suspension->expiration, $expected_expiration, "Suspension expiration date updated" );

    Koha::Patron::Debarments::DelUniqueDebarment( { borrowernumber => $patron->borrowernumber, type => 'SUSPENSION' } );

    t::lib::Mocks::mock_preference( 'CumulativeRestrictionPeriods', '1' );
    AddIssue( $patron, $item_1->barcode, $five_days_ago );    # Add an overdue
    AddIssue( $patron, $item_2->barcode, $ten_days_ago );     # Add another overdue
    AddReturn( $item_1->barcode, $library->{branchcode}, undef, $now );
    $suspensions = $patron->restrictions->search( { type => 'SUSPENSION' } );
    is( $suspensions->count, 1, "Only one suspension" );
    $THE_suspension = $suspensions->next;

    $expected_expiration = output_pref(
        {
            dt         => $now->clone->add( days => ( 5 - 1 ) * 2 ),
            dateformat => 'sql',
            dateonly   => 1
        }
    );
    is( $THE_suspension->expiration, $expected_expiration, "Suspension expiration date updated" );

    AddReturn( $item_2->barcode, $library->{branchcode}, undef, $now );
    $suspensions = $patron->restrictions->search( { type => 'SUSPENSION' } );
    is( $suspensions->count, 1, "Only one suspension" );
    $THE_suspension = $suspensions->next;

    $expected_expiration = output_pref(
        {
            dt         => $now->clone->add( days => ( 5 - 1 ) * 2 + ( 10 - 1 ) * 2 ),
            dateformat => 'sql',
            dateonly   => 1
        }
    );
    is( $THE_suspension->expiration, $expected_expiration, "Suspension expiration date updated" );
};

subtest 'AddReturn + suspension_chargeperiod' => sub {
    plan tests => 29;

    my $library = $builder->build( { source => 'Branch' } );
    my $patron  = $builder->build_object(
        { class => 'Koha::Patrons', value => { categorycode => $patron_category->{categorycode} } } );

    my $biblionumber = $builder->build_sample_biblio(
        {
            branchcode => $library->{branchcode},
        }
    )->biblionumber;
    my $item_1 = $builder->build_sample_item(
        {
            biblionumber => $biblionumber,
            library      => $library->{branchcode},
        }
    );

    # And the issuing rule
    Koha::CirculationRules->search->delete;
    Koha::CirculationRules->set_rules(
        {
            categorycode => '*',
            itemtype     => '*',
            branchcode   => '*',
            rules        => {
                issuelength             => 1,
                firstremind             => 0,        # 0 day of grace
                finedays                => 2,        # 2 days of fine per day of overdue
                suspension_chargeperiod => 1,
                lengthunit              => 'days',
            }
        }
    );

    my $now           = dt_from_string;
    my $five_days_ago = $now->clone->subtract( days => 5 );

    # We want to charge 2 days every day, without grace
    # With 5 days of overdue: 5 * Z
    my $expected_expiration = $now->clone->add( days => ( 5 * 2 ) / 1 );
    test_debarment_on_checkout(
        {
            item            => $item_1,
            library         => $library,
            patron          => $patron,
            due_date        => $five_days_ago,
            expiration_date => $expected_expiration,
        }
    );

    # Same with undef firstremind
    Koha::CirculationRules->search->delete;
    Koha::CirculationRules->set_rules(
        {
            categorycode => '*',
            itemtype     => '*',
            branchcode   => '*',
            rules        => {
                issuelength             => 1,
                firstremind             => undef,    # 0 day of grace
                finedays                => 2,        # 2 days of fine per day of overdue
                suspension_chargeperiod => 1,
                lengthunit              => 'days',
            }
        }
    );
    {
        my $now           = dt_from_string;
        my $five_days_ago = $now->clone->subtract( days => 5 );

        # We want to charge 2 days every day, without grace
        # With 5 days of overdue: 5 * Z
        my $expected_expiration = $now->clone->add( days => ( 5 * 2 ) / 1 );
        test_debarment_on_checkout(
            {
                item            => $item_1,
                library         => $library,
                patron          => $patron,
                due_date        => $five_days_ago,
                expiration_date => $expected_expiration,
            }
        );
    }

    # We want to charge 2 days every 2 days, without grace
    # With 5 days of overdue: (5 * 2) / 2
    Koha::CirculationRules->set_rule(
        {
            categorycode => undef,
            branchcode   => undef,
            itemtype     => undef,
            rule_name    => 'suspension_chargeperiod',
            rule_value   => '2',
        }
    );

    $expected_expiration = $now->clone->add( days => floor( 5 * 2 ) / 2 );
    test_debarment_on_checkout(
        {
            item            => $item_1,
            library         => $library,
            patron          => $patron,
            due_date        => $five_days_ago,
            expiration_date => $expected_expiration,
        }
    );

    # We want to charge 2 days every 3 days, with 1 day of grace
    # With 5 days of overdue: ((5-1) / 3 ) * 2
    Koha::CirculationRules->set_rules(
        {
            categorycode => undef,
            branchcode   => undef,
            itemtype     => undef,
            rules        => {
                suspension_chargeperiod => 3,
                firstremind             => 1,
            }
        }
    );
    $expected_expiration = $now->clone->add( days => floor( ( ( 5 - 1 ) / 3 ) * 2 ) );
    test_debarment_on_checkout(
        {
            item            => $item_1,
            library         => $library,
            patron          => $patron,
            due_date        => $five_days_ago,
            expiration_date => $expected_expiration,
        }
    );

    # Use finesCalendar to know if holiday must be skipped to calculate the due date
    # We want to charge 2 days every days, with 0 day of grace (to not burn brains)
    Koha::CirculationRules->set_rules(
        {
            categorycode => undef,
            branchcode   => undef,
            itemtype     => undef,
            rules        => {
                finedays                => 2,
                suspension_chargeperiod => 1,
                firstremind             => 0,
            }
        }
    );
    t::lib::Mocks::mock_preference( 'finesCalendar',       'noFinesWhenClosed' );
    t::lib::Mocks::mock_preference( 'SuspensionsCalendar', 'noSuspensionsWhenClosed' );

    # Adding a holiday 2 days ago
    my $calendar     = C4::Calendar->new( branchcode => $library->{branchcode} );
    my $two_days_ago = $now->clone->subtract( days => 2 );
    $calendar->insert_single_holiday(
        day         => $two_days_ago->day,
        month       => $two_days_ago->month,
        year        => $two_days_ago->year,
        title       => 'holidayTest-2d',
        description => 'holidayDesc 2 days ago'
    );

    # With 5 days of overdue, only 4 (x finedays=2) days must charged (one was an holiday)
    $expected_expiration = $now->clone->add( days => floor( ( ( 5 - 0 - 1 ) / 1 ) * 2 ) );
    test_debarment_on_checkout(
        {
            item            => $item_1,
            library         => $library,
            patron          => $patron,
            due_date        => $five_days_ago,
            expiration_date => $expected_expiration,
        }
    );

    # Adding a holiday 2 days ahead, with finesCalendar=noFinesWhenClosed it should be skipped
    my $two_days_ahead = $now->clone->add( days => 2 );
    $calendar->insert_single_holiday(
        day         => $two_days_ahead->day,
        month       => $two_days_ahead->month,
        year        => $two_days_ahead->year,
        title       => 'holidayTest+2d',
        description => 'holidayDesc 2 days ahead'
    );

    # Same as above, but we should skip D+2
    $expected_expiration = $now->clone->add( days => floor( ( ( 5 - 0 - 1 ) / 1 ) * 2 ) + 1 );
    test_debarment_on_checkout(
        {
            item            => $item_1,
            library         => $library,
            patron          => $patron,
            due_date        => $five_days_ago,
            expiration_date => $expected_expiration,
        }
    );

    # Adding another holiday, day of expiration date
    my $expected_expiration_dt = dt_from_string($expected_expiration);
    $calendar->insert_single_holiday(
        day         => $expected_expiration_dt->day,
        month       => $expected_expiration_dt->month,
        year        => $expected_expiration_dt->year,
        title       => 'holidayTest_exp',
        description => 'holidayDesc on expiration date'
    );

    # Expiration date will be the day after
    test_debarment_on_checkout(
        {
            item            => $item_1,
            library         => $library,
            patron          => $patron,
            due_date        => $five_days_ago,
            expiration_date => $expected_expiration_dt->clone->add( days => 1 ),
        }
    );

    test_debarment_on_checkout(
        {
            item            => $item_1,
            library         => $library,
            patron          => $patron,
            return_date     => $now->clone->add( days => 5 ),
            expiration_date => $now->clone->add( days => 5 + ( 5 * 2 - 1 ) ),
        }
    );

    test_debarment_on_checkout(
        {
            item            => $item_1,
            library         => $library,
            patron          => $patron,
            due_date        => $now->clone->add( days => 1 ),
            return_date     => $now->clone->add( days => 5 ),
            expiration_date => $now->clone->add( days => 5 + ( 4 * 2 - 1 ) ),
        }
    );

    Koha::CirculationRules->search->delete;
    Koha::CirculationRules->set_rules(
        {
            categorycode => undef,
            itemtype     => undef,
            branchcode   => undef,
            rules        => {
                finedays   => 0,
                lengthunit => 'days',
            }
        }
    );

    Koha::Patron::Debarments::AddDebarment(
        {
            borrowernumber => $patron->borrowernumber,
            expiration     => '9999-12-31',
            type           => 'MANUAL',
        }
    );

    AddIssue( $patron, $item_1->barcode, $now->clone->subtract( days => 1 ) );
    my ( undef, $message ) = AddReturn( $item_1->barcode, $library->{branchcode}, undef, $now );
    is(
        $message->{WasReturned} && exists $message->{ForeverDebarred}, 1,
        'Forever debarred message for Addreturn when overdue'
    );

    Koha::Patron::Debarments::DelUniqueDebarment(
        {
            borrowernumber => $patron->borrowernumber,
            type           => 'MANUAL',
        }
    );
    Koha::Patron::Debarments::AddDebarment(
        {
            borrowernumber => $patron->borrowernumber,
            expiration     => $now->clone->add( days => 10 ),
            type           => 'MANUAL',
        }
    );

    AddIssue( $patron, $item_1->barcode, $now->clone->subtract( days => 1 ) );
    ( undef, $message ) = AddReturn( $item_1->barcode, $library->{branchcode}, undef, $now );
    is(
        $message->{WasReturned} && exists $message->{PrevDebarred}, 1,
        'Previously debarred message for Addreturn when overdue'
    );
};

subtest 'CanBookBeIssued + AutoReturnCheckedOutItems' => sub {
    plan tests => 2;

    my $library = $builder->build_object( { class => 'Koha::Libraries' } );
    my $patron1 = $builder->build_object(
        {
            class => 'Koha::Patrons',
            value => {
                branchcode   => $library->branchcode,
                categorycode => $patron_category->{categorycode}
            }
        }
    );
    my $patron2 = $builder->build_object(
        {
            class => 'Koha::Patrons',
            value => {
                branchcode   => $library->branchcode,
                categorycode => $patron_category->{categorycode}
            }
        }
    );

    t::lib::Mocks::mock_userenv( { patron => $patron1, branchcode => $library->branchcode } );

    my $item = $builder->build_sample_item(
        {
            library => $library->branchcode,
        }
    );

    my ( $error, $question, $alerts );
    my $issue = AddIssue( $patron1, $item->barcode );

    t::lib::Mocks::mock_preference( 'AutoReturnCheckedOutItems', 0 );
    ( $error, $question, $alerts ) = CanBookBeIssued( $patron2, $item->barcode );
    is(
        $question->{ISSUED_TO_ANOTHER}, 1,
        'ISSUED_TO_ANOTHER question flag should be set if AutoReturnCheckedOutItems is disabled and item is checked out to another'
    );

    t::lib::Mocks::mock_preference( 'AutoReturnCheckedOutItems', 1 );
    ( $error, $question, $alerts ) = CanBookBeIssued( $patron2, $item->barcode );
    is(
        $alerts->{RETURNED_FROM_ANOTHER}->{patron}->borrowernumber, $patron1->borrowernumber,
        'RETURNED_FROM_ANOTHER alert flag should be set if AutoReturnCheckedOutItems is enabled and item is checked out to another'
    );

    t::lib::Mocks::mock_preference( 'AutoReturnCheckedOutItems', 0 );
};

subtest 'AddReturn | is_overdue' => sub {
    plan tests => 9;

    t::lib::Mocks::mock_preference(
        'MarkLostItemsAsReturned',
        'batchmod|moredetail|cronjob|additem|pendingreserves|onpayment'
    );
    t::lib::Mocks::mock_preference( 'CalculateFinesOnReturn', 1 );
    t::lib::Mocks::mock_preference( 'finesMode',              'production' );
    t::lib::Mocks::mock_preference( 'MaxFine',                '100' );

    my $library = $builder->build( { source => 'Branch' } );
    my $patron  = $builder->build_object(
        {
            class => 'Koha::Patrons',
            value => { categorycode => $patron_category->{categorycode} }
        }
    );
    my $manager = $builder->build_object( { class => "Koha::Patrons" } );
    t::lib::Mocks::mock_userenv( { patron => $manager, branchcode => $manager->branchcode } );

    my $item = $builder->build_sample_item(
        {
            library          => $library->{branchcode},
            replacementprice => 7
        }
    );

    Koha::CirculationRules->search->delete;
    Koha::CirculationRules->set_rules(
        {
            categorycode => undef,
            itemtype     => undef,
            branchcode   => undef,
            rules        => {
                issuelength  => 6,
                lengthunit   => 'days',
                fine         => 1,        # Charge 1 every day of overdue
                chargeperiod => 1,
            }
        }
    );

    my $now           = dt_from_string;
    my $one_day_ago   = $now->clone->subtract( days => 1 );
    my $two_days_ago  = $now->clone->subtract( days => 2 );
    my $five_days_ago = $now->clone->subtract( days => 5 );
    my $ten_days_ago  = $now->clone->subtract( days => 10 );

    # No return date specified, today will be used => 10 days overdue charged
    AddIssue( $patron, $item->barcode, $ten_days_ago );    # date due was 10d ago
    AddReturn( $item->barcode, $library->{branchcode} );
    is( int( $patron->account->balance() ), 10, 'Patron should have a charge of 10 (10 days x 1)' );
    Koha::Account::Lines->search( { borrowernumber => $patron->borrowernumber } )->delete;

    # specify return date 5 days before => no overdue charged
    AddIssue( $patron, $item->barcode, $five_days_ago );    # date due was 5d ago
    AddReturn( $item->barcode, $library->{branchcode}, undef, $ten_days_ago );
    is( int( $patron->account->balance() ), 0, 'AddReturn: pass return_date => no overdue' );
    Koha::Account::Lines->search( { borrowernumber => $patron->borrowernumber } )->delete;

    # specify return date 5 days later => 5 days overdue charged
    AddIssue( $patron, $item->barcode, $ten_days_ago );     # date due was 10d ago
    AddReturn( $item->barcode, $library->{branchcode}, undef, $five_days_ago );
    is( int( $patron->account->balance() ), 5, 'AddReturn: pass return_date => overdue' );
    Koha::Account::Lines->search( { borrowernumber => $patron->borrowernumber } )->delete;

    # specify return date 5 days later, specify exemptfine => no overdue charge
    AddIssue( $patron, $item->barcode, $ten_days_ago );     # date due was 10d ago
    AddReturn( $item->barcode, $library->{branchcode}, 1, $five_days_ago );
    is( int( $patron->account->balance() ), 0, 'AddReturn: pass return_date => no overdue' );
    Koha::Account::Lines->search( { borrowernumber => $patron->borrowernumber } )->delete;

    subtest 'bug 22877 | Lost item return' => sub {

        plan tests => 3;

        my $issue = AddIssue( $patron, $item->barcode, $ten_days_ago );    # date due was 10d ago

        # Fake fines cronjob on this checkout
        my ($fine) = CalcFine(
            $item,         $patron->categorycode, $library->{branchcode},
            $ten_days_ago, $now
        );
        UpdateFine(
            {
                issue_id       => $issue->issue_id,
                itemnumber     => $item->itemnumber,
                borrowernumber => $patron->borrowernumber,
                amount         => $fine,
                due            => output_pref($ten_days_ago)
            }
        );
        is(
            int( $patron->account->balance() ),
            10, "Overdue fine of 10 days overdue"
        );

        # Fake longoverdue with charge and not marking returned
        LostItem( $item->itemnumber, 'cronjob', 0 );
        is(
            int( $patron->account->balance() ),
            17, "Lost fine of 7 plus 10 days overdue"
        );

        # Now we return it today
        AddReturn( $item->barcode, $library->{branchcode} );
        is(
            int( $patron->account->balance() ),
            17, "Should have a single 10 days overdue fine and lost charge"
        );

        # Cleanup
        Koha::Account::Lines->search( { borrowernumber => $patron->borrowernumber } )->delete;
    };

    subtest 'bug 8338 | backdated return resulting in zero amount fine' => sub {

        plan tests => 17;

        t::lib::Mocks::mock_preference( 'CalculateFinesOnBackdate', 1 );

        my $issue = AddIssue( $patron, $item->barcode, $one_day_ago );    # date due was 1d ago

        # Fake fines cronjob on this checkout
        my ($fine) = CalcFine(
            $item,        $patron->categorycode, $library->{branchcode},
            $one_day_ago, $now
        );
        UpdateFine(
            {
                issue_id       => $issue->issue_id,
                itemnumber     => $item->itemnumber,
                borrowernumber => $patron->borrowernumber,
                amount         => $fine,
                due            => output_pref($one_day_ago)
            }
        );
        is(
            int( $patron->account->balance() ),
            1, "Overdue fine of 1 day overdue"
        );

        # Backdated return (dropbox mode example - charge should be removed)
        AddReturn( $item->barcode, $library->{branchcode}, 1, $one_day_ago );
        is(
            int( $patron->account->balance() ),
            0, "Overdue fine should be annulled"
        );
        my $lines = Koha::Account::Lines->search( { borrowernumber => $patron->borrowernumber } );
        is( $lines->count, 0, "Overdue fine accountline has been removed" );

        $issue = AddIssue( $patron, $item->barcode, $two_days_ago );    # date due was 2d ago

        # Fake fines cronjob on this checkout
        ($fine) = CalcFine(
            $item,         $patron->categorycode, $library->{branchcode},
            $two_days_ago, $now
        );
        UpdateFine(
            {
                issue_id       => $issue->issue_id,
                itemnumber     => $item->itemnumber,
                borrowernumber => $patron->borrowernumber,
                amount         => $fine,
                due            => output_pref($one_day_ago)
            }
        );
        is(
            int( $patron->account->balance() ),
            2, "Overdue fine of 2 days overdue"
        );

        # Payment made against fine
        $lines = Koha::Account::Lines->search( { borrowernumber => $patron->borrowernumber } );
        my $debit  = $lines->next;
        my $credit = $patron->account->add_credit(
            {
                amount    => 2,
                type      => 'PAYMENT',
                interface => 'test',
            }
        );
        $credit->apply( { debits => [$debit] } );

        is(
            int( $patron->account->balance() ),
            0, "Overdue fine should be paid off"
        );
        $lines = Koha::Account::Lines->search( { borrowernumber => $patron->borrowernumber } );
        is( $lines->count, 2, "Overdue (debit) and Payment (credit) present" );
        my $line = $lines->next;
        is( $line->amount + 0,            2, "Overdue fine amount remains as 2 days" );
        is( $line->amountoutstanding + 0, 0, "Overdue fine amountoutstanding reduced to 0" );

        # Backdated return (dropbox mode example - charge should be removed)
        AddReturn( $item->barcode, $library->{branchcode}, undef, $one_day_ago );
        is(
            int( $patron->account->balance() ),
            -1, "Refund credit has been applied"
        );
        $lines = Koha::Account::Lines->search(
            { borrowernumber => $patron->borrowernumber },
            { order_by       => { '-asc' => 'accountlines_id' } }
        );
        is( $lines->count, 3, "Overdue (debit), Payment (credit) and Refund (credit) are all present" );

        $line = $lines->next;
        is( $line->amount + 0,            1,          "Overdue fine amount has been reduced to 1" );
        is( $line->amountoutstanding + 0, 0,          "Overdue fine amount outstanding remains at 0" );
        is( $line->status,                'RETURNED', "Overdue fine is fixed" );
        $line = $lines->next;
        is( $line->amount + 0,            -2, "Original payment amount remains as 2" );
        is( $line->amountoutstanding + 0,  0, "Original payment remains applied" );
        $line = $lines->next;
        is( $line->amount + 0,            -1, "Refund amount correctly set to 1" );
        is( $line->amountoutstanding + 0, -1, "Refund amount outstanding unspent" );

        # Cleanup
        Koha::Account::Lines->search( { borrowernumber => $patron->borrowernumber } )->delete;
    };

    subtest 'bug 25417 | backdated return + exemptfine' => sub {

        plan tests => 2;

        t::lib::Mocks::mock_preference( 'CalculateFinesOnBackdate', 1 );

        my $issue = AddIssue( $patron, $item->barcode, $one_day_ago );    # date due was 1d ago

        # Fake fines cronjob on this checkout
        my ($fine) = CalcFine(
            $item,        $patron->categorycode, $library->{branchcode},
            $one_day_ago, $now
        );
        UpdateFine(
            {
                issue_id       => $issue->issue_id,
                itemnumber     => $item->itemnumber,
                borrowernumber => $patron->borrowernumber,
                amount         => $fine,
                due            => output_pref($one_day_ago)
            }
        );
        is(
            int( $patron->account->balance() ),
            1, "Overdue fine of 1 day overdue"
        );

        # Backdated return (dropbox mode example - charge should no longer exist)
        AddReturn( $item->barcode, $library->{branchcode}, 1, $one_day_ago );
        is(
            int( $patron->account->balance() ),
            0, "Overdue fine should be annulled"
        );

        # Cleanup
        Koha::Account::Lines->search( { borrowernumber => $patron->borrowernumber } )->delete;
    };

    subtest 'bug 24075 | backdated return with return datetime matching due datetime' => sub {
        plan tests => 7;

        t::lib::Mocks::mock_preference( 'CalculateFinesOnBackdate', 1 );

        my $due_date = dt_from_string;
        my $issue    = AddIssue( $patron, $item->barcode, $due_date );

        # Add fine
        UpdateFine(
            {
                issue_id       => $issue->issue_id,
                itemnumber     => $item->itemnumber,
                borrowernumber => $patron->borrowernumber,
                amount         => 0.25,
                due            => output_pref($due_date)
            }
        );
        is(
            $patron->account->balance(),
            0.25, 'Overdue fine of $0.25 recorded'
        );

        # Backdate return to exact due date and time
        my ( undef, $message ) = AddReturn(
            $item->barcode, $library->{branchcode},
            undef,          $due_date
        );

        my $accountline = Koha::Account::Lines->find( { issue_id => $issue->id } );
        ok( !$accountline, 'accountline removed as expected' );

        # Re-issue
        $issue = AddIssue( $patron, $item->barcode, $due_date );

        # Add fine
        UpdateFine(
            {
                issue_id       => $issue->issue_id,
                itemnumber     => $item->itemnumber,
                borrowernumber => $patron->borrowernumber,
                amount         => .25,
                due            => output_pref($due_date)
            }
        );
        is(
            $patron->account->balance(),
            0.25, 'Overdue fine of $0.25 recorded'
        );

        # Partial pay accruing fine
        my $lines = Koha::Account::Lines->search(
            {
                borrowernumber => $patron->borrowernumber,
                issue_id       => $issue->id
            }
        );
        my $debit  = $lines->next;
        my $credit = $patron->account->add_credit(
            {
                amount    => .20,
                type      => 'PAYMENT',
                interface => 'test',
            }
        );
        $credit->apply( { debits => [$debit] } );

        is( $patron->account->balance(), .05, 'Overdue fine reduced to $0.05' );

        # Backdate return to exact due date and time
        ( undef, $message ) = AddReturn(
            $item->barcode, $library->{branchcode},
            undef,          $due_date
        );

        $lines = Koha::Account::Lines->search(
            {
                borrowernumber => $patron->borrowernumber,
                old_issue_id   => $issue->id
            }
        );
        $accountline = $lines->next;
        is(
            $accountline->amountoutstanding + 0,
            0, 'Partially paid fee amount outstanding was reduced to 0'
        );
        is(
            $accountline->amount + 0,
            0, 'Partially paid fee amount was reduced to 0'
        );
        is( $patron->account->balance(), -0.20, 'Patron refund recorded' );

        # Cleanup
        Koha::Account::Lines->search( { borrowernumber => $patron->borrowernumber } )->delete;
    };

    subtest 'enh 23091 | Lost item return policies' => sub {
        plan tests => 5;

        my $manager = $builder->build_object( { class => "Koha::Patrons" } );

        my $branchcode_false =
            $builder->build( { source => 'Branch' } )->{branchcode};
        my $specific_rule_false = $builder->build(
            {
                source => 'CirculationRule',
                value  => {
                    branchcode   => $branchcode_false,
                    categorycode => undef,
                    itemtype     => undef,
                    rule_name    => 'lostreturn',
                    rule_value   => 0
                }
            }
        );
        my $branchcode_refund =
            $builder->build( { source => 'Branch' } )->{branchcode};
        my $specific_rule_refund = $builder->build(
            {
                source => 'CirculationRule',
                value  => {
                    branchcode   => $branchcode_refund,
                    categorycode => undef,
                    itemtype     => undef,
                    rule_name    => 'lostreturn',
                    rule_value   => 'refund'
                }
            }
        );
        my $branchcode_restore =
            $builder->build( { source => 'Branch' } )->{branchcode};
        my $specific_rule_restore = $builder->build(
            {
                source => 'CirculationRule',
                value  => {
                    branchcode   => $branchcode_restore,
                    categorycode => undef,
                    itemtype     => undef,
                    rule_name    => 'lostreturn',
                    rule_value   => 'restore'
                }
            }
        );
        my $branchcode_charge =
            $builder->build( { source => 'Branch' } )->{branchcode};
        my $specific_rule_charge = $builder->build(
            {
                source => 'CirculationRule',
                value  => {
                    branchcode   => $branchcode_charge,
                    categorycode => undef,
                    itemtype     => undef,
                    rule_name    => 'lostreturn',
                    rule_value   => 'charge'
                }
            }
        );

        my $branchcode_refund_unpaid =
            $builder->build( { source => 'Branch' } )->{branchcode};
        my $specific_rule_refund_unpaid = $builder->build(
            {
                source => 'CirculationRule',
                value  => {
                    branchcode   => $branchcode_refund_unpaid,
                    categorycode => undef,
                    itemtype     => undef,
                    rule_name    => 'lostreturn',
                    rule_value   => 'refund_unpaid'
                }
            }
        );

        my $replacement_amount = 99.00;
        t::lib::Mocks::mock_preference( 'AllowReturnToBranch',          'anywhere' );
        t::lib::Mocks::mock_preference( 'WhenLostChargeReplacementFee', 1 );
        t::lib::Mocks::mock_preference( 'WhenLostForgiveFine',          0 );
        t::lib::Mocks::mock_preference( 'BlockReturnOfLostItems',       0 );
        t::lib::Mocks::mock_preference(
            'RefundLostOnReturnControl',
            'CheckinLibrary'
        );
        t::lib::Mocks::mock_preference(
            'NoRefundOnLostReturnedItemsAge',
            undef
        );
        t::lib::Mocks::mock_preference( 'UseCashRegisters', 0 );

        subtest 'lostreturn | refund_unpaid' => sub {
            plan tests => 21;

            t::lib::Mocks::mock_userenv( { patron => $manager, branchcode => $branchcode_refund_unpaid } );

            my $item = $builder->build_sample_item( { replacementprice => $replacement_amount } );

            # Issue the item
            my $issue = C4::Circulation::AddIssue( $patron, $item->barcode );

            # Mark item as lost
            $item->itemlost(3)->store;
            C4::Circulation::LostItem( $item->itemnumber, 1 );

            my $lost_fee_lines = Koha::Account::Lines->search(
                {
                    borrowernumber  => $patron->id,
                    itemnumber      => $item->itemnumber,
                    debit_type_code => 'LOST'
                }
            );
            is( $lost_fee_lines->count, 1, 'Lost item fee produced' );
            my $lost_fee_line = $lost_fee_lines->next;
            is(
                int( $lost_fee_line->amount ),
                $replacement_amount, 'The right LOST amount is generated'
            );
            is(
                int( $lost_fee_line->amountoutstanding ),
                $replacement_amount,
                'The right LOST amountoutstanding is generated'
            );
            is( $lost_fee_line->status, undef, 'The LOST status was not set' );

            is(
                int( $patron->account->balance ),
                $replacement_amount,
                "Account balance equals the replacement amount after being charged lost fee when no payments has been made"
            );

            # Return lost item without any payments having been made
            my ( $returned, $message ) = AddReturn( $item->barcode, $branchcode_refund_unpaid );

            $lost_fee_line->discard_changes;

            is( int( $lost_fee_line->amount ),            $replacement_amount, 'The LOST amount is left intact' );
            is( int( $lost_fee_line->amountoutstanding ), 0,                   'The LOST amountoutstanding is zero' );
            is( $lost_fee_line->status,                   'FOUND',             'The FOUND status was set' );
            is(
                int( $patron->account->balance ),
                0,
                'Account balance should be zero after returning item with lost fee when no payments has been made'
            );

            # Create a second item
            $item = $builder->build_sample_item( { replacementprice => $replacement_amount } );

            # Issue the item
            $issue = C4::Circulation::AddIssue( $patron, $item->barcode );

            # Mark item as lost
            $item->itemlost(3)->store;
            C4::Circulation::LostItem( $item->itemnumber, 1 );

            $lost_fee_lines = Koha::Account::Lines->search(
                {
                    borrowernumber  => $patron->id,
                    itemnumber      => $item->itemnumber,
                    debit_type_code => 'LOST'
                }
            );
            is( $lost_fee_lines->count, 1, 'Lost item fee produced' );
            $lost_fee_line = $lost_fee_lines->next;

            # Make partial payment
            $patron->account->payin_amount(
                {
                    type         => 'PAYMENT',
                    interface    => 'intranet',
                    payment_type => 'CASH',
                    user_id      => $patron->borrowernumber,
                    amount       => 39.00,
                    debits       => [$lost_fee_line]
                }
            );

            $lost_fee_line->discard_changes;

            is(
                int( $lost_fee_line->amountoutstanding ),
                60,
                'The LOST amountoutstanding is the expected amount after partial payment of lost fee'
            );

            is(
                int( $patron->account->balance ),
                60,
                'Account balance is the expected amount after partial payment of lost fee'
            );

            # Return lost item with partial payment having been made
            ( $returned, $message ) = AddReturn( $item->barcode, $branchcode_refund_unpaid );

            $lost_fee_line->discard_changes;

            is(
                int( $lost_fee_line->amountoutstanding ), 0,
                'The LOST amountoutstanding is zero after returning lost item with partial payment'
            );
            is( $lost_fee_line->status, 'FOUND', 'The FOUND status was set for lost item with partial payment' );
            is(
                int( $patron->account->balance ),
                0,
                'Account balance should be zero after returning item with lost fee when partial payment has been made'
            );

            # Create a third item
            $item = $builder->build_sample_item( { replacementprice => $replacement_amount } );

            # Issue the item
            $issue = C4::Circulation::AddIssue( $patron, $item->barcode );

            # Mark item as lost
            $item->itemlost(3)->store;
            C4::Circulation::LostItem( $item->itemnumber, 1 );

            $lost_fee_lines = Koha::Account::Lines->search(
                {
                    borrowernumber  => $patron->id,
                    itemnumber      => $item->itemnumber,
                    debit_type_code => 'LOST'
                }
            );
            is( $lost_fee_lines->count, 1, 'Lost item fee produced' );
            $lost_fee_line = $lost_fee_lines->next;

            # Make full payment
            $patron->account->payin_amount(
                {
                    type         => 'PAYMENT',
                    interface    => 'intranet',
                    payment_type => 'CASH',
                    user_id      => $patron->borrowernumber,
                    amount       => $replacement_amount,
                    debits       => [$lost_fee_line]
                }
            );

            $lost_fee_line->discard_changes;

            is(
                int( $lost_fee_line->amountoutstanding ),
                0,
                'The LOST amountoutstanding is the expected amount after partial payment of lost fee'
            );

            is(
                int( $patron->account->balance ),
                0,
                'Account balance is the expected amount after partial payment of lost fee'
            );

            # Return lost item with partial payment having been made
            ( $returned, $message ) = AddReturn( $item->barcode, $branchcode_refund_unpaid );

            $lost_fee_line->discard_changes;

            is(
                int( $lost_fee_line->amountoutstanding ), 0,
                'The LOST amountoutstanding is zero after returning lost item with full payment'
            );
            is( $lost_fee_line->status, 'FOUND', 'The FOUND status was set for lost item with partial payment' );
            is(
                int( $patron->account->balance ),
                0,
                'Account balance should be zero after returning item with lost fee when full payment has been made'
            );
        };

        subtest 'lostreturn | false' => sub {
            plan tests => 12;

            t::lib::Mocks::mock_userenv( { patron => $manager, branchcode => $branchcode_false } );

            my $item = $builder->build_sample_item( { replacementprice => $replacement_amount } );

            # Issue the item
            my $issue = C4::Circulation::AddIssue( $patron, $item->barcode, $ten_days_ago );

            # Fake fines cronjob on this checkout
            my ($fine) = CalcFine(
                $item,         $patron->categorycode, $library->{branchcode},
                $ten_days_ago, $now
            );
            UpdateFine(
                {
                    issue_id       => $issue->issue_id,
                    itemnumber     => $item->itemnumber,
                    borrowernumber => $patron->borrowernumber,
                    amount         => $fine,
                    due            => output_pref($ten_days_ago)
                }
            );
            my $overdue_fees = Koha::Account::Lines->search(
                {
                    borrowernumber  => $patron->id,
                    itemnumber      => $item->itemnumber,
                    debit_type_code => 'OVERDUE'
                }
            );
            is( $overdue_fees->count, 1, 'Overdue item fee produced' );
            my $overdue_fee = $overdue_fees->next;
            is(
                $overdue_fee->amount + 0,
                10, 'The right OVERDUE amount is generated'
            );
            is(
                $overdue_fee->amountoutstanding + 0,
                10,
                'The right OVERDUE amountoutstanding is generated'
            );

            # Simulate item marked as lost
            $item->itemlost(3)->store;
            C4::Circulation::LostItem( $item->itemnumber, 1 );

            my $lost_fee_lines = Koha::Account::Lines->search(
                {
                    borrowernumber  => $patron->id,
                    itemnumber      => $item->itemnumber,
                    debit_type_code => 'LOST'
                }
            );
            is( $lost_fee_lines->count, 1, 'Lost item fee produced' );
            my $lost_fee_line = $lost_fee_lines->next;
            is(
                $lost_fee_line->amount + 0,
                $replacement_amount, 'The right LOST amount is generated'
            );
            is(
                $lost_fee_line->amountoutstanding + 0,
                $replacement_amount,
                'The right LOST amountoutstanding is generated'
            );
            is( $lost_fee_line->status, undef, 'The LOST status was not set' );

            # Return lost item
            my ( $returned, $message ) = AddReturn( $item->barcode, $branchcode_false, undef, $five_days_ago );

            $overdue_fee->discard_changes;
            is(
                $overdue_fee->amount + 0,
                10, 'The OVERDUE amount is left intact'
            );
            is(
                $overdue_fee->amountoutstanding + 0,
                10,
                'The OVERDUE amountoutstanding is left intact'
            );

            $lost_fee_line->discard_changes;
            is(
                $lost_fee_line->amount + 0,
                $replacement_amount, 'The LOST amount is left intact'
            );
            is(
                $lost_fee_line->amountoutstanding + 0,
                $replacement_amount,
                'The LOST amountoutstanding is left intact'
            );

            # FIXME: Should we set the LOST fee status to 'FOUND' regardless of whether we're refunding or not?
            is( $lost_fee_line->status, undef, 'The LOST status was not set' );
        };

        subtest 'lostreturn | refund' => sub {
            plan tests => 12;

            t::lib::Mocks::mock_userenv( { patron => $manager, branchcode => $branchcode_refund } );

            my $item = $builder->build_sample_item( { replacementprice => $replacement_amount } );

            # Issue the item
            my $issue = C4::Circulation::AddIssue( $patron, $item->barcode, $ten_days_ago );

            # Fake fines cronjob on this checkout
            my ($fine) = CalcFine(
                $item,         $patron->categorycode, $library->{branchcode},
                $ten_days_ago, $now
            );
            UpdateFine(
                {
                    issue_id       => $issue->issue_id,
                    itemnumber     => $item->itemnumber,
                    borrowernumber => $patron->borrowernumber,
                    amount         => $fine,
                    due            => output_pref($ten_days_ago)
                }
            );
            my $overdue_fees = Koha::Account::Lines->search(
                {
                    borrowernumber  => $patron->id,
                    itemnumber      => $item->itemnumber,
                    debit_type_code => 'OVERDUE'
                }
            );
            is( $overdue_fees->count, 1, 'Overdue item fee produced' );
            my $overdue_fee = $overdue_fees->next;
            is(
                $overdue_fee->amount + 0,
                10, 'The right OVERDUE amount is generated'
            );
            is(
                $overdue_fee->amountoutstanding + 0,
                10,
                'The right OVERDUE amountoutstanding is generated'
            );

            # Simulate item marked as lost
            $item->itemlost(3)->store;
            C4::Circulation::LostItem( $item->itemnumber, 1 );

            my $lost_fee_lines = Koha::Account::Lines->search(
                {
                    borrowernumber  => $patron->id,
                    itemnumber      => $item->itemnumber,
                    debit_type_code => 'LOST'
                }
            );
            is( $lost_fee_lines->count, 1, 'Lost item fee produced' );
            my $lost_fee_line = $lost_fee_lines->next;
            is(
                $lost_fee_line->amount + 0,
                $replacement_amount, 'The right LOST amount is generated'
            );
            is(
                $lost_fee_line->amountoutstanding + 0,
                $replacement_amount,
                'The right LOST amountoutstanding is generated'
            );
            is( $lost_fee_line->status, undef, 'The LOST status was not set' );

            # Return the lost item
            my ( undef, $message ) = AddReturn( $item->barcode, $branchcode_refund, undef, $five_days_ago );

            $overdue_fee->discard_changes;
            is(
                $overdue_fee->amount + 0,
                10, 'The OVERDUE amount is left intact'
            );
            is(
                $overdue_fee->amountoutstanding + 0,
                10,
                'The OVERDUE amountoutstanding is left intact'
            );

            $lost_fee_line->discard_changes;
            is(
                $lost_fee_line->amount + 0,
                $replacement_amount, 'The LOST amount is left intact'
            );
            is(
                $lost_fee_line->amountoutstanding + 0,
                0,
                'The LOST amountoutstanding is refunded'
            );
            is( $lost_fee_line->status, 'FOUND', 'The LOST status was set to FOUND' );
        };

        subtest 'lostreturn | restore' => sub {
            plan tests => 13;

            t::lib::Mocks::mock_userenv( { patron => $manager, branchcode => $branchcode_restore } );

            my $item = $builder->build_sample_item( { replacementprice => $replacement_amount } );

            # Issue the item
            my $issue = C4::Circulation::AddIssue( $patron, $item->barcode, $ten_days_ago );

            # Fake fines cronjob on this checkout
            my ($fine) = CalcFine(
                $item,         $patron->categorycode, $library->{branchcode},
                $ten_days_ago, $now
            );
            UpdateFine(
                {
                    issue_id       => $issue->issue_id,
                    itemnumber     => $item->itemnumber,
                    borrowernumber => $patron->borrowernumber,
                    amount         => $fine,
                    due            => output_pref($ten_days_ago)
                }
            );
            my $overdue_fees = Koha::Account::Lines->search(
                {
                    borrowernumber  => $patron->id,
                    itemnumber      => $item->itemnumber,
                    debit_type_code => 'OVERDUE'
                }
            );
            is( $overdue_fees->count, 1, 'Overdue item fee produced' );
            my $overdue_fee = $overdue_fees->next;
            is(
                $overdue_fee->amount + 0,
                10, 'The right OVERDUE amount is generated'
            );
            is(
                $overdue_fee->amountoutstanding + 0,
                10,
                'The right OVERDUE amountoutstanding is generated'
            );

            # Simulate item marked as lost
            $item->itemlost(3)->store;
            C4::Circulation::LostItem( $item->itemnumber, 1 );

            my $lost_fee_lines = Koha::Account::Lines->search(
                {
                    borrowernumber  => $patron->id,
                    itemnumber      => $item->itemnumber,
                    debit_type_code => 'LOST'
                }
            );
            is( $lost_fee_lines->count, 1, 'Lost item fee produced' );
            my $lost_fee_line = $lost_fee_lines->next;
            is(
                $lost_fee_line->amount + 0,
                $replacement_amount, 'The right LOST amount is generated'
            );
            is(
                $lost_fee_line->amountoutstanding + 0,
                $replacement_amount,
                'The right LOST amountoutstanding is generated'
            );
            is( $lost_fee_line->status, undef, 'The LOST status was not set' );

            # Simulate refunding overdue fees upon marking item as lost
            my $overdue_forgive = $patron->account->add_credit(
                {
                    amount     => 10.00,
                    user_id    => $manager->borrowernumber,
                    library_id => $branchcode_restore,
                    interface  => 'test',
                    type       => 'FORGIVEN',
                    item_id    => $item->itemnumber
                }
            );
            $overdue_forgive->apply( { debits => [$overdue_fee] } );
            $overdue_fee->discard_changes;
            is( $overdue_fee->amountoutstanding + 0, 0, 'Overdue fee forgiven' );

            # Do nothing
            my ( undef, $message ) = AddReturn( $item->barcode, $branchcode_restore, undef, $five_days_ago );

            $overdue_fee->discard_changes;
            is(
                $overdue_fee->amount + 0,
                10, 'The OVERDUE amount is left intact'
            );
            is(
                $overdue_fee->amountoutstanding + 0,
                10,
                'The OVERDUE amountoutstanding is restored'
            );

            $lost_fee_line->discard_changes;
            is(
                $lost_fee_line->amount + 0,
                $replacement_amount, 'The LOST amount is left intact'
            );
            is(
                $lost_fee_line->amountoutstanding + 0,
                0,
                'The LOST amountoutstanding is refunded'
            );
            is( $lost_fee_line->status, 'FOUND', 'The LOST status was set to FOUND' );
        };

        subtest 'lostreturn | charge' => sub {
            plan tests => 18;

            t::lib::Mocks::mock_userenv( { patron => $manager, branchcode => $branchcode_charge } );

            my $item = $builder->build_sample_item( { replacementprice => $replacement_amount } );

            # Issue the item
            my $issue = C4::Circulation::AddIssue( $patron, $item->barcode, $ten_days_ago );

            # Fake fines cronjob on this checkout
            my ($fine) = CalcFine(
                $item,         $patron->categorycode, $library->{branchcode},
                $ten_days_ago, $now
            );
            UpdateFine(
                {
                    issue_id       => $issue->issue_id,
                    itemnumber     => $item->itemnumber,
                    borrowernumber => $patron->borrowernumber,
                    amount         => $fine,
                    due            => output_pref($ten_days_ago)
                }
            );
            my $overdue_fees = Koha::Account::Lines->search(
                {
                    borrowernumber  => $patron->id,
                    itemnumber      => $item->itemnumber,
                    debit_type_code => 'OVERDUE'
                }
            );
            is( $overdue_fees->count, 1, 'Overdue item fee produced' );
            my $overdue_fee = $overdue_fees->next;
            is(
                $overdue_fee->amount + 0,
                10, 'The right OVERDUE amount is generated'
            );
            is(
                $overdue_fee->amountoutstanding + 0,
                10,
                'The right OVERDUE amountoutstanding is generated'
            );

            # Simulate item marked as lost
            $item->itemlost(3)->store;
            C4::Circulation::LostItem( $item->itemnumber, 1 );

            my $lost_fee_lines = Koha::Account::Lines->search(
                {
                    borrowernumber  => $patron->id,
                    itemnumber      => $item->itemnumber,
                    debit_type_code => 'LOST'
                }
            );
            is( $lost_fee_lines->count, 1, 'Lost item fee produced' );
            my $lost_fee_line = $lost_fee_lines->next;
            is(
                $lost_fee_line->amount + 0,
                $replacement_amount, 'The right LOST amount is generated'
            );
            is(
                $lost_fee_line->amountoutstanding + 0,
                $replacement_amount,
                'The right LOST amountoutstanding is generated'
            );
            is( $lost_fee_line->status, undef, 'The LOST status was not set' );

            # Simulate refunding overdue fees upon marking item as lost
            my $overdue_forgive = $patron->account->add_credit(
                {
                    amount     => 10.00,
                    user_id    => $manager->borrowernumber,
                    library_id => $branchcode_charge,
                    interface  => 'test',
                    type       => 'FORGIVEN',
                    item_id    => $item->itemnumber
                }
            );
            $overdue_forgive->apply( { debits => [$overdue_fee] } );
            $overdue_fee->discard_changes;
            is( $overdue_fee->amountoutstanding + 0, 0, 'Overdue fee forgiven' );

            # Do nothing
            my ( undef, $message ) = AddReturn( $item->barcode, $branchcode_charge, undef, $five_days_ago );

            $lost_fee_line->discard_changes;
            is(
                $lost_fee_line->amount + 0,
                $replacement_amount, 'The LOST amount is left intact'
            );
            is(
                $lost_fee_line->amountoutstanding + 0,
                0,
                'The LOST amountoutstanding is refunded'
            );
            is( $lost_fee_line->status, 'FOUND', 'The LOST status was set to FOUND' );

            $overdue_fees = Koha::Account::Lines->search(
                {
                    borrowernumber  => $patron->id,
                    itemnumber      => $item->itemnumber,
                    debit_type_code => 'OVERDUE'
                },
                { order_by => { '-asc' => 'accountlines_id' } }
            );
            is( $overdue_fees->count, 2, 'A second OVERDUE fee has been added' );
            $overdue_fee = $overdue_fees->next;
            is(
                $overdue_fee->amount + 0,
                10, 'The original OVERDUE amount is left intact'
            );
            is(
                $overdue_fee->amountoutstanding + 0,
                0,
                'The original OVERDUE amountoutstanding is left as forgiven'
            );
            $overdue_fee = $overdue_fees->next;
            is(
                $overdue_fee->amount + 0,
                5, 'The new OVERDUE amount is correct for the backdated return'
            );
            is(
                $overdue_fee->amountoutstanding + 0,
                5,
                'The new OVERDUE amountoutstanding is correct for the backdated return'
            );

            my $patron_2 = $builder->build_object(
                {
                    class => 'Koha::Patrons',
                    value => { categorycode => $patron_category->{categorycode} }
                }
            );
            $issue = C4::Circulation::AddIssue( $patron_2, $item->barcode, $five_days_ago );

            # Do nothing
            my $four_days_ago = $now->clone->subtract( days => 4 );
            ( undef, $message ) = AddReturn( $item->barcode, $branchcode_charge, undef, $four_days_ago );
            my $overdue_fees_2 = Koha::Account::Lines->search(
                {
                    borrowernumber  => $patron_2->id,
                    itemnumber      => $item->itemnumber,
                    debit_type_code => 'OVERDUE'
                }
            );
            is( $overdue_fees_2->count, 1, 'Normal overdue generated when item returned late' );

            # Simulate item marked as lost
            $item->itemlost(2)->store;
            $item->discard_changes();

            #C4::Circulation::LostItem( $item->itemnumber, 1 );
            ( undef, $message ) = AddReturn( $item->barcode, $branchcode_charge, undef );
            $overdue_fees_2 = Koha::Account::Lines->search(
                {
                    borrowernumber  => $patron_2->id,
                    itemnumber      => $item->itemnumber,
                    debit_type_code => 'OVERDUE'
                }
            );
            is(
                $overdue_fees_2->count, 1,
                'No overdue generated when an item previously lost by a patron is lost after another patron has borrwed it'
            );
        };
    };
};

subtest '_FixOverduesOnReturn' => sub {
    plan tests => 14;

    my $manager = $builder->build_object( { class => "Koha::Patrons" } );
    t::lib::Mocks::mock_userenv( { patron => $manager, branchcode => $manager->branchcode } );

    my $biblio = $builder->build_sample_biblio( { author => 'Hall, Kylie' } );

    my $branchcode = $library2->{branchcode};

    my $item = $builder->build_sample_item(
        {
            biblionumber     => $biblio->biblionumber,
            library          => $branchcode,
            replacementprice => 99.00,
            itype            => $itemtype,
        }
    );

    my $patron = $builder->build( { source => 'Borrower' } );

    ## Start with basic call, should just close out the open fine
    my $accountline = Koha::Account::Line->new(
        {
            borrowernumber    => $patron->{borrowernumber},
            debit_type_code   => 'OVERDUE',
            status            => 'UNRETURNED',
            itemnumber        => $item->itemnumber,
            amount            => 99.00,
            amountoutstanding => 99.00,
            interface         => 'test',
        }
    )->store();

    C4::Circulation::_FixOverduesOnReturn( $patron->{borrowernumber}, $item->itemnumber, undef, 'RETURNED' );

    $accountline->_result()->discard_changes();

    is( $accountline->amountoutstanding + 0, 99, 'Fine has the same amount outstanding as previously' );
    isnt(
        $accountline->status, 'UNRETURNED',
        'Open fine ( account type OVERDUE ) has been closed out ( status not UNRETURNED )'
    );
    is( $accountline->status, 'RETURNED', 'Passed status has been used to set as RETURNED )' );

    ## Run again, with exemptfine enabled
    $accountline->set(
        {
            debit_type_code   => 'OVERDUE',
            status            => 'UNRETURNED',
            amountoutstanding => 99.00,
        }
    )->store();

    C4::Circulation::_FixOverduesOnReturn( $patron->{borrowernumber}, $item->itemnumber, 1, 'RETURNED' );

    $accountline->_result()->discard_changes();
    my $offset = Koha::Account::Offsets->search( { debit_id => $accountline->id, type => 'APPLY' } )->next();

    is( $accountline->amountoutstanding + 0, 0, 'Fine amountoutstanding has been reduced to 0' );
    isnt(
        $accountline->status, 'UNRETURNED',
        'Open fine ( account type OVERDUE ) has been closed out ( status not UNRETURNED )'
    );
    is(
        $accountline->status, 'RETURNED',
        'Open fine ( account type OVERDUE ) has been set to returned ( status RETURNED )'
    );
    is( ref $offset,         "Koha::Account::Offset", "Found matching offset for fine reduction via forgiveness" );
    is( $offset->amount + 0, -99,                     "Amount of offset is correct" );
    my $credit = $offset->credit;
    is( ref $credit,                    "Koha::Account::Line", "Found matching credit for fine forgiveness" );
    is( $credit->amount + 0,            -99,                   "Credit amount is set correctly" );
    is( $credit->amountoutstanding + 0,  0,                    "Credit amountoutstanding is correctly set to 0" );

    # Bug 25417 - Only forgive fines where there is an amount outstanding to forgive
    $accountline->set(
        {
            debit_type_code   => 'OVERDUE',
            status            => 'UNRETURNED',
            amountoutstanding => 0.00,
        }
    )->store();
    $offset->delete;

    C4::Circulation::_FixOverduesOnReturn( $patron->{borrowernumber}, $item->itemnumber, 1, 'RETURNED' );

    $accountline->_result()->discard_changes();
    $offset = Koha::Account::Offsets->search( { debit_id => $accountline->id, type => 'CREATE' } )->next();
    is( $offset, undef, "No offset created when trying to forgive fine with no outstanding balance" );
    isnt(
        $accountline->status, 'UNRETURNED',
        'Open fine ( account type OVERDUE ) has been closed out ( status not UNRETURNED )'
    );
    is( $accountline->status, 'RETURNED', 'Passed status has been used to set as RETURNED )' );
};

subtest 'Set waiting flag' => sub {
    plan tests => 11;

    my $library_1 = $builder->build( { source => 'Branch' } );
    my $patron_1  = $builder->build(
        {
            source => 'Borrower',
            value  => { branchcode => $library_1->{branchcode}, categorycode => $patron_category->{categorycode} }
        }
    );
    my $library_2 = $builder->build( { source => 'Branch' } );
    my $patron_2  = $builder->build(
        {
            source => 'Borrower',
            value  => { branchcode => $library_2->{branchcode}, categorycode => $patron_category->{categorycode} }
        }
    );

    my $item = $builder->build_sample_item(
        {
            library => $library_1->{branchcode},
        }
    );

    set_userenv($library_2);
    my $reserve_id = AddReserve(
        {
            branchcode     => $library_2->{branchcode},
            borrowernumber => $patron_2->{borrowernumber},
            biblionumber   => $item->biblionumber,
            priority       => 1,
            itemnumber     => $item->itemnumber,
        }
    );

    set_userenv($library_1);
    my $do_transfer = 1;
    my ( $res, $rr ) = AddReturn( $item->barcode, $library_1->{branchcode} );
    ModReserveAffect( $item->itemnumber, undef, $do_transfer, $reserve_id );
    my $hold = Koha::Holds->find($reserve_id);
    is( $hold->found, 'T', 'Hold is in transit' );

    my ($status) = CheckReserves($item);
    is( $status, 'Transferred', 'Hold is not waiting yet' );

    set_userenv($library_2);
    $do_transfer = 0;
    AddReturn( $item->barcode, $library_2->{branchcode} );
    ModReserveAffect( $item->itemnumber, undef, $do_transfer, $reserve_id );
    $hold = Koha::Holds->find($reserve_id);
    is( $hold->found, 'W', 'Hold is waiting' );
    ($status) = CheckReserves($item);
    is( $status, 'Waiting', 'Now the hold is waiting' );

    #Bug 21944 - Waiting transfer checked in at branch other than pickup location
    set_userenv($library_1);
    ( undef, my $messages, undef, undef ) = AddReturn( $item->barcode, $library_1->{branchcode} );
    $hold = Koha::Holds->find($reserve_id);
    is( $hold->found,                      undef,             'Hold is no longer marked waiting' );
    is( $hold->priority,                   1,                 "Hold is now priority one again" );
    is( $hold->waitingdate,                undef,             "Hold no longer has a waiting date" );
    is( $hold->itemnumber,                 $item->itemnumber, "Hold has retained its' itemnumber" );
    is( $messages->{ResFound}->{ResFound}, "Reserved",        "Hold is still returned" );
    is( $messages->{ResFound}->{found},    undef,             "Hold is no longer marked found in return message" );
    is( $messages->{ResFound}->{priority}, 1,                 "Hold is priority 1 in return message" );
};

subtest 'Cancel transfers on lost items' => sub {
    plan tests => 6;

    my $library_to    = $builder->build_object( { class => 'Koha::Libraries' } );
    my $item          = $builder->build_sample_item();
    my $holdingbranch = $item->holdingbranch;

    # Historic transfer (datearrived is defined)
    my $old_transfer = $builder->build_object(
        {
            class => 'Koha::Item::Transfers',
            value => {
                itemnumber    => $item->itemnumber,
                frombranch    => $holdingbranch,
                tobranch      => $library_to->branchcode,
                reason        => 'Manual',
                datesent      => \'NOW()',
                datearrived   => \'NOW()',
                datecancelled => undef,
                daterequested => \'NOW()'
            }
        }
    );

    # Queued transfer (datesent is undefined)
    my $transfer_1 = $builder->build_object(
        {
            class => 'Koha::Item::Transfers',
            value => {
                itemnumber    => $item->itemnumber,
                frombranch    => $holdingbranch,
                tobranch      => $library_to->branchcode,
                reason        => 'Manual',
                datesent      => undef,
                datearrived   => undef,
                datecancelled => undef,
                daterequested => \'NOW()'
            }
        }
    );

    # In transit transfer (datesent is defined, datearrived and datecancelled are both undefined)
    my $transfer_2 = $builder->build_object(
        {
            class => 'Koha::Item::Transfers',
            value => {
                itemnumber    => $item->itemnumber,
                frombranch    => $holdingbranch,
                tobranch      => $library_to->branchcode,
                reason        => 'Manual',
                datesent      => \'NOW()',
                datearrived   => undef,
                datecancelled => undef,
                daterequested => \'NOW()'
            }
        }
    );

    # Simulate item being marked as lost
    $item->itemlost(1)->store;
    LostItem( $item->itemnumber, 'test', 1 );

    $transfer_1->discard_changes;
    isnt( $transfer_1->datecancelled, undef, "Queud transfer was cancelled upon item lost" );
    is( $transfer_1->cancellation_reason, 'ItemLost', "Cancellation reason was set to 'ItemLost'" );
    $transfer_2->discard_changes;
    isnt( $transfer_2->datecancelled, undef, "Active transfer was cancelled upon item lost" );
    is( $transfer_2->cancellation_reason, 'ItemLost', "Cancellation reason was set to 'ItemLost'" );
    $old_transfer->discard_changes;
    is( $old_transfer->datecancelled, undef, "Old transfers are unaffected" );
    $item->discard_changes;
    is( $item->holdingbranch, $holdingbranch, "Items holding branch remains unchanged" );
};

subtest 'CanBookBeIssued | is_overdue' => sub {
    plan tests => 3;

    # Set a simple circ policy
    Koha::CirculationRules->set_rules(
        {
            categorycode => undef,
            branchcode   => undef,
            itemtype     => undef,
            rules        => {
                maxissueqty     => 1,
                reservesallowed => 25,
                issuelength     => 14,
                lengthunit      => 'days',
                renewalsallowed => 1,
                renewalperiod   => 7,
                norenewalbefore => undef,
                auto_renew      => 0,
                fine            => .10,
                chargeperiod    => 1,
            }
        }
    );

    my $now          = dt_from_string()->truncate( to => 'day' );
    my $five_days_go = $now->clone->add( days => 5 );
    my $ten_days_go  = $now->clone->add( days => 10 );
    my $library      = $builder->build( { source => 'Branch' } );
    my $patron       = $builder->build_object(
        { class => 'Koha::Patrons', value => { categorycode => $patron_category->{categorycode} } } );

    my $item = $builder->build_sample_item(
        {
            library => $library->{branchcode},
        }
    );

    my $issue       = AddIssue( $patron, $item->barcode, $five_days_go );             # date due was 10d ago
    my $actualissue = Koha::Checkouts->find( { itemnumber => $item->itemnumber } );
    is(
        output_pref( { str => $actualissue->date_due, dateonly => 1 } ),
        output_pref( { str => $five_days_go, dateonly => 1 } ), "First issue works"
    );
    my ( $issuingimpossible, $needsconfirmation ) =
        CanBookBeIssued( $patron, $item->barcode, $ten_days_go, undef, undef, undef );
    is( $needsconfirmation->{RENEW_ISSUE}, 1,     "This is a renewal" );
    is( $needsconfirmation->{TOO_MANY},    undef, "Not too many, is a renewal" );
};

subtest 'ItemsDeniedRenewal rules are checked' => sub {
    plan tests => 4;

    my $idr_lib = $builder->build_object( { class => 'Koha::Libraries' } );
    Koha::CirculationRules->set_rules(
        {
            categorycode => '*',
            itemtype     => '*',
            branchcode   => $idr_lib->branchcode,
            rules        => {
                reservesallowed => 25,
                issuelength     => 14,
                lengthunit      => 'days',
                renewalsallowed => 10,
                renewalperiod   => 7,
                norenewalbefore => undef,
                auto_renew      => 0,
                fine            => .10,
                chargeperiod    => 1,
            }
        }
    );

    my $allow_book = $builder->build_sample_item(
        {
            homebranch    => $idr_lib->branchcode,
            holdingbranch => $idr_lib->branchcode,
        }
    );

    my $idr_borrower = $builder->build_object(
        {
            class => 'Koha::Patrons',
            value => {
                branchcode => $idr_lib->branchcode,
            }
        }
    );
    my $future = dt_from_string->add( days => 1 );
    my $issue  = $builder->build_object(
        {
            class => 'Koha::Checkouts',
            value => {
                returndate      => undef,
                renewals_count  => 0,
                auto_renew      => 0,
                borrowernumber  => $idr_borrower->borrowernumber,
                itemnumber      => $allow_book->itemnumber,
                onsite_checkout => 0,
                date_due        => $future,
            }
        }
    );

    my $mock_item_class = Test::MockModule->new("Koha::Item");
    $mock_item_class->mock( 'is_denied_renewal', sub { return 1; } );

    my ( $mayrenew, $error ) = CanBookBeRenewed( $idr_borrower, $issue );
    is( $mayrenew, 0,                     'Renewal blocked when $item->is_denied_renewal returns true' );
    is( $error,    'item_denied_renewal', 'Renewal blocked when $item->is_denied_renewal returns true' );

    $mock_item_class->unmock('is_denied_renewal');
    $mock_item_class->mock( 'is_denied_renewal', sub { return 0; } );

    ( $mayrenew, $error ) = CanBookBeRenewed( $idr_borrower, $issue );
    is( $mayrenew, 1,     'Renewal allowed when $item->is_denied_renewal returns false' );
    is( $error,    undef, 'Renewal allowed when $item->is_denied_renewal returns false' );

    $mock_item_class->unmock('is_denied_renewal');
};

subtest 'CanBookBeIssued | item-level_itypes=biblio' => sub {
    plan tests => 2;

    t::lib::Mocks::mock_preference( 'item-level_itypes', 0 );    # biblio
    my $library = $builder->build( { source => 'Branch' } );
    my $patron  = $builder->build_object(
        { class => 'Koha::Patrons', value => { categorycode => $patron_category->{categorycode} } } );

    my $item = $builder->build_sample_item(
        {
            library => $library->{branchcode},
        }
    );

    my ( $issuingimpossible, $needsconfirmation ) =
        CanBookBeIssued( $patron, $item->barcode, undef, undef, undef, undef );
    is_deeply( $needsconfirmation, {}, 'Item can be issued to this patron' );
    is_deeply( $issuingimpossible, {}, 'Item can be issued to this patron' );
};

subtest 'CanBookBeIssued | notforloan' => sub {
    plan tests => 2;

    t::lib::Mocks::mock_preference( 'AllowNotForLoanOverride', 0 );

    my $library = $builder->build( { source => 'Branch' } );
    my $patron  = $builder->build_object(
        { class => 'Koha::Patrons', value => { categorycode => $patron_category->{categorycode} } } );

    my $itemtype = $builder->build(
        {
            source => 'Itemtype',
            value  => { notforloan => 0, }
        }
    );
    my $item = $builder->build_sample_item(
        {
            library => $library->{branchcode},
            itype   => $itemtype->{itemtype},
        }
    );
    $item->biblioitem->itemtype( $itemtype->{itemtype} )->store;

    my ( $issuingimpossible, $needsconfirmation );

    subtest 'item-level_itypes = 1' => sub {
        plan tests => 6;

        t::lib::Mocks::mock_preference( 'item-level_itypes', 1 );    # item
                                                                     # Is for loan at item type and item level
        ( $issuingimpossible, $needsconfirmation ) =
            CanBookBeIssued( $patron, $item->barcode, undef, undef, undef, undef );
        is_deeply( $needsconfirmation, {}, 'Item can be issued to this patron' );
        is_deeply( $issuingimpossible, {}, 'Item can be issued to this patron' );

        # not for loan at item type level
        Koha::ItemTypes->find( $itemtype->{itemtype} )->notforloan(1)->store;
        ( $issuingimpossible, $needsconfirmation ) =
            CanBookBeIssued( $patron, $item->barcode, undef, undef, undef, undef );
        is_deeply( $needsconfirmation, {}, 'No confirmation needed, AllowNotForLoanOverride=0' );
        is_deeply(
            $issuingimpossible,
            { NOT_FOR_LOAN => 1, itemtype_notforloan => $itemtype->{itemtype} },
            'Item can not be issued, not for loan at item type level'
        );

        # not for loan at item level
        Koha::ItemTypes->find( $itemtype->{itemtype} )->notforloan(0)->store;
        $item->notforloan(1)->store;
        ( $issuingimpossible, $needsconfirmation ) =
            CanBookBeIssued( $patron, $item->barcode, undef, undef, undef, undef );
        is_deeply( $needsconfirmation, {}, 'No confirmation needed, AllowNotForLoanOverride=0' );
        is_deeply(
            $issuingimpossible,
            { NOT_FOR_LOAN => 1, item_notforloan => 1 },
            'Item can not be issued, not for loan at item type level'
        );
    };

    subtest 'item-level_itypes = 0' => sub {
        plan tests => 6;

        t::lib::Mocks::mock_preference( 'item-level_itypes', 0 );    # biblio

        # We set another itemtype for biblioitem
        my $itemtype = $builder->build(
            {
                source => 'Itemtype',
                value  => { notforloan => 0, }
            }
        );

        # for loan at item type and item level
        $item->notforloan(0)->store;
        $item->biblioitem->itemtype( $itemtype->{itemtype} )->store;
        ( $issuingimpossible, $needsconfirmation ) =
            CanBookBeIssued( $patron, $item->barcode, undef, undef, undef, undef );
        is_deeply( $needsconfirmation, {}, 'Item can be issued to this patron' );
        is_deeply( $issuingimpossible, {}, 'Item can be issued to this patron' );

        # not for loan at item type level
        Koha::ItemTypes->find( $itemtype->{itemtype} )->notforloan(1)->store;
        ( $issuingimpossible, $needsconfirmation ) =
            CanBookBeIssued( $patron, $item->barcode, undef, undef, undef, undef );
        is_deeply( $needsconfirmation, {}, 'No confirmation needed, AllowNotForLoanOverride=0' );
        is_deeply(
            $issuingimpossible,
            { NOT_FOR_LOAN => 1, itemtype_notforloan => $itemtype->{itemtype} },
            'Item can not be issued, not for loan at item type level'
        );

        # not for loan at item level
        Koha::ItemTypes->find( $itemtype->{itemtype} )->notforloan(0)->store;
        $item->notforloan(1)->store;
        ( $issuingimpossible, $needsconfirmation ) =
            CanBookBeIssued( $patron, $item->barcode, undef, undef, undef, undef );
        is_deeply( $needsconfirmation, {}, 'No confirmation needed, AllowNotForLoanOverride=0' );
        is_deeply(
            $issuingimpossible,
            { NOT_FOR_LOAN => 1, item_notforloan => 1 },
            'Item can not be issued, not for loan at item type level'
        );
    };

    # TODO test with AllowNotForLoanOverride = 1
};

subtest 'CanBookBeIssued | recalls' => sub {
    plan tests => 3;

    t::lib::Mocks::mock_preference( "UseRecalls",        'opac' );
    t::lib::Mocks::mock_preference( "item-level_itypes", 1 );
    my $patron1 = $builder->build_object( { class => 'Koha::Patrons' } );
    my $patron2 = $builder->build_object( { class => 'Koha::Patrons' } );
    my $item    = $builder->build_sample_item;
    Koha::CirculationRules->set_rules(
        {
            branchcode   => undef,
            itemtype     => undef,
            categorycode => undef,
            rules        => {
                recalls_allowed => 10,
            },
        }
    );

    # item-level recall
    my $recall = Koha::Recall->new(
        {
            patron_id         => $patron1->borrowernumber,
            biblio_id         => $item->biblionumber,
            item_id           => $item->itemnumber,
            item_level        => 1,
            pickup_library_id => $patron1->branchcode,
        }
    )->store;

    my ( $issuingimpossible, $needsconfirmation ) =
        CanBookBeIssued( $patron2, $item->barcode, undef, undef, undef, undef );
    is(
        $needsconfirmation->{RECALLED}->id, $recall->id,
        "Another patron has placed an item-level recall on this item"
    );

    $recall->set_cancelled;

    # biblio-level recall
    $recall = Koha::Recall->new(
        {
            patron_id         => $patron1->borrowernumber,
            biblio_id         => $item->biblionumber,
            item_id           => undef,
            item_level        => 0,
            pickup_library_id => $patron1->branchcode,
        }
    )->store;

    ( $issuingimpossible, $needsconfirmation ) =
        CanBookBeIssued( $patron2, $item->barcode, undef, undef, undef, undef );
    is(
        $needsconfirmation->{RECALLED}->id, $recall->id,
        "Another patron has placed a biblio-level recall and this item is eligible to fill it"
    );

    $recall->set_cancelled;

    # biblio-level recall
    $recall = Koha::Recall->new(
        {
            patron_id         => $patron1->borrowernumber,
            biblio_id         => $item->biblionumber,
            item_id           => undef,
            item_level        => 0,
            pickup_library_id => $patron1->branchcode,
        }
    )->store;
    $recall->set_waiting( { item => $item, expirationdate => dt_from_string() } );

    my ( undef, undef, undef, $messages ) = CanBookBeIssued( $patron1, $item->barcode, undef, undef, undef, undef );
    is( $messages->{RECALLED}, $recall->id, "This book can be issued by this patron and they have placed a recall" );

    $recall->set_cancelled;
};

subtest 'CanBookBeIssued | bookings' => sub {
    plan tests => 7;

    my $schema = Koha::Database->schema;
    $schema->storage->txn_begin;

    my $patron1        = $builder->build_object( { class => 'Koha::Patrons' } );
    my $patron2        = $builder->build_object( { class => 'Koha::Patrons' } );
    my $pickup_library = $builder->build_object( { class => 'Koha::Libraries' } );
    my $item           = $builder->build_sample_item( { bookable => 1 } );

    # item-level booking
    my $booking = Koha::Booking->new(
        {
            patron_id         => $patron1->borrowernumber,
            pickup_library_id => $pickup_library->branchcode,
            item_id           => $item->itemnumber,
            biblio_id         => $item->biblio->biblionumber,
            start_date        => dt_from_string()->subtract( days => 1 ),
            end_date          => dt_from_string()->add( days => 6 ),
        }
    )->store();

    # Booking encompasses proposed checkout
    my ( $issuingimpossible, $needsconfirmation, $alerts, $messages ) = CanBookBeIssued(
        $patron2, $item->barcode,
        dt_from_string()->add( days => 5 ),
        undef, undef, undef
    );
    is(
        $issuingimpossible->{BOOKED_TO_ANOTHER}->booking_id,
        $booking->booking_id,
        "Another patron has booked this item with a start date before the proposed due date"
    );

    ( $issuingimpossible, $needsconfirmation, $alerts, $messages ) = CanBookBeIssued(
        $patron1, $item->barcode,
        dt_from_string()->add( days => 5 ),
        undef, undef, undef
    );
    is(
        $alerts->{BOOKED}->booking_id,
        $booking->booking_id, "Booked to this user"
    );

    # Booking start will clash before issue due
    $booking->start_date( dt_from_string()->add( days => 3 ) )->store();

    ( $issuingimpossible, $needsconfirmation, $alerts, $messages ) = CanBookBeIssued(
        $patron2, $item->barcode,
        dt_from_string()->add( days => 5 ),
        undef, undef, undef
    );
    is(
        $needsconfirmation->{BOOKED_TO_ANOTHER}->booking_id,
        $booking->booking_id,
        "Another patron has booked this item for a period starting before the proposed due date"
    );

    ( $issuingimpossible, $needsconfirmation, $alerts, $messages ) = CanBookBeIssued(
        $patron1, $item->barcode,
        dt_from_string()->add( days => 5 ),
        undef, undef, undef
    );
    is(
        $needsconfirmation->{BOOKED_EARLY}->booking_id,
        $booking->booking_id,
        "Booked to this user, but they're collecting early"
    );

    # Requested due date runs into the next booking for this item
    $booking->start_date( dt_from_string()->subtract( days => 1 ) )->store();

    my $subsequent_booking = Koha::Booking->new(
        {
            patron_id         => $patron2->borrowernumber,
            pickup_library_id => $pickup_library->branchcode,
            item_id           => $item->itemnumber,
            biblio_id         => $item->biblio->biblionumber,
            start_date        => dt_from_string()->add( days => 8 ),
            end_date          => dt_from_string()->add( days => 12 ),
        }
    )->store();

    ( $issuingimpossible, $needsconfirmation, $alerts, $messages ) = CanBookBeIssued(
        $patron1, $item->barcode,
        dt_from_string()->add( days => 9 ),
        undef, undef, undef
    );
    is(
        $needsconfirmation->{BOOKED_DUE_DATE_CLASH}->booking_id,
        $subsequent_booking->booking_id,
        "Requested due date running into the next booking needs confirmation"
    );

    ( $issuingimpossible, $needsconfirmation, $alerts, $messages ) = CanBookBeIssued(
        $patron1, $item->barcode,
        dt_from_string()->add( days => 5 ),
        undef, undef, undef
    );
    is(
        $needsconfirmation->{BOOKED_DUE_DATE_CLASH}, undef,
        "No confirmation needed when the requested due date stays clear of the next booking"
    );

    ( $issuingimpossible, $needsconfirmation, $alerts, $messages ) = CanBookBeIssued(
        $patron1, $item->barcode,
        undef,    undef, undef, undef
    );
    is(
        $needsconfirmation->{BOOKED_DUE_DATE_CLASH}, undef,
        "No confirmation triggered by a calculated due date; only explicit overrides are checked"
    );

    $schema->storage->txn_rollback;
};

subtest 'AddReturn should clear items.onloan for unissued items' => sub {
    plan tests => 1;

    t::lib::Mocks::mock_preference( "AllowReturnToBranch", 'anywhere' );
    my $item = $builder->build_sample_item(
        {
            onloan => '2018-01-01',
        }
    );

    AddReturn( $item->barcode, $item->homebranch );
    $item->discard_changes;    # refresh
    is( $item->onloan, undef, 'AddReturn did clear items.onloan' );
};

subtest 'AddReturn | recalls' => sub {
    plan tests => 3;

    t::lib::Mocks::mock_preference( "UseRecalls",        'opac' );
    t::lib::Mocks::mock_preference( "item-level_itypes", 1 );
    my $patron1 = $builder->build_object( { class => 'Koha::Patrons' } );
    my $patron2 = $builder->build_object( { class => 'Koha::Patrons' } );
    my $item1   = $builder->build_sample_item;
    Koha::CirculationRules->set_rules(
        {
            branchcode   => undef,
            itemtype     => undef,
            categorycode => undef,
            rules        => {
                recalls_allowed => 10,
            },
        }
    );

    # this item can fill a recall with pickup at this branch
    AddIssue( $patron1, $item1->barcode );
    my $recall1 = Koha::Recall->new(
        {
            patron_id         => $patron2->borrowernumber,
            biblio_id         => $item1->biblionumber,
            item_id           => $item1->itemnumber,
            item_level        => 1,
            pickup_library_id => $item1->homebranch,
        }
    )->store;
    my ( $doreturn, $messages, $iteminfo, $borrowerinfo ) = AddReturn( $item1->barcode, $item1->homebranch );
    is( $messages->{RecallFound}->id, $recall1->id, "Recall found" );
    $recall1->set_cancelled;

    # this item can fill a recall but needs transfer
    AddIssue( $patron1, $item1->barcode );
    $recall1 = Koha::Recall->new(
        {
            patron_id         => $patron2->borrowernumber,
            biblio_id         => $item1->biblionumber,
            item_id           => $item1->itemnumber,
            item_level        => 1,
            pickup_library_id => $patron2->branchcode,
        }
    )->store;
    ( $doreturn, $messages, $iteminfo, $borrowerinfo ) = AddReturn( $item1->barcode, $item1->homebranch );
    is( $messages->{RecallNeedsTransfer}, $item1->homebranch, "Recall requiring transfer found" );
    $recall1->set_cancelled;

    # this item is already in transit, do not ask to transfer
    AddIssue( $patron1, $item1->barcode );
    $recall1 = Koha::Recall->new(
        {
            patron_id         => $patron2->borrowernumber,
            biblio_id         => $item1->biblionumber,
            item_id           => $item1->itemnumber,
            item_level        => 1,
            pickup_library_id => $patron2->branchcode,
        }
    )->store;
    $recall1->start_transfer;
    ( $doreturn, $messages, $iteminfo, $borrowerinfo ) = AddReturn( $item1->barcode, $patron2->branchcode );
    is( $messages->{TransferredRecall}->id, $recall1->id, "In transit recall found" );
    $recall1->set_cancelled;
};

subtest 'AddReturn | bundles' => sub {
    plan tests => 1;

    my $schema = Koha::Database->schema;
    $schema->storage->txn_begin;

    my $patron1      = $builder->build_object( { class => 'Koha::Patrons' } );
    my $host_item1   = $builder->build_sample_item;
    my $bundle_item1 = $builder->build_sample_item;
    $schema->resultset('ItemBundle')->create( { host => $host_item1->itemnumber, item => $bundle_item1->itemnumber } );

    my ( $doreturn, $messages, $iteminfo, $borrowerinfo ) =
        AddReturn( $bundle_item1->barcode, $bundle_item1->homebranch );
    is(
        $messages->{InBundle}->id, $host_item1->id,
        'AddReturn returns InBundle host item when item is part of a bundle'
    );

    $schema->storage->txn_rollback;
};

subtest 'AddRenewal and AddIssuingCharge tests' => sub {

    plan tests => 13;

    t::lib::Mocks::mock_preference( 'item-level_itypes', 1 );

    my $issuing_charges = 15;
    my $title           = 'A title';
    my $author          = 'Author, An';
    my $barcode         = 'WHATARETHEODDS';

    my $circ = Test::MockModule->new('C4::Circulation');
    $circ->mock(
        'GetIssuingCharges',
        sub {
            return $issuing_charges;
        }
    );

    my $library  = $builder->build_object( { class => 'Koha::Libraries' } );
    my $itemtype = $builder->build_object( { class => 'Koha::ItemTypes', value => { rentalcharge_daily => 0.00 } } );
    my $patron   = $builder->build_object(
        {
            class => 'Koha::Patrons',
            value => { branchcode => $library->id }
        }
    );

    my $biblio  = $builder->build_sample_biblio( { title => $title, author => $author } );
    my $item_id = Koha::Item->new(
        {
            biblionumber     => $biblio->biblionumber,
            homebranch       => $library->id,
            holdingbranch    => $library->id,
            barcode          => $barcode,
            replacementprice => 23.00,
            itype            => $itemtype->id
        },
    )->store->itemnumber;
    my $item = Koha::Items->find($item_id);

    my $context = Test::MockModule->new('C4::Context');
    $context->mock( userenv => { branch => $library->id } );

    # Check the item out
    AddIssue( $patron, $item->barcode );

    throws_ok {
        AddRenewal(
            {
                borrowernumber  => $patron->borrowernumber,
                itemnumber      => $item->itemnumber,
                branch          => $library->id,
                lastreneweddate => { break => "the_renewal" }
            }
        );
    }
    'Koha::Exceptions::Checkout::FailedRenewal', 'Exception is thrown when renewal update to issues fails';

    t::lib::Mocks::mock_preference( 'RenewalLog', 0 );
    my $date           = output_pref( { dt => dt_from_string(), dateonly => 1, dateformat => 'iso' } );
    my %params_renewal = (
        timestamp => { -like => $date . "%" },
        module    => "CIRCULATION",
        action    => "RENEWAL",
    );
    my $old_log_size = Koha::ActionLogs->count( \%params_renewal );
    AddRenewal(
        {
            borrowernumber => $patron->id,
            itemnumber     => $item->id,
            branch         => $library->id
        }
    );
    my $new_log_size = Koha::ActionLogs->count( \%params_renewal );
    is( $new_log_size, $old_log_size, 'renew log not added because of the syspref RenewalLog' );

    my $checkouts = $patron->checkouts;

    # The following will fail if run on 00:00:00
    unlike(
        $checkouts->next->lastreneweddate, qr/00:00:00/,
        'AddRenewal should set the renewal date with the time part'
    );

    my $lines = Koha::Account::Lines->search(
        {
            borrowernumber => $patron->id,
            itemnumber     => $item->id
        }
    );

    is( $lines->count, 2 );

    my $line = $lines->next;
    is(
        $line->debit_type_code, 'RENT',
        'The issue of item with issuing charge generates an accountline of the correct type'
    );
    is( $line->branchcode,  $library->id, 'AddIssuingCharge correctly sets branchcode' );
    is( $line->description, '',           'AddIssue does not set a hardcoded description for the accountline' );

    $line = $lines->next;
    is(
        $line->debit_type_code, 'RENT_RENEW',
        'The renewal of item with issuing charge generates an accountline of the correct type'
    );
    is( $line->branchcode,  $library->id, 'AddRenewal correctly sets branchcode' );
    is( $line->description, '',           'AddRenewal does not set a hardcoded description for the accountline' );

    t::lib::Mocks::mock_preference( 'RenewalLog', 1 );

    $context = Test::MockModule->new('C4::Context');
    $context->mock( userenv => { branch => undef, interface => 'CRON' } )
        ;    #Test statistical logging of renewal via cron (atuo_renew)

    my $now = dt_from_string;
    $date         = output_pref( { dt => $now, dateonly => 1, dateformat => 'iso' } );
    $old_log_size = Koha::ActionLogs->count( \%params_renewal );
    my $sth = $dbh->prepare("SELECT COUNT(*) FROM statistics WHERE itemnumber = ? AND branch = ?");
    $sth->execute( $item->id, $library->id );
    my ($old_stats_size) = $sth->fetchrow_array;
    AddRenewal(
        {
            borrowernumber => $patron->id,
            itemnumber     => $item->id,
            branch         => $library->id
        }
    );
    $new_log_size = Koha::ActionLogs->count( \%params_renewal );
    $sth->execute( $item->id, $library->id );
    my ($new_stats_size) = $sth->fetchrow_array;
    is( $new_log_size,   $old_log_size + 1,   'renew log successfully added' );
    is( $new_stats_size, $old_stats_size + 1, 'renew statistic successfully added with passed branch' );

    AddReturn( $item->id, $library->id, undef, $date );
    AddIssue( $patron, $item->barcode, $now );
    AddRenewal(
        {
            borrowernumber => $patron->id,
            itemnumber     => $item->id,
            branch         => $library->id,
            skipfinecalc   => 1
        }
    );
    my $lines_skipped = Koha::Account::Lines->search(
        {
            borrowernumber => $patron->id,
            itemnumber     => $item->id
        }
    );
    is( $lines_skipped->count, 5, 'Passing skipfinecalc causes fine calculation on renewal to be skipped' );

};

subtest 'AddRenewal() adds to renewals' => sub {
    plan tests => 5;

    my $library = $builder->build_object( { class => 'Koha::Libraries' } );
    my $patron  = $builder->build_object(
        {
            class => 'Koha::Patrons',
            value => { branchcode => $library->id }
        }
    );

    my $item = $builder->build_sample_item();

    set_userenv( $library->unblessed );

    #mock the system preference
    t::lib::Mocks::mock_preference( 'AutomaticRenewalPeriodBase', 'now' );

    # Check the item out
    my $issue = AddIssue( $patron, $item->barcode );
    is( ref($issue), 'Koha::Checkout', 'Issue added' );

    # Renew item
    my $duedate = AddRenewal(
        {
            borrowernumber => $patron->id,
            itemnumber     => $item->id,
            branch         => $library->id,
            automatic      => 1
        }
    );

    ok( $duedate, "Renewal added" );

    my $renewals = Koha::Checkouts::Renewals->search( { checkout_id => $issue->issue_id } );
    is( $renewals->count, 1, 'One renewal added' );
    my $THE_renewal = $renewals->next;
    is( $THE_renewal->renewer_id,   C4::Context->userenv->{'number'}, 'Renewer recorded from context' );
    is( $THE_renewal->renewal_type, 'Automatic', 'AddRenewal "automatic" parameter sets renewal type to "Automatic"' );
};

subtest 'ProcessOfflinePayment() tests' => sub {

    plan tests => 4;

    my $amount = 123;

    my $patron  = $builder->build_object( { class => 'Koha::Patrons' } );
    my $library = $builder->build_object( { class => 'Koha::Libraries' } );
    my $result  = C4::Circulation::ProcessOfflinePayment(
        { cardnumber => $patron->cardnumber, amount => $amount, branchcode => $library->id } );

    is( $result, 'Success.', 'The right string is returned' );

    my $lines = $patron->account->lines;
    is( $lines->count, 1, 'line created correctly' );

    my $line = $lines->next;
    is( $line->amount + 0, $amount * -1, 'amount picked from params' );
    is( $line->branchcode, $library->id, 'branchcode set correctly' );

};

subtest 'Incremented fee tests' => sub {
    plan tests => 19;

    my $dt = dt_from_string();
    Time::Fake->offset( $dt->epoch );

    t::lib::Mocks::mock_preference( 'item-level_itypes', 1 );

    my $library = $builder->build_object( { class => 'Koha::Libraries' } )->store;

    $module->mock( 'userenv', sub { { branch => $library->id } } );

    my $patron = $builder->build_object(
        {
            class => 'Koha::Patrons',
            value => { categorycode => $patron_category->{categorycode} }
        }
    );

    my $itemtype = $builder->build_object(
        {
            class => 'Koha::ItemTypes',
            value => {
                notforloan                  => 0,
                rentalcharge                => 0,
                rentalcharge_daily          => 1,
                rentalcharge_daily_calendar => 0
            }
        }
    )->store;

    my $item = $builder->build_sample_item(
        {
            library => $library->id,
            itype   => $itemtype->id,
        }
    );

    is( $itemtype->rentalcharge_daily + 0, 1,             'Daily rental charge stored and retrieved correctly' );
    is( $item->effective_itemtype,         $itemtype->id, "Itemtype set correctly for item" );

    my $now         = dt_from_string;
    my $dt_from     = $now->clone;
    my $dt_to       = $now->clone->add( days => 7 );
    my $dt_to_renew = $now->clone->add( days => 13 );

    # Daily Tests
    my $issue       = AddIssue( $patron, $item->barcode, $dt_to, undef, $dt_from );
    my $accountline = Koha::Account::Lines->find( { itemnumber => $item->id } );
    is(
        $accountline->amount + 0,
        7,
        "Daily rental charge calculated correctly with rentalcharge_daily_calendar = 0"
    );
    $accountline->delete();
    AddRenewal(
        {
            borrowernumber  => $patron->id,
            itemnumber      => $item->id,
            branch          => $library->id,
            datedue         => $dt_to_renew,
            lastreneweddate => $dt_to
        }
    );
    $accountline = Koha::Account::Lines->find( { itemnumber => $item->id } );
    is(
        $accountline->amount + 0,
        6,
        "Daily rental charge calculated correctly with rentalcharge_daily_calendar = 0, for renewal"
    );
    $accountline->delete();
    $issue->delete();

    t::lib::Mocks::mock_preference( 'finesCalendar', 'noFinesWhenClosed' );
    $itemtype->rentalcharge_daily_calendar(1)->store();
    $issue       = AddIssue( $patron, $item->barcode, $dt_to, undef, $dt_from );
    $accountline = Koha::Account::Lines->find( { itemnumber => $item->id } );
    is(
        $accountline->amount + 0,
        7,
        "Daily rental charge calculated correctly with rentalcharge_daily_calendar = 1"
    );
    $accountline->delete();
    AddRenewal(
        {
            borrowernumber  => $patron->id,
            itemnumber      => $item->id,
            branch          => $library->id,
            datedue         => $dt_to_renew,
            lastreneweddate => $dt_to
        }
    );
    $accountline = Koha::Account::Lines->find( { itemnumber => $item->id } );
    is(
        $accountline->amount + 0,
        6,
        "Daily rental charge calculated correctly with rentalcharge_daily_calendar = 1, for renewal"
    );
    $accountline->delete();
    $issue->delete();

    my $calendar = C4::Calendar->new( branchcode => $library->id );

    # DateTime 1..7 (Mon..Sun), C4::Calendar 0..6 (Sun..Sat)
    my $closed_day =
          ( $dt_from->day_of_week == 6 ) ? 0
        : ( $dt_from->day_of_week == 7 ) ? 1
        :                                  $dt_from->day_of_week + 1;
    my $closed_day_name = $dt_from->clone->add( days => 1 )->day_name;
    $calendar->insert_week_day_holiday(
        weekday     => $closed_day,
        title       => 'Test holiday',
        description => 'Test holiday'
    );
    $issue       = AddIssue( $patron, $item->barcode, $dt_to, undef, $dt_from );
    $accountline = Koha::Account::Lines->find( { itemnumber => $item->id } );
    is(
        $accountline->amount + 0,
        6,
        "Daily rental charge calculated correctly with rentalcharge_daily_calendar = 1 and closed $closed_day_name"
    );
    $accountline->delete();
    AddRenewal(
        {
            borrowernumber  => $patron->id,
            itemnumber      => $item->id,
            branch          => $library->id,
            datedue         => $dt_to_renew,
            lastreneweddate => $dt_to
        }
    );
    $accountline = Koha::Account::Lines->find( { itemnumber => $item->id } );
    is(
        $accountline->amount + 0,
        5,
        "Daily rental charge calculated correctly with rentalcharge_daily_calendar = 1 and closed $closed_day_name, for renewal"
    );
    $accountline->delete();
    $issue->delete();

    $itemtype->rentalcharge(2)->store;
    is( $itemtype->rentalcharge + 0, 2, 'Rental charge updated and retrieved correctly' );
    $issue = AddIssue( $patron, $item->barcode, $dt_to, undef, $dt_from );
    my $accountlines = Koha::Account::Lines->search( { itemnumber => $item->id } );
    is( $accountlines->count, '2', "Fixed charge and accrued charge recorded distinctly" );
    $accountlines->delete();
    AddRenewal(
        {
            borrowernumber  => $patron->id,
            itemnumber      => $item->id,
            branch          => $library->id,
            datedue         => $dt_to_renew,
            lastreneweddate => $dt_to
        }
    );
    $accountlines = Koha::Account::Lines->search( { itemnumber => $item->id } );
    is( $accountlines->count, '2', "Fixed charge and accrued charge recorded distinctly, for renewal" );
    $accountlines->delete();
    $issue->delete();
    $itemtype->rentalcharge(0)->store;
    is( $itemtype->rentalcharge + 0, 0, 'Rental charge reset and retrieved correctly' );

    # Hourly
    Koha::CirculationRules->set_rule(
        {
            categorycode => $patron->categorycode,
            itemtype     => $itemtype->id,
            branchcode   => $library->id,
            rule_name    => 'lengthunit',
            rule_value   => 'hours',
        }
    );

    $itemtype->rentalcharge_hourly('0.25')->store();
    is( $itemtype->rentalcharge_hourly, '0.25', 'Hourly rental charge stored and retrieved correctly' );

    $dt_to       = $now->clone->add( hours => 168 );
    $dt_to_renew = $now->clone->add( hours => 312 );

    $itemtype->rentalcharge_hourly_calendar(0)->store();
    $issue       = AddIssue( $patron, $item->barcode, $dt_to, undef, $dt_from );
    $accountline = Koha::Account::Lines->find( { itemnumber => $item->id } );
    is(
        $accountline->amount + 0,
        42,
        "Hourly rental charge calculated correctly with rentalcharge_hourly_calendar = 0 (168h * 0.25u)"
    );
    $accountline->delete();
    AddRenewal(
        {
            borrowernumber  => $patron->id,
            itemnumber      => $item->id,
            branch          => $library->id,
            datedue         => $dt_to_renew,
            lastreneweddate => $dt_to
        }
    );
    $accountline = Koha::Account::Lines->find( { itemnumber => $item->id } );
    is(
        $accountline->amount + 0,
        36,
        "Hourly rental charge calculated correctly with rentalcharge_hourly_calendar = 0, for renewal (312h - 168h * 0.25u)"
    );
    $accountline->delete();
    $issue->delete();

    $itemtype->rentalcharge_hourly_calendar(1)->store();
    $issue       = AddIssue( $patron, $item->barcode, $dt_to, undef, $dt_from );
    $accountline = Koha::Account::Lines->find( { itemnumber => $item->id } );
    is(
        $accountline->amount + 0,
        36,
        "Hourly rental charge calculated correctly with rentalcharge_hourly_calendar = 1 and closed $closed_day_name (168h - 24h * 0.25u)"
    );
    $accountline->delete();
    AddRenewal(
        {
            borrowernumber  => $patron->id,
            itemnumber      => $item->id,
            branch          => $library->id,
            datedue         => $dt_to_renew,
            lastreneweddate => $dt_to
        }
    );
    $accountline = Koha::Account::Lines->find( { itemnumber => $item->id } );
    is(
        $accountline->amount + 0,
        30,
        "Hourly rental charge calculated correctly with rentalcharge_hourly_calendar = 1 and closed $closed_day_name, for renewal (312h - 168h - 24h * 0.25u"
    );
    $accountline->delete();
    $issue->delete();

    $calendar->delete_holiday( weekday => $closed_day );
    $issue       = AddIssue( $patron, $item->barcode, $dt_to, undef, $dt_from );
    $accountline = Koha::Account::Lines->find( { itemnumber => $item->id } );
    is(
        $accountline->amount + 0,
        42,
        "Hourly rental charge calculated correctly with rentalcharge_hourly_calendar = 1 (168h - 0h * 0.25u"
    );
    $accountline->delete();
    AddRenewal(
        {
            borrowernumber  => $patron->id,
            itemnumber      => $item->id,
            branch          => $library->id,
            datedue         => $dt_to_renew,
            lastreneweddate => $dt_to
        }
    );
    $accountline = Koha::Account::Lines->find( { itemnumber => $item->id } );
    is(
        $accountline->amount + 0,
        36,
        "Hourly rental charge calculated correctly with rentalcharge_hourly_calendar = 1, for renewal (312h - 168h - 0h * 0.25u)"
    );
    $accountline->delete();
    $issue->delete();
    Time::Fake->reset;
};

subtest 'CanBookBeIssued & RentalFeesCheckoutConfirmation' => sub {
    plan tests => 2;

    t::lib::Mocks::mock_preference( 'RentalFeesCheckoutConfirmation', 1 );
    t::lib::Mocks::mock_preference( 'item-level_itypes',              1 );

    my $library = $builder->build_object( { class => 'Koha::Libraries' } )->store;
    my $patron  = $builder->build_object(
        {
            class => 'Koha::Patrons',
            value => { categorycode => $patron_category->{categorycode} }
        }
    );

    my $itemtype = $builder->build_object(
        {
            class => 'Koha::ItemTypes',
            value => {
                notforloan         => 0,
                rentalcharge       => 0,
                rentalcharge_daily => 0
            }
        }
    );

    my $item = $builder->build_sample_item(
        {
            library    => $library->id,
            notforloan => 0,
            itemlost   => 0,
            withdrawn  => 0,
            itype      => $itemtype->id,
        }
    )->store;

    my ( $issuingimpossible, $needsconfirmation );
    my $dt_from = dt_from_string();
    my $dt_due  = $dt_from->clone->add( days => 3 );

    $itemtype->rentalcharge(1)->store;
    ( $issuingimpossible, $needsconfirmation ) =
        CanBookBeIssued( $patron, $item->barcode, $dt_due, undef, undef, undef );
    is_deeply( $needsconfirmation, { RENTALCHARGE => '1.00' }, 'Item needs rentalcharge confirmation to be issued' );
    $itemtype->rentalcharge('0')->store;
    $itemtype->rentalcharge_daily(1)->store;
    ( $issuingimpossible, $needsconfirmation ) =
        CanBookBeIssued( $patron, $item->barcode, $dt_due, undef, undef, undef );
    is_deeply(
        $needsconfirmation, { RENTALCHARGE => '3' },
        'Item needs rentalcharge confirmation to be issued, increment'
    );
    $itemtype->rentalcharge_daily('0')->store;
};

subtest 'CanBookBeIssued & CircConfirmItemParts' => sub {
    plan tests => 1;

    t::lib::Mocks::mock_preference( 'CircConfirmItemParts', 1 );

    my $patron = $builder->build_object(
        {
            class => 'Koha::Patrons',
            value => { categorycode => $patron_category->{categorycode} }
        }
    );

    my $item = $builder->build_sample_item(
        {
            materials => 'includes DVD',
        }
    )->store;

    my $dt_due = dt_from_string->add( days => 3 );

    my ( $issuingimpossible, $needsconfirmation ) =
        CanBookBeIssued( $patron, $item->barcode, $dt_due, undef, undef, undef );
    is_deeply(
        $needsconfirmation, { ADDITIONAL_MATERIALS => 'includes DVD' },
        'Item needs confirmation of additional parts'
    );
};

subtest 'Do not return on renewal (LOST charge)' => sub {
    plan tests => 1;

    t::lib::Mocks::mock_preference( 'MarkLostItemsAsReturned', 'onpayment' );
    my $library = $builder->build_object( { class => "Koha::Libraries" } );
    my $manager = $builder->build_object( { class => "Koha::Patrons" } );
    t::lib::Mocks::mock_userenv( { patron => $manager, branchcode => $manager->branchcode } );

    my $biblio = $builder->build_sample_biblio;

    my $item = $builder->build_sample_item(
        {
            biblionumber     => $biblio->biblionumber,
            library          => $library->branchcode,
            replacementprice => 99.00,
            itype            => $itemtype,
        }
    );

    my $patron = $builder->build_object( { class => 'Koha::Patrons' } );
    AddIssue( $patron, $item->barcode );

    my $accountline = Koha::Account::Line->new(
        {
            borrowernumber    => $patron->borrowernumber,
            debit_type_code   => 'LOST',
            status            => undef,
            itemnumber        => $item->itemnumber,
            amount            => 12,
            amountoutstanding => 12,
            interface         => 'something',
        }
    )->store();

    # AddRenewal doesn't call _FixAccountForLostAndFound
    AddIssue( $patron, $item->barcode );

    is(
        $patron->checkouts->count, 1,
        'Renewal should not return the item even if a LOST payment has been made earlier'
    );
};

subtest 'Lost status does not change when preferences are set to 0' => sub {
    plan tests => 2;

    my $library = $builder->build_object( { class => "Koha::Libraries" } );
    my $manager = $builder->build_object( { class => "Koha::Patrons" } );
    t::lib::Mocks::mock_userenv( { patron => $manager, branchcode => $manager->branchcode } );

    my $biblio = $builder->build_sample_biblio;
    my $patron = $builder->build_object( { class => 'Koha::Patrons' } );

    my $item = $builder->build_sample_item(
        {
            biblionumber     => $biblio->biblionumber,
            library          => $library->branchcode,
            replacementprice => 99,
            itype            => $itemtype,
            itemlost         => 1,
        }
    );

    my $debitCharge = Koha::Account::Line->new(
        {
            borrowernumber    => $patron->borrowernumber,
            debit_type_code   => 'LOST',
            status            => undef,
            itemnumber        => $item->itemnumber,
            amount            => 12,
            amountoutstanding => 12,
            interface         => 'something',
        }
    )->store();

    # Test for UpdateItemLostStatusWhenPaid
    t::lib::Mocks::mock_preference( 'UpdateItemLostStatusWhenPaid', 0 );

    my $paymentLine = Koha::Account::Line->new(
        {
            borrowernumber    => $patron->borrowernumber,
            credit_type_code  => 'CREDIT',
            status            => undef,
            itemnumber        => $item->itemnumber,
            amountoutstanding => 0 - 12,
            amount            => 0 - 12,
            interface         => 'something',
        }
    )->store();

    my $offset = Koha::Account::Offset->new(
        {
            credit_id => $paymentLine->id,
            debit_id  => $debitCharge->id,
            type      => 'APPLY',
            amount    => 0
        }
    )->store();

    $paymentLine->apply( { debits => [$debitCharge] } );

    is(
        Koha::Items->find( $item->itemnumber )->itemlost, 1,
        "Payment should not change itemlost status when UpdateItemLostStatusWhenPaid is 0"
    );

    # Test for UpdateItemLostStatusWhenWriteOff
    t::lib::Mocks::mock_preference( 'UpdateItemLostStatusWhenWriteOff', 0 );

    my $writeOffLine = Koha::Account::Line->new(
        {
            borrowernumber    => $patron->borrowernumber,
            credit_type_code  => 'WRITEOFF',
            status            => undef,
            itemnumber        => $item->itemnumber,
            amountoutstanding => 0 - 12,
            amount            => 0 - 12,
            interface         => 'something',
        }
    )->store();

    $offset = Koha::Account::Offset->new(
        {
            credit_id => $writeOffLine->id,
            debit_id  => $debitCharge->id,
            type      => 'APPLY',
            amount    => 0
        }
    )->store();

    $writeOffLine->apply( { debits => [$debitCharge] } );

    is(
        Koha::Items->find( $item->itemnumber )->itemlost, 1,
        "Write-off should not change itemlost status when UpdateItemLostStatusWhenWriteOff is 0"
    );
};

# Test for UpdateItemLostStatusWhenPaid
subtest 'Update lost item to authorized value on payment of balance' => sub {
    plan tests => 5;

    my $library = $builder->build_object( { class => "Koha::Libraries" } );
    my $manager = $builder->build_object( { class => "Koha::Patrons" } );
    t::lib::Mocks::mock_userenv( { patron => $manager, branchcode => $manager->branchcode } );

    my $biblio = $builder->build_sample_biblio;
    my $patron = $builder->build_object( { class => 'Koha::Patrons' } );

    for my $status ( 2 .. 6 ) {
        t::lib::Mocks::mock_preference( 'UpdateItemLostStatusWhenPaid', $status );

        my $item = $builder->build_sample_item(
            {
                biblionumber     => $biblio->biblionumber,
                library          => $library->branchcode,
                replacementprice => 99,
                itype            => $itemtype,
                itemlost         => 1,
            }
        );

        my $debitCharge = Koha::Account::Line->new(
            {
                borrowernumber    => $patron->borrowernumber,
                debit_type_code   => 'LOST',
                status            => undef,
                itemnumber        => $item->itemnumber,
                amount            => 12,
                amountoutstanding => 12,
                interface         => 'something',
            }
        )->store();

        my $paymentLine = Koha::Account::Line->new(
            {
                borrowernumber    => $patron->borrowernumber,
                credit_type_code  => 'CREDIT',
                status            => undef,
                itemnumber        => $item->itemnumber,
                amountoutstanding => 0 - 12,
                amount            => 0 - 12,
                interface         => 'something',
            }
        )->store();

        my $offset = Koha::Account::Offset->new(
            {
                credit_id => $paymentLine->id,
                debit_id  => $debitCharge->id,
                type      => 'APPLY',
                amount    => 0
            }
        )->store();

        $paymentLine->apply( { debits => [$debitCharge] } );

        is(
            Koha::Items->find( $item->itemnumber )->itemlost, $status,
            "Payment should set itemlost to status $status"
        );
    }
};

subtest 'Paying or writing off a lost charge does not mark a found copy lost again' => sub {
    plan tests => 2;

    my $library = $builder->build_object( { class => "Koha::Libraries" } );
    my $manager = $builder->build_object( { class => "Koha::Patrons" } );
    t::lib::Mocks::mock_userenv( { patron => $manager, branchcode => $manager->branchcode } );
    t::lib::Mocks::mock_preference( 'UpdateItemLostStatusWhenPaid',     3 );
    t::lib::Mocks::mock_preference( 'UpdateItemLostStatusWhenWriteOff', 4 );

    my $patron = $builder->build_object( { class => 'Koha::Patrons' } );

    for my $credit_type ( 'PAYMENT', 'WRITEOFF' ) {

        # The copy was charged as lost, then came back; the charge was kept
        my $item  = $builder->build_sample_item( { library => $library->branchcode, itemlost => 0 } );
        my $debit = $patron->account->add_debit(
            { amount => 12, type => 'LOST', interface => 'intranet', item_id => $item->itemnumber } );

        if ( $credit_type eq 'PAYMENT' ) {
            $patron->account->pay( { amount => 12, lines => [$debit], interface => 'intranet' } );
        } else {
            $patron->account->pay( { amount => 12, lines => [$debit], type => 'WRITEOFF', interface => 'intranet' } );
        }

        is(
            $item->get_from_storage->itemlost, 0,
            "$credit_type of the lost charge leaves the found copy not lost"
        );
    }
};

# Test for UpdateItemLostStatusWhenWriteOff
subtest 'Update lost item to authorized value on write-off of balance' => sub {
    plan tests => 5;

    my $library = $builder->build_object( { class => "Koha::Libraries" } );
    my $manager = $builder->build_object( { class => "Koha::Patrons" } );
    t::lib::Mocks::mock_userenv( { patron => $manager, branchcode => $manager->branchcode } );

    my $biblio = $builder->build_sample_biblio;
    my $patron = $builder->build_object( { class => 'Koha::Patrons' } );

    for my $status ( 2 .. 6 ) {
        t::lib::Mocks::mock_preference( 'UpdateItemLostStatusWhenWriteOff', $status );

        my $item = $builder->build_sample_item(
            {
                biblionumber     => $biblio->biblionumber,
                library          => $library->branchcode,
                replacementprice => 99,
                itype            => $itemtype,
                itemlost         => 1,
            }
        );

        my $debitCharge = Koha::Account::Line->new(
            {
                borrowernumber    => $patron->borrowernumber,
                debit_type_code   => 'LOST',
                status            => undef,
                itemnumber        => $item->itemnumber,
                amount            => 12,
                amountoutstanding => 12,
                interface         => 'something',
            }
        )->store();

        my $writeOffLine = Koha::Account::Line->new(
            {
                borrowernumber    => $patron->borrowernumber,
                credit_type_code  => 'WRITEOFF',
                status            => undef,
                itemnumber        => $item->itemnumber,
                amountoutstanding => 0 - 12,
                amount            => 0 - 12,
                interface         => 'something',
            }
        )->store();

        my $offset = Koha::Account::Offset->new(
            {
                credit_id => $writeOffLine->id,
                debit_id  => $debitCharge->id,
                type      => 'APPLY',
                amount    => 0
            }
        )->store();

        $writeOffLine->apply( { debits => [$debitCharge] } );

        is(
            Koha::Items->find( $item->itemnumber )->itemlost, $status,
            "Write-off should set itemlost to status $status"
        );
    }
};

subtest 'Filling a hold should cancel existing transfer' => sub {
    plan tests => 4;

    t::lib::Mocks::mock_preference( 'AutomaticItemReturn', 1 );

    my $libraryA = $builder->build_object( { class => 'Koha::Libraries' } );
    my $libraryB = $builder->build_object( { class => 'Koha::Libraries' } );
    my $patron   = $builder->build_object(
        {
            class => 'Koha::Patrons',
            value => {
                categorycode => $patron_category->{categorycode},
                branchcode   => $libraryA->branchcode,
            }
        }
    );

    my $item = $builder->build_sample_item(
        {
            homebranch => $libraryB->branchcode,
        }
    );

    my ( undef, $message ) = AddReturn( $item->barcode, $libraryA->branchcode, undef, undef );
    is(
        Koha::Item::Transfers->search( { itemnumber => $item->itemnumber, datearrived => undef } )->count, 1,
        "We generate a transfer on checkin"
    );
    AddReserve(
        {
            branchcode     => $libraryA->branchcode,
            borrowernumber => $patron->borrowernumber,
            biblionumber   => $item->biblionumber,
            itemnumber     => $item->itemnumber
        }
    );
    my $reserves = Koha::Holds->search( { itemnumber => $item->itemnumber } );
    is( $reserves->count, 1, "Reserve is placed" );
    ( undef, $message ) = AddReturn( $item->barcode, $libraryA->branchcode, undef, undef );
    my $reserve = $reserves->next;
    ModReserveAffect( $item->itemnumber, $patron->borrowernumber, 0, $reserve->reserve_id );
    $reserve->discard_changes;
    ok( $reserve->found eq 'W', "Reserve is marked waiting" );
    is(
        Koha::Item::Transfers->search( { itemnumber => $item->itemnumber, datearrived => undef } )->count, 0,
        "No outstanding transfers when hold is waiting"
    );
};

subtest 'Confirming a hold on an item checked out again is refused' => sub {
    plan tests => 9;

    my $library = $builder->build_object( { class => 'Koha::Libraries' } );
    set_userenv($library);
    my $patron_a = $builder->build_object(
        {
            class => 'Koha::Patrons',
            value => {
                categorycode => $patron_category->{categorycode},
                branchcode   => $library->branchcode,
            }
        }
    );
    my $patron_b = $builder->build_object(
        {
            class => 'Koha::Patrons',
            value => {
                categorycode => $patron_category->{categorycode},
                branchcode   => $library->branchcode,
            }
        }
    );
    my $patron_c = $builder->build_object(
        {
            class => 'Koha::Patrons',
            value => {
                categorycode => $patron_category->{categorycode},
                branchcode   => $library->branchcode,
            }
        }
    );

    my $item = $builder->build_sample_item(
        {
            homebranch => $library->branchcode,
        }
    );

    # The item is checked out to patron A
    AddIssue( $patron_a, $item->barcode );

    # Patron B places an item level hold on it
    my $reserve_id = AddReserve(
        {
            branchcode     => $library->branchcode,
            borrowernumber => $patron_b->borrowernumber,
            biblionumber   => $item->biblionumber,
            itemnumber     => $item->itemnumber,
        }
    );

    # The item is returned: a hold is found
    my ( $returned, $messages ) = AddReturn( $item->barcode, $library->branchcode, undef, undef );
    ok( $returned,             'Item is returned' );
    ok( $messages->{ResFound}, 'A hold is found on checkin' );

    # While the hold confirmation is pending, the item is checked out
    # again (forced checkout) to patron C
    AddIssue( $patron_c, $item->barcode );
    ok( Koha::Items->find( $item->itemnumber )->checkout, 'Item is checked out again' );

    # Confirming the hold must not set it waiting: the item is on loan
    my $confirmed = ModReserveAffect( $item->itemnumber, $patron_b->borrowernumber, 0, $reserve_id );
    ok( !$confirmed, 'Hold is not confirmed while the item is on loan' );
    my $hold = Koha::Holds->find($reserve_id);
    ok( ( $hold->found // q{} ) ne 'W', 'Hold is not set waiting' );

    # The same applies when the hold would need a transfer
    $confirmed = ModReserveAffect( $item->itemnumber, $patron_b->borrowernumber, 1, $reserve_id );
    ok( !$confirmed, 'Hold is not confirmed for a transfer while the item is on loan' );
    $hold->discard_changes;
    ok( ( $hold->found // q{} ) ne 'T', 'Hold is not set in transit' );

    # Once the item is returned again, the hold can be confirmed
    AddReturn( $item->barcode, $library->branchcode, undef, undef );
    $confirmed = ModReserveAffect( $item->itemnumber, $patron_b->borrowernumber, 0, $reserve_id );
    ok( $confirmed, 'Hold is confirmed once the item is returned' );
    $hold->discard_changes;
    is( $hold->found, 'W', 'Hold is set waiting' );
};

subtest 'Tests for NoRefundOnLostReturnedItemsAge with AddReturn' => sub {

    plan tests => 4;

    t::lib::Mocks::mock_preference( 'BlockReturnOfLostItems', 0 );
    my $library = $builder->build_object( { class => 'Koha::Libraries' } );
    my $patron  = $builder->build_object(
        {
            class => 'Koha::Patrons',
            value => { categorycode => $patron_category->{categorycode} }
        }
    );

    my $biblionumber = $builder->build_sample_biblio(
        {
            branchcode => $library->branchcode,
        }
    )->biblionumber;

    # And the circulation rule
    Koha::CirculationRules->search->delete;
    Koha::CirculationRules->set_rules(
        {
            categorycode => undef,
            itemtype     => undef,
            branchcode   => undef,
            rules        => {
                issuelength => 14,
                lengthunit  => 'days',
            }
        }
    );
    $builder->build(
        {
            source => 'CirculationRule',
            value  => {
                branchcode   => undef,
                categorycode => undef,
                itemtype     => undef,
                rule_name    => 'lostreturn',
                rule_value   => 'refund'
            }
        }
    );

    subtest 'NoRefundOnLostReturnedItemsAge = undef' => sub {
        plan tests => 3;

        t::lib::Mocks::mock_preference( 'WhenLostChargeReplacementFee',   1 );
        t::lib::Mocks::mock_preference( 'NoRefundOnLostReturnedItemsAge', undef );

        my $lost_on = dt_from_string->subtract( days => 7 )->date;

        my $item = $builder->build_sample_item(
            {
                biblionumber     => $biblionumber,
                library          => $library->branchcode,
                replacementprice => '42',
            }
        );
        my $issue = AddIssue( $patron, $item->barcode );
        LostItem( $item->itemnumber, 'cli', 0 );
        $item->_result->itemlost(1);
        $item->_result->itemlost_on($lost_on);
        $item->_result->update();

        my $a = Koha::Account::Lines->search(
            {
                itemnumber     => $item->id,
                borrowernumber => $patron->borrowernumber
            }
        )->next;
        ok( $a, "Found accountline for lost fee" );
        is( $a->amountoutstanding + 0, 42, "Lost fee charged correctly" );
        my ( $doreturn, $messages ) = AddReturn( $item->barcode, $library->branchcode, undef, dt_from_string );
        $a = $a->get_from_storage;
        is( $a->amountoutstanding + 0, 0, "Lost fee was refunded" );
        $a->delete;
    };

    subtest 'NoRefundOnLostReturnedItemsAge > length of days item has been lost' => sub {
        plan tests => 3;

        t::lib::Mocks::mock_preference( 'WhenLostChargeReplacementFee',   1 );
        t::lib::Mocks::mock_preference( 'NoRefundOnLostReturnedItemsAge', 7 );

        my $lost_on = dt_from_string->subtract( days => 6 )->date;

        my $item = $builder->build_sample_item(
            {
                biblionumber     => $biblionumber,
                library          => $library->branchcode,
                replacementprice => '42',
            }
        );
        my $issue = AddIssue( $patron, $item->barcode );
        LostItem( $item->itemnumber, 'cli', 0 );
        $item->_result->itemlost(1);
        $item->_result->itemlost_on($lost_on);
        $item->_result->update();

        my $a = Koha::Account::Lines->search(
            {
                itemnumber     => $item->id,
                borrowernumber => $patron->borrowernumber
            }
        )->next;
        ok( $a, "Found accountline for lost fee" );
        is( $a->amountoutstanding + 0, 42, "Lost fee charged correctly" );
        my ( $doreturn, $messages ) = AddReturn( $item->barcode, $library->branchcode, undef, dt_from_string );
        $a = $a->get_from_storage;
        is( $a->amountoutstanding + 0, 0, "Lost fee was refunded" );
        $a->delete;
    };

    subtest 'NoRefundOnLostReturnedItemsAge = length of days item has been lost' => sub {
        plan tests => 3;

        t::lib::Mocks::mock_preference( 'WhenLostChargeReplacementFee',   1 );
        t::lib::Mocks::mock_preference( 'NoRefundOnLostReturnedItemsAge', 7 );

        my $lost_on = dt_from_string->subtract( days => 7 )->date;

        my $item = $builder->build_sample_item(
            {
                biblionumber     => $biblionumber,
                library          => $library->branchcode,
                replacementprice => '42',
            }
        );
        my $issue = AddIssue( $patron, $item->barcode );
        LostItem( $item->itemnumber, 'cli', 0 );
        $item->_result->itemlost(1);
        $item->_result->itemlost_on($lost_on);
        $item->_result->update();

        my $a = Koha::Account::Lines->search(
            {
                itemnumber     => $item->id,
                borrowernumber => $patron->borrowernumber
            }
        )->next;
        ok( $a, "Found accountline for lost fee" );
        is( $a->amountoutstanding + 0, 42, "Lost fee charged correctly" );
        my ( $doreturn, $messages ) = AddReturn( $item->barcode, $library->branchcode, undef, dt_from_string );
        $a = $a->get_from_storage;
        is( $a->amountoutstanding + 0, 42, "Lost fee was not refunded" );
        $a->delete;
    };

    subtest 'NoRefundOnLostReturnedItemsAge < length of days item has been lost' => sub {
        plan tests => 3;

        t::lib::Mocks::mock_preference( 'WhenLostChargeReplacementFee',   1 );
        t::lib::Mocks::mock_preference( 'NoRefundOnLostReturnedItemsAge', 7 );

        my $lost_on = dt_from_string->subtract( days => 8 )->date;

        my $item = $builder->build_sample_item(
            {
                biblionumber     => $biblionumber,
                library          => $library->branchcode,
                replacementprice => '42',
            }
        );
        my $issue = AddIssue( $patron, $item->barcode );
        LostItem( $item->itemnumber, 'cli', 0 );
        $item->_result->itemlost(1);
        $item->_result->itemlost_on($lost_on);
        $item->_result->update();

        my $a = Koha::Account::Lines->search(
            {
                itemnumber     => $item->id,
                borrowernumber => $patron->borrowernumber
            }
        );
        $a = $a->next;
        ok( $a, "Found accountline for lost fee" );
        is( $a->amountoutstanding + 0, 42, "Lost fee charged correctly" );
        my ( $doreturn, $messages ) = AddReturn( $item->barcode, $library->branchcode, undef, dt_from_string );
        $a = $a->get_from_storage;
        is( $a->amountoutstanding + 0, 42, "Lost fee was not refunded" );
        $a->delete;
    };
};

subtest 'Tests for NoRefundOnLostReturnedItemsAge with AddIssue' => sub {

    plan tests => 4;

    t::lib::Mocks::mock_preference( 'BlockReturnOfLostItems', 0 );
    my $library = $builder->build_object( { class => 'Koha::Libraries' } );
    my $patron  = $builder->build_object(
        {
            class => 'Koha::Patrons',
            value => { categorycode => $patron_category->{categorycode} }
        }
    );
    my $patron2 = $builder->build_object(
        {
            class => 'Koha::Patrons',
            value => { categorycode => $patron_category->{categorycode} }
        }
    );

    my $biblionumber = $builder->build_sample_biblio(
        {
            branchcode => $library->branchcode,
        }
    )->biblionumber;

    # And the circulation rule
    Koha::CirculationRules->search->delete;
    Koha::CirculationRules->set_rules(
        {
            categorycode => undef,
            itemtype     => undef,
            branchcode   => undef,
            rules        => {
                issuelength => 14,
                lengthunit  => 'days',
            }
        }
    );
    $builder->build(
        {
            source => 'CirculationRule',
            value  => {
                branchcode   => undef,
                categorycode => undef,
                itemtype     => undef,
                rule_name    => 'lostreturn',
                rule_value   => 'refund'
            }
        }
    );

    subtest 'NoRefundOnLostReturnedItemsAge = undef' => sub {
        plan tests => 3;

        t::lib::Mocks::mock_preference( 'WhenLostChargeReplacementFee',   1 );
        t::lib::Mocks::mock_preference( 'NoRefundOnLostReturnedItemsAge', undef );

        my $lost_on = dt_from_string->subtract( days => 7 )->date;

        my $item = $builder->build_sample_item(
            {
                biblionumber     => $biblionumber,
                library          => $library->branchcode,
                replacementprice => '42',
            }
        );
        my $issue = AddIssue( $patron, $item->barcode );
        LostItem( $item->itemnumber, 'cli', 0 );
        $item->_result->itemlost(1);
        $item->_result->itemlost_on($lost_on);
        $item->_result->update();

        my $a = Koha::Account::Lines->search(
            {
                itemnumber     => $item->id,
                borrowernumber => $patron->borrowernumber
            }
        )->next;
        ok( $a, "Found accountline for lost fee" );
        is( $a->amountoutstanding + 0, 42, "Lost fee charged correctly" );
        $issue = AddIssue( $patron2, $item->barcode );
        $a     = $a->get_from_storage;
        is( $a->amountoutstanding + 0, 0, "Lost fee was refunded" );
        $a->delete;
        $issue->delete;
    };

    subtest 'NoRefundOnLostReturnedItemsAge > length of days item has been lost' => sub {
        plan tests => 3;

        t::lib::Mocks::mock_preference( 'WhenLostChargeReplacementFee',   1 );
        t::lib::Mocks::mock_preference( 'NoRefundOnLostReturnedItemsAge', 7 );

        my $lost_on = dt_from_string->subtract( days => 6 )->date;

        my $item = $builder->build_sample_item(
            {
                biblionumber     => $biblionumber,
                library          => $library->branchcode,
                replacementprice => '42',
            }
        );
        my $issue = AddIssue( $patron, $item->barcode );
        LostItem( $item->itemnumber, 'cli', 0 );
        $item->_result->itemlost(1);
        $item->_result->itemlost_on($lost_on);
        $item->_result->update();

        my $a = Koha::Account::Lines->search(
            {
                itemnumber     => $item->id,
                borrowernumber => $patron->borrowernumber
            }
        )->next;
        ok( $a, "Found accountline for lost fee" );
        is( $a->amountoutstanding + 0, 42, "Lost fee charged correctly" );
        $issue = AddIssue( $patron2, $item->barcode );
        $a     = $a->get_from_storage;
        is( $a->amountoutstanding + 0, 0, "Lost fee was refunded" );
        $a->delete;
    };

    subtest 'NoRefundOnLostReturnedItemsAge = length of days item has been lost' => sub {
        plan tests => 3;

        t::lib::Mocks::mock_preference( 'WhenLostChargeReplacementFee',   1 );
        t::lib::Mocks::mock_preference( 'NoRefundOnLostReturnedItemsAge', 7 );

        my $lost_on = dt_from_string->subtract( days => 7 )->date;

        my $item = $builder->build_sample_item(
            {
                biblionumber     => $biblionumber,
                library          => $library->branchcode,
                replacementprice => '42',
            }
        );
        my $issue = AddIssue( $patron, $item->barcode );
        LostItem( $item->itemnumber, 'cli', 0 );
        $item->_result->itemlost(1);
        $item->_result->itemlost_on($lost_on);
        $item->_result->update();

        my $a = Koha::Account::Lines->search(
            {
                itemnumber     => $item->id,
                borrowernumber => $patron->borrowernumber
            }
        )->next;
        ok( $a, "Found accountline for lost fee" );
        is( $a->amountoutstanding + 0, 42, "Lost fee charged correctly" );
        $issue = AddIssue( $patron2, $item->barcode );
        $a     = $a->get_from_storage;
        is( $a->amountoutstanding + 0, 42, "Lost fee was not refunded" );
        $a->delete;
    };

    subtest 'NoRefundOnLostReturnedItemsAge < length of days item has been lost' => sub {
        plan tests => 3;

        t::lib::Mocks::mock_preference( 'WhenLostChargeReplacementFee',   1 );
        t::lib::Mocks::mock_preference( 'NoRefundOnLostReturnedItemsAge', 7 );

        my $lost_on = dt_from_string->subtract( days => 8 )->date;

        my $item = $builder->build_sample_item(
            {
                biblionumber     => $biblionumber,
                library          => $library->branchcode,
                replacementprice => '42',
            }
        );
        my $issue = AddIssue( $patron, $item->barcode );
        LostItem( $item->itemnumber, 'cli', 0 );
        $item->_result->itemlost(1);
        $item->_result->itemlost_on($lost_on);
        $item->_result->update();

        my $a = Koha::Account::Lines->search(
            {
                itemnumber     => $item->id,
                borrowernumber => $patron->borrowernumber
            }
        );
        $a = $a->next;
        ok( $a, "Found accountline for lost fee" );
        is( $a->amountoutstanding + 0, 42, "Lost fee charged correctly" );
        $issue = AddIssue( $patron2, $item->barcode );
        $a     = $a->get_from_storage;
        is( $a->amountoutstanding + 0, 42, "Lost fee was not refunded" );
        $a->delete;
    };
};

subtest 'transferbook tests' => sub {
    plan tests => 9;

    throws_ok { C4::Circulation::transferbook( {} ); }
    'Koha::Exceptions::MissingParameter',
        'Koha::Patron->store raises an exception on missing params';

    throws_ok { C4::Circulation::transferbook( { to_branch => 'anything' } ); }
    'Koha::Exceptions::MissingParameter',
        'Koha::Patron->store raises an exception on missing params';

    throws_ok { C4::Circulation::transferbook( { from_branch => 'anything' } ); }
    'Koha::Exceptions::MissingParameter',
        'Koha::Patron->store raises an exception on missing params';

    my ( $doreturn, $messages ) = C4::Circulation::transferbook( { to_branch => 'there', from_branch => 'here' } );
    is( $doreturn, 0, "No return without barcode" );
    ok( exists $messages->{BadBarcode}, "We get a BadBarcode message if no barcode passed" );
    is( $messages->{BadBarcode}, undef, "No barcode passed means undef BadBarcode" );

    ( $doreturn, $messages ) =
        C4::Circulation::transferbook( { to_branch => 'there', from_branch => 'here', barcode => 'BadBarcode' } );
    is( $doreturn, 0, "No return without barcode" );
    ok( exists $messages->{BadBarcode}, "We get a BadBarcode message if no barcode passed" );
    is( $messages->{BadBarcode}, 'BadBarcode', "No barcode passed means undef BadBarcode" );

};

subtest 'Checkout should correctly terminate a transfer' => sub {
    plan tests => 7;

    my $library_1 = $builder->build_object( { class => 'Koha::Libraries' } );
    my $patron_1  = $builder->build_object(
        {
            class => 'Koha::Patrons',
            value => { branchcode => $library_1->branchcode }
        }
    );
    my $library_2 = $builder->build_object( { class => 'Koha::Libraries' } );
    my $patron_2  = $builder->build_object(
        {
            class => 'Koha::Patrons',
            value => { branchcode => $library_2->branchcode }
        }
    );

    my $item = $builder->build_sample_item(
        {
            library => $library_1->branchcode,
        }
    );

    t::lib::Mocks::mock_userenv( { patron => $patron_1, branchcode => $library_1->branchcode } );
    my $reserve_id = AddReserve(
        {
            branchcode     => $library_2->branchcode,
            borrowernumber => $patron_2->borrowernumber,
            biblionumber   => $item->biblionumber,
            itemnumber     => $item->itemnumber,
            priority       => 1,
        }
    );

    my $do_transfer = 1;
    ModItemTransfer(
        $item->itemnumber,      $library_1->branchcode,
        $library_2->branchcode, 'Reserve'
    );
    ModReserveAffect( $item->itemnumber, undef, $do_transfer, $reserve_id );
    my $hold = Koha::Holds->find($reserve_id);
    is( $hold->found, 'T', 'Hold is in transit' );
    my $transfer = $item->get_transfer;
    is( $transfer->frombranch, $library_1->branchcode );
    is( $transfer->tobranch,   $library_2->branchcode );
    is( $transfer->reason,     'Reserve' );

    t::lib::Mocks::mock_userenv( { patron => $patron_2, branchcode => $library_2->branchcode } );
    AddIssue( $patron_1, $item->barcode );
    $transfer = $transfer->get_from_storage;
    isnt( $transfer->datearrived, undef );
    $hold = $hold->get_from_storage;
    is( $hold->found, undef, 'Hold is not waiting or transit' );
    is( $hold->priority, 1, );
};

subtest 'AddIssue records staff who checked out item if appropriate' => sub {
    plan tests => 2;

    $module->mock( 'userenv', sub { { branch => $library->{id} } } );

    my $library = $builder->build_object( { class => 'Koha::Libraries' } );
    my $patron  = $builder->build_object(
        {
            class => 'Koha::Patrons',
            value => { categorycode => $patron_category->{categorycode} }
        }
    );
    my $issuer = $builder->build_object(
        {
            class => 'Koha::Patrons',
            value => { categorycode => $patron_category->{categorycode} }
        }
    );
    my $item_1 = $builder->build_sample_item( { library => $library->{branchcode} } );

    my $item_2 = $builder->build_sample_item( { library => $library->branchcode } );

    $module->mock( 'userenv', sub { { branch => $library->id, number => $issuer->borrowernumber } } );

    my $dt_from = dt_from_string();
    my $dt_to   = dt_from_string()->add( days => 7 );

    my $issue_1 = AddIssue( $patron, $item_1->barcode, $dt_to, undef, $dt_from );

    is(
        $issue_1->issuer, undef,
        "Staff who checked out the item not recorded when RecordStaffUserOnCheckout turned off"
    );

    t::lib::Mocks::mock_preference( 'RecordStaffUserOnCheckout', 1 );

    my $issue_2 = AddIssue( $patron, $item_2->barcode, $dt_to, undef, $dt_from );

    is(
        $issue_2->issuer->borrowernumber, $issuer->borrowernumber,
        "Staff who checked out the item recorded when RecordStaffUserOnCheckout turned on"
    );
};

subtest 'AddIssue/AddReturn | booking status handling' => sub {
    plan tests => 9;

    my $schema = Koha::Database->schema;
    $schema->storage->txn_begin;

    my $patron1        = $builder->build_object( { class => 'Koha::Patrons' } );
    my $patron2        = $builder->build_object( { class => 'Koha::Patrons' } );
    my $pickup_library = $builder->build_object( { class => 'Koha::Libraries' } );
    my $item           = $builder->build_sample_item( { bookable => 1 } );

    # Test 1: Patron checks out item with their own booking - should mark as issued
    my $booking1 = Koha::Booking->new(
        {
            patron_id         => $patron1->borrowernumber,
            pickup_library_id => $pickup_library->branchcode,
            item_id           => $item->itemnumber,
            biblio_id         => $item->biblio->biblionumber,
            start_date        => dt_from_string(),
            end_date          => dt_from_string()->add( days => 7 ),
        }
    )->store();

    my $issue1 = AddIssue( $patron1, $item->barcode, dt_from_string()->add( days => 7 ) );
    $booking1->discard_changes();

    is( $booking1->status, 'issued', "Patron's own booking marked as issued when item checked out" );

    # Return the item - booking should now be completed
    AddReturn( $item->barcode, $pickup_library->branchcode );
    $booking1->discard_changes();
    is( $booking1->status, 'completed', "Booking marked as completed when item returned" );

    $booking1->delete();

    # Test 1b: Onsite checkout of a booked item, then switched to a regular checkout - booking stays issued
    t::lib::Mocks::mock_preference( 'OnSiteCheckouts',       1 );
    t::lib::Mocks::mock_preference( 'SwitchOnSiteCheckouts', 1 );

    my $booking1b = Koha::Booking->new(
        {
            patron_id         => $patron1->borrowernumber,
            pickup_library_id => $pickup_library->branchcode,
            item_id           => $item->itemnumber,
            biblio_id         => $item->biblio->biblionumber,
            start_date        => dt_from_string(),
            end_date          => dt_from_string()->add( days => 7 ),
        }
    )->store();

    AddIssue(
        $patron1, $item->barcode, dt_from_string()->add( days => 7 ), undef, undef, undef,
        { onsite_checkout => 1 }
    );
    $booking1b->discard_changes();
    is( $booking1b->status, 'issued', "Booking marked as issued on onsite checkout" );

    lives_ok {
        AddIssue(
            $patron1, $item->barcode, dt_from_string()->add( days => 7 ), undef, undef, undef,
            { switch_onsite_checkout => 1 }
        )
    }
    'Switching an onsite checkout to a regular checkout does not trigger clash detection';
    $booking1b->discard_changes();
    is( $booking1b->status, 'issued', "Booking still issued after switching to a regular checkout" );

    AddReturn( $item->barcode, $pickup_library->branchcode );
    $booking1b->delete();

    # Test 2: Another patron checks out item with different patron's booking overlapping actual booking period - should cancel booking
    my $booking2 = Koha::Booking->new(
        {
            patron_id         => $patron1->borrowernumber,
            pickup_library_id => $pickup_library->branchcode,
            item_id           => $item->itemnumber,
            biblio_id         => $item->biblio->biblionumber,
            start_date        => dt_from_string()->add( days => 1 ),
            end_date          => dt_from_string()->add( days => 5 ),
        }
    )->store();

    my $issue2 = AddIssue( $patron2, $item->barcode, dt_from_string()->add( days => 3 ) );
    $booking2->discard_changes();

    is(
        $booking2->status, 'cancelled',
        "Another patron's booking cancelled when checkout overlaps actual booking period"
    );

    # Clean up for next test
    AddReturn( $item->barcode, $pickup_library->branchcode );
    $booking2->delete();

    # Test 3: Another patron checks out item - checkout period only in lead period - should NOT cancel booking
    # First set up a lead period rule
    Koha::CirculationRules->set_rules(
        {
            branchcode => '*',
            itemtype   => $item->effective_itemtype,
            rules      => {
                bookings_lead_period => 3,
            },
        }
    );

    my $booking3 = Koha::Booking->new(
        {
            patron_id         => $patron1->borrowernumber,
            pickup_library_id => $pickup_library->branchcode,
            item_id           => $item->itemnumber,
            biblio_id         => $item->biblio->biblionumber,
            start_date        => dt_from_string()->add( days => 5 ),
            end_date          => dt_from_string()->add( days => 10 ),
        }
    )->store();

    # Issue that would return before booking starts (only conflicts due to lead period)
    my $issue3 = AddIssue( $patron2, $item->barcode, dt_from_string()->add( days => 4 ) );
    $booking3->discard_changes();

    is(
        $booking3->status, 'new',
        "Another patron's booking NOT cancelled when checkout only conflicts with lead period"
    );

    # Clean up for next test
    AddReturn( $item->barcode, $pickup_library->branchcode );
    $booking3->delete();

    # Test 4: Edge case - checkout period starts before booking and ends after booking (encompasses booking)
    my $booking4 = Koha::Booking->new(
        {
            patron_id         => $patron1->borrowernumber,
            pickup_library_id => $pickup_library->branchcode,
            item_id           => $item->itemnumber,
            biblio_id         => $item->biblio->biblionumber,
            start_date        => dt_from_string()->add( days => 2 ),
            end_date          => dt_from_string()->add( days => 4 ),
        }
    )->store();

    # Issue that encompasses the entire booking period
    my $issue4 = AddIssue( $patron2, $item->barcode, dt_from_string()->add( days => 6 ) );
    $booking4->discard_changes();

    is(
        $booking4->status, 'cancelled',
        "Another patron's booking cancelled when checkout encompasses entire booking period"
    );

    # Clean up for next test
    AddReturn( $item->barcode, $pickup_library->branchcode );
    $booking4->delete();

    # Test 5: No booking found - should not cause errors
    my $issue5 = AddIssue( $patron1, $item->barcode, dt_from_string()->add( days => 7 ) );

    ok( $issue5, "AddIssue works normally when no booking is found" );

    $schema->storage->txn_rollback;
};

subtest 'AddIssue | booking end_date sync with due date override' => sub {
    plan tests => 8;

    my $schema = Koha::Database->schema;
    $schema->storage->txn_begin;

    my $patron         = $builder->build_object( { class => 'Koha::Patrons' } );
    my $patron2        = $builder->build_object( { class => 'Koha::Patrons' } );
    my $pickup_library = $builder->build_object( { class => 'Koha::Libraries' } );
    my $item           = $builder->build_sample_item( { bookable => 1 } );

    # Case 1: Due date matches booking end_date - no sync needed
    my $end_date = dt_from_string()->add( days => 7 )->truncate( to => 'minute' );
    my $booking  = Koha::Booking->new(
        {
            patron_id         => $patron->borrowernumber,
            pickup_library_id => $pickup_library->branchcode,
            item_id           => $item->itemnumber,
            biblio_id         => $item->biblio->biblionumber,
            start_date        => dt_from_string(),
            end_date          => $end_date,
        }
    )->store();

    AddIssue( $patron, $item->barcode, $end_date->clone );
    $booking->discard_changes();
    is(
        dt_from_string( $booking->end_date )->compare($end_date), 0,
        "Booking end_date unchanged when due date matches"
    );

    AddReturn( $item->barcode, $pickup_library->branchcode );
    $booking->delete();

    # Case 2: Due date overridden at checkout - booking end_date follows
    $booking = Koha::Booking->new(
        {
            patron_id         => $patron->borrowernumber,
            pickup_library_id => $pickup_library->branchcode,
            item_id           => $item->itemnumber,
            biblio_id         => $item->biblio->biblionumber,
            start_date        => dt_from_string(),
            end_date          => $end_date,
        }
    )->store();

    my $override_due = dt_from_string()->add( days => 10 )->truncate( to => 'minute' );
    AddIssue( $patron, $item->barcode, $override_due->clone );
    $booking->discard_changes();
    is( $booking->status, 'issued', "Booking marked issued on checkout" );
    is(
        dt_from_string( $booking->end_date )->compare($override_due), 0,
        "Booking end_date synced to overridden due date"
    );

    AddReturn( $item->barcode, $pickup_library->branchcode );
    $booking->delete();

    # Case 3: Override clashes with a subsequent booking - original end_date kept
    $booking = Koha::Booking->new(
        {
            patron_id         => $patron->borrowernumber,
            pickup_library_id => $pickup_library->branchcode,
            item_id           => $item->itemnumber,
            biblio_id         => $item->biblio->biblionumber,
            start_date        => dt_from_string(),
            end_date          => $end_date,
        }
    )->store();

    my $subsequent_booking = Koha::Booking->new(
        {
            patron_id         => $patron2->borrowernumber,
            pickup_library_id => $pickup_library->branchcode,
            item_id           => $item->itemnumber,
            biblio_id         => $item->biblio->biblionumber,
            start_date        => dt_from_string()->add( days => 8 ),
            end_date          => dt_from_string()->add( days => 12 ),
        }
    )->store();

    AddIssue( $patron, $item->barcode, $override_due->clone );
    $booking->discard_changes();
    is( $booking->status, 'issued', "Booking still marked issued when override clashes" );
    is(
        dt_from_string( $booking->end_date )->compare($end_date), 0,
        "Booking end_date kept when override would clash with a subsequent booking"
    );

    AddReturn( $item->barcode, $pickup_library->branchcode );
    $booking->delete();
    $subsequent_booking->delete();

    # Case 4: Early collection due back before the booking starts - the
    # start_date follows the checkout so the period is not inverted
    Koha::CirculationRules->set_rule(
        {
            branchcode => '*',
            itemtype   => $item->effective_itemtype,
            rule_name  => 'bookings_lead_period',
            rule_value => 5,
        }
    );

    $booking = Koha::Booking->new(
        {
            patron_id         => $patron->borrowernumber,
            pickup_library_id => $pickup_library->branchcode,
            item_id           => $item->itemnumber,
            biblio_id         => $item->biblio->biblionumber,
            start_date        => dt_from_string()->add( days => 3 ),
            end_date          => dt_from_string()->add( days => 10 ),
        }
    )->store();

    my $early_due   = dt_from_string()->add( days => 1 )->truncate( to => 'minute' );
    my $early_issue = AddIssue( $patron, $item->barcode, $early_due->clone );
    $booking->discard_changes();
    is( $booking->status, 'issued', "Booking marked issued when collected early" );
    is(
        dt_from_string( $booking->end_date )->compare($early_due), 0,
        "Booking end_date synced to an override before the booking start"
    );
    is(
        $booking->start_date, $early_issue->issuedate,
        "Booking start_date pulled back to the checkout date instead of storing an inverted period"
    );

    $schema->storage->txn_rollback;
};

subtest "Item's onloan value should be set if checked out item is checked out to a different patron" => sub {
    plan tests => 2;

    my $library_1 = $builder->build_object( { class => 'Koha::Libraries' } );
    my $patron_1  = $builder->build_object(
        {
            class => 'Koha::Patrons',
            value => { branchcode => $library_1->branchcode }
        }
    );
    my $patron_2 = $builder->build_object(
        {
            class => 'Koha::Patrons',
            value => { branchcode => $library_1->branchcode }
        }
    );

    my $item = $builder->build_sample_item(
        {
            library => $library_1->branchcode,
        }
    );

    AddIssue( $patron_1, $item->barcode );
    ok( $item->get_from_storage->onloan, "Item's onloan column is set after initial checkout" );
    AddIssue( $patron_2, $item->barcode );
    ok( $item->get_from_storage->onloan, "Item's onloan column is set after second checkout" );
};

subtest "SendCirculationAlert" => sub {
    plan tests => 3;

    # When you would unsuspectingly call this unit test (with perl, not prove), you will be bitten by LOCK.
    # LOCK will commit changes and ruin your data
    # In order to prevent that, we will add KOHA_TESTING to $ENV; see further Circulation.pm
    $ENV{KOHA_TESTING} = 1;

    # Setup branch, borrowr, and notice
    my $library = $builder->build_object( { class => 'Koha::Libraries' } );
    set_userenv( $library->unblessed );
    my $patron = $builder->build_object( { class => 'Koha::Patrons' } );
    C4::Members::Messaging::SetMessagingPreference(
        {
            borrowernumber          => $patron->id,
            message_transport_types => ['sms'],
            message_attribute_id    => 5
        }
    );
    my $item           = $builder->build_sample_item();
    my $checkin_notice = $builder->build_object(
        {
            class => 'Koha::Notice::Templates',
            value => {
                module     => 'circulation',
                code       => 'CHECKIN',
                branchcode => $library->branchcode,
                name       => 'Test Checkin',
                is_html    => 0,
                content    => "Checkins:\n----\n[% biblio.title %]-[% old_checkout.issue_id %]\n----Thank you.",
                message_transport_type => 'sms',
                lang                   => 'default'
            }
        }
    )->store;

    # Checkout an item, mark it returned, generate a notice
    my $issue_1 = AddIssue( $patron, $item->barcode );
    MarkIssueReturned( $patron->borrowernumber, $item->itemnumber, undef, 0, { skip_record_index => 1 } );
    C4::Circulation::SendCirculationAlert(
        {
            type     => 'CHECKIN',
            item     => $item->unblessed,
            borrower => $patron->unblessed,
            branch   => $library->branchcode,
            issue    => $issue_1
        }
    );
    my $notice = Koha::Notice::Messages->find( { borrowernumber => $patron->id, letter_code => 'CHECKIN' } );
    is(
        $notice->content, "Checkins:\n" . $item->biblio->title . "-" . $issue_1->id . "\nThank you.",
        'Letter generated with expected output on first checkin'
    );
    is(
        $notice->to_address, $patron->smsalertnumber,
        "Letter has the correct to_address set to smsalertnumber for SMS type notices"
    );

    # Checkout an item, mark it returned, generate a notice
    my $issue_2 = AddIssue( $patron, $item->barcode );
    MarkIssueReturned( $patron->borrowernumber, $item->itemnumber, undef, 0, { skip_record_index => 1 } );
    C4::Circulation::SendCirculationAlert(
        {
            type     => 'CHECKIN',
            item     => $item->unblessed,
            borrower => $patron->unblessed,
            branch   => $library->branchcode,
            issue    => $issue_2
        }
    );
    $notice->discard_changes();
    is(
        $notice->content,
        "Checkins:\n"
            . $item->biblio->title . "-"
            . $issue_1->id . "\n"
            . $item->biblio->title . "-"
            . $issue_2->id
            . "\nThank you.", 'Letter appended with expected output on second checkin'
    );

};

subtest 'AddIssue | booking_id field linkage' => sub {
    plan tests => 6;

    my $library = $builder->build_object( { class => 'Koha::Libraries' } );
    my $patron1 = $builder->build_object( { class => 'Koha::Patrons' } );
    my $patron2 = $builder->build_object( { class => 'Koha::Patrons' } );
    my $item    = $builder->build_sample_item( { bookable => 1 } );

    # Patron checks out item with their own booking - booking_id should be set
    my $booking1 = Koha::Booking->new(
        {
            patron_id         => $patron1->borrowernumber,
            pickup_library_id => $library->branchcode,
            item_id           => $item->itemnumber,
            biblio_id         => $item->biblio->biblionumber,
            start_date        => dt_from_string(),
            end_date          => dt_from_string()->add( days => 5 ),
        }
    )->store();

    my $issue1 = AddIssue( $patron1, $item->barcode, dt_from_string()->add( days => 7 ) );
    is( $issue1->booking_id, $booking1->booking_id, "Checkout linked to patron's own booking via booking_id" );

    # Verify the relationship accessor works
    my $linked_booking = $issue1->booking;
    is( $linked_booking->booking_id, $booking1->booking_id, "Booking relationship accessor returns correct booking" );

    # Verify booking_id is preserved when moved to old_issues on return
    my ( $returned, undef, undef, undef ) = AddReturn( $item->barcode, $library->branchcode );
    is( $returned, 1, "Item returned successfully" );

    my $old_checkout = Koha::Old::Checkouts->find( { issue_id => $issue1->issue_id } );
    is( $old_checkout->booking_id, $booking1->booking_id, "booking_id preserved in old_issues after return" );

    # Verify old_checkout booking relationship works
    my $old_linked_booking = $old_checkout->booking;
    is( $old_linked_booking->booking_id, $booking1->booking_id, "Old checkout booking relationship accessor works" );

    # Another patron checks out - no booking_id should be set
    $booking1->delete();
    my $issue2 = AddIssue( $patron2, $item->barcode, dt_from_string()->add( days => 7 ) );
    is( $issue2->booking_id, undef, "No booking_id set when checkout is not from a patron's own booking" );
};

subtest 'AddRenewal | booking_id preservation' => sub {
    plan tests => 3;

    my $library = $builder->build_object( { class => 'Koha::Libraries' } );
    my $patron  = $builder->build_object( { class => 'Koha::Patrons' } );
    my $item    = $builder->build_sample_item( { library => $library->branchcode } );

    # Set up renewal rules
    Koha::CirculationRules->set_rules(
        {
            branchcode   => $library->branchcode,
            categorycode => $patron->categorycode,
            itemtype     => $item->effective_itemtype,
            rules        => {
                renewalsallowed => 10,
                renewalperiod   => 7,
                issuelength     => 7,
            }
        }
    );

    # Create a simple booking using the builder
    my $booking = $builder->build_object(
        {
            class => 'Koha::Bookings',
            value => {
                patron_id         => $patron->borrowernumber,
                item_id           => $item->itemnumber,
                pickup_library_id => $library->branchcode,
                status            => 'completed'
            }
        }
    );

    # Create a checkout and manually set booking_id to simulate a booking-linked checkout
    my $issue = AddIssue( $patron, $item->barcode );
    $issue->booking_id( $booking->booking_id )->store;

    # Renew the checkout
    AddRenewal(
        {
            borrowernumber => $patron->borrowernumber,
            itemnumber     => $item->itemnumber,
            branch         => $library->branchcode,
        }
    );

    # Refresh the issue object and test that booking_id is preserved
    $issue = $issue->get_from_storage;
    is( $issue->booking_id,     $booking->booking_id, "booking_id preserved after renewal" );
    is( $issue->renewals_count, 1,                    "Renewal count incremented" );
    ok( defined $issue->booking_id, "booking_id field is not null after renewal" );
};

subtest 'AddRenewal | booking end_date sync' => sub {
    plan tests => 6;

    my $schema = Koha::Database->schema;
    $schema->storage->txn_begin;

    my $library = $builder->build_object( { class => 'Koha::Libraries' } );
    my $patron  = $builder->build_object( { class => 'Koha::Patrons' } );
    my $patron2 = $builder->build_object( { class => 'Koha::Patrons' } );
    my $item    = $builder->build_sample_item( { library => $library->branchcode, bookable => 1 } );

    Koha::CirculationRules->set_rules(
        {
            branchcode   => $library->branchcode,
            categorycode => $patron->categorycode,
            itemtype     => $item->effective_itemtype,
            rules        => {
                renewalsallowed => 10,
                renewalperiod   => 7,
                issuelength     => 7,
            }
        }
    );

    my $start_date = dt_from_string()->truncate( to => 'minute' );
    my $end_date   = $start_date->clone->add( days => 7 );

    my $booking = $builder->build_object(
        {
            class => 'Koha::Bookings',
            value => {
                patron_id         => $patron->borrowernumber,
                item_id           => $item->itemnumber,
                biblio_id         => $item->biblio->biblionumber,
                pickup_library_id => $library->branchcode,
                start_date        => $start_date,
                end_date          => $end_date,
                status            => 'issued',
            }
        }
    );

    my $issue = AddIssue( $patron, $item->barcode, $end_date->clone );
    $issue->booking_id( $booking->booking_id )->store;

    # Renewal to a specific due date pulls the booking end_date along
    my $new_due_date = $end_date->clone->add( days => 3 );
    AddRenewal(
        {
            borrowernumber => $patron->borrowernumber,
            itemnumber     => $item->itemnumber,
            branch         => $library->branchcode,
            datedue        => $new_due_date->clone,
        }
    );
    $booking->discard_changes;
    is(
        dt_from_string( $booking->end_date )->compare($new_due_date), 0,
        "Booking end_date synced to the renewal due date"
    );
    is( $booking->status, 'issued', "Booking remains issued after renewal" );

    # A renewal that would clash with the next booking keeps the original end_date
    my $next_booking = $builder->build_object(
        {
            class => 'Koha::Bookings',
            value => {
                patron_id         => $patron2->borrowernumber,
                item_id           => $item->itemnumber,
                biblio_id         => $item->biblio->biblionumber,
                pickup_library_id => $library->branchcode,
                start_date        => $new_due_date->clone->add( days => 5 ),
                end_date          => $new_due_date->clone->add( days => 9 ),
                status            => 'new',
            }
        }
    );

    my $clashing_due_date = $new_due_date->clone->add( days => 6 );
    AddRenewal(
        {
            borrowernumber => $patron->borrowernumber,
            itemnumber     => $item->itemnumber,
            branch         => $library->branchcode,
            datedue        => $clashing_due_date->clone,
        }
    );
    my $renewed_issue = Koha::Checkouts->find( $issue->issue_id );
    $booking->discard_changes;
    is(
        dt_from_string( $renewed_issue->date_due )->compare($clashing_due_date), 0,
        "Checkout renewed to the requested due date"
    );
    is(
        dt_from_string( $booking->end_date )->compare($new_due_date), 0,
        "Booking end_date kept when the renewal clashes with the next booking"
    );

    # A renewal due before the booking start pulls the start_date back too
    $booking->set(
        {
            start_date => dt_from_string()->add( days => 5 ),
            end_date   => dt_from_string()->add( days => 8 ),
        }
    )->store;

    my $short_due_date = dt_from_string()->add( days => 2 )->truncate( to => 'minute' );
    AddRenewal(
        {
            borrowernumber => $patron->borrowernumber,
            itemnumber     => $item->itemnumber,
            branch         => $library->branchcode,
            datedue        => $short_due_date->clone,
        }
    );
    $booking->discard_changes;
    is(
        dt_from_string( $booking->end_date )->compare($short_due_date), 0,
        "Booking end_date synced to a renewal due date before the booking start"
    );
    is(
        $booking->start_date, $issue->get_from_storage->issuedate,
        "Booking start_date pulled back to the checkout date instead of storing an inverted period"
    );

    $schema->storage->txn_rollback;
};

subtest "GetSoonestRenewDate tests" => sub {
    plan tests => 6;
    Koha::CirculationRules->set_rule(
        {
            categorycode => undef,
            branchcode   => undef,
            itemtype     => undef,
            rule_name    => 'norenewalbefore',
            rule_value   => '7',
        }
    );
    my $patron = $builder->build_object(
        {
            class => 'Koha::Patrons',
            value => {
                autorenew_checkouts => 1,
            }
        }
    );
    my $item    = $builder->build_sample_item();
    my $issue   = AddIssue( $patron, $item->barcode );
    my $datedue = dt_from_string( $issue->date_due() );

    # Bug 14395
    # Test 'exact time' setting for syspref NoRenewalBeforePrecision
    t::lib::Mocks::mock_preference( 'NoRenewalBeforePrecision', 'exact_time' );
    is(
        GetSoonestRenewDate( $patron, $issue ),
        $datedue->clone->add( days => -7 ),
        'Bug 14395: Renewals permitted 7 days before due date, as expected'
    );

    # Bug 14395
    # Test 'date' setting for syspref NoRenewalBeforePrecision
    t::lib::Mocks::mock_preference( 'NoRenewalBeforePrecision', 'date' );
    is(
        GetSoonestRenewDate( $patron, $issue ),
        $datedue->clone->add( days => -7 )->truncate( to => 'day' ),
        'Bug 14395: Renewals permitted 7 days before due date, as expected'
    );

    Koha::CirculationRules->set_rule(
        {
            categorycode => undef,
            branchcode   => undef,
            itemtype     => undef,
            rule_name    => 'norenewalbefore',
            rule_value   => undef,
        }
    );

    is(
        GetSoonestRenewDate( $patron, $issue ),
        dt_from_string,
        'Checkouts without auto-renewal can be renewed immediately if no norenewalbefore'
    );

    t::lib::Mocks::mock_preference( 'NoRenewalBeforePrecision', 'date' );
    $issue->auto_renew(1)->store;
    is(
        GetSoonestRenewDate( $patron, $issue, 1 ),
        $datedue->clone->truncate( to => 'day' ),
        'Checkouts with auto-renewal can be renewed earliest on due date if noautorenewalbefore'
    );
    t::lib::Mocks::mock_preference( 'NoRenewalBeforePrecision', 'exact' );
    is(
        GetSoonestRenewDate( $patron, $issue, 1 ),
        $datedue,
        'Checkouts with auto-renewal can be renewed earliest on due date if noautorenewalbefore'
    );

    t::lib::Mocks::mock_preference( 'NoRenewalBeforePrecision', 'date' );
    Koha::CirculationRules->set_rule(
        {
            categorycode => undef,
            branchcode   => undef,
            itemtype     => undef,
            rule_name    => 'norenewalbefore',
            rule_value   => 1,
        }
    );
    $issue->date_due(dt_from_string)->store;
    is(
        GetSoonestRenewDate( $patron, $issue ),
        dt_from_string->subtract( days => 1 )->truncate( to => 'day' ),
        'Checkouts with auto-renewal can be renewed 1 day before due date if no renewalbefore = 1 and precision = "date"'
    );

};

subtest "CanBookBeIssued + needsconfirmation message" => sub {
    plan tests => 4;

    my $patron  = $builder->build_object( { class => 'Koha::Patrons' } );
    my $library = $builder->build_object( { class => 'Koha::Libraries' } );
    my $item    = $builder->build_sample_item;
    my $hold    = $builder->build_object(
        {
            class => 'Koha::Holds',
            value => {
                biblionumber  => $item->biblionumber,
                branchcode    => $library->branchcode,
                itemnumber    => undef,
                itemtype      => undef,
                priority      => 1,
                found         => undef,
                suspend       => 0,
                item_group_id => undef
            }
        }
    );

    my ( $error, $needsconfirmation, $alerts, $messages );

    ( $error, $needsconfirmation, $alerts, $messages ) = CanBookBeIssued( $patron, $item->barcode );
    is( $needsconfirmation->{resbranchcode}, $hold->branchcode, "Branchcodes match when hold exists." );

    $hold->priority(0)->store();

    $hold->found("W")->store();
    ( $error, $needsconfirmation, $alerts, $messages ) = CanBookBeIssued( $patron, $item->barcode );
    is( $needsconfirmation->{resbranchcode}, $hold->branchcode, "Branchcodes match when hold is waiting." );

    $hold->found("T")->store();
    ( $error, $needsconfirmation, $alerts, $messages ) = CanBookBeIssued( $patron, $item->barcode );
    is( $needsconfirmation->{resbranchcode}, $hold->branchcode, "Branchcodes match when hold is being transferred." );

    $hold->found("P")->store();
    ( $error, $needsconfirmation, $alerts, $messages ) = CanBookBeIssued( $patron, $item->barcode );
    is( $needsconfirmation->{resbranchcode}, $hold->branchcode, "Branchcodes match when hold is being processed." );
};

subtest 'Tests for BlockReturnOfWithdrawnItems' => sub {

    plan tests => 7;

    my @indexed_biblionumbers;
    my $index_records = sub {
        my ( $self, $record_numbers ) = @_;
        push @indexed_biblionumbers, ref $record_numbers ? @{$record_numbers} : $record_numbers;
    };
    my $es_indexer_mock    = Test::MockModule->new('Koha::SearchEngine::Elasticsearch::Indexer');
    my $zebra_indexer_mock = Test::MockModule->new('Koha::SearchEngine::Zebra::Indexer');
    $es_indexer_mock->mock( 'index_records', $index_records );
    $zebra_indexer_mock->mock( 'index_records', $index_records );

    t::lib::Mocks::mock_preference( 'BlockReturnOfWithdrawnItems', 1 );
    t::lib::Mocks::mock_preference( 'RecordLocalUseOnReturn',      0 );
    my $item = $builder->build_sample_item();
    $item->withdrawn(1)->itemlost(1)->store;
    @indexed_biblionumbers = ();
    my @return = AddReturn( $item->barcode, $item->homebranch, 0, undef );
    is_deeply(
        [ @return[ 0 .. 3 ] ],
        [ 0, { NotIssued => $item->barcode, withdrawn => 1 }, undef, {} ],
        "Item returned as withdrawn, no other messages"
    );
    isa_ok( $return[4], 'Koha::Checkin', 'AddReturn returns the created checkin record' );
    is_deeply( \@indexed_biblionumbers, [], "Nothing changed, the record is not reindexed" );

    # Inconsistent data: onloan is set but the item is not checked out
    $item->onloan( dt_from_string() )->store;
    @indexed_biblionumbers = ();
    AddReturn( $item->barcode, $item->homebranch, 0, undef );
    is( $item->get_from_storage->onloan, undef, "onloan is cleared even if the return is blocked" );
    is_deeply(
        \@indexed_biblionumbers, [ $item->biblionumber ],
        "The record is reindexed once after clearing onloan"
    );

    t::lib::Mocks::mock_preference( 'RecordLocalUseOnReturn', 1 );
    $item->onloan( dt_from_string() )->store;
    @indexed_biblionumbers = ();
    AddReturn( $item->barcode, $item->homebranch, 0, undef );
    is( $item->get_from_storage->localuse, 1, "Local use is recorded" );
    is_deeply(
        \@indexed_biblionumbers, [ $item->biblionumber ],
        "The record is reindexed only once when local use is also recorded"
    );

    t::lib::Mocks::mock_preference( 'RecordLocalUseOnReturn', 0 );
};

subtest 'Tests for Wrongbranch blocker (AllowReturnToBranch)' => sub {

    plan tests => 1;

    t::lib::Mocks::mock_preference( 'AllowReturnToBranch', 'homebranch' );
    my $library_a = $builder->build_object( { class => 'Koha::Libraries' } );
    my $library_b = $builder->build_object( { class => 'Koha::Libraries' } );
    my $item      = $builder->build_sample_item(
        { homebranch => $library_a->branchcode, holdingbranch => $library_a->branchcode } );

    my @return = AddReturn( $item->barcode, $library_b->branchcode, 0, undef );
    is_deeply(
        [ @return[ 0 .. 3 ] ],
        [
            0,
            {
                NotIssued   => $item->barcode,
                Wrongbranch => {
                    Wrongbranch => $library_b->branchcode,
                    Rightbranch => $library_a->branchcode,
                }
            },
            undef,
            {}
        ],
        "AddReturn reports the Wrongbranch blocker with the item's homebranch as the right branch"
    );
};
subtest '_attach_messages_to_checkin() tests' => sub {

    plan tests => 40;

    $schema->storage->txn_begin;

    my $library = $builder->build_object( { class => 'Koha::Libraries' } );
    my $item    = $builder->build_sample_item( { library => $library->branchcode } );

    # This test exercises the $messages -> object_messages translation only;
    # ensure the itemtype has no checkinmsg so the independent
    # item_type_checkinmsg message does not fire and skew the count.
    Koha::ItemTypes->find( $item->effective_itemtype )->checkinmsg(undef)->store;

    my $checkin = Koha::Checkin->new(
        {
            item_id    => $item->itemnumber,
            library_id => $library->branchcode,
            interface  => 'commandline',
        }
    )->store;

    my $mock_recall = Test::MockObject->new();
    $mock_recall->mock( 'id', sub { 111 } );
    my $mock_claim = Test::MockObject->new();
    $mock_claim->mock( 'id', sub { 222 } );
    my $mock_auto_claim = Test::MockObject->new();
    $mock_auto_claim->mock( 'id', sub { 333 } );
    my $mock_host_item = Test::MockObject->new();
    $mock_host_item->mock( 'itemnumber',   sub { 444 } );
    $mock_host_item->mock( 'biblionumber', sub { 555 } );
    $mock_host_item->mock( 'barcode',      sub { 'HOST_BC' } );

    # Exercise every message key _attach_messages_to_checkin recognises in
    # a single pass. Some combinations (e.g. Debarred + PrevDebarred +
    # ForeverDebarred) never co-occur in a real AddReturn call, but the
    # function itself doesn't mutually exclude them, so this is fine for
    # full branch coverage of the translation logic itself.
    my $messages = {
        DataCorrupted       => 'boom',
        WasTransfered       => 42,
        TransferTo          => 'CPL',
        TransferTrigger     => 'ReturnToHome',
        NeedsTransfer       => 'MPL',
        WrongTransfer       => 'FPL',
        WrongTransferItem   => 55,
        TransferArrived     => 'ORIGIN',
        ResFound            => { ResFound => 'Waiting', reserve_id => 5, borrowernumber => 6, branchcode => 'CPL' },
        RecallFound         => $mock_recall,
        RecallNeedsTransfer => 1,
        LostItemFeeRefunded => 1,
        LostItemFeeCharged  => 1,
        LostItemFeeRestored => 1,
        LostItemPaymentNotRefunded  => 1,
        ProcessingFeeRefunded       => 1,
        NotIssued                   => $item->barcode,
        LocalUse                    => 1,
        WasLost                     => 1,
        withdrawn                   => 1,
        WasReturned                 => 1,
        Debarred                    => '2027-01-01',
        PrevDebarred                => '2026-01-01',
        ForeverDebarred             => '9999-12-31',
        NotForLoanStatusUpdated     => { from => 0,     to => 1 },
        ItemLocationUpdated         => { from => 'GEN', to => 'FIC' },
        ReturnClaims                => $mock_claim,
        ClaimAutoResolved           => $mock_auto_claim,
        Wrongbranch                 => { Wrongbranch => 'CPL', Rightbranch => 'MPL' },
        RecallPlacedAtHoldingBranch => 1,
        InBundle                    => $mock_host_item,
    };

    C4::Circulation::_attach_messages_to_checkin( $checkin, $messages );

    my @m       = @{ $checkin->object_messages };
    my %by_code = map { $_->message => $_ } @m;

    is( scalar(@m), 27, 'One message attached per recognised key' );

    ok( $by_code{data_corrupted}, 'data_corrupted attached' );
    is( $by_code{data_corrupted}->payload->{error}, 'boom', 'data_corrupted payload' );

    ok( $by_code{transferred}, 'transferred attached' );
    is( $by_code{transferred}->payload->{transfer_id}, 42, 'transferred payload transfer_id' );

    ok( $by_code{needs_transfer},   'needs_transfer attached' );
    ok( $by_code{wrong_transfer},   'wrong_transfer attached' );
    ok( $by_code{transfer_arrived}, 'transfer_arrived attached' );

    ok( $by_code{hold_found}, 'hold_found attached' );
    is( $by_code{hold_found}->payload->{reserve_id}, 5, 'hold_found payload reserve_id' );

    ok( $by_code{recall_found}, 'recall_found attached' );
    is( $by_code{recall_found}->payload->{recall_id}, 111, 'recall_found payload recall_id' );

    ok( $by_code{lost_item_fee_refunded},         'lost_item_fee_refunded attached' );
    ok( $by_code{lost_item_fee_charged},          'lost_item_fee_charged attached' );
    ok( $by_code{lost_item_fee_restored},         'lost_item_fee_restored attached' );
    ok( $by_code{lost_item_payment_not_refunded}, 'lost_item_payment_not_refunded attached' );
    ok( $by_code{processing_fee_refunded},        'processing_fee_refunded attached' );

    ok( $by_code{not_issued},   'not_issued attached' );
    ok( $by_code{local_use},    'local_use attached' );
    ok( $by_code{was_lost},     'was_lost attached' );
    ok( $by_code{withdrawn},    'withdrawn attached' );
    ok( $by_code{was_returned}, 'was_returned attached' );

    ok( $by_code{debarred},              'debarred attached' );
    ok( $by_code{previously_debarred},   'previously_debarred attached' );
    ok( $by_code{indefinitely_debarred}, 'indefinitely_debarred attached' );

    ok( $by_code{not_for_loan_status_updated}, 'not_for_loan_status_updated attached' );
    is_deeply(
        $by_code{not_for_loan_status_updated}->payload, { from => 0, to => 1 },
        'not_for_loan_status_updated payload'
    );
    ok( $by_code{item_location_updated}, 'item_location_updated attached' );

    ok( $by_code{return_claim},        'return_claim attached' );
    ok( $by_code{claim_auto_resolved}, 'claim_auto_resolved attached' );

    ok( $by_code{wrong_branch}, 'wrong_branch attached' );
    is( $by_code{wrong_branch}->payload->{wrong_branch}, 'CPL', 'wrong_branch payload' );

    ok( $by_code{recall_placed_at_holding_branch}, 'recall_placed_at_holding_branch attached' );

    ok( $by_code{in_bundle}, 'in_bundle attached' );
    is( $by_code{in_bundle}->payload->{host_item_id},     444,       'in_bundle payload host_item_id' );
    is( $by_code{in_bundle}->payload->{host_biblio_id},   555,       'in_bundle payload host_biblio_id' );
    is( $by_code{in_bundle}->payload->{host_external_id}, 'HOST_BC', 'in_bundle payload host_external_id' );

    # UpdateNotForLoanStatusOnCheckin with ONLYMESSAGE: the keyword is not exposed
    my $notice_checkin = Koha::Checkin->new(
        {
            item_id    => $item->itemnumber,
            library_id => $library->branchcode,
            interface  => 'commandline',
        }
    )->store;
    C4::Circulation::_attach_messages_to_checkin(
        $notice_checkin,
        { NotForLoanStatusUpdated => { from => -1, to => 'ONLYMESSAGE' } }
    );
    my @notice = @{ $notice_checkin->object_messages };
    is( scalar(@notice),     1,                            'One message attached for ONLYMESSAGE' );
    is( $notice[0]->message, 'not_for_loan_status_notice', 'not_for_loan_status_notice attached' );
    is_deeply( $notice[0]->payload, { status => -1 }, 'not_for_loan_status_notice payload has the status only' );

    $schema->storage->txn_rollback;
};

subtest 'Tests for transfer not in transit' => sub {

    plan tests => 2;

    # These tests are to ensure a 'pending' transfer, generated by
    # stock rotation, will be advanced when checked in

    my $item     = $builder->build_sample_item();
    my $transfer = $builder->build_object(
        {
            class => 'Koha::Item::Transfers',
            value => {
                itemnumber => $item->id,
                reason     => 'StockrotationRepatriation',
                datesent   => undef,
                frombranch => $item->homebranch,
            }
        }
    );
    my @return = AddReturn( $item->barcode, $item->homebranch, 0, undef );
    is_deeply(
        [ @return[ 0 .. 3 ] ],
        [
            0,
            {
                TransferTo      => $transfer->tobranch,         WasTransfered => $transfer->id,
                TransferTrigger => 'StockrotationRepatriation', NotIssued     => $item->barcode
            },
            undef,
            {}
        ],
        "Item is reported to have been transferred"
    );

    $transfer->discard_changes;
    is( $transfer->datesent, undef, 'The datesent field remains unpopulated, i.e. transfer is not yet initiated' );
};

subtest 'Tests for RecordLocalUseOnReturn' => sub {

    plan tests => 5;

    t::lib::Mocks::mock_preference( 'RecordLocalUseOnReturn', 0 );
    my $item = $builder->build_sample_item();

    my $item_2 = $builder->build_sample_item(
        {
            onloan => undef,
        }
    );

    $item->withdrawn(1)->itemlost(1)->store;
    my @return = AddReturn( $item->barcode, $item->homebranch, 0, undef );
    is_deeply(
        [ @return[ 0 .. 3 ] ],
        [ 0, { NotIssued => $item->barcode, withdrawn => 1 }, undef, {} ],
        "RecordLocalUSeOnReturn is off, no local use recorded"
    );

    AddReturn( $item_2->barcode, $item_2->homebranch );
    $item_2->discard_changes;    # refresh
    is( $item_2->localuse, undef, 'Without RecordLocalUseOnReturn no localuse is recorded.' );

    t::lib::Mocks::mock_preference( 'RecordLocalUseOnReturn', 1 );
    my @return2 = AddReturn( $item->barcode, $item->homebranch, 0, undef );
    is_deeply(
        [ @return2[ 0 .. 3 ] ],
        [ 0, { NotIssued => $item->barcode, withdrawn => 1, LocalUse => 1 }, undef, {} ], "Local use is recorded"
    );

    AddReturn( $item_2->barcode, $item_2->homebranch );
    $item_2->discard_changes;    # refresh
    is( $item_2->localuse, 1, 'With RecordLocalUseOnReturn localuse is recorded.' );

    AddReturn( $item_2->barcode, $item_2->homebranch );
    $item_2->discard_changes;    # refresh
    is( $item_2->localuse, 2, 'With RecordLocalUseOnReturn localuse is recorded.' );
};

subtest 'Test CanBookBeIssued param ignore_reserves (Bug 35322)' => sub {
    plan tests => 4;

    my $homebranch    = $builder->build( { source => 'Branch' } );
    my $holdingbranch = $builder->build( { source => 'Branch' } );
    my $patron_1      = $builder->build_object(
        { class => 'Koha::Patrons', value => { categorycode => $patron_category->{categorycode} } } );
    my $patron_2 = $builder->build_object(
        { class => 'Koha::Patrons', value => { categorycode => $patron_category->{categorycode} } } );

    my $item = $builder->build_sample_item(
        {
            homebranch    => $homebranch->{branchcode},
            holdingbranch => $holdingbranch->{branchcode},
        }
    );

    Koha::CirculationRules->search()->delete();
    Koha::CirculationRules->set_rules(
        {
            categorycode => undef,
            itemtype     => undef,
            branchcode   => undef,
            rules        => {
                reservesallowed => 25,
                issuelength     => 14,
                lengthunit      => 'days',
                renewalsallowed => 1,
                renewalperiod   => 7,
                chargeperiod    => 1,
                maxissueqty     => 20,
            }
        }
    );

    my $reserve_id = AddReserve(
        {
            branchcode       => $homebranch,
            borrowernumber   => $patron_1->id,
            biblionumber     => $item->biblionumber,
            priority         => 1,
            reservation_date => dt_from_string,
            expiration_date  => dt_from_string,
            itemnumber       => $item->id,
            found            => 'W',
        }
    );

    set_userenv($holdingbranch);

    my ( $error, $question, $alerts ) = CanBookBeIssued( $patron_2, $item->barcode, undef, undef, 0 );
    is(
        keys(%$error) + keys(%$alerts), 0,
        'There should not be any errors or alerts (impossible)' . str( $error, $question, $alerts )
    );
    is( exists $question->{RESERVE_WAITING}, 1, 'RESERVE_WAITING is set' );

    ( $error, $question, $alerts ) = CanBookBeIssued( $patron_2, $item->barcode, undef, undef, 1 );
    is(
        keys(%$error) + keys(%$alerts), 0,
        'There should not be any errors or alerts (impossible)' . str( $error, $question, $alerts )
    );
    isnt( exists $question->{RESERVE_WAITING}, 1, 'RESERVE_WAITING is not set' );

};

subtest "Check AutomaticRenewalPeriodBase vs ManualRenewalPeriodBase ( Bug 30331 )" => sub {
    plan tests => 4;

    my $library = $builder->build_object( { class => 'Koha::Libraries' } );
    my $patron =
        $builder->build_object( { class => 'Koha::Patrons', value => { branchcode => $library->branchcode } } );
    my $item  = $builder->build_sample_item( { library => $library->branchcode } );
    my $staff = $builder->build_object( { class => "Koha::Patrons" } );
    t::lib::Mocks::mock_userenv( { patron => $staff, branchcode => $library->branchcode } );

    Koha::CirculationRules->set_rules(
        {
            categorycode => undef,
            branchcode   => undef,
            itemtype     => $item->effective_itemtype,
            rules        => {
                issuelength     => 14,
                lengthunit      => 'days',
                renewalperiod   => 7,
                renewalsallowed => 5,
            }
        }
    );

    #Manual renewal with ManualRenewalPeriodBase === 'date_due'
    t::lib::Mocks::mock_preference( 'ManualRenewalPeriodBase',    'date_due' );
    t::lib::Mocks::mock_preference( 'AutomaticRenewalPeriodBase', 'now' );

    my $issue        = AddIssue( $patron, $item->barcode );
    my $original_due = dt_from_string( $issue->date_due );
    my $expected_due = $original_due->clone()->add( days => 7 );

    my $manual_due = AddRenewal(
        {
            borrowernumber => $patron->borrowernumber,
            itemnumber     => $item->itemnumber,
            branch         => $library->branchcode,
            automatic      => 0,
        }
    );

    is(
        $manual_due->truncate( to => 'day' )->ymd,
        $expected_due->truncate( to => 'day' )->ymd,
        'Manual renewal based off of old due date'
    );

    #Manual renewal with ManualRenewalPeriodBase === 'now'
    t::lib::Mocks::mock_preference( 'ManualRenewalPeriodBase', 'now' );

    $issue = Koha::Checkouts->find( { itemnumber => $item->itemnumber } );
    my $now = dt_from_string();
    $expected_due = $now->clone()->add( days => 7 );

    $manual_due = AddRenewal(
        {
            borrowernumber => $patron->borrowernumber,
            itemnumber     => $item->itemnumber,
            branch         => $library->branchcode,
            automatic      => 0,
        }
    );

    is(
        $manual_due->truncate( to => 'day' )->ymd,
        $expected_due->truncate( to => 'day' )->ymd,
        'Manual renewal based off of current date'
    );

    #Automatic renewal with AutomaticRenewalPeriodBase === 'date_due'
    t::lib::Mocks::mock_preference( 'ManualRenewalPeriodBase',    'now' );
    t::lib::Mocks::mock_preference( 'AutomaticRenewalPeriodBase', 'date_due' );

    $issue        = Koha::Checkouts->find( { itemnumber => $item->itemnumber } );
    $original_due = dt_from_string( $issue->date_due );
    $expected_due = $original_due->clone()->add( days => 7 );

    my $auto_due = AddRenewal(
        {
            borrowernumber => $patron->borrowernumber,
            itemnumber     => $item->itemnumber,
            branch         => $library->branchcode,
            automatic      => 1,
        }
    );

    is(
        $auto_due->truncate( to => 'day' )->ymd,
        $expected_due->truncate( to => 'day' )->ymd,
        'Automatic renewal uses old checkout date'
    );

    #Automatic renewal with AutomaticRenewalPeriodBase === 'now'
    t::lib::Mocks::mock_preference( 'ManualRenewalPeriodBase',    'date_due' );
    t::lib::Mocks::mock_preference( 'AutomaticRenewalPeriodBase', 'now' );

    $issue        = Koha::Checkouts->find( { itemnumber => $item->itemnumber } );
    $now          = dt_from_string();
    $expected_due = $now->clone()->add( days => 7 );

    $auto_due = AddRenewal(
        {
            borrowernumber => $patron->borrowernumber,
            itemnumber     => $item->itemnumber,
            branch         => $library->branchcode,
            automatic      => 1,
        }
    );

    is(
        $auto_due->truncate( to => 'day' )->ymd,
        $expected_due->truncate( to => 'day' )->ymd,
        'Automatic renewal uses current date'
    );
};

subtest 'NoRefundOnLostFinesPaidAge' => sub {
    plan tests => 2;

    t::lib::Mocks::mock_preference( 'BlockReturnOfLostItems', 0 );
    my $library = $builder->build_object( { class => 'Koha::Libraries' } );
    my $patron  = $builder->build_object(
        {
            class => 'Koha::Patrons',
            value => { categorycode => $patron_category->{categorycode} }
        }
    );

    my $biblionumber = $builder->build_sample_biblio(
        {
            branchcode => $library->branchcode,
        }
    )->biblionumber;

    Koha::CirculationRules->search->delete;
    Koha::CirculationRules->set_rules(
        {
            categorycode => undef,
            itemtype     => undef,
            branchcode   => undef,
            rules        => {
                issuelength => 14,
                lengthunit  => 'days',
            }
        }
    );
    $builder->build(
        {
            source => 'CirculationRule',
            value  => {
                branchcode   => undef,
                categorycode => undef,
                itemtype     => undef,
                rule_name    => 'lostreturn',
                rule_value   => 'refund'
            }
        }
    );

    my $item = $builder->build_sample_item(
        {
            biblionumber => $biblionumber,
            library      => $library->branchcode,
        }
    );
    my $lost_on = dt_from_string->subtract( days => 5 )->date;
    my $issue   = AddIssue( $patron, $item->barcode );
    LostItem( $item->itemnumber, 'cli', 0 );
    $item->_result->itemlost(1);
    $item->_result->itemlost_on($lost_on);
    $item->_result->update();

    my $debit = Koha::Account::Line->new(
        {
            borrowernumber    => $patron->id,
            date              => '1970-01-01 14:00:01',
            amount            => 5,
            amountoutstanding => 0,
            interface         => 'commandline',
            debit_type_code   => 'LOST',
            itemnumber        => $item->itemnumber
        }
    )->store();
    my $credit = Koha::Account::Line->new(
        {
            borrowernumber    => $patron->id,
            date              => '1970-01-01 14:00:01',
            amountoutstanding =>  0,
            amount            => -5,
            interface         => 'commandline',
            credit_type_code  => 'PAYMENT'
        }
    )->store();
    my $offset = Koha::Account::Offset->new(
        {
            credit_id  => $credit->id,
            debit_id   => $debit->id,
            type       => 'APPLY',
            amount     => -5,
            created_on => '1971-01-01 14:00:01'
        }
    )->store();

    t::lib::Mocks::mock_preference( 'NoRefundOnLostFinesPaidAge', undef );
    my ( $return, $messages ) = AddReturn( $item->barcode, $library->branchcode, undef, dt_from_string );

    is( $patron->account->balance, -5, 'Lost fine has been refunded' );

    my $patron2 = $builder->build_object(
        {
            class => 'Koha::Patrons',
            value => { categorycode => $patron_category->{categorycode} }
        }
    );
    my $item2 = $builder->build_sample_item(
        {
            biblionumber => $biblionumber,
            library      => $library->branchcode,
        }
    );
    my $lost_on2 = dt_from_string->subtract( days => 5 )->date;
    my $issue2   = AddIssue( $patron2, $item2->barcode );
    LostItem( $item2->itemnumber, 'cli', 0 );
    $item2->_result->itemlost(1);
    $item2->_result->itemlost_on($lost_on2);
    $item2->_result->update();

    my $debit2 = Koha::Account::Line->new(
        {
            borrowernumber    => $patron2->id,
            date              => '1970-01-01 14:00:01',
            amount            => 5,
            amountoutstanding => 0,
            interface         => 'commandline',
            debit_type_code   => 'LOST',
            itemnumber        => $item2->itemnumber
        }
    )->store();
    my $credit2 = Koha::Account::Line->new(
        {
            borrowernumber    => $patron2->id,
            date              => '1970-01-01 14:00:01',
            amount            => -5,
            amountoutstanding =>  0,
            interface         => 'commandline',
            credit_type_code  => 'PAYMENT'
        }
    )->store();
    my $offset2 = Koha::Account::Offset->new(
        {
            credit_id  => $credit2->id,
            debit_id   => $debit2->id,
            type       => 'APPLY',
            amount     => -5,
            created_on => '1971-01-01 14:00:01'
        }
    )->store();

    t::lib::Mocks::mock_preference( 'NoRefundOnLostFinesPaidAge', 5 );
    my ( $return2, $messages2 ) = AddReturn( $item2->barcode, $library->branchcode, undef, dt_from_string );

    is(
        $patron2->account->balance, 0,
        'Lost fine has not been refunded as it is older than NoRefundOnLostFinesPaidAge'
    );
};

subtest 'ChildNeedsGuarantor' => sub {
    plan tests => 12;

    t::lib::Mocks::mock_preference( 'ChildNeedsGuarantor', 0 );
    my $library        = $builder->build_object( { class => 'Koha::Libraries' } );
    my $child_category = $builder->build_object(
        {
            class => 'Koha::Patron::Categories',
            value => {
                category_type => 'C',
                enrolmentfee  => 0,
            }
        }
    );
    my $guarantee_category = $builder->build_object(
        {
            class => 'Koha::Patron::Categories',
            value => {
                category_type    => 'P',
                enrolmentfee     => 0,
                can_be_guarantee => 1,
            }
        }
    );
    my $guarantor_category = $builder->build_object(
        {
            class => 'Koha::Patron::Categories',
            value => {
                category_type    => 'P',
                enrolmentfee     => 0,
                can_be_guarantee => 0,
            }
        }
    );
    my $child_patron = $builder->build_object(
        {
            class => 'Koha::Patrons',
            value => { categorycode => $child_category->categorycode, contactname => '' }
        }
    );
    my $guarantee_patron = $builder->build_object(
        {
            class => 'Koha::Patrons',
            value => { categorycode => $guarantee_category->categorycode, contactname => '' }
        }
    );
    my $guarantor_patron = $builder->build_object(
        {
            class => 'Koha::Patrons',
            value => { categorycode => $guarantee_category->categorycode, contactname => '' }
        }
    );
    t::lib::Mocks::mock_preference( 'ChildNeedsGuarantor',             1 );
    t::lib::Mocks::mock_preference( 'TrackLastPatronActivityTriggers', 'check_in,check_out,renewal' );

    my $biblionumber = $builder->build_sample_biblio(
        {
            branchcode => $library->branchcode,
        }
    )->biblionumber;

    Koha::CirculationRules->set_rules(
        {
            categorycode => undef,
            itemtype     => undef,
            branchcode   => $library->branchcode,
            rules        => {
                issuelength => 14,
                lengthunit  => 'days',
            }
        }
    );

    my $item = $builder->build_sample_item(
        {
            biblionumber => $biblionumber,
            library      => $library->branchcode,
        }
    );

    t::lib::Mocks::mock_preference( 'ChildNeedsGuarantor', 0 );
    warnings_like {
        AddIssue( $child_patron, $item->barcode, undef );
    }
    undef, "AddIssue generates no warning when Child type patron is missing a guarantor and not ChildsNeedsGuarantor";
    warnings_like {
        AddRenewal(
            {
                borrowernumber => $child_patron->borrowernumber, itemnumber => $item->itemnumber,
                branch         => $library->branchcode
            }
        );
    }
    undef, "AddRenewal generates no warning when Child type patron is missing a guarantor and not ChildNeedsGuarantor";
    warnings_like {
        AddReturn( $item->barcode, $library->branchcode, undef, undef );
    }
    undef, "AddReturn generates no warning when Child type patron is missing a guarantor and not ChildNeedsGuarantor";

    warnings_like {
        AddIssue( $guarantee_patron, $item->barcode, undef );
    }
    undef,
        "AddIssue generates no warning when can_be_guarantee type patron is missing a guarantor and not ChildsNeedsGuarantor";
    warnings_like {
        AddRenewal(
            {
                borrowernumber => $guarantee_patron->borrowernumber, itemnumber => $item->itemnumber,
                branch         => $library->branchcode
            }
        );
    }
    undef,
        "AddRenewal generates no warning when can_be_guarantee type patron is missing a guarantor and not ChildNeedsGuarantor";
    warnings_like {
        AddReturn( $item->barcode, $library->branchcode, undef, undef );
    }
    undef,
        "AddReturn generates no warning when can_be_guarantee type patron is missing a guarantor and not ChildNeedsGuarantor";

    t::lib::Mocks::mock_preference( 'ChildNeedsGuarantor', 1 );
    $child_patron->contactname("Anybody")->store;
    warnings_like {
        AddIssue( $child_patron, $item->barcode, undef );
    }
    undef, "AddIssue generates no warning when Child type patron has a guarantor and ChildsNeedsGuarantor";
    warnings_like {
        AddRenewal(
            {
                borrowernumber => $child_patron->borrowernumber, itemnumber => $item->itemnumber,
                branch         => $library->branchcode
            }
        );
    }
    undef, "AddRenewal generates no warning when Child type patron has a guarantor and not ChildNeedsGuarantor";
    warnings_like {
        AddReturn( $item->barcode, $library->branchcode, undef, undef );
    }
    undef, "AddReturn generates no warning when Child type patron has a guarantor and not ChildNeedsGuarantor";

    $guarantee_patron->add_guarantor( { guarantor_id => $guarantor_patron->borrowernumber, relationship => 'father' } );
    warnings_like {
        AddIssue( $guarantee_patron, $item->barcode, undef );
    }
    undef,
        "AddIssue generates no warning when can_be_guarantee type patron has a guarantor and not ChildsNeedsGuarantor";
    warnings_like {
        AddRenewal(
            {
                borrowernumber => $guarantee_patron->borrowernumber, itemnumber => $item->itemnumber,
                branch         => $library->branchcode
            }
        );
    }
    undef,
        "AddRenewal generates no warning when can_be_guarantee type patron has a guarantor and not ChildNeedsGuarantor";
    warnings_like {
        AddReturn( $item->barcode, $library->branchcode, undef, undef );
    }
    undef,
        "AddReturn generates no warning when can_be_guarantee type patron has a guarantor and not ChildNeedsGuarantor";
};

subtest 'Bug 9762: AddIssue override JSON logging' => sub {
    plan tests => 11;

    my $library = $builder->build_object( { class => 'Koha::Libraries' } );
    my $patron  = $builder->build_object( { class => 'Koha::Patrons' } );
    my $item    = $builder->build_sample_item( { library => $library->branchcode } );

    t::lib::Mocks::mock_userenv( { patron => $patron, branchcode => $library->branchcode } );
    t::lib::Mocks::mock_preference( 'IssueLog', 1 );

    # Clear any existing logs
    Koha::ActionLogs->search( { module => 'CIRCULATION', action => 'ISSUE' } )->delete;

    # Test 1: Normal checkout without overrides - should log JSON with empty arrays
    my $issue = C4::Circulation::AddIssue( $patron, $item->barcode );
    ok( $issue, 'Item checked out successfully' );

    my $logs = Koha::ActionLogs->search(
        {
            module => 'CIRCULATION',
            action => 'ISSUE',
            object => $patron->borrowernumber
        },
        { order_by => { -desc => 'timestamp' } }
    );
    is( $logs->count, 1, 'One log entry created for normal checkout' );
    my $log      = $logs->next;
    my $log_data = eval { from_json( $log->info ) };
    ok( !$@, 'Normal checkout log info is valid JSON' );
    is( $log_data->{itemnumber}, $item->itemnumber, 'JSON contains correct itemnumber' );
    is_deeply( $log_data->{confirmations}, [], 'Confirmations is empty array for normal checkout' );
    is_deeply( $log_data->{forced},        [], 'Forced is empty array for normal checkout' );

    # Return the item for next test
    C4::Circulation::AddReturn( $item->barcode, $library->branchcode );

    # Test 2: Checkout with confirmations - should log JSON with confirmations
    my $item2 = $builder->build_sample_item( { library => $library->branchcode } );

    my $issue2 = C4::Circulation::AddIssue(
        $patron,
        $item2->barcode,
        undef, undef, undef, undef,
        {
            confirmations => [ 'DEBT', 'AGE_RESTRICTION' ],
            forced        => []
        }
    );
    ok( $issue2, 'Item with confirmations checked out successfully' );

    $logs = Koha::ActionLogs->search(
        {
            module => 'CIRCULATION',
            action => 'ISSUE',
            object => $patron->borrowernumber,
            info   => { 'LIKE', '%' . $item2->itemnumber . '%' }    # Find the second test log by itemnumber
        },
        { order_by => { -desc => 'timestamp' } }
    );
    is( $logs->count, 1, 'One log entry created for override checkout' );
    $log = $logs->next;

    $log_data = eval { from_json( $log->info ) };
    ok( !$@,                               'Log info is valid JSON' );
    ok( exists $log_data->{confirmations}, 'JSON contains confirmations array' );
    is_deeply( $log_data->{confirmations}, [ 'DEBT', 'AGE_RESTRICTION' ], 'Confirmations logged correctly' );
};

subtest 'Bug 9762: AddRenewal override JSON logging' => sub {
    plan tests => 11;

    my $library = $builder->build_object( { class => 'Koha::Libraries' } );
    my $patron  = $builder->build_object( { class => 'Koha::Patrons' } );
    my $item    = $builder->build_sample_item( { library => $library->branchcode } );

    t::lib::Mocks::mock_userenv( { patron => $patron, branchcode => $library->branchcode } );
    t::lib::Mocks::mock_preference( 'RenewalLog', 1 );

    # Issue the item first
    my $issue = C4::Circulation::AddIssue( $patron, $item->barcode );

    # Clear any existing renewal logs
    Koha::ActionLogs->search( { module => 'CIRCULATION', action => 'RENEWAL' } )->delete;

    # Test 1: Normal renewal without overrides - should log item number only
    C4::Circulation::AddRenewal(
        {
            borrowernumber => $patron->borrowernumber,
            itemnumber     => $item->itemnumber,
            branch         => $library->branchcode
        }
    );

    my $logs = Koha::ActionLogs->search(
        {
            module => 'CIRCULATION',
            action => 'RENEWAL',
            object => $patron->borrowernumber
        },
        { order_by => { -desc => 'timestamp' } }
    );
    is( $logs->count, 1, 'One log entry created for normal renewal' );
    my $log = $logs->next;

    my $log_data = eval { from_json( $log->info ) };
    ok( !$@, 'Normal renewal log info is valid JSON' );
    is( $log_data->{itemnumber}, $item->itemnumber, 'Normal renewal JSON contains itemnumber' );
    is_deeply( $log_data->{confirmations}, [], 'Normal renewal has empty confirmations array' );
    is_deeply( $log_data->{forced},        [], 'Normal renewal has empty forced array' );

    # Test 2: Renewal with overrides - should log JSON with confirmations
    C4::Circulation::AddRenewal(
        {
            borrowernumber => $patron->borrowernumber,
            itemnumber     => $item->itemnumber,
            branch         => $library->branchcode,
            confirmations  => [ 'ON_RESERVE', 'RENEWAL_LIMIT' ],
            forced         => ['TOO_MUCH']
        }
    );

    # Get only the most recent renewal log (the one with overrides)
    my $override_log = Koha::ActionLogs->search(
        {
            module => 'CIRCULATION',
            action => 'RENEWAL',
            object => $patron->borrowernumber,
            info   => { 'like' => '%ON_RESERVE%' }    # Only get the log with our test overrides
        },
        { order_by => { -desc => 'timestamp' }, rows => 1 }
    )->next;

    ok( $override_log, 'Found override renewal log entry' );
    $log_data = eval { from_json( $override_log->info ) };
    ok( !$@,                               'Override renewal log info is valid JSON' );
    ok( exists $log_data->{confirmations}, 'JSON contains confirmations array' );
    ok( exists $log_data->{forced},        'JSON contains forced array' );
    is_deeply( $log_data->{confirmations}, [ 'ON_RESERVE', 'RENEWAL_LIMIT' ], 'Confirmations logged correctly' );
    is_deeply( $log_data->{forced},        ['TOO_MUCH'],                      'Forced overrides logged correctly' );
};

subtest 'Bug 40866: CanBookBeIssued returns correct number of values' => sub {
    plan tests => 2;

    my $library = $builder->build_object( { class => 'Koha::Libraries' } );
    my $patron =
        $builder->build_object( { class => 'Koha::Patrons', value => { branchcode => $library->branchcode } } );
    my $item = $builder->build_sample_item( { library => $library->branchcode } );

    t::lib::Mocks::mock_userenv( { patron => $patron, branchcode => $library->branchcode } );

    # CanBookBeIssued should return exactly 4 values after Bug 40866 cleanup
    # (issuingimpossible, needsconfirmation, alerts, messages)
    # The 5th return value (@message_log) from the original Bug 9762 implementation was removed
    my @result = C4::Circulation::CanBookBeIssued( $patron, $item->barcode );

    is( scalar @result, 4, 'CanBookBeIssued returns exactly 4 values' );
    ok( ref( $result[0] ) eq 'HASH', 'First return value is issuingimpossible hashref' );
};

subtest 'Bug 41728: AddReturn marks the linked ISO18626 request as LoanCompleted' => sub {
    plan tests => 2;

    my $library = $builder->build_object( { class => 'Koha::Libraries' } );
    my $patron =
        $builder->build_object( { class => 'Koha::Patrons', value => { branchcode => $library->branchcode } } );
    my $item = $builder->build_sample_item( { library => $library->branchcode } );

    t::lib::Mocks::mock_userenv( { patron => $patron, branchcode => $library->branchcode } );
    my $checkout = AddIssue( $patron, $item->barcode );

    my $iso18626_request = $builder->build_object(
        {
            class => 'Koha::ILL::ISO18626::Requests',
            value => { status => 'Loaned', issue_id => $checkout->id },
        }
    );

    my $mock_request = Test::MockModule->new('Koha::ILL::ISO18626::Request');
    $mock_request->mock(
        'send_message',
        sub {
            my ( $self, $type, $message ) = @_;
            $self->add_message( { type => $type, message => $message } );
            return 1;
        }
    );

    AddReturn( $item->barcode, $library->branchcode );

    $iso18626_request->discard_changes;
    is( $iso18626_request->status, 'LoanCompleted', 'AddReturn marks the linked ISO18626 request as LoanCompleted' );
    ok( $iso18626_request->messages->count > 0, 'AddReturn sends a supplyingAgencyMessage for the completed loan' );
};

subtest 'AddReturn checkin record user_id' => sub {
    plan tests => 6;

    # Restore real userenv (top-level $module may have mocked it)
    $module->unmock('userenv');

    my $library = $builder->build_object( { class => 'Koha::Libraries' } );
    my $patron =
        $builder->build_object( { class => 'Koha::Patrons', value => { branchcode => $library->branchcode } } );
    my $staff = $builder->build_object( { class => 'Koha::Patrons', value => { branchcode => $library->branchcode } } );

    # Case 1: valid userenv — user_id should be set
    t::lib::Mocks::mock_userenv( { patron => $staff, branchcode => $library->branchcode } );
    my $item_1 = $builder->build_sample_item( { library => $library->branchcode } );
    AddIssue( $patron, $item_1->barcode );
    my ( undef, undef, undef, undef, $checkin_1 ) = AddReturn( $item_1->barcode, $library->branchcode );
    ok( $checkin_1, 'Checkin record created with valid userenv' );
    is( $checkin_1->user_id, $staff->borrowernumber, 'user_id set to logged-in staff borrowernumber' );

    # Case 2: userenv without number — user_id should be undef
    my $item_2 = $builder->build_sample_item( { library => $library->branchcode } );
    AddIssue( $patron, $item_2->barcode );
    $module->mock( 'userenv', sub { { branch => $library->branchcode } } );
    my ( undef, undef, undef, undef, $checkin_2 ) = AddReturn( $item_2->barcode, $library->branchcode );
    $module->unmock('userenv');
    ok( $checkin_2, 'Checkin record created with userenv missing number' );
    is( $checkin_2->user_id, undef, 'user_id is undef when userenv has no number key' );

    # Case 3: userenv with explicit undef number — user_id should be undef
    my $item_3 = $builder->build_sample_item( { library => $library->branchcode } );
    t::lib::Mocks::mock_userenv( { patron => $staff, branchcode => $library->branchcode } );
    AddIssue( $patron, $item_3->barcode );
    $module->mock( 'userenv', sub { { branch => $library->branchcode, number => undef } } );
    my ( undef, undef, undef, undef, $checkin_3 ) = AddReturn( $item_3->barcode, $library->branchcode );
    $module->unmock('userenv');
    ok( $checkin_3, 'Checkin record created with userenv but undef number' );
    is( $checkin_3->user_id, undef, 'user_id is undef when userenv number is undef' );
};

$schema->storage->txn_rollback;
C4::Context->clear_syspref_cache();
$branches = Koha::Libraries->search();
for my $branch ( $branches->next ) {
    my $key = $branch->branchcode . "_holidays";
    $cache->clear_from_cache($key);
}

subtest 'AddReturn always creates a Koha::Checkin record' => sub {

    plan tests => 10;

    $schema->storage->txn_begin;

    my $library = $builder->build_object( { class => 'Koha::Libraries' } );
    my $user    = $builder->build_object( { class => 'Koha::Patrons' } );
    my $patron  = $builder->build_object( { class => 'Koha::Patrons' } );

    t::lib::Mocks::mock_userenv( { branchcode => $library->branchcode, borrowernumber => $user->borrowernumber } );

    # Normal return
    my $item = $builder->build_sample_item( { library => $library->branchcode } );
    AddIssue( $patron, $item->barcode );

    my ( $doreturn, $messages, $issue, $borrower, $checkin ) = AddReturn( $item->barcode, $library->branchcode );

    ok( $doreturn, 'Normal return succeeded' );
    is( ref($checkin), 'Koha::Checkin', 'Checkin record created for normal return' );

    # Blocked: withdrawn
    t::lib::Mocks::mock_preference( 'BlockReturnOfWithdrawnItems', 1 );
    my $withdrawn_item = $builder->build_sample_item( { library => $library->branchcode, withdrawn => 1 } );
    AddIssue( $patron, $withdrawn_item->barcode );

    ( $doreturn, $messages, $issue, $borrower, $checkin ) = AddReturn( $withdrawn_item->barcode, $library->branchcode );

    ok( !$doreturn, 'Withdrawn return was blocked' );
    is( ref($checkin),     'Koha::Checkin',             'Checkin record created despite withdrawn block' );
    is( $checkin->item_id, $withdrawn_item->itemnumber, 'Correct item on blocked checkin' );

    # Blocked: wrong branch
    t::lib::Mocks::mock_preference( 'BlockReturnOfWithdrawnItems', 0 );
    t::lib::Mocks::mock_preference( 'AllowReturnToBranch',         'homebranch' );

    my $other_library = $builder->build_object( { class => 'Koha::Libraries' } );
    my $item2         = $builder->build_sample_item( { library => $other_library->branchcode } );
    AddIssue( $patron, $item2->barcode );

    ( $doreturn, $messages, $issue, $borrower, $checkin ) = AddReturn( $item2->barcode, $library->branchcode );

    ok( !$doreturn, 'Wrong branch return was blocked' );
    is( ref($checkin),     'Koha::Checkin',    'Checkin record created despite wrong branch block' );
    is( $checkin->item_id, $item2->itemnumber, 'Correct item on wrong-branch checkin' );

    # Interface is always recorded
    C4::Context->interface('sip');
    my $item3 = $builder->build_sample_item( { library => $library->branchcode } );
    AddIssue( $patron, $item3->barcode );
    t::lib::Mocks::mock_preference( 'AllowReturnToBranch', 'anywhere' );

    ( $doreturn, $messages, $issue, $borrower, $checkin ) = AddReturn( $item3->barcode, $library->branchcode );

    is( $checkin->interface, 'sip', 'interface recorded from C4::Context->interface' );
    C4::Context->interface('intranet');

    ( $doreturn, $messages, $issue, $borrower, $checkin ) = AddReturn( $item3->barcode, $library->branchcode );
    is( $checkin->interface, 'intranet', 'interface updates with context' );

    $schema->storage->txn_rollback;
};

subtest 'AddReturn populates checkin_id on accountlines' => sub {

    plan tests => 11;

    $schema->storage->txn_begin;

    t::lib::Mocks::mock_preference( 'finesMode',              'production' );
    t::lib::Mocks::mock_preference( 'CalculateFinesOnReturn', 1 );
    t::lib::Mocks::mock_preference( 'BlockReturnOfLostItems', 0 );

    my $library = $builder->build_object( { class => 'Koha::Libraries' } );
    my $patron  = $builder->build_object( { class => 'Koha::Patrons' } );
    my $item    = $builder->build_sample_item( { library => $library->branchcode, replacementprice => 42 } );

    t::lib::Mocks::mock_userenv( { branchcode => $library->branchcode } );

    Koha::CirculationRules->set_rules(
        {
            branchcode   => $library->branchcode,
            categorycode => $patron->categorycode,
            itemtype     => $item->effective_itemtype,
            rules        => {
                fine         => 1.00,
                finedays     => 0,
                firstremind  => 0,
                chargeperiod => 1,
                lengthunit   => 'days',
            }
        }
    );

    Koha::CirculationRules->set_rule(
        {
            branchcode => $library->branchcode,
            rule_name  => 'lostreturn',
            rule_value => 'refund',
        }
    );

    # Scenario 1: Overdue fine gets checkin_id
    my $due_date = dt_from_string->subtract( days => 14 );
    AddIssue( $patron, $item->barcode, $due_date );

    my ( $doreturn, $messages, $issue, $borrower, $checkin ) = AddReturn(
        $item->barcode, $library->branchcode,
    );

    ok( $checkin, 'Scenario 1: Checkin record created' );

    my $overdue_line = Koha::Account::Lines->search(
        {
            borrowernumber  => $patron->borrowernumber,
            itemnumber      => $item->itemnumber,
            debit_type_code => 'OVERDUE',
        }
    )->single;

    ok( $overdue_line, 'Scenario 1: OVERDUE debit was created' );
    is( $overdue_line->checkin_id, $checkin->id, 'Scenario 1: OVERDUE debit has checkin_id' );

    # Scenario 2: Exempt fine FORGIVEN credit gets checkin_id
    AddIssue( $patron, $item->barcode, $due_date );

    ( $doreturn, $messages, $issue, $borrower, $checkin ) = AddReturn(
        $item->barcode, $library->branchcode, 1,    # exemptfine
    );

    ok( $checkin, 'Scenario 2: Checkin record created (exempt)' );

    my $forgiven = Koha::Account::Lines->search(
        {
            borrowernumber   => $patron->borrowernumber,
            itemnumber       => $item->itemnumber,
            credit_type_code => 'FORGIVEN',
        }
    )->single;

    ok( $forgiven, 'Scenario 2: FORGIVEN credit was created' );
    is( $forgiven->checkin_id, $checkin->id, 'Scenario 2: FORGIVEN credit has checkin_id' );

    # Scenario 3: Lost item refund (LOST_FOUND) gets checkin_id
    AddIssue( $patron, $item->barcode );
    LostItem( $item->itemnumber, 'cli', 0 );
    $item->_result->itemlost(1);
    $item->_result->itemlost_on(dt_from_string);
    $item->_result->update();

    ( $doreturn, $messages, $issue, $borrower, $checkin ) = AddReturn(
        $item->barcode, $library->branchcode, undef, dt_from_string,
    );

    ok( $checkin, 'Scenario 3: Checkin record created (lost return)' );

    my $lost_found = Koha::Account::Lines->search(
        {
            itemnumber       => $item->itemnumber,
            credit_type_code => 'LOST_FOUND',
        }
    )->single;

    ok( $lost_found, 'Scenario 3: LOST_FOUND credit was created' );
    is( $lost_found->checkin_id, $checkin->id, 'Scenario 3: LOST_FOUND credit has checkin_id' );

    # Scenario 4: Lost item processing fee refund (PROCESSING_FOUND) gets checkin_id
    Koha::CirculationRules->set_rule(
        {
            branchcode => $library->branchcode,
            rule_name  => q{processingreturn},
            rule_value => q{refund},
        }
    );

    AddIssue( $patron, $item->barcode );
    LostItem( $item->itemnumber, q{cli}, 0 );
    $item->discard_changes;
    $item->_result->itemlost(1);
    $item->_result->itemlost_on(dt_from_string);
    $item->_result->update();

    $patron->account->add_debit(
        {
            amount    => 2,
            type      => q{PROCESSING},
            item_id   => $item->itemnumber,
            interface => q{intranet},
        }
    );

    ( $doreturn, $messages, $issue, $borrower, $checkin ) = AddReturn(
        $item->barcode, $library->branchcode, undef, dt_from_string,
    );

    my $processing_found = Koha::Account::Lines->search(
        {
            itemnumber       => $item->itemnumber,
            credit_type_code => q{PROCESSING_FOUND},
        }
    )->single;

    ok( $processing_found, q{Scenario 4: PROCESSING_FOUND credit was created} );
    is( $processing_found->checkin_id, $checkin->id, q{Scenario 4: PROCESSING_FOUND credit has checkin_id} );

    $schema->storage->txn_rollback;
};

subtest 'AddReturn checkin messages use the returning patron when anonymised' => sub {

    plan tests => 4;

    $schema->storage->txn_begin;

    my $library   = $builder->build_object( { class => 'Koha::Libraries' } );
    my $anonymous = $builder->build_object( { class => 'Koha::Patrons' } );
    my $patron    = $builder->build_object(
        { class => 'Koha::Patrons', value => { privacy => 2, branchcode => $library->branchcode } } );

    t::lib::Mocks::mock_userenv( { branchcode => $library->branchcode } );
    t::lib::Mocks::mock_preference( 'AnonymousPatron',        $anonymous->borrowernumber );
    t::lib::Mocks::mock_preference( 'FineNotifyAtCheckin',    1 );
    t::lib::Mocks::mock_preference( 'WaitingNotifyAtCheckin', 1 );

    # The patron owes money and has a hold waiting at the library
    $patron->account->add_debit( { amount => 5, interface => 'commandline', type => 'MANUAL' } );
    $builder->build_object(
        {
            class => 'Koha::Holds',
            value => {
                borrowernumber => $patron->borrowernumber,
                branchcode     => $library->branchcode,
                found          => 'W',
            }
        }
    );

    my $item = $builder->build_sample_item( { library => $library->branchcode } );
    AddIssue( $patron, $item->barcode );

    my ( undef, undef, undef, undef, $checkin ) = AddReturn( $item->barcode, $library->branchcode );

    is(
        $checkin->checkout->borrowernumber, $anonymous->borrowernumber,
        'The returned checkout has been anonymised'
    );

    my %messages = map { $_->message => $_ } @{ $checkin->object_messages };

    ok( $messages{patron_has_fines}, 'patron_has_fines message attached' );
    is(
        $messages{patron_has_fines} && $messages{patron_has_fines}->payload->{patron_id},
        $patron->borrowernumber, 'patron_has_fines refers to the patron who returned the item'
    );
    is(
        $messages{patron_has_waiting_holds} && $messages{patron_has_waiting_holds}->payload->{patron_id},
        $patron->borrowernumber, 'patron_has_waiting_holds refers to the patron who returned the item'
    );

    $schema->storage->txn_rollback;
};

subtest q{AddReturn waiting holds notice uses the check-in library} => sub {

    plan tests => 3;

    $schema->storage->txn_begin;

    my $checkin_library = $builder->build_object( { class => q{Koha::Libraries} } );
    my $staff_library   = $builder->build_object( { class => q{Koha::Libraries} } );
    my $patron          = $builder->build_object( { class => q{Koha::Patrons} } );

    t::lib::Mocks::mock_preference( q{WaitingNotifyAtCheckin}, 1 );

    # The patron has a hold waiting at the check-in library
    $builder->build_object(
        {
            class => q{Koha::Holds},
            value => {
                borrowernumber => $patron->borrowernumber,
                branchcode     => $checkin_library->branchcode,
                found          => q{W},
            }
        }
    );

    my $item = $builder->build_sample_item( { library => $checkin_library->branchcode } );

    # The logged in library is not the check-in library
    t::lib::Mocks::mock_userenv( { branchcode => $checkin_library->branchcode } );
    AddIssue( $patron, $item->barcode );
    t::lib::Mocks::mock_userenv( { branchcode => $staff_library->branchcode } );

    my ( undef, undef, undef, undef, $checkin ) = AddReturn( $item->barcode, $checkin_library->branchcode );
    my %messages = map { $_->message => $_ } @{ $checkin->object_messages };
    ok(
        $messages{patron_has_waiting_holds},
        q{patron_has_waiting_holds counts the holds waiting at the check-in library}
    );

    # No logged in user (e.g. automatic check-in from a cron job)
    t::lib::Mocks::mock_userenv( { branchcode => $checkin_library->branchcode } );
    AddIssue( $patron, $item->barcode );
    C4::Context->unset_userenv;

    lives_ok { ( undef, undef, undef, undef, $checkin ) = AddReturn( $item->barcode, $checkin_library->branchcode ) }
    q{AddReturn does not die without a logged in user};

    %messages = map { $_->message => $_ } @{ $checkin->object_messages };
    ok( $messages{patron_has_waiting_holds}, q{patron_has_waiting_holds is attached without a logged in user} );

    $schema->storage->txn_rollback;
};

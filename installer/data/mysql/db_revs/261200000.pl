use Modern::Perl;
use utf8;
use Encode qw( encode_utf8 );

return {
    bug_number  => undef,
    description => 'Increase DBRev for 26.12',
    up          => sub {
        my ($args) = @_;
        my ( $dbh, $out ) = @$args{qw(dbh out)};
        say $out encode_utf8 '🧙 A release is never late, nor is it early. It arrives precisely when it means to';
        say $out encode_utf8 '🌉 You shall not pass (QA)';
        say $out encode_utf8 '🔥 Fly, you fools (to Bugzilla)';
        say $out encode_utf8 '🐎 Look for 27.05 on the first light of the sixth month';
    },
    }

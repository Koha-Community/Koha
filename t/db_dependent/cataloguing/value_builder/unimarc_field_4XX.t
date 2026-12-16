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

use CGI;

use Test::NoWarnings;
use Test::More tests => 2;

use C4::Templates;
use Koha::Plugins;

subtest 'fillinput copies values verbatim' => sub {
    plan tests => 4;

    my $title    = q{L'Adattamento umano all'ambiente};
    my $quoted   = q{The "Royal" squadron};
    my $ampersed = q{Chatto & Windus};
    my $script   = q{Zztest</script><script>alert(1)</script>};

    my $template = C4::Templates::gettemplate( 'cataloguing/value_builder/unimarc_field_4XX.tt', 'intranet', CGI->new );
    $template->param(
        fillinput        => 1,
        index            => 'tag_463_subfield_t_1',
        subfield_value_t => $title,
        subfield_value_a => $quoted,
        subfield_value_o => $ampersed,
        subfield_value_e => $script,
    );
    my $output = $template->output;

    like(
        $output, qr/subfield\.value = "L'Adattamento umano all'ambiente";/,
        'Apostrophes are not turned into HTML entities'
    );
    like(
        $output, qr/subfield\.value = "The \\"Royal\\" squadron";/,
        'Double quotes are escaped for JavaScript, not for HTML'
    );
    like(
        $output, qr/subfield\.value = "Chatto & Windus";/,
        'Ampersands are not turned into HTML entities'
    );
    unlike(
        $output, qr{</script><script>alert},
        'A value cannot close the inline script'
    );
};

# RELEASE NOTES FOR KOHA 25.05.17
20 Nov 2026

Koha is the first free and open source software library automation
package (ILS). Development is sponsored by libraries of varying types
and sizes, volunteers, and support companies from around the world. The
website for the Koha project is:

- [Koha Community](https://koha-community.org)

Koha 25.05.17 can be downloaded from:

- [Download](https://download.koha-community.org/koha-25.05.17.tar.gz)

Installation instructions can be found at:

- [Koha Wiki](https://wiki.koha-community.org/wiki/Installation_Documentation)
- OR in the INSTALL files that come in the tarball

Koha 25.05.17 is a bugfix/maintenance release.

It includes 6 bugfixes.

**System requirements**

You can learn about the system components (like OS and database) needed for running Koha on the [community wiki](https://wiki.koha-community.org/wiki/System_requirements_and_recommendations).


#### Security bugs

- [43076](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=43076) Blind Server-side Request Forgery (SSRF) in the REST API sushi_service
- [43689](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=43689) Reflected XSS regression in opac-imageviewer.pl: imagenumber is injected unescaped into a bare JS argument (showCover(...)), bypassing the html TT filter
- [44017](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=44017) Client header normalization bypass permits unauthenticated system-preference overrides

## Bugfixes

### Accessibility

#### Other bugs fixed

- [42300](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=42300) OPAC detail page: authority links have no text
  >This fixes an accessibility issue on OPAC details pages for magnifying glass icon links to authority records: "Links must have discernible text".
  >
  >The magnifying glass icon links now have a title and aria label "View authority record".

### Acquisitions

#### Critical bugs fixed

- [40840](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=40840) Failure of an EDI SFTP account will kill edi_cron.pl preventing uploads from subsequent accounts

### Serials

#### Other bugs fixed

- [37796](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=37796) Generated issue has incorrect number in pattern when receiving
  >This fixes an issue with incorrect numbering patterns and the next expected issue shown, after a serial is received.
  >
  >Example of an incorrect numbering pattern before this fix: 
  >- Monthly serial received for August 2025 (its status shows as 'Arrived' for August 2025).
  >- The next expected serial was then shown as August 2025 instead of September 2025 (its status was shown as 'Expected' with a incorrect numbering pattern of August 2025)

## Documentation

The Koha manual is maintained in Sphinx. The home page for Koha
documentation is

- [Koha Documentation](https://koha-community.org/documentation/)
As of the date of these release notes, the Koha manual is available in the following languages:

- [English (USA)](https://koha-community.org/manual/25.05/en/html/)
- [French](https://koha-community.org/manual/25.05/fr/html/) (81%)
- [German](https://koha-community.org/manual/25.05/de/html/) (82%)
- [Greek](https://koha-community.org/manual/25.05/el/html/) (88%)
- [Hindi](https://koha-community.org/manual/25.05/hi/html/) (60%)
- [Portuguese](https://koha-community.org/manual/25.05/pt/html/) (60%)
- [Portuguese (Brazil)](https://koha-community.org/manual/25.05/pt_BR/html/) (60%)

The Git repository for the Koha manual can be found at

- [Koha Git Repository](https://gitlab.com/koha-community/koha-manual)

## Translations

Complete or near-complete translations of the OPAC and staff
interface are available in this release for the following languages:
<div style="column-count: 2;">

- Afrikaans (98%)
- Arabic (ar_ARAB) (92%)
- Armenian (hy_ARMN) (100%)
- Azerbaijani (64%)
- Bulgarian (bg_CYRL) (100%)
- Chinese (Simplified Han script) (83%)
- Chinese (Traditional Han script) (97%)
- Czech (67%)
- Dutch (89%)
- English (100%)
- English (New Zealand) (98%)
- English (USA)
- Finnish (99%)
- French (99%)
- French (Canada) (99%)
- German (100%)
- Greek (66%)
- Hindi (94%)
- Italian (83%)
- Khmer (Central) (57%)
- Norwegian Bokmål (71%)
- Persian (fa_ARAB) (93%)
- Polish (100%)
- Portuguese (Brazil) (99%)
- Portuguese (Portugal) (88%)
- Russian (93%)
- Slovak (59%)
- Spanish (98%)
- Swedish (89%)
- Telugu (65%)
- Turkish (80%)
- Ukrainian (74%)
- Uzbek (68%)
- Western Armenian (hyw_ARMN) (60%)
</div>

Partial translations are available for various other languages.

The Koha team welcomes additional translations; please see

- [Koha Translation Info](https://wiki.koha-community.org/wiki/Translating_Koha)

For information about translating Koha, and join the koha-translate 
list to volunteer:

- [Koha Translate List](https://lists.koha-community.org/cgi-bin/mailman/listinfo/koha-translate)

The most up-to-date translations can be found at:

- [Koha Translation](https://translate.koha-community.org/)

## Release Team

The release team for Koha 25.05.17 is


- Release Manager: 

## Credits



We thank the following individuals who contributed patches to Koha 25.05.17
<div style="column-count: 2;">

- Pedro Amorim (5)
- Alex Buckley (1)
- Nick Clemens (2)
- David Cook (1)
- Jonathan Druart (1)
- Lucas Gass (1)
- Kyle M Hall (1)
- Martin Renvoize (1)
- Marcel de Rooy (1)
</div>

We thank the following libraries, companies, and other institutions who contributed
patches to Koha 25.05.17
<div style="column-count: 2;">

- [ByWater Solutions](https://bywatersolutions.com) (4)
- [Catalyst](https://www.catalyst.net.nz/products/library-management-koha) (1)
- Koha Community Developers (1)
- [OpenFifth](https://openfifth.co.uk) (6)
- [Prosentient Systems](https://www.prosentient.com.au) (1)
- Rijksmuseum, Netherlands (1)
</div>

We also especially thank the following individuals who tested patches
for Koha
<div style="column-count: 2;">

- Alex Buckley (8)
- Nick Clemens (1)
- David Cook (5)
- Jonathan Druart (1)
- Lucas Gass (3)
- Owen Leonard (1)
- David Nind (1)
- Jacob O'Mara (4)
- Wesley Owen (2)
- Martin Renvoize (6)
- Marcel de Rooy (6)
- Wainui Witika-Park (5)
</div>





We regret any omissions.  If a contributor has been inadvertently missed,
please send a patch against these release notes to koha-devel@lists.koha-community.org.

## Revision control notes

The Koha project uses Git for version control.  The current development
version of Koha can be retrieved by checking out the main branch of:

- [Koha Git Repository](https://git.koha-community.org/koha-community/koha)

The branch for this version of Koha and future bugfixes in this release
line is 25.05.x.

## Bugs and feature requests

Bug reports and feature requests can be filed at the Koha bug
tracker at:

- [Koha Bugzilla](https://bugs.koha-community.org)

He rau ringa e oti ai.
(Many hands finish the work)

Autogenerated release notes updated last on 20 Nov 2026 01:04:34.

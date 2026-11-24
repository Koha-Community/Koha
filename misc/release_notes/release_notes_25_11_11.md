# RELEASE NOTES FOR KOHA 25.11.11
24 Nov 2026

Koha is the first free and open source software library automation
package (ILS). Development is sponsored by libraries of varying types
and sizes, volunteers, and support companies from around the world. The
website for the Koha project is:

- [Koha Community](https://koha-community.org)

Koha 25.11.11 can be downloaded from:

- [Download](https://download.koha-community.org/koha-25.11.11.tar.gz)

Installation instructions can be found at:

- [Koha Wiki](https://wiki.koha-community.org/wiki/Installation_Documentation)
- OR in the INSTALL files that come in the tarball

Koha 25.11.11 is a bugfix/maintenance release with security patches.

It includes 3 enhancements, 22 bugfixes (3 security).

**System requirements**

You can learn about the system components (like OS and database) needed for running Koha on the [community wiki](https://wiki.koha-community.org/wiki/System_requirements_and_recommendations).


#### Security bugs

- [43076](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=43076) Blind Server-side Request Forgery (SSRF) in the REST API sushi_service
- [43689](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=43689) Reflected XSS regression in opac-imageviewer.pl: imagenumber is injected unescaped into a bare JS argument (showCover(...)), bypassing the html TT filter
- [44017](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=44017) Client header normalization bypass permits unauthenticated system-preference overrides

## Bugfixes

### Accessibility

#### Other bugs fixed

- [42235](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=42235) On OPAC messaging preferences page table header contains no text
  >This fixes two accessibility issues with the patron's OPAC messaging table (OPAC > [log in] > Your account > Messaging): "Table header text should not be empty".
  >
  >Previously:
  >1. The first column header has no text.
  >2. When responsive table controls were shown for the table, there was no title in the last column header with the controls (a green "+" button is shown when the browser window is narrower and all the columns can't be displayed).
  >
  >Now:
  >1. The first column header now has the text "Message type".
  >2. The responsive table control column header has the text "Expand" when the responsive controls are shown.

### Architecture, internals, and plumbing

#### Critical bugs fixed

- [43121](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=43121) Vue: Don't pattern match on translatable strings

### Cataloging

#### Other bugs fixed

- [43239](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=43239) Serial items item type can be set incorrectly when receiving multiple items
  >This fixes the item type created for serials, when item records are created for subscriptions.
  >
  >Explanation:
  >
  >It is possible to create subscription item records with the wrong
  >item type if:
  >- the makePreviousSerialAvailablesystem preference is enabled, and 
  >- there is no value selected for the "Item type for older issues" field.
  >
  >In installations where item types differ between items and records, this causes data inconsistencies and leads to errors in a record's holdings table.
  >
  >This fix changes the behaviour of the serials subscription form so that if
  >makePreviousSerialAvailable is enabled and a subscription's "Item type for older issues" field is empty/not selected, the previous item type value is kept for item records. It also adds a hint text to the subscription form about this change.

  **Sponsored by** *Koha-Suomi Oy*

### Command-line Utilities

#### Other bugs fixed

- [35061](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=35061) Fix documentation for --preserve-field in import_patrons.pl

### ERM

#### Critical bugs fixed

- [44067](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=44067) Unable to Save Agreements with related records with notes field

### ILL

#### Other bugs fixed

- [43204](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=43204) ILL availability search: Source column links to plain OPAC URL instead of the deep link

### Installation and upgrade (command-line installer)

#### Critical bugs fixed

- [43231](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=43231) Bug 40658 still breaks CLI for 25.11 after Bug 42795

### Notices

#### Other bugs fixed

- [43342](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=43342) Default OVERDUES_SLIP contains empty lines

### OPAC

#### Critical bugs fixed

- [41197](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=41197) opac/opac-account-pay-return.pl should not require CSRF

#### Other bugs fixed

- [20846](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=20846) Suppressed records still appear in public lists
- [40799](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=40799) Loading spinner not removed because .cover-slider is now used instead of .cover-slides
  >This fixes the display of cover images on detail pages in the OPAC. For cover images with a shorter height, the loading spinner indicating that the image is currently loading was still shown after the image is loaded.
- [42634](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=42634) Self-checkout Finish/logout does not reliably clear the JWT cookie

  **Sponsored by** *OpenFifth*

### Plugin architecture

#### Critical bugs fixed

- [41648](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=41648) Incorrect 'update_date' breaks the plugins home page

  **Sponsored by** *OpenFifth*

### Reports

#### Other bugs fixed

- [42451](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=42451) "convert" op in guided_reports.pl is broken due to JS error

### SIP2

#### Other bugs fixed

- [40800](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=40800) TransferArrived needlessly triggers alerts in SIP

  **Sponsored by** *OpenFifth*

### Searching - Elasticsearch

#### Other bugs fixed

- [39769](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=39769) es_indexer_daemon.pl uses stale L1 cache
  >The Elasticsearch indexer daemon is a long-lived process that never cleared its L1 (in-process) cache, meaning changes to system preferences like IncludeSeeFromInSearches were not picked up until the daemon was manually restarted. The L1 cache is now flushed before each indexing batch, so preference changes take effect on the next indexing run without requiring a daemon restart.

### Staff interface

#### Other bugs fixed

- [42661](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=42661) Redudant repetition in "Patron: %s Patron's home library: (%s /%s )" when HidePatronName is activated
- [43331](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=43331) No class on collection code in holdings table on bib detail

### Test Suite

#### Other bugs fixed

- [43203](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=43203) Item.t doesn't clean up after itself correctly

## Enhancements 

### Acquisitions

#### Enhancements

- [42789](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=42789) EDI ORDRSP: Item and suggestion status not updated when order line cancelled by supplier
  >When a supplier's EDI order response (ORDRSP) cancels an order line, the order is now cancelled in the same way as a manual cancellation from the acquisitions pages. Items on the order are deleted, where Koha allows it, and a purchase suggestion linked to the order is reverted from ORDERED to ACCEPTED. The cancellation reason and date are recorded on the order.
  >
  >Previously only the order status and cancellation fields were updated, so the items and the suggestion were left unchanged. Biblio records are not deleted.

  **Sponsored by** *OpenFifth*

### OPAC

#### Enhancements

- [41706](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=41706) "Use of uninitialized value..." warning in C4/Record.pm
  >Removes the cause of "[WARN] Use of uninitialized value $2 in split at /kohadevbox/koha/C4/Record.pm line 924." warnings from the plack-opac-error.log when viewing record detail pages in the OPAC. This was related to the Cite feature.

  **Sponsored by** *Ignatianum University in Cracow*

## Documentation

The Koha manual is maintained in Sphinx. The home page for Koha
documentation is

- [Koha Documentation](https://koha-community.org/documentation/)
As of the date of these release notes, the Koha manual is available in the following languages:

- [English (USA)](https://koha-community.org/manual/25.11/en/html/)
- [French](https://koha-community.org/manual/25.11/fr/html/) (81%)
- [German](https://koha-community.org/manual/25.11/de/html/) (82%)
- [Greek](https://koha-community.org/manual/25.11/el/html/) (88%)
- [Hindi](https://koha-community.org/manual/25.11/hi/html/) (60%)
- [Portuguese](https://koha-community.org/manual/25.11/pt/html/) (60%)
- [Portuguese (Brazil)](https://koha-community.org/manual/25.11/pt_BR/html/) (60%)

The Git repository for the Koha manual can be found at

- [Koha Git Repository](https://gitlab.com/koha-community/koha-manual)

## Translations

Complete or near-complete translations of the OPAC and staff
interface are available in this release for the following languages:
<div style="column-count: 2;">

- Afrikaans (99%)
- Arabic (ar_ARAB) (89%)
- Armenian (hy_ARMN) (100%)
- Azerbaijani (64%)
- Bulgarian (bg_CYRL) (100%)
- Chinese (Simplified Han script) (81%)
- Chinese (Traditional Han script) (94%)
- Czech (65%)
- Dutch (89%)
- English (100%)
- English (New Zealand) (99%)
- English (USA)
- Finnish (99%)
- French (100%)
- French (Canada) (99%)
- German (100%)
- Greek (64%)
- Hindi (92%)
- Italian (80%)
- Khmer (Central) (58%)
- Norwegian Bokmål (68%)
- Persian (fa_ARAB) (90%)
- Polish (100%)
- Portuguese (Brazil) (99%)
- Portuguese (Portugal) (88%)
- Russian (92%)
- Slovak (58%)
- Spanish (96%)
- Swedish (88%)
- Telugu (63%)
- Turkish (78%)
- Ukrainian (73%)
- Uzbek (69%)
- Western Armenian (hyw_ARMN) (58%)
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

The release team for Koha 25.11.11 is
- Release Manager: Pedro Amorim

- QA Manager: Lisette Scheer

- QA Team:
  - Marcel de Rooy
  - Martin Renvoize
  - Jonathan Druart
  - Laura Escamilla
  - Lucas Gass
  - Tomás Cohen Arazi
  - Lisette Scheer
  - Nick Clemens
  - Paul Derscheid
  - Emily Lamancusa
  - David Cook
  - Matt Blenkinsop
  - Andrew Fuerste-Henry
  - Brendan Lawlor
  - Pedro Amorim
  - Kyle M Hall
  - Aleisha Amohia
  - David Nind
  - Baptiste Wojtkowski
  - Jan Kissig
  - Katrin Fischer
  - Thomas Klausner
  - Julian Maurice
  - Owen Leonard
  - Lucas Gass

- Documentation Manager: Aude Charillon

- Documentation Team:
  - Philip Orr
  - Caroline Cyr La Rose
  - David Nind
  - Marion Durand

- Translation Manager: Jonathan Druart


- Wiki curators:
  - George Williams
  - Thomas Dukleth

- Release Maintainers:
  - 26.05 -- Lucas Gass
  - 25.11 -- Baptiste Wojtkowski
  - 25.05 -- Wainui Witika-Park
  - 24.11 -- Fridolin Somers

- Release Maintainer assistants:
  - 26.05 --Jacob O'Mara
  - 25.05 -- Alex Buckley & Aleisha Amohia



## Credits

We thank the following libraries, companies, and other institutions who are known to have sponsored
new features in Koha 25.11.11
<div style="column-count: 2;">

- Ignatianum University in Cracow
- [Koha-Suomi Oy](https://koha-suomi.fi)
- [OpenFifth](https://openfifth.co.uk)
</div>

We thank the following individuals who contributed patches to Koha 25.11.11
<div style="column-count: 2;">

- Pedro Amorim (6)
- Tomás Cohen Arazi (2)
- Matt Blenkinsop (3)
- David Cook (1)
- Roman Dolny (1)
- Jonathan Druart (5)
- Laura Escamilla (2)
- Katrin Fischer (2)
- Andrew Fuerste-Henry (2)
- Kyle M Hall (4)
- David Nind (1)
- Martin Renvoize (8)
- Olivia Reynolds (2)
- Emmi Takkinen (1)
- Hammat Wele (1)
- Baptiste Wojtkowski (5)
- Sam Young (1)
</div>

We thank the following libraries, companies, and other institutions who contributed
patches to Koha 25.11.11
<div style="column-count: 2;">

- [BibLibre](https://www.biblibre.com) (5)
- [Bibliotheksservice-Zentrum Baden-Württemberg (BSZ)](https://bsz-bw.de) (2)
- [ByWater Solutions](https://bywatersolutions.com) (9)
- David Nind (1)
- [Jezuici](https://jezuici.pl/) (1)
- Koha Community Developers (5)
- [Koha-Suomi Oy](https://koha-suomi.fi) (1)
- [OpenFifth](https://openfifth.co.uk) (19)
- [Prosentient Systems](https://www.prosentient.com.au) (1)
- [Solutions inLibro inc](https://inlibro.com) (1)
- [Theke Solutions](https://theke.io) (2)
</div>

We also especially thank the following individuals who tested patches
for Koha
<div style="column-count: 2;">

- Aleisha Amohia (1)
- Nick Clemens (2)
- David Cook (8)
- Jonathan Druart (5)
- Sharon Dugdale (3)
- Laura Escamilla (3)
- Katrin Fischer (3)
- Andrew Fuerste-Henry (1)
- Lucas Gass (31)
- Kyle M Hall (5)
- Owen Leonard (4)
- Michaela (2)
- David Nind (11)
- Martin Renvoize (6)
- Marcel de Rooy (6)
- Lisette Scheer (2)
- Edith Speller (1)
- Michelle Spinney (1)
- Emmi Takkinen (1)
- Jackie Usher (2)
- John Vinke (1)
- Baptiste Wojtkowski (30)
- Anneli Österman (1)
</div>





We regret any omissions.  If a contributor has been inadvertently missed,
please send a patch against these release notes to koha-devel@lists.koha-community.org.

## Revision control notes

The Koha project uses Git for version control.  The current development
version of Koha can be retrieved by checking out the main branch of:

- [Koha Git Repository](https://git.koha-community.org/koha-community/koha)

The branch for this version of Koha and future bugfixes in this release
line is 25.11.x.

## Bugs and feature requests

Bug reports and feature requests can be filed at the Koha bug
tracker at:

- [Koha Bugzilla](https://bugs.koha-community.org)

He rau ringa e oti ai.
(Many hands finish the work)

Autogenerated release notes updated last on 24 Nov 2026 13:48:20.

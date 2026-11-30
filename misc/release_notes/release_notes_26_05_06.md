# RELEASE NOTES FOR KOHA 26.05.06
30 Nov 2026

Koha is the first free and open source software library automation
package (ILS). Development is sponsored by libraries of varying types
and sizes, volunteers, and support companies from around the world. The
website for the Koha project is:

- [Koha Community](https://koha-community.org)

Koha 26.05.06 can be downloaded from:

- [Download](https://download.koha-community.org/koha-26.05.06.tar.gz)

Installation instructions can be found at:

- [Koha Wiki](https://wiki.koha-community.org/wiki/Installation_Documentation)
- OR in the INSTALL files that come in the tarball

Koha 26.05.06 is a bugfix/maintenance release with security fixes.

It includes 4 security fixes, 9 enhancements, 72 bugfixes.

**System requirements**

You can learn about the system components (like OS and database) needed for running Koha on the [community wiki](https://wiki.koha-community.org/wiki/System_requirements_and_recommendations).


#### Security bugs

- [43050](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=43050) /public/patrons/{patron_id}/self_renewal does not verify subject patron vs object patron
- [43076](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=43076) Blind Server-side Request Forgery (SSRF) in the REST API sushi_service
- [43689](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=43689) Reflected XSS regression in opac-imageviewer.pl: imagenumber is injected unescaped into a bare JS argument (showCover(...)), bypassing the html TT filter
- [44017](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=44017) Client header normalization bypass permits unauthenticated system-preference overrides

## Bugfixes

### Acquisitions

#### Other bugs fixed

- [39215](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=39215) EDIFACT quote files should skip orders that cannot be processed rather than failing to complete
  >When an EDIFACT quote file contains a line that cannot be processed, for example an LLO GIR branchcode that does not exist, that line is reported in the EDIFACT messages and skipped, and the other lines are still imported. Previously the whole file failed and the message stayed on "Processing". The message now ends as "received" or "error".
  >
  >**Upgrade notes**
  >- A basket with an unprocessable line is left open rather than automatically ordered, so staff can correct the line and order it manually.

  **Sponsored by** *OpenFifth*
- [41742](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=41742) Use of uninitialized value in repeat (x)... warning in acqui-home.pl
  >Fixes a "Use of uninitialized value in repeat" warning in the Acquisitions error log. Subfunds are again shown with a ">" prefix, and sub-subfunds with ">>", in the fund dropdowns on Acquisitions pages.
- [43259](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=43259) Add to group does not add to group
  >This fixes adding baskets to basket groups for acquisitions (Acquisitions > [select a vendor] > Basket groups).
  >
  >Before this patch, attempting to "Add to group" or "Remove" a basket to a basket group did not work - nothing happened (and generated a JavaScript error in the browser console).
  >
  >Now, baskets can be successfully added or removed from basket groups.

### Architecture, internals, and plumbing

#### Other bugs fixed

- [36549](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=36549) es_indexer_daemon.pl leaks memory
- [39160](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=39160) Mojolicious::Plugin::OAuth2 is loaded suboptimally
- [42993](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=42993) Koha::Edifact::Transport should log transport failures via Koha::Logger
- [43513](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=43513) Add .mailmap entries for Lawrence O'Regan-Lloyd
- [43523](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=43523) Initial patron lookup in cleanborrowers.pl is slow

### Cataloging

#### Other bugs fixed

- [32542](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=32542) Coce images not appearing in staff interface
- [39909](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=39909) Batch modification with regex does not work with control fields
- [42651](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=42651) When CatalogConcerns is enabled the concern table is not loaded on detail.pl and a Uncaught TypeError is thrown
  >Fixes a JavaScript error that prevented the Catalog Concerns table from loading on bibliographic detail pages when Acquisition Details was enabled.
- [43650](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=43650) incremental EAN-13 barcodes produce unexpected sequence

### Circulation

#### Critical bugs fixed

- [43872](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=43872) Spelling fix in Bug 23415 causes auto renewals to send that should not
  >Fixes a misspelled `auto_renew_error` value (`auto_too_much_oweing` instead of `auto_too_much_owing`) left in existing checkouts and old checkouts, which could cause patrons to receive an auto-renewal notice in error.
  >
  >**Upgrade notes**
  >- The database update corrects the existing rows automatically.

#### Other bugs fixed

- [41445](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=41445) Wrong info about holds selection after hold suspending
  >This fixes the holds table for a patron after a single hold is suspended (in the "Check out" and "Details" section for a patron record in the staff interface).
  >
  >After suspending a hold, no holds are selected in the holds table.
  >
  >Previously, after suspending a hold:
  >- The tick box in table header (the first column) was selected
  >- There was no tick in any of the tick boxes for individual
  >  holds
  >- The count at the bottom for "holds selected" was the total
  >  number of holds
  >- The action buttons were active ("Cancel selected" and "Suspend selected")

  **Sponsored by** *Cape Libraries Automated Materials Sharing*
- [42505](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=42505) Hold transfer slip popup blocked by browser after 'Print slip and confirm' is clicked on hold-found modal

  **Sponsored by** *OpenFifth*
- [43346](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=43346) MarkLostItemsAsReturned does not work without userenv set
- [43769](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=43769) existing_holds table search/filter by pickup library is broken on request.tt
  >Fixes a problem with DataTables searching where partial matches could not be searched for.
- [43771](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=43771) Override ability for "no renewal before" part of AllowRenewalLimitOverride is not working from patron accounts unless another block exists

  **Sponsored by** *Koha-Suomi Oy*
- [43803](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=43803) Confirming a hold at checkin can set the hold to waiting on an item that has been checked out again (item ends up both on loan and waiting)

### Command-line Utilities

#### Other bugs fixed

- [43799](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=43799) cart_to_shelf cron waits an extra hour to update items
- [43813](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=43813) Remove To Do from runreport.pl

### Course reserves

#### Other bugs fixed

- [42013](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=42013) Confirmation dialog for "Remove all reserves" never shown on course details page

### ERM

#### Critical bugs fixed

- [44067](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=44067) Unable to Save Agreements with related records with notes field
  >Fixes an intermittent error ("Properties not allowed: _strings") when saving an ERM agreement that has related records, such as agreement relationships. The API no longer adds an unexpected `_strings` property to related records.

### Hold requests

#### Other bugs fixed

- [39419](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=39419) Holds API treats 'expiration_date' as 'patron_expiration_date'

  **Sponsored by** *Cape Libraries Automated Materials Sharing*
- [42722](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=42722) Improve invalidPickupBranch error message
- [43448](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=43448) Unreachable code in reserve/request.pl

### ILL

#### Critical bugs fixed

- [43674](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=43674) ISO 18626 messages are missing the mandatory ISO18626Message envelope

#### Other bugs fixed

- [42653](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=42653) ILL request with log entries from multiple backends causes 500 error

### Installation and upgrade (command-line installer)

#### Critical bugs fixed

- [43231](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=43231) Bug 40658 still breaks CLI for 25.11 after Bug 42795

### MARC Authority data support

#### Critical bugs fixed

- [31925](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=31925) AutoCreateAuthorities needs to preserve subject heading thesaurus to not create duplicate authority records

  **Sponsored by** *Heythrop Library*

### MARC Bibliographic data support

#### Other bugs fixed

- [43665](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=43665) Fix HTML entities in fields filled by marc21_linking_section.pl

  **Sponsored by** *BibLibre*

### Notices

#### Other bugs fixed

- [43288](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=43288) Change amount missing from printed fee receipts (change_given/change param mismatch)
  >This fixes pop-up printable payment receipts for payments made by patrons (when the FinePaymentAutoPopup system preference is set to "Do").
  >
  >If change is given for a payment, the line "Change given" on the printable receipt was missing.
- [43380](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=43380) Koha will generate spurious print notices if itiva is enabled and a patron has only selected phone notices
- [43740](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=43740) Notice module "Patrons (custom slip)" is sometimes "Patron (custom slip)"

### OPAC

#### Other bugs fixed

- [41982](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=41982) Linked items resulting from EasyAnalyticalRecords are not shown on OPAC results page

  **Sponsored by** *Pontificia Università di San Tommaso d'Aquino (Angelicum)*
- [42274](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=42274) opac-tags.pl should return JSON instead of JS script
- [43229](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=43229) Purchase suggestions incorrectly promises an email confirmation for anonymous suggestions
  >On the OPAC purchase suggestion form, a patron who is not logged in is now told to log in if they want an email when the library processes their suggestion. A logged-in patron is told that they will receive that email. The log-in prompt is shown only when `opacuserlogin` is enabled.
- [43237](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=43237) 'Expand' column header doesn't appear consistently for collapsed responsive tables in the OPAC

  **Sponsored by** *Athens County Public Libraries*
- [43311](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=43311) Make opac-memberentry.tt set CSRF header
  >On the OPAC, changing "Allow guarantor to see checkouts" under Your account > Personal details now saves without a 403 error.
- [43312](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=43312) Make opac-user.tt set the CSRF header for article request cancellation
  >On the OPAC, cancelling an article request from Your account no longer fails with a 403 error.
- [43344](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=43344) OPAC does not show the On order item status when acquisition details are enabled
- [43519](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=43519) Direct links to article request form still work when the feature is disabled

  **Sponsored by** *Athens County Public Libraries*
- [43540](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=43540) Switching OPAC language loses /bib/<id> short URLs, redirects to homepage

### Packaging

#### Other bugs fixed

- [43732](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=43732) koha-create doesn't output a message about enabling email
- [43734](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=43734) koha-create requires --create-db despite the documentation saying it's the default

### Patrons

#### Critical bugs fixed

- [43831](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=43831) Patron duplicate check matches every new patron when an existing patron is blank in all compared fields

#### Other bugs fixed

- [43825](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=43825) Patron edit page doesn't return to moremember.pl when it should

### REST API

#### Other bugs fixed

- [43460](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=43460) REST API XML payload conversion breaks plugin API routes that consume XML

### Reports

#### Other bugs fixed

- [43296](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=43296) Circulation statistics do not work with non-numeric patron attribute codes
- [43623](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=43623) LIMIT OFFSET syntax not correctly handled in reports

  **Sponsored by** *Cape Libraries Automated Materials Sharing*

### SIP2

#### Other bugs fixed

- [42860](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=42860) UNIVERSAL::require is deprecated and should be replaced
- [43397](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=43397) SIP accounts with a blank AE field template send an empty patron name
- [43727](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=43727) SIP no block checkouts and offline checkouts leave another patron's waiting hold in place

### Searching - Zebra

#### Other bugs fixed

- [43498](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=43498) UNIMARC: authority search returns no results when the authority type is only in 942$a

  **Sponsored by** *Altsol*

### Staff interface

#### Other bugs fixed

- [43370](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=43370) Holdings table displays a user-selected column on the pages where it is empty
- [43383](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=43383) Problem adding to a list or cart when using browser's back button
- [43394](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=43394) DT - pagination is broken if pageLength is not an integer
  >This fixes navigating patron card batch entries in the patron card editor (Tools > Patrons and circulation > Patron card creator). The "Next" pagination link now works as expected.
  >
  >Previously, the next page link did not work (nothing happened) and there was a JavaScript error in the browser console.
- [43654](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=43654) Item search: DataTables column filters ignored when 2+ conditions are combined (follow-up to Bug 36930)
  >This fixes item search in the staff interface (Search > Item search) so that the filters in the search results now work as expected.
  >
  >Before the patch: when using multiple search criteria in the section where you can enter specific values for fields (such as Barcode, Title, and so on), using the filters in the search results table did not do anything. For example (using sample data in koha-testing-docker):
  >- Barcode is 3999%
  >- AND Title is %perl%
  >  ==> Results: 18
  >- In the filter for the Title column, enter template
  >  ==> Results: no change to results
  >
  >After the patch: filters in the table now work as expected.
- [43714](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=43714) stockrotation.pl runs out for memory when rotas have too many items in a stage
  >Optimizes the prefetch in stockrotations.pl to make the retrieval of stock rotation items faster.

### System Administration

#### Other bugs fixed

- [42810](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=42810) New patron category form does not show self-renewal information message field
  >This fixes the patron category form - when creating a new patron category the "Self-renewal information message" field is now shown (under the "Account expiry and self-renewal" section). 
  >
  >Before this:
  >1. Only the field hint text was shown when creating a new patron category.
  >2. The field was only shown when editing an existing patron category.
- [43314](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=43314) Add cron reminder to AnonymizeLastBorrower/AnonymizeLastBorrowerDays description
  >This adds a note to the AnonymizeLastBorrower system preference with a hint about needing to run the cron job.

### Templates

#### Critical bugs fixed

- [43782](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=43782) GenerateCSRF caches token with global key causing cross-session CSRF 403 errors on Plack workers

#### Other bugs fixed

- [38948](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=38948) Modal error on some pages: Can't access property "backdrop"

  **Sponsored by** *Athens County Public Libraries*
- [39420](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=39420) Item edit breadcrumbs wrong
- [42685](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=42685) Capitalization corrections in some ILL files
  >This fixes two user interface capitalization issues for the ILL module:
  >1. "ISO18626 Messages" to "ISO18626 messages"
  >2. "Requesting Agencies" to "Requesting agencies"
- [43220](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=43220) Patron name and card number should not be clickable in headings
  >This fixes the "Checking out to [patron name (patron number)]" message on the patron check out page to remove the link for the patron name and card number.
  >
  >(A follow-up bug, Bug 43866 - Patron name and card number should not be clickable in remaining 'Checking out to' headings, removes the link from the check out page when a patron can't check out (for example, when they have restrictions) and the batch check out page.)

  **Sponsored by** *Athens County Public Libraries*
- [43595](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=43595) Missing space between title and author in items search
- [43786](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=43786) Incorrect string concat in templates

### Test Suite

#### Other bugs fixed

- [42801](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=42801) Race condition in ERM/UsageReports_spec.ts
- [43117](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=43117) t/Form_MessagingPreferences.t does not use Test::NoWarnings

### Tools

#### Critical bugs fixed

- [43604](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=43604) commit_file.pl --revert dies: safe_to_delete calls can_edit_items_from on undef

#### Other bugs fixed

- [43868](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=43868) Log viewer search does not find circulation entries by item barcode

## Enhancements 

### Accessibility

#### Enhancements

- [39890](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=39890) Accessibility: Add more Bypass blocks to the OPAC.
  >The OPAC has more skip links for keyboard and screen reader users: "Skip to menu", "Skip to the search" and "Skip to footer". Each one appears on the pages where the matching menu, search box or footer is shown.

### Architecture, internals, and plumbing

#### Enhancements

- [43777](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=43777) Koha::Biblio::Metadata->record should repair recoverable MARCXML faults on read

  **Sponsored by** *OpenFifth*

### Hold requests

#### Enhancements

- [38638](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=38638) Offer non-priority option when placing multiple holds
  >This adds the "Non priority hold" option when placing multiple holds in the staff interface (search the catalog, select several records, click "Place hold" from the toolbar). 
  >
  >Note: This option already exists when placing individual holds for a record.

  **Sponsored by** *Athens County Public Libraries*

### MARC Bibliographic data support

#### Enhancements

- [41697](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=41697) Update MARC21 default framework to Update 41 (December 2025)
  >This enhancement updates the MARC21 default bibliographic framework to include changes brought by Update 41 to the MARC21 format.
  >
  >**Note that this only affects new installations. If you wish to apply the changes from Update 41 to your own frameworks, you can do so in Administration > MARC bibliographic framework.**
  >
  >The changes included here are the following :
  >
  >- New value r - Remote sensing image in 006/08 for Maps
  >- New value t - 4K Ultra HD Blu-ray in 007/04 for Videorecordings
  >- New value r - Remote sensing image in 008/25 for Maps
  >- Added subfield $6 - Linkage (NR) to field 060
  >- Added subfield $6 - Linkage (NR) to field 070
  >- Added subfield $z - Title statement context note (NR) to field 245
  >- Added subfield $i - Relationship information (R) to field 381
  >- Added subfield $4 - Relationship (R) to field 381
  >- Subfield $g renamed to Conversion date/time in field 884

### OPAC

#### Enhancements

- [41318](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=41318) AmazonLocale system preference - add Brazil as an option
  >This enhancement lets you manually set the top-level domain using the AmazonLocaleTld system preference (previously AmazonLocale), instead of using a hard-coded predefined list.
  >
  >Notes:
  >- AmazonLocale system preference is now renamed to AmazonLocaleTld.
  >- There is no dropdown list, but you can click on the domains listed under options in the description to add it.
  >- The system preference is not actually used to retrieve the image, it is used for the link "Amazon cover image (see the original image)" at the bottom of the light box after clicking on the image.
  >- If AmazonLocale is set and you click the link in the light box, it often leads to a page not found (404) or broken pages on the Amazon country domain.

### Point of Sale

#### Enhancements

- [43325](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=43325) Remove event attribute from point of sale receipt window

  **Sponsored by** *Athens County Public Libraries*

### Self checkout

#### Enhancements

- [43671](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=43671) Holds impair SCO module load time
  >This fixes the self-checkout module to improve the loading time for the holds tab, particularly where there are a large number of holds.
  >
  >It adds a new system preference, SCOLoadHoldsByDefault (enabled by default). If not enabled, there is a button "Load your holds" when you click the "Holds" tab.

### System Administration

#### Enhancements

- [43319](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=43319) Remove event attribute from library_groups.tt

  **Sponsored by** *Athens County Public Libraries*

### Test Suite

#### Enhancements

- [42772](https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=42772) Upgrade Cypress to 15.16.0
  >The Cypress test suite is upgraded to Cypress 15.16.0. Test writers should use `cy.env()` for sensitive values, or `Cypress.expose()` for public configuration, in place of `Cypress.env()`. The `experimentalStudio` option has been removed from the Cypress configuration, as Cypress Studio is now available to all users.

## New system preferences

- AmazonLocaleTld
- SCOLoadHoldsByDefault

## Deleted system preferences

- AmazonLocale

## Documentation

The Koha manual is maintained in Sphinx. The home page for Koha
documentation is

- [Koha Documentation](https://koha-community.org/documentation/)
As of the date of these release notes, the Koha manual is available in the following languages:

- [English (USA)](https://koha-community.org/manual/26.05/en/html/)
- [French](https://koha-community.org/manual/26.05/fr/html/) (81%)
- [German](https://koha-community.org/manual/26.05/de/html/) (82%)
- [Greek](https://koha-community.org/manual/26.05/el/html/) (88%)
- [Hindi](https://koha-community.org/manual/26.05/hi/html/) (60%)
- [Portuguese](https://koha-community.org/manual/26.05/pt/html/) (60%)
- [Portuguese (Brazil)](https://koha-community.org/manual/26.05/pt_BR/html/) (60%)

The Git repository for the Koha manual can be found at

- [Koha Git Repository](https://gitlab.com/koha-community/koha-manual)

## Translations

Complete or near-complete translations of the OPAC and staff
interface are available in this release for the following languages:
<div style="column-count: 2;">

- Afrikaans (99%)
- Albanian (100%)
- Arabic (ar_ARAB) (87%)
- Armenian (hy_ARMN) (100%)
- Azerbaijani (62%)
- Bulgarian (bg_CYRL) (100%)
- Chinese (Simplified Han script) (79%)
- Chinese (Traditional Han script) (92%)
- Czech (64%)
- Dutch (87%)
- English (100%)
- English (New Zealand) (99%)
- English (USA)
- Finnish (99%)
- French (99%)
- French (Canada) (99%)
- German (100%)
- Greek (63%)
- Hindi (89%)
- Italian (79%)
- Khmer (Central) (57%)
- Norwegian Bokmål (67%)
- Persian (fa_ARAB) (88%)
- Polish (100%)
- Portuguese (Brazil) (98%)
- Portuguese (Portugal) (88%)
- Russian (90%)
- Slovak (56%)
- Spanish (93%)
- Swedish (89%)
- Telugu (62%)
- Turkish (76%)
- Ukrainian (71%)
- Uzbek (68%)
- Western Armenian (hyw_ARMN) (57%)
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

The release team for Koha 26.05.06 is


- Release Manager: 

## Credits

We thank the following libraries, companies, and other institutions who are known to have sponsored
new features in Koha 26.05.06
<div style="column-count: 2;">

- Altsol
- Athens County Public Libraries
- [BibLibre](https://www.biblibre.com)
- [Cape Libraries Automated Materials Sharing](https://info.clamsnet.org)
- [Heythrop Library](https://heythroplibrary.co.uk)
- [Koha-Suomi Oy](https://koha-suomi.fi)
- [OpenFifth](https://openfifth.co.uk)
- Pontificia Università di San Tommaso d'Aquino (Angelicum)
</div>

We thank the following individuals who contributed patches to Koha 26.05.06
<div style="column-count: 2;">

- Pedro Amorim (13)
- Tomás Cohen Arazi (3)
- Nick Clemens (5)
- David Cook (3)
- Frédéric Demians (1)
- Paul Derscheid (5)
- Jonathan Druart (19)
- Laura Escamilla (2)
- Katrin Fischer (1)
- Andrew Fuerste-Henry (4)
- Lucas Gass (14)
- Thibaud Guillot (2)
- Kyle M Hall (17)
- Andreas Jonsson (2)
- Janusz Kaczmarek (2)
- kdask (1)
- Jan Kissig (1)
- Emily Lamancusa (6)
- Johan Larsson (1)
- Brendan Lawlor (8)
- Owen Leonard (9)
- Nina Martinez (1)
- nela (1)
- Andrew Nugged (3)
- Lawrence O'Regan-Lloyd (2)
- Eric Phetteplace (1)
- Martin Renvoize (23)
- Adolfo Rodríguez (1)
- Caroline Cyr La Rose (2)
- Robin Sheat (2)
- Slava Shishkin (4)
- Fridolin Somers (1)
- Samuel Sowanick (1)
- Tadeusz „tadzik” Sośnierz (1)
- Arthur Suzuki (2)
- Emmi Takkinen (1)
- Lari Taskula (2)
- Baptiste Wojtkowski (3)
- Sam Young (1)
</div>

We thank the following libraries, companies, and other institutions who contributed
patches to Koha 26.05.06
<div style="column-count: 2;">

- altsol.gr (1)
- Athens County Public Libraries (9)
- [BibLibre](https://www.biblibre.com) (9)
- [Bibliotheksservice-Zentrum Baden-Württemberg (BSZ)](https://bsz-bw.de) (1)
- [ByWater Solutions](https://bywatersolutions.com) (43)
- [Cape Libraries Automated Materials Sharing](https://info.clamsnet.org) (10)
- corvallisoregon.gov (1)
- [HKS3](https://koha-support.eu) (1)
- [Hypernova Oy](https://www.hypernova.fi) (2)
- imcode.com (1)
- Independant Individuals (10)
- kallisti.net.nz (2)
- Koha Community Developers (19)
- [Koha-Suomi Oy](https://koha-suomi.fi) (1)
- Kreablo AB (2)
- [LMSCloud](https://www.lmscloud.de) (5)
- [Montgomery County Public Libraries](https://montgomerycountymd.gov) (6)
- nyabla.net (1)
- [OpenFifth](https://openfifth.co.uk) (36)
- [Prosentient Systems](https://www.prosentient.com.au) (3)
- [Solutions inLibro inc](https://inlibro.com) (2)
- Tamil (1)
- [Theke Solutions](https://theke.io) (3)
- Wildau University of Technology (1)
- [Xercode](https://xebook.es) (1)
</div>

We also especially thank the following individuals who tested patches
for Koha
<div style="column-count: 2;">

- Aleisha Amohia (1)
- Tomás Cohen Arazi (1)
- Matt Blenkinsop (1)
- Bastien CHAUVET (2)
- Nick Clemens (6)
- David Cook (15)
- Ray Delahunty (2)
- Frédéric Demians (8)
- Paul Derscheid (8)
- Roman Dolny (6)
- Jonathan Druart (15)
- Laura Escamilla (7)
- Katrin Fischer (4)
- Andrew Fuerste-Henry (22)
- Lucas Gass (299)
- Stephen Graham (2)
- Clemens Gresser (3)
- Mike Grgurev (11)
- Kyle M Hall (7)
- Jan Kissig (4)
- Emily Lamancusa (5)
- Brendan Lawlor (4)
- Owen Leonard (7)
- David Liddle (1)
- Phan Quang Minh (3)
- David Nind (47)
- Jacob O'Mara (4)
- Hannah Prince (2)
- Martin Renvoize (17)
- Olivia Reynolds (1)
- Phil Ringnalda (4)
- Jason Robb (2)
- Marcel de Rooy (12)
- Mathieu Saby (2)
- Lisette Scheer (7)
- Rae Schumann (3)
- Tadeusz „tadzik” Sośnierz (1)
- Michelle Spinney (3)
- Christian Stelzenmüller (1)
- Emmi Takkinen (1)
- Jackie Usher (1)
- John Vinke (5)
- Baptiste Wojtkowski (3)
</div>





We regret any omissions.  If a contributor has been inadvertently missed,
please send a patch against these release notes to koha-devel@lists.koha-community.org.

## Revision control notes

The Koha project uses Git for version control.  The current development
version of Koha can be retrieved by checking out the main branch of:

- [Koha Git Repository](https://git.koha-community.org/koha-community/koha)

The branch for this version of Koha and future bugfixes in this release
line is 26.05.x-security.

## Bugs and feature requests

Bug reports and feature requests can be filed at the Koha bug
tracker at:

- [Koha Bugzilla](https://bugs.koha-community.org)

He rau ringa e oti ai.
(Many hands finish the work)

Autogenerated release notes updated last on 30 Nov 2026 02:18:03.

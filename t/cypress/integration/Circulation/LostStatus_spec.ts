// Bug 44310 - Setting an item as not lost from the item details page must not
// charge the lost fees.
//
// The checked out item has been claimed returned without a fee, and the claim
// resolved without changing its lost status: it is still checked out, and lost
// with the ClaimReturnedLostValue.

const claimReturnedLostValue = "4"; // Missing
const lostValue = "1"; // Lost
const replacementPrice = 25;
const processingFee = 5;

const prefs = {
    ClaimReturnedLostValue: claimReturnedLostValue,
    ClaimReturnedChargeFee: "no_charge",
    WhenLostChargeReplacementFee: "1",
    MarkLostItemsAsReturned: "",
};

describe("Lost status on the item details page", () => {
    let objects: any;
    let circulationRules: any;
    let savedPrefs: Record<string, string> = {};

    // Log in from a clean state: logging in again with the cookies of a
    // previous login fails the CSRF check
    const login = () => {
        cy.clearAllCookies();
        cy.login();
    };

    const query = (sql: string, values: any[] = []) =>
        cy.task("query", { sql, values });

    const lostCharges = (itemId: number) =>
        query(
            "SELECT debit_type_code, amount FROM accountlines WHERE itemnumber = ? AND debit_type_code IN ('LOST', 'PROCESSING') ORDER BY debit_type_code",
            [itemId]
        );

    const setLostStatus = (item: any, value: string) => {
        cy.visit(
            `/cgi-bin/koha/catalogue/moredetail.pl?biblionumber=${item.biblio_id}&itemnumber=${item.item_id}`
        );
        cy.get(
            `#container${item.item_id} li.lost select[name="itemlost"]`
        ).select(value);
        cy.get(`#container${item.item_id} li.lost`)
            .contains("input", "Set status")
            .click();
    };

    before(() => {
        query(
            `SELECT variable, value FROM systempreferences WHERE variable IN (${Object.keys(
                prefs
            )
                .map(() => "?")
                .join(",")})`,
            Object.keys(prefs)
        ).then((rows: any[]) => {
            rows.forEach(row => (savedPrefs[row.variable] = row.value));
        });

        login();
        cy.visit("/cgi-bin/koha/mainpage.pl");
        Object.entries(prefs).forEach(([variable, value]) =>
            cy.set_syspref(variable, value)
        );
    });

    after(() => {
        login();
        cy.visit("/cgi-bin/koha/mainpage.pl");
        Object.entries(savedPrefs).forEach(([variable, value]) =>
            cy.set_syspref(variable, value ?? "")
        );
    });

    beforeEach(() => {
        cy.task("insertSampleCheckout").then((checkout: any) => {
            objects = checkout;
            const item = objects.items[0];

            query(
                "UPDATE items SET replacementprice = ? WHERE itemnumber = ?",
                [replacementPrice, item.item_id]
            );
            cy.task("insertSampleCirculationRules", {
                item_type_id: item.item_type_id,
                rules: { lost_item_processing_fee: processingFee },
            }).then(rules => (circulationRules = rules));

            // Claimed returned without a fee, then resolved without changing
            // the lost status
            cy.task("apiPost", {
                endpoint: "/api/v1/return_claims",
                body: { item_id: item.item_id, charge_lost_fee: false },
            }).then((claim: any) =>
                cy.task("apiPut", {
                    endpoint: `/api/v1/return_claims/${claim.claim_id}/resolve`,
                    body: {
                        resolution: "RET_BY_PATRON",
                        new_lost_status: claimReturnedLostValue,
                    },
                })
            );
        });

        login();
    });

    afterEach(() => {
        const item = objects.items[0];
        query(
            "DELETE FROM accountlines WHERE itemnumber = ? OR borrowernumber = ?",
            [item.item_id, objects.patron.patron_id]
        );
        query("DELETE FROM old_issues WHERE itemnumber = ?", [item.item_id]);
        cy.task("deleteSampleObjects", [objects, circulationRules]);
    });

    it("does not charge the lost fees when setting the item as not lost", () => {
        const item = objects.items[0];

        query("SELECT itemlost FROM items WHERE itemnumber = ?", [
            item.item_id,
        ]).then((rows: any[]) =>
            expect(String(rows[0].itemlost)).to.eq(claimReturnedLostValue)
        );
        lostCharges(item.item_id).should("have.length", 0);

        // "Choose" is not lost
        setLostStatus(item, "");

        cy.get(
            `#container${item.item_id} li.lost select[name="itemlost"]`
        ).should("have.value", "");
        query("SELECT itemlost, onloan FROM items WHERE itemnumber = ?", [
            item.item_id,
        ]).then((rows: any[]) => {
            expect(rows[0].itemlost).to.eq(0);
            expect(rows[0].onloan, "still checked out").not.to.be.null;
        });
        lostCharges(item.item_id).should("have.length", 0);
    });

    it("still charges the lost fees when setting a lost status", () => {
        const item = objects.items[0];

        setLostStatus(item, lostValue);

        cy.get(
            `#container${item.item_id} li.lost select[name="itemlost"]`
        ).should("have.value", lostValue);
        lostCharges(item.item_id).then((rows: any[]) => {
            expect(rows.map(row => row.debit_type_code)).to.deep.eq([
                "LOST",
                "PROCESSING",
            ]);
            expect(Number(rows[0].amount)).to.eq(replacementPrice);
            expect(Number(rows[1].amount)).to.eq(processingFee);
        });
    });
});

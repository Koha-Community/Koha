const RESTdefaultPageSize = "20"; // FIXME Mock this
const baseTotalCount = "21";

// Wait for the table to be idle: the filters are rebuilt (replacing the
// selects) when columns are shown/hidden by a draw, so a filter must not be
// used before the draw triggered by the previous request has completed.
// cy.wait("@request") only guarantees that the response was received.
const waitForTableIdle = (table_id: string) => {
    cy.window().should(win => {
        const settings = (win as any)
            .$(`#${table_id}`)
            .DataTable()
            .settings()[0];
        expect(settings.bDrawing, "table is drawing").to.be.false;
        expect(
            settings.jqXHR ? settings.jqXHR.readyState : 4,
            "request is complete"
        ).to.equal(4);
    });
};

describe("catalogue/detail/holdings_table with items", () => {
    const table_id = "holdings_table";
    beforeEach(() => {
        cy.login();
        cy.title().should("eq", "Koha staff interface");
        cy.window().then(win => {
            win.localStorage.clear();
        });

        cy.task("query", {
            sql: "SELECT value FROM systempreferences WHERE variable='AlwaysShowHoldingsTableFilters'",
        }).then(value => {
            cy.wrap(value).as("syspref_AlwaysShowHoldingsTableFilters");
        });

        cy.task("insertSampleBiblio", { item_count: baseTotalCount }).then(
            objects => {
                cy.wrap(objects).as("objects");
            }
        );
    });

    afterEach(function () {
        cy.task("deleteSampleObjects", [this.objects]);
        cy.set_syspref(
            "AlwaysShowHoldingsTableFilters",
            this.syspref_AlwaysShowHoldingsTableFilters
        );
    });

    it("Correctly init the table", function () {
        // Do not use `() => {` or this.objects won't be retrieved
        const biblio_id = this.objects.biblio.biblio_id;

        cy.intercept("get", `/api/v1/biblios/${biblio_id}/items*`).as(
            "searchItems"
        );

        cy.set_syspref("AlwaysShowHoldingsTableFilters", 1).then(() => {
            cy.visit(
                "/cgi-bin/koha/catalogue/detail.pl?biblionumber=" + biblio_id
            );

            cy.wait("@searchItems");

            cy.get(`#${table_id}_wrapper tbody tr`).should(
                "have.length",
                RESTdefaultPageSize
            );

            cy.get(`#${table_id}_wrapper .dt-info`).contains(
                `Showing 1 to ${RESTdefaultPageSize} of ${baseTotalCount} entries`
            );
        });
    });

    it("Show filters", function () {
        // Do not use `() => {` or this.objects won't be retrieved
        const biblio_id = this.objects.biblio.biblio_id;

        cy.intercept("get", `/api/v1/biblios/${biblio_id}/items*`).as(
            "searchItems"
        );

        cy.set_syspref("AlwaysShowHoldingsTableFilters", 0).then(() => {
            cy.visit(
                "/cgi-bin/koha/catalogue/detail.pl?biblionumber=" + biblio_id
            );

            // Hide the 'URL' column
            cy.mock_table_settings(
                {
                    columns: { uri: { is_hidden: 1 } },
                },
                "items_table_settings.holdings"
            );

            cy.wait("@searchItems");

            cy.get("@columns").then(columns => {
                cy.get(`#${table_id}_wrapper tbody tr`).should(
                    "have.length",
                    RESTdefaultPageSize
                );

                // Filters are not displayed
                cy.get(`#${table_id} thead tr`).should("have.length", 1);

                cy.get(`#${table_id} th`).contains("Status");
                cy.get(`#${table_id} th`).contains("URL").should("not.exist");
                cy.get(`#${table_id} th`)
                    .contains("Course reserves")
                    .should("not.exist");

                cy.get(`.${table_id}_table_controls .show_filters`).click();
                cy.wait("@searchItems");
                cy.get(`#${table_id}_wrapper .dt-info`).contains(
                    `Showing 1 to ${RESTdefaultPageSize} of ${baseTotalCount} entries`
                );
                // Filters are displayed
                cy.get(`#${table_id} thead tr`).should("have.length", 2);

                cy.get(`#${table_id} th`).contains("Status");
                cy.get(`#${table_id} th`).contains("URL").should("not.exist");
                cy.get(`#${table_id} th`)
                    .contains("Course reserves")
                    .should("not.exist");
            });
        });

        cy.set_syspref("AlwaysShowHoldingsTableFilters", 1).then(() => {
            cy.visit(
                "/cgi-bin/koha/catalogue/detail.pl?biblionumber=" + biblio_id
            );

            // Hide the 'URL' column
            cy.mock_table_settings(
                {
                    columns: { uri: { is_hidden: 1 } },
                },
                "items_table_settings.holdings"
            );

            cy.wait("@searchItems");

            cy.get("@columns").then(columns => {
                cy.get(`#${table_id}_wrapper tbody tr`).should(
                    "have.length",
                    RESTdefaultPageSize
                );

                // Filters are displayed
                cy.get(`#${table_id} thead tr`).should("have.length", 2);

                cy.get(`.${table_id}_table_controls .hide_filters`).click();
                cy.wait("@searchItems");

                // Filters are not displayed
                cy.get(`#${table_id} thead tr`).should("have.length", 1);
            });
        });
    });

    it("Filters by code and description", function () {
        // Do not use `() => {` or this.objects won't be retrieved
        const biblio_id = this.objects.biblio.biblio_id;

        cy.intercept("get", `/api/v1/biblios/${biblio_id}/items*`).as(
            "searchItems"
        );

        // Show the filters from the start: showing them later rebuilds the
        // table, which is covered by "Show filters" and is not what is tested
        // here. The syspref is restored in afterEach.
        cy.set_syspref("AlwaysShowHoldingsTableFilters", 1);

        cy.visit("/cgi-bin/koha/catalogue/detail.pl?biblionumber=" + biblio_id);

        cy.wait("@searchItems");

        cy.task("query", {
            sql: "SELECT homebranch FROM items WHERE biblionumber=? LIMIT 1",
            values: [biblio_id],
        }).then(result => {
            let library_id = result[0].homebranch;
            cy.task("query", {
                sql: "SELECT branchname FROM branches WHERE branchcode=?",
                values: [library_id],
            }).then(result => {
                let library_name = result[0].branchname;
                cy.get(`#${table_id}_wrapper input.dt-input`).type(library_id);

                cy.wait("@searchItems").then(interception => {
                    const q = interception.request.query.q;
                    expect(q).to.match(
                        new RegExp(
                            `"me.home_library_id":{"like":"%${library_id}%"}`
                        )
                    );
                });

                cy.get(`#${table_id}_wrapper input.dt-input`).clear();
                cy.wait("@searchItems");
                cy.get(`#${table_id}_wrapper input.dt-input`).type(
                    library_name
                );

                cy.wait("@searchItems").then(interception => {
                    const q = interception.request.query.q;
                    expect(q).to.match(
                        new RegExp(`"me.home_library_id":\\["${library_id}"\\]`)
                    );
                });

                cy.get(`#${table_id}_wrapper input.dt-input`).clear();
                cy.wait("@searchItems");
                cy.get(`#${table_id}_wrapper input.dt-input`).type("[");
                cy.wait("@searchItems").then(interception => {
                    const q = interception.request.query.q;
                    expect(q).to.match(
                        new RegExp(`"me.home_library_id":{"like":"%\\[%"}`)
                    );
                });
            });
        });

        cy.task("query", {
            sql: "SELECT itype FROM items WHERE biblionumber=? LIMIT 1",
            values: [biblio_id],
        }).then(result => {
            let item_type_id = result[0].itype;
            cy.task("query", {
                sql: "SELECT description FROM itemtypes WHERE itemtype=?",
                values: [item_type_id],
            }).then(result => {
                let item_type_description = result[0].description;

                cy.get(`#${table_id}_wrapper input.dt-input`).clear();
                cy.wait("@searchItems");
                cy.get(`#${table_id}_wrapper input.dt-input`).type(
                    item_type_id
                );

                cy.wait("@searchItems").then(interception => {
                    const q = interception.request.query.q;
                    expect(q).to.match(
                        new RegExp(
                            `"me.item_type_id":{"like":"%${item_type_id}%"}`
                        )
                    );
                });

                cy.get(`#${table_id}_wrapper input.dt-input`).clear();
                cy.wait("@searchItems");
                cy.get(`#${table_id}_wrapper input.dt-input`).type(
                    item_type_description
                );

                cy.wait("@searchItems").then(interception => {
                    const q = interception.request.query.q;
                    expect(q).to.match(
                        new RegExp(`"me.item_type_id":\\["${item_type_id}"\\]`)
                    );
                });

                cy.viewport(2999, 2999);
                cy.get(`#${table_id}_wrapper input.dt-input`).clear();
                cy.wait("@searchItems");
                // Show filters if not there already
                waitForTableIdle(table_id);

                // Select first (non-empty) option
                cy.get(`#${table_id}_wrapper th#holdings_itype select`).then(
                    select => {
                        const raw_value = select.find("option").eq(1).val();
                        expect(raw_value).to.match(/^\^/);
                        expect(raw_value).to.match(/\$$/);
                        item_type_id = raw_value.replace(/^\^|\$$/g, ""); // Remove ^ and $
                    }
                );
                cy.get(`#${table_id}_wrapper th#holdings_itype select option`)
                    .eq(1)
                    .then(o => {
                        cy.get(
                            `#${table_id}_wrapper th#holdings_itype select`
                        ).select(o.val(), { force: true });
                    });
                cy.wait("@searchItems").then(interception => {
                    const q = interception.request.query.q;
                    expect(q).to.match(
                        new RegExp(`{"me.item_type_id":"${item_type_id}"}`)
                    );
                });
            });
        });
    });

    it("Filters by code and description - BEA/Bearville vs BCH/Beachville", function () {
        const biblio_id = this.objects.biblio.biblio_id;

        cy.task("buildSampleObject", {
            object: "library",
            values: { library_id: "BCH", name: "Beachville" },
        })
            .then(generatedLibrary => {
                return cy.task("insertObject", {
                    type: "library",
                    object: generatedLibrary,
                });
            })
            .then(library => {
                this.objects.libraries.push(library);
                cy.task("query", {
                    sql: "UPDATE items SET homebranch=?, holdingbranch=? WHERE itemnumber=?",
                    values: [
                        library.library_id,
                        library.library_id,
                        this.objects.items[0].item_id,
                    ],
                });
            });
        cy.task("buildSampleObject", {
            object: "library",
            values: { library_id: "BEA", name: "Bearville" },
        })
            .then(generatedLibrary => {
                return cy.task("insertObject", {
                    type: "library",
                    object: generatedLibrary,
                });
            })
            .then(library => {
                this.objects.libraries.push(library);
            });

        cy.intercept("get", `/api/v1/biblios/${biblio_id}/items*`).as(
            "searchItems"
        );

        // Show the filters from the start: showing them later rebuilds the
        // table, which is covered by "Show filters" and is not what is tested
        // here. The syspref is restored in afterEach.
        cy.set_syspref("AlwaysShowHoldingsTableFilters", 1);

        cy.visit("/cgi-bin/koha/catalogue/detail.pl?biblionumber=" + biblio_id);

        cy.wait("@searchItems");
        waitForTableIdle(table_id);

        cy.get(`#${table_id}_wrapper th#holdings_holdingbranch select`).select(
            "^BEA$",
            { force: true }
        );
        cy.wait("@searchItems");
        // There is no item for BEA/Bearville
        // The item from BCH/Beachville is filtered out
        cy.get(`#${table_id}_wrapper .dt-info`).contains(
            `No entries to show (filtered from ${baseTotalCount} total entries)`
        );

        waitForTableIdle(table_id);
        cy.get(`#${table_id}_wrapper th#holdings_holdingbranch select`).select(
            "^BCH$",
            { force: true }
        );
        cy.wait("@searchItems");
        // There is one item for BCH/Beachville
        cy.get(`#${table_id}_wrapper .dt-info`).contains(
            `Showing 1 to 1 of 1 entries (filtered from ${baseTotalCount} total entries)`
        );
    });

    it("Does not display a column that is empty on the current page", function () {
        // Do not use `() => {` or this.objects won't be retrieved
        const biblio_id = this.objects.biblio.biblio_id;
        const call_number_column = `#${table_id} th[data-colname="itemcallnumber"]`;

        // The filters row is a clone of the header and carries the same
        // data-colname, so it must stay off for the assertions below.
        cy.set_syspref("AlwaysShowHoldingsTableFilters", 0);

        // Keep a call number on the first page only
        cy.intercept("GET", `/api/v1/biblios/${biblio_id}/items*`, req => {
            const is_second_page = req.query._page == 2;
            req.continue(res => {
                if (!Array.isArray(res.body)) return;
                res.body = res.body.map(item => ({
                    ...item,
                    callnumber: is_second_page ? null : "CN_" + item.item_id,
                }));
            });
        }).as("searchItems");

        cy.visit("/cgi-bin/koha/catalogue/detail.pl?biblionumber=" + biblio_id);
        cy.wait("@searchItems");

        // Turn the column off then on, to record a user choice
        cy.get(`#${table_id}_wrapper .buttons-colvis`).click();
        cy.get(`#${table_id}_wrapper .dt-button-collection`)
            .contains("Call number")
            .click();
        cy.get(`#${table_id}_wrapper .dt-button-collection`)
            .contains("Call number")
            .click();
        // The column has values on the first page, so it is displayed there
        cy.get(call_number_column).should("exist");
        cy.get("body").type("{esc}", { force: true });

        // The column has no value on the second page, it must not be displayed
        cy.get(`#${table_id}_wrapper .dt-paging .dt-paging-button.next`)
            .first()
            .click();
        cy.wait("@searchItems");
        cy.get(`#${table_id}_wrapper .dt-info`).contains(
            `Showing 21 to ${baseTotalCount} of ${baseTotalCount} entries`
        );
        cy.get(call_number_column).should("not.exist");

        // The user choice is kept, the column is displayed again on the first page
        cy.get(`#${table_id}_wrapper .dt-paging .dt-paging-button.previous`)
            .first()
            .click();
        cy.wait("@searchItems");
        cy.get(`#${table_id}_wrapper .dt-info`).contains(
            `Showing 1 to ${RESTdefaultPageSize} of ${baseTotalCount} entries`
        );
        cy.get(call_number_column).should("exist");
    });
});

describe("catalogue/detail/holdings_table without items", () => {
    const table_id = "holdings_table";
    beforeEach(() => {
        cy.login();
        cy.title().should("eq", "Koha staff interface");
        cy.window().then(win => {
            win.localStorage.clear();
        });

        cy.task("query", {
            sql: "SELECT value FROM systempreferences WHERE variable='AlwaysShowHoldingsTableFilters'",
        }).then(value => {
            cy.wrap(value).as("syspref_AlwaysShowHoldingsTableFilters");
        });

        cy.task("insertSampleBiblio", { item_count: 0 }).then(objects => {
            cy.wrap(objects).as("objects");
        });
    });

    afterEach(function () {
        cy.task("deleteSampleObjects", [this.objects]);
        cy.set_syspref(
            "AlwaysShowHoldingsTableFilters",
            this.syspref_AlwaysShowHoldingsTableFilters
        );
    });

    it("Do not display the table", function () {
        // Do not use `() => {` or this.objects won't be retrieved
        const biblio_id = this.objects.biblio.biblio_id;

        cy.intercept("get", `/api/v1/biblios/${biblio_id}/items*`).as(
            "searchItems"
        );

        cy.visit("/cgi-bin/koha/catalogue/detail.pl?biblionumber=" + biblio_id);

        // No API request
        cy.get("@searchItems.all").should("have.length", 0);

        cy.get(`#${table_id}_wrapper`).should("not.exist");
    });
});

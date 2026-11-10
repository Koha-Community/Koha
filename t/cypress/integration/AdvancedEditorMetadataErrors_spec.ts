describe("Advanced Editor metadata errors", () => {
    const sampleTitle = `Cypress Advanced Editor metadata errors ${Cypress._.random(100000, 999999)}`;
    let sampleBiblioId;
    const sampleBiblioIds = [];

    function createSampleBiblio() {
        return cy
            .request({
                method: "POST",
                url: "/api/v1/biblios",
                followRedirect: false,
                headers: {
                    Accept: "application/json",
                    "Content-Type": "application/marc-in-json",
                    "x-confirm-not-duplicate": 1,
                },
                body: {
                    leader: "     nam a22     7a 4500",
                    fields: [
                        {
                            "245": {
                                ind1: "",
                                ind2: "",
                                subfields: [{ a: sampleTitle }],
                            },
                        },
                    ],
                },
            })
            .then(response => {
                expect(response.status).to.equal(200);
                sampleBiblioId = response.body.id;
                sampleBiblioIds.push(sampleBiblioId);
            });
    }

    function insertError(tag, subfield, message) {
        return cy.task("query", {
            sql: "INSERT INTO biblio_metadata_errors (metadata_id, error_type, tag, subfield, message) SELECT id, 'nonxml_stripped', ?, ?, ? FROM biblio_metadata WHERE biblionumber = ?",
            values: [tag, subfield, message, sampleBiblioId],
        });
    }

    function countErrors() {
        return cy
            .task("query", {
                sql: "SELECT COUNT(*) AS total FROM biblio_metadata_errors e JOIN biblio_metadata m ON m.id = e.metadata_id WHERE m.biblionumber = ?",
                values: [sampleBiblioId],
            })
            .then(rows => Number(rows[0].total));
    }

    function visitAdvancedEditor() {
        cy.visit(
            `/cgi-bin/koha/cataloguing/editor.pl?cypress_test=${sampleBiblioId}#catalog/${sampleBiblioId}`
        );
        cy.get("#editor .CodeMirror", { timeout: 30000 }).should("be.visible");
    }

    beforeEach(() => {
        sampleBiblioId = null;
        cy.login();
        cy.get("#logged-in-menu").should("be.visible");
        cy.clearLocalStorage();
    });

    after(() => {
        let cleanup = cy.wrap(null);
        sampleBiblioIds.forEach(biblioId => {
            cleanup = cleanup.then(() =>
                cy.task("deleteSampleObjects", {
                    biblio: { biblio_id: biblioId },
                })
            );
        });
        return cleanup;
    });

    it("does not show the warnings banner for a record without metadata errors", () => {
        createSampleBiblio().then(() => {
            visitAdvancedEditor();
            cy.get("#metadata-repairs-notice").should("not.be.visible");
        });
    });

    it("lists existing unresolved errors and marks one resolved", () => {
        createSampleBiblio()
            .then(() =>
                insertError(
                    "245",
                    "a",
                    "245$a: invalid char value 31 (U+001F) at position 5"
                )
            )
            .then(() => {
                visitAdvancedEditor();

                cy.get("#metadata-repairs-notice", { timeout: 30000 })
                    .should("be.visible")
                    .and("contain", "Data quality warnings");
                cy.get("#metadata-repairs-list tr")
                    .should("have.length", 1)
                    .and("contain", "245$a")
                    .and("contain", "invalid char value 31");

                cy.get("#metadata-repairs-list .metadata-resolve").click();

                cy.get("#metadata-repairs-notice").should("not.be.visible");
                countErrors().should("eq", 0);
            });
    });

    it("shows the faults repaired when a record with invalid characters is loaded", () => {
        createSampleBiblio().then(() => {
            const corrupt_marcxml =
                '<?xml version="1.0" encoding="UTF-8"?>' +
                '<record xmlns="http://www.loc.gov/MARC21/slim"><leader>     nam a22     7a 4500</leader>' +
                '<datafield tag="245" ind1=" " ind2=" "><subfield code="a">' +
                sampleTitle +
                "\u001f</subfield></datafield></record>";

            return cy
                .task("query", {
                    sql: "UPDATE biblio_metadata SET metadata = ? WHERE biblionumber = ?",
                    values: [corrupt_marcxml, sampleBiblioId],
                })
                .then(() => {
                    visitAdvancedEditor();

                    cy.get("#metadata-repairs-notice", {
                        timeout: 30000,
                    }).should("be.visible");
                    cy.get("#metadata-repairs-list tr")
                        .should("have.length.at.least", 1)
                        .and("contain", "245$a");
                    countErrors().should("be.greaterThan", 0);
                });
        });
    });
});

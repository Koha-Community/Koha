// File: t/cypress/integration/Admin/AuthTagStructure_spec.ts

describe("Authority framework MARC structure", () => {
    const authtypecode = "CYPRESS_AT";

    const clean = () =>
        cy
            .task("query", {
                sql: "DELETE FROM auth_tag_structure WHERE authtypecode = ?",
                values: [authtypecode],
            })
            .then(() =>
                cy.task("query", {
                    sql: "DELETE FROM auth_types WHERE authtypecode = ?",
                    values: [authtypecode],
                })
            );

    beforeEach(() => {
        cy.login();
        cy.title().should("eq", "Koha staff interface");
        clean().then(() =>
            cy.task("query", {
                sql: "INSERT INTO auth_types (authtypecode, authtypetext, auth_tag_to_report, summary) VALUES (?, ?, 199, '')",
                values: [authtypecode, "Cypress custom type"],
            })
        );
    });

    afterEach(() => {
        clean();
    });

    it("offers to create the structure of a new authority type from an existing one", () => {
        cy.visit(
            `/cgi-bin/koha/admin/auth_tag_structure.pl?authtypecode=${authtypecode}`
        );
        cy.get("h1, .alert").should("not.contain", "GROUP BY");
        cy.contains(`Create authority framework for ${authtypecode} using`);
        cy.get("select[name=existingauthtypecode] option").should(
            "have.length.greaterThan",
            1
        );
    });
});

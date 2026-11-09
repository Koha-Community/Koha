// Routes listing the library groups flagged for a feature. They return the
// minimal representation, and are authorized by the feature's own permission
// rather than manage_libraries. Add the route of a new feature here.
const FEATURE_ENDPOINTS = {
    record_source_editing: "/record_source_editing_groups",
};

export class LibraryGroupsAPIClient {
    constructor(HttpClient) {
        this.httpClient = new HttpClient({
            baseURL: "/api/v1",
        });
    }

    // The full group configuration, requires the manage_libraries permission
    get library_groups() {
        return {
            getAll: (query, params) =>
                this.httpClient.getAll({
                    endpoint: "/library_groups",
                    query,
                    params,
                    headers: {},
                }),
        };
    }

    // The groups available to a feature, e.g.
    // APIClient.library_groups.features.record_source_editing.getAll()
    get features() {
        return Object.fromEntries(
            Object.entries(FEATURE_ENDPOINTS).map(([feature, endpoint]) => [
                feature,
                {
                    getAll: (query, params) =>
                        this.httpClient.getAll({
                            endpoint,
                            query,
                            params,
                            headers: {},
                        }),
                },
            ])
        );
    }
}

export default LibraryGroupsAPIClient;

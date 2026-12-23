# Architecture and system design

[Back to capstone dossier](README.md)

The following is a conceptual evidence map for the project, not a claim of deployment. Components and transitions must be confirmed against the existing artifacts or marked as planned/historical.

```mermaid
flowchart TD
    N0["Historical client"] --> N1["Historical EventFlow service"]
    N1["Historical EventFlow service"] --> N2["Historical local cluster"]
    N2["Historical local cluster"] --> N3["Documented checks and retirement handoff"]
    N3["Documented checks and retirement handoff"]
```

**Design decision:** prefer explicit boundaries and traceable inputs/outputs over introducing unnecessary new components; review alternatives against the research question, requirements, effort and risk.

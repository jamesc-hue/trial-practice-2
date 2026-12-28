# Trial controller

This project is the controller for one small trial. Fixed software here decides what runs,
checks the result and keeps the record. No AI has a login to this project.

- Do not edit anything here by hand. A change arrives only as a newly reviewed version.
- `main` holds the controller. `ledger` holds the record of every run. `vault` holds one
  encrypted sign-in. `vault-test` is used by a timing test with dummy values.
- Only the owner starts a run, from the Actions tab.
- Every run ends with one notice to the owner. A rehearsal gives one for all its runs. Nothing here releases anything.
- The full description is in the review document `11-GitHub-trial-ready-v3.md`.

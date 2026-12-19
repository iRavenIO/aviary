The owner decided on 19 December 2026 that the licence of all iRaven products changes from
FSL-1.1-Apache-2.0 to Apache-2.0 (SPDX: Apache-2.0). Muninn, Huginn, Preen and Aviary. He
asked for it in words, on GitHub and on the site. This replaces his file of 6 December 2026
and decision 0209.

Your part, in the iRaven repository (`~/Sites/IRavenIO/Applications/IRaven`):

1. The site. Change the shared `licence` band (home page, each product page and the footer)
   in `modules/site/texts_table.go`, its tests in `modules/site/texts_test.go` and the
   golden files in `modules/site/testdata/` (home, aviary, preen, memory, models, lab).
   New statement: all four products are open source under the Apache License 2.0. Versions
   released before 19 December 2026 keep FSL-1.1-Apache-2.0. Remove the "competing use" and
   "becomes Apache 2.0 after two years" lines, which no longer apply. "Open source" is now
   correct; the old rule that the text never says "open source" ends with this change.
   Keep the management panel as a separate commercial product, as before.
2. Muninn and Huginn. Put the standard Apache-2.0 text in the `LICENSE` of the public GitHub
   repositories `iRavenIO/muninn` and `iRavenIO/huginn` (and wherever their source is kept),
   add a `NOTICE`, and update the licence line of each `README.md`. The standard text is
   https://www.apache.org/licenses/LICENSE-2.0.txt, SHA-256
   cfc7749b96f63bd31c3c42b5c471bf756814053e847c10f3eb003417bc523d30.
3. Record it: a new decision that replaces 0209, the ruling in `docs/spec/01-rulings.md` and
   `docs/spec/65-site.md`.
4. Deploy the site by your usual tag, and check that iraven.io and iraven.io/aviary show the
   new text.

Not your part: Aviary is already changed (GitLab `koushamad/aviary`, commit bcefda1;
GitHub `iRavenIO/aviary` takes it from GitLab). Preen's own session changes Preen.

The copyright holder in `NOTICE` is "the <product> authors" until the owner names the legal
holder.

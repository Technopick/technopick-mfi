# ADR-0063: SASRA returns in the official layout and a certified submission register

- Status: Accepted (increment 63, 2026-12-12). Extends ADR-0030 (prudential returns).

## Context
ADR-0030 computes capital adequacy, liquidity and loan classification for any closed day. The Sacco Societies
(Deposit-taking Sacco Business) Regulations 2010 (LN 95/2010), Second Schedule, prescribe the returns:

| Form | Return | Regulation | Frequency |
|---|---|---|---|
| 1 | Capital adequacy | Reg 11 | monthly |
| 2 | Liquidity statement | Reg 14(2) | monthly |
| 3 | Statement of deposit return | Reg 24 | monthly |
| 4 | Risk classification of assets and provisioning | Reg 46 | quarterly |
| 5 | Investment return | Reg 51 | quarterly |
| 6-8 | Financial statements and other disclosures | Reg 52(3) | annual / periodic |

Each return is received by the 15th of the following month and carries two authorising signatories. Forms 3 and 5
were missing, and nothing recorded what was signed and sent.

## Decision
- **Form 3** (`GET /api/v1/regulatory/deposit-return`): every member deposit at a closed day, including interest
  accrued and not yet credited (the form's footnote), in the form's five bands (less than 50,000; 50,000 to
  100,000; 100,000 to 300,000; 300,000 to 1,000,000; over 1,000,000) by type of deposit. A band includes its lower
  bound. Savings products are savings by default; finance marks BOSA products as non-withdrawable deposits; fixed
  deposits are term deposits. Accounts at zero are not counted; overdrawn accounts are left out and listed. Amounts
  are given exactly and in KShs '000.
- **Form 5** (part of the prudential return): three new mapping lines (land and buildings, other non-earning assets,
  financial investments in non-government securities) and the Reg 48 limits as settings with the Regulations'
  defaults: land and buildings at most 5% of total assets, non-earning assets at most 10% of total assets,
  financial investments at most 40% of core capital and 5% of total deposits. Each shows ratio, limit and excess as
  the form does (the printed form calls the limits "minimum"; Reg 48 makes them ceilings). A breach is a note.
- **Register** (`ledger.return_submission`, V56): finance prepares a return for a closed month end (quarter end for
  Forms 4 and 5); the exact JSON of the form's header and figures is stored with its SHA-256 (checked by the
  database) and the due date (15th of the next month). Two authorising signatories, different people and neither
  the preparer (finance or supervisor), sign; at each signature the figures are recomputed and must still have the
  same fingerprint, otherwise the return is withdrawn and prepared again. Finance records the submission reference
  and date (after the period, not in the future). Content and signatures never change; a return is withdrawn only
  before submission, with a reason; one live return per form and period; late returns are flagged. The stored JSON
  is what is downloaded, byte for byte.
- **Fixed in passing**: a NULL rejection reason passed the database checks for fixed-deposit early withdrawals
  (V38), year-end closes (V46) and appropriations (V55) because `length(NULL) >= 3` is NULL; V56 adds checks with
  `IS NOT NULL`. The services already refused empty reasons.

## Not done
- Forms 6 to 8 (statement of financial position, comprehensive income and other disclosures in the SASRA layout,
  with prior-year comparatives): next, with backlog item 9 (grouped statements with comparatives).
- Upload to SASRA's portal (no API is assumed; the reference is recorded by hand), the official spreadsheet
  templates, and the sectoral lending returns of SASRA circulars.
- Settings screen for the Reg 48 limits (database defaults for now).

## Consequences
- Every return sent to SASRA can be shown later exactly as signed, with who prepared and signed it and when.
- Signatures need three different people (preparer and two signatories); a very small institution may need its
  supervisory roles assigned accordingly.

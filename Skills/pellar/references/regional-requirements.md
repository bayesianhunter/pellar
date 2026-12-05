# Regional declarations and ICP filing

For distribution in China mainland, inspect `settings gaps --search
availability-in-china-mainland --json` and discover `availability` commands
with `commands --path availability --json`. Read the exact app's China
territory availability when the owner asks about distribution readiness.

Run `pellar apps availability-preflight --app <id> --territory CHN --json`
for an explicit mainland target. Its `portalOnlyChecks` are mandatory owner
handoffs, not failed API reads or proof that the app offers regulated features.
Do not claim mainland release readiness from current `AVAILABLE` evidence while
these declarations remain unverified.

## AI content and security assessment declarations

All apps distributed in China mainland must complete both Yes/No declarations
in App Store Connect > Apps > the exact app > General > App Compliance:

| Declaration | Owner review and supporting documents |
| --- | --- |
| AI-Generated or Synthetic Content | Assess whether mainland users can access AI chatbots, image/video generation, voice/face alteration or other generation/synthesis services. If Yes, provide approved LLM or algorithm filing name/number and third-party technology authorization or usage agreement where applicable. |
| Security Assessment | Assess whether mainland features require assessment, including distributing AI-generated/synthetic content or end-to-end encrypted instant messaging. If Yes, provide the platform's passed-review proof and the completed assessment report. |

The Account Holder or Admin completes these declarations. Select No when the
app does not offer the relevant features in mainland China, including when they
are disabled or geoblocked there. Explain applicability from the app's actual
product behavior; the owner decides the answer. Do not infer Yes from this
notice or treat a missing API field as No.

The public OpenAPI exposes no operations to read or submit these declarations
or their documents. Both checks remain `not_verified_by_public_api` in Pellar.
Direct the owner to complete them on the website and confirm each status is
Active; Pending Verification is not approval. Do not fabricate an API field,
use private endpoints or mark a check verified from a successful API request.
Report owner-provided website evidence separately from API observations.

New apps must complete the requirements immediately. Existing mainland apps
must have completed and verified declarations by January 31, 2027 to remain
available. Failed or incomplete verification affects mainland availability;
other selected countries and regions can still release. If verification fails,
the owner updates and saves the information on App Compliance; Apple reviews
the updated declarations with the next app version submitted for review. Return
to Pellar for the remaining authorized release work after the website handoff.

## ICP filing

The public OpenAPI exposes `ICP_NUMBER_MISSING` and `ICP_NUMBER_INVALID` in
`TerritoryAvailability.attributes.contentStatuses`. It does not expose the
filing number itself or a public operation to create/update that number.
An absent field in an app-information response cannot establish whether a
filing number was saved. A territory status is evidence of distribution state,
not read-back equality of the owner's ICP number.

Filing details are handled on the App Store Connect website, outside Pellar.
Direct the owner to My Apps > the exact app > General > App Information >
Availability in China mainland, then continue in Pellar. Do not operate the
website for this handoff, invent a JSON field or call a private endpoint.

## Report the return value and hand off

Follow [the common Apple error and handoff guidance](runbook.md#7-apple-errors-and-owner-handoffs).
Distinguish a territory's `contentStatuses` value from a rejected submission
request:

| Apple return value | Meaning |
| --- | --- |
| `ICP_NUMBER_MISSING` | Apple reports missing ICP filing information for China mainland availability. |
| `ICP_NUMBER_INVALID` | Apple reports invalid ICP filing information for China mainland availability. |
| `STATE_ERROR.ICP_NUMBER_MIIT_PROVIDER_NAME_MISMATCH` | Apple reports that the filing's provider/developer name does not match MIIT's records. |

These are Apple's reported validation results, not proof of which saved value
is wrong. Do not prescribe changing the legal entity, filing again or merely
clicking confirmation based on the code or previous accepted submissions.
Current China `AVAILABLE` alone does not prove that a new submission will
pass. Do not claim Pellar read or verified the filing details. Keep filing
documents and identifying registration data out of public feedback, fixtures
and PRs.

Before declaring this gap resolved after an Apple update, inspect the new
public read/mutation schemas, roles, actual response and exact write/read-back
workflow.

Sources:
- [AI content and security assessment declarations, roles, statuses and deadlines](https://developer.apple.com/help/app-store-connect/manage-compliance-information/view-china-mainland-compliance-information)
- [App information and China mainland requirements](https://developer.apple.com/help/app-store-connect/reference/app-information/app-information)
- [Territory availability attributes](https://developer.apple.com/documentation/appstoreconnectapi/territoryavailability/attributes-data.dictionary)

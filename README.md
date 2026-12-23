# Entra Client Secret Rotation with Azure Key Vault and CyberArk PVWA

This directory contains a Consumption Logic App workflow that creates Microsoft
Entra application client secrets, publishes each secret to Azure Key Vault and
CyberArk PVWA or Privilege Cloud, and removes expired workflow-managed
credentials.

The primary workflow is
[Secret-rotation-KeyVault.json](./Secret-rotation-KeyVault.json).

For Logic Apps Standard on a Workflow Service Plan, see
[Secret-rotation-Standard.json](./Secret-rotation-Standard.json) and its
[parameter values](./Secret-rotation-Standard.parameters.json). These are
workflow files, not a deployment template or a provisioned hosting plan.

### Logic Apps Standard setup

1. Create a Logic Apps Standard app on a Workflow Service Plan with its
   required storage account. Create a **stateful** workflow. Keep its trigger
   disabled until configuration and cutover checks are complete.
2. In a Standard project, place the contents of
   `Secret-rotation-Standard.json` in the workflow folder as `workflow.json`.
   Put the contents of `Secret-rotation-Standard.parameters.json` in the
   project-root `parameters.json`; merge the entries if that file already
   contains parameters. In Azure portal, use the Standard app's **Parameters**
   editor for these entries instead.
3. Replace the parameter placeholders and the `Init_Applications` entries.
   The four parameters are non-secret; the Graph secret value remains in Key
   Vault. Configure the Standard app's managed identity to read that secret,
   read the PVWA credentials, and write the target Key Vault secrets.
4. Verify connectivity, OAuth credentials, PVWA permissions, and secure
   inputs/outputs. Test with separate non-production applications, vaults, and
   CyberArk accounts before cutover.
5. Disable the Consumption workflow and wait for its active runs to finish
   before enabling Standard against the same targets. Verify the next scheduled
   run and secret expiration; the existing trigger history isn't migrated.

Microsoft's
[export guidance](https://learn.microsoft.com/en-us/azure/logic-apps/export-from-consumption-to-standard-logic-app)
states that Standard ignores exported trigger concurrency settings. Although
the definition retains `runs: 1`, do not rely on it to prevent overlapping
rotations; validate an independent concurrency safeguard before production.
Do not run both workflows against the same targets concurrently. This file
has not been validated against a deployed Standard runtime.

## Workflow behavior

The recurrence trigger starts one run every 90 days in UTC. Each run
iterates through the application entries in `Init_Applications`, with up to
five applications processed concurrently. Before the loop, it retrieves the
shared Graph authenticator client secret from Key Vault using managed identity.
If that read fails, no application rotation starts.

For each application, the workflow:

1. Creates a credential in the Entra application registration through Microsoft
   Graph `POST /v1.0/applications(appId='{clientId}')/addPassword`.
2. Requests a 94-day lifetime, providing approximately four days of overlap
   with the next scheduled rotation when runs occur on time.
3. Stores the plaintext secret in an Azure Key Vault secret with:
   - the Entra application ID as a tag;
   - the Microsoft Graph credential key ID as a tag;
   - a `rotatedBy=logic-app` tag;
   - matching enabled and expiration attributes.
4. Retrieves the PVWA or Privilege Cloud API username and password from Azure
   Key Vault using the Logic App managed identity.
5. Logs on to PVWA/Privilege Cloud through
   `/PasswordVault/API/Auth/CyberArk/Logon`.
6. Updates the configured vaulted account through
   `/PasswordVault/API/Accounts/{accountId}/Password/Update/`.
7. Logs off through `/PasswordVault/API/Auth/Logoff`.
8. Retrieves the application's password credentials.
9. Removes only expired credentials whose display name starts with
   `logicapp-rotated-`, excluding the newly created key ID.

### Flowchart

```mermaid
flowchart TD
    Start["Every 90 days (UTC)"] --> Init["Initialize application list"]
    Init --> GraphSecret["Read Graph client secret from Key Vault<br/>using managed identity"]
    GraphSecret -->|Success| Loop["For each application<br/>up to five in parallel"]
    GraphSecret -->|Failure| Stop["Application loop does not run"]

    subgraph PerApp["For each application"]
        Create["Create 94-day Entra client secret<br/>using Microsoft Graph"] --> Store["Store new secret in Key Vault<br/>using managed identity"]
        Store --> Username["Read PVWA username from Key Vault"]
        Store --> Password["Read PVWA password from Key Vault"]
        Username --> Logon["Log on to PVWA / Privilege Cloud"]
        Password --> Logon
        Logon --> Publish["Update CyberArk account password"]
        Publish -->|Succeeded, failed, timed out, or skipped| Logoff["Attempt PVWA logoff"]
        Publish -->|Succeeded| GetApp["Get application credentials from Graph"]
        GetApp --> Filter["Filter expired logicapp-rotated credentials"]
        Filter --> Remove["Remove matching credentials one at a time"]
    end

    Loop --> Create
```

The two Key Vault credential reads run in parallel. PVWA logoff and Graph
cleanup are separate branches; cleanup starts only after successful CyberArk
publication and does not wait for logoff.

## Authentication

| System | Authentication |
|---|---|
| Microsoft Graph | `ActiveDirectoryOAuth` with `tenantId`, `appId`, and a client secret read from Key Vault |
| Azure Key Vault | Logic App system-assigned managed identity |
| PVWA/Privilege Cloud | CyberArk API username and password retrieved from Key Vault |

The Graph credential must be able to create, read, and remove password
credentials for every target Entra application. Assign the least required
Microsoft Graph application permissions and application ownership, as
appropriate for the tenant configuration.

The Logic App managed identity must have access to:

- write the target Key Vault secret;
- read the two CyberArk PVWA API credential secrets;
- read the Graph authenticator secret in the configured credential vault.

Store the Graph authenticator secret and PVWA API credentials in Key Vault,
not in the workflow definition or application array. The managed identity
uses the public-cloud Key Vault audience `https://vault.azure.net`.

## Configuration

For Consumption, replace the non-secret placeholders in the outer `parameters`
section and `Init_Applications`. Values in the outer `parameters` section
override defaults in `definition.parameters`. Standard uses its project-root
`parameters.json` instead, as described above.

### Workflow parameters

- `tenantId`: Microsoft Entra tenant ID used for Graph authentication.
- `appId`: client ID of the authenticator application.
- `graphCredentialVaultName`: name of the Key Vault containing the Graph
  authenticator's client secret, without a scheme or DNS suffix.
- `graphCredentialSecretName`: Key Vault secret name containing that client
  secret value (not the secret's ID).

Store the Graph client secret value in the configured vault before enabling
the workflow. The same credential is used for all configured applications.
The workflow does not rotate this bootstrap credential itself; manage its
rotation separately and avoid configuring its vault secret as a target
`secretName`. Do not commit the value to source control.

### Azure portal code view

This file is for a **Consumption** logic app's code view; it is not an ARM
deployment template or a Standard logic app workflow file.

1. Back up the existing workflow definition and parameters, and disable the
   workflow before replacing them.
2. In the Consumption logic app, open **Development Tools > Logic app code
   view**. Replace the existing JSON with the contents of
   [Secret-rotation-KeyVault.json](./Secret-rotation-KeyVault.json).
3. Replace the outer parameter values and the placeholders in
   `Init_Applications`. The outer parameter entries use `value`; their types
   are declared under `definition.parameters`.
4. Save and ensure the Graph authenticator client secret is stored in the
   configured Key Vault. Never save a real secret in this repository. The
   former `secretValue` workflow parameter is no longer used.
5. Confirm the managed identity and permissions, then test in a non-production
   environment before enabling the schedule.

If saving still fails, capture the complete Azure portal validation error
without including credentials. JSON syntax validation alone does not validate
the workflow against the Logic Apps service.

### Application array fields

- `appId`: target Entra application (client) ID.
- `keyVaultName`: Key Vault DNS name without `https://` or `.vault.azure.net`.
- `secretName`: target Key Vault secret name.
- `cyberArkHost`: PVWA or Privilege Cloud hostname without a scheme or path.
- `cyberArkAccountId`: CyberArk vaulted account ID.
- `cyberArkUsernameSecretName`: Key Vault secret containing the PVWA API
  username.
- `cyberArkPasswordSecretName`: Key Vault secret containing the PVWA API
  password.

The PVWA REST API is not an Azure-managed identity endpoint. A PVWA session
requires the CyberArk API username and password.

## Deployment prerequisites

Before enabling the workflow:

1. Create or identify the target Entra applications and record their client
   IDs.
2. Create a Key Vault and the target application secret names.
3. Grant the Logic App managed identity permission to read the Graph
   authenticator and PVWA credential secrets and write the target secrets.
4. Store the PVWA/Privilege Cloud API username and password as Key Vault
   secrets.
5. Create or identify one CyberArk vaulted account per target application.
6. Confirm the PVWA API user can update those account passwords.
7. Create an authenticator Entra application with Graph password-credential
   permissions, and securely store its client secret in the configured vault.
8. Make the authenticator owner of, or otherwise authorize it for, each target
   application.
9. Replace all placeholders with the relevant resource and secret names.
10. Disable the workflow for initial testing, run manually once, and inspect
    every action before enabling the recurrence trigger.

Confirm the Entra application's credential policy permits the 94-day
lifetime. When changing an existing deployment from the previous seven-day
lifetime, ensure a successful rotation creates and publishes a 94-day
credential before the currently active credential expires; changing the
schedule does not extend existing credentials. Check the actual next trigger
time after deployment.

Network requirements include HTTPS connectivity from the Logic App to:

- `graph.microsoft.com`;
- the configured Azure Key Vault;
- the PVWA or Privilege Cloud hostname.

## Operational sequence and failure behavior

The main chain is:

`Get_Graph_client_secret`
-> `Add_new_client_secret`
-> `Store_secret_in_Key_Vault`
-> `Get_PVWA_username` and `Get_PVWA_password`
-> `PVWA_logon`
-> `Publish_to_CyberArk`
-> `PVWA_logoff` and Graph credential inventory/cleanup (separate branches)

Important failure characteristics:

- If the Graph authenticator secret cannot be read, the application loop does
  not run.
- Secret creation and the CyberArk update do not retry automatically. This
  avoids duplicate Graph credentials and ambiguous repeated CyberArk writes.
- If Key Vault publication fails, the workflow does not publish or clean up
  any Entra credentials through the remaining path.
- If CyberArk publication fails, expired-credential cleanup still does not
  start because it depends on successful CyberArk publication.
- The workflow does not remove a newly created credential automatically if a
  downstream publication fails. Investigate the run, confirm the new value,
  and complete publication before retrying or manually removing credentials.
- PVWA logoff runs after a CyberArk publish attempt. It does not guarantee
  cleanup if PVWA logon itself failed.
- The cleanup removes only expired credentials created with the
  `logicapp-rotated-` display-name prefix.

## Monitoring

Monitor failed recurrence runs and alert on failures from:

- Key Vault reads or writes;
- PVWA logon or logoff;
- CyberArk account password updates;
- Microsoft Graph secret creation or removal.

Review Logic App run history, but keep secure inputs and outputs enabled.
Microsoft Graph, Key Vault, and PVWA credential data is marked for secure
handling in the relevant actions.

## Security and review considerations

- Never commit tenant IDs, client secrets, Key Vault values, PVWA credentials,
  or CyberArk account IDs intended to be confidential.
- Keep the 90-day cadence and use a secret lifetime with sufficient
  overlap. The configured lifetime is 94 days.
- Limit the Graph authenticator to the minimum required applications and
  permissions.
- Limit Key Vault access to the workflow managed identity and required
  secret names.
- Limit PVWA API access to the specific vaulted accounts.
- Restrict PVWA access over private or trusted network paths where supported.
- Use run-history diagnostics and Key Vault/PVWA audit logs for traceability.
- Test in a non-production tenant and a non-production CyberArk environment
  before enabling production rotation.

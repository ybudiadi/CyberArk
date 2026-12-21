# Entra Client Secret Rotation with Azure Key Vault and CyberArk PVWA

This directory contains a Consumption Logic App workflow that creates Microsoft
Entra application client secrets, publishes each secret to Azure Key Vault and
CyberArk PVWA or Privilege Cloud, and removes expired workflow-managed
credentials.

The primary workflow is
[Secret-rotation-KeyVault.json](./Secret-rotation-KeyVault.json).

## Workflow behavior

The recurrence trigger starts one run every three days in UTC. Each run
iterates through the application entries in `Init_Applications`, with up to
five applications processed concurrently.

For each application, the workflow:

1. Creates a credential in the Entra application registration through Microsoft
   Graph `POST /v1.0/applications(appId='{clientId}')/addPassword`.
2. Requests a seven-day lifetime, creating overlap for secret consumers.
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

## Authentication

| System | Authentication |
|---|---|
| Microsoft Graph | Workflow parameters `tenantId`, `appId`, and `secretValue` using `ActiveDirectoryOAuth` |
| Azure Key Vault | Logic App system-assigned managed identity |
| PVWA/Privilege Cloud | CyberArk API username and password retrieved from Key Vault |

The Graph credential must be able to create, read, and remove password
credentials for every target Entra application. Assign the least required
Microsoft Graph application permissions and application ownership, as
appropriate for the tenant configuration.

The Logic App managed identity must have access to:

- write the target Key Vault secret;
- read the two CyberArk PVWA API credential secrets;
- the public-cloud Key Vault audience `https://vault.azure.net`.

Store the PVWA API credentials in Key Vault rather than in the workflow
definition or application array.

## Configuration

Replace placeholders in `definition.parameters` and `Init_Applications`.

### Workflow parameters

- `tenantId`: Microsoft Entra tenant ID used for Graph authentication.
- `appId`: client ID of the authenticator application.
- `secretValue`: secure client secret for the authenticator application.

Configure `secretValue` as a secure workflow parameter at deployment or
configuration time. Do not commit a real secret value to source control.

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
3. Grant the Logic App managed identity Key Vault Secret read/write permissions.
4. Store the PVWA/Privilege Cloud API username and password as Key Vault
   secrets.
5. Create or identify one CyberArk vaulted account per target application.
6. Confirm the PVWA API user can update those account passwords.
7. Create an authenticator Entra application with Graph password-credential
   permissions and a secure client secret.
8. Make the authenticator owner of, or otherwise authorize it for, each target
   application.
9. Replace all placeholders and configure `secretValue` securely.
10. Disable the workflow for initial testing, run manually once, and inspect
    every action before enabling the recurrence trigger.

Network requirements include HTTPS connectivity from the Logic App to:

- `graph.microsoft.com`;
- the configured Azure Key Vault;
- the PVWA or Privilege Cloud hostname.

## Operational sequence and failure behavior

The main chain is:

`Add_new_client_secret`
-> `Store_secret_in_Key_Vault`
-> `Get_PVWA_username` and `Get_PVWA_password`
-> `PVWA_logon`
-> `Publish_to_CyberArk`
-> `PVWA_logoff`
-> Graph credential inventory and cleanup

Important failure characteristics:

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
- Keep the three-day cadence and use a secret lifetime with sufficient
  overlap. The current default is seven days.
- Limit the Graph authenticator to the minimum required applications and
  permissions.
- Limit Key Vault access to the workflow managed identity and required
  secret names.
- Limit PVWA API access to the specific vaulted accounts.
- Restrict PVWA access over private or trusted network paths where supported.
- Use run-history diagnostics and Key Vault/PVWA audit logs for traceability.
- Test in a non-production tenant and a non-production CyberArk environment
  before enabling production rotation.

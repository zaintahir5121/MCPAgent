# AvantraAgent — Azure infrastructure (Bicep)

One template, three environments. `main.bicep` deploys everything AvantraAgent needs into one resource group;
`dev.bicepparam`, `qa.bicepparam` and `prod.bicepparam` choose the sizes (see the BOM in
`docs/solution-design/AvantraAgent-Azure-BOM.xlsx`).

| | Dev | QA | Prod |
|---|---|---|---|
| Container Apps | 0.5 vCPU / 1 GiB, 0–2 replicas | 1 vCPU / 2 GiB, 0–3 | 1 vCPU / 2 GiB, 2–6, zone-redundant, VNet |
| Azure SQL | S0 | S1 | General Purpose Gen5 2 vCore |
| Azure AI Search | Basic | Basic | Standard S1 × 2 replicas, semantic ranker |
| Azure OpenAI | gpt-4.1-mini + text-embedding-3-large (Global Standard) | same | same, higher quota |
| Network | public endpoints + RBAC | public endpoints + RBAC | private endpoints, public access off |

## Deploy

```bash
az group create -n rg-avantraagent-dev -l southeastasia
az deployment group create -g rg-avantraagent-dev -f main.bicep -p dev.bicepparam
```

Prerequisites: a shared Azure Container Registry with the image (CI pushes it), an Entra ID group for SQL admins
(set its object id in the parameter file), and Azure OpenAI quota for the two models in the subscription.

After the first deployment, a SQL admin creates the database user for the app's managed identity:

```sql
CREATE USER [id-avantraagent-dev] FROM EXTERNAL PROVIDER;
ALTER ROLE db_datareader ADD MEMBER [id-avantraagent-dev];
ALTER ROLE db_datawriter ADD MEMBER [id-avantraagent-dev];
ALTER ROLE db_ddladmin ADD MEMBER [id-avantraagent-dev];   -- EF Core migrations at startup
```

Notes:
- The app reaches Azure SQL, AI Search, Key Vault and Storage with its **managed identity**. The Azure OpenAI key is
  written to Key Vault and passed to the app as a Key Vault secret reference, never in plain app settings.
- Model names/versions and Global Standard availability should be checked for the subscription before deploying.
- Not yet validated against a live subscription: run `az bicep build` and a `what-if` first.

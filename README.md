# Performance Analyzer

AI-driven Azure API Management performance monitoring. Queries distributed traces from Log Analytics, follows request chains across the collection pipeline, and uses Azure OpenAI (GPT-4o-mini) to surface actionable insights as structured reports in blob storage.

This repo contains **only the analyzer**. The data collection pipeline (APIM API, Logic App, transform function) lives in [apim-data-collector](../apim-data-collector). Shared infrastructure (APIM, Log Analytics, App Insights, Storage) lives in [azure-shared-infra](../azure-shared-infra).

---

## Architecture

  
> 📷 PNG version: [docs/architecture.png](docs/architecture.png) — viewable in any image viewer.
    
  ![Architecture diagram](docs/architecture.png)


```
APIM "Data Collection API"
  │
  ├── POST /collectlogic  ──▶  Logic App Standard (WS1)
  │                              └── collect-and-transform workflow
  │                                    └── calls Function App /api/transform
  │
  └── POST /transform     ──▶  Azure Function App (Python ~4)
                                 └── transform function
                                       └── normalises + stores to Blob Storage

Azure Function App (timer, every hour)
  └── analyze_apim_performance
        ├── Queries Log Analytics (APIM requests)
        ├── Follows distributed traces (operation_Id)
        └── Calls Azure OpenAI → GPT-3.5-turbo → structured analysis

Managed Identity everywhere — no secrets in code or config.
```

### Azure resources

**Deployed by this repo:**

| Resource | SKU | Purpose |
|---|---|---|
| Function App `paai-func-analyze-dev` | Consumption (Y1) | Timer-triggered AI analyzer (hourly) |
| Azure OpenAI `paai-openai-dev` | S0 | GPT-4o-mini for trace analysis |
| blob container `analysis` | — | Persists analysis reports |

**Referenced from [azure-shared-infra](../azure-shared-infra):**

| Resource | Purpose |
|---|---|---|
| Log Analytics `paai-law-dev` | Source of APIM trace data (KQL queries) |
| Application Insights `paai-appi-dev` | `query_resource()` for classic table resolution |
| Storage Account `paaistsdev` | Shared runtime state + blob endpoint |

> The data collection pipeline (APIM API + Logic App + transform function) that generates the telemetry is in [apim-data-collector](../apim-data-collector).

---

## Folder structure

```
.
├── infra/
│   ├── main.bicep                  ← entry point; deploy this
│   └── modules/
│       └── role-assignments.bicep  ← analyzer managed identity access
│
├── src/
│   └── functionapp/
│       ├── analyze_apim_performance/ ← timer-triggered AI analysis function (hourly)
│       ├── host.json
│       └── requirements.txt
│
├── docs/
│   └── architecture.drawio         ← draw.io architecture diagram
│
└── scripts/
    ├── deploy.ps1                  ← deploy + publish function code
    └── teardown.ps1                ← delete the resource group
```

---

## Prerequisites

- [Azure CLI](https://learn.microsoft.com/cli/azure/install-azure-cli) (`az login`)
- [Azure Functions Core Tools](https://learn.microsoft.com/azure/azure-functions/functions-run-local) (`func`)
- [PowerShell 7+](https://github.com/PowerShell/PowerShell)
- An active Azure subscription
- **Deploy in order:**
  ```powershell
  # 1. Shared infrastructure
  pwsh ../azure-shared-infra/scripts/deploy.ps1 -ApimPublisherEmail "you@domain.com" -ApimPublisherName "Your Name"

  # 2. Data collection pipeline (generates telemetry to analyze)
  pwsh ../apim-data-collector/scripts/deploy.ps1

  # 3. This repo (analyzer)
  pwsh ./scripts/deploy.ps1
  ```

---

## Deployment

```powershell
# deploy with defaults (region: westeurope, env: dev, prefix: paai)
pwsh ./scripts/deploy.ps1

# or override any parameter
pwsh ./scripts/deploy.ps1 `
  -ResourceGroup  "my-rg"    `
  -Location       "eastus"   `
  -Env            "prd"      `
  -Prefix         "myapp"
```

The deploy script:
1. Creates the resource group (if it does not exist)
2. Validates shared infrastructure (APIM, App Insights, Log Analytics) is present
3. Runs `az deployment group create` with `infra/main.bicep` (Function App + OpenAI + analysis container)
4. Publishes Function App code via `func azure functionapp publish`

The analyzer runs hourly, queries Log Analytics for APIM traces, calls GPT-4o-mini, and writes JSON reports to the `analysis` blob container.

---

## Teardown

```powershell
pwsh ./scripts/teardown.ps1 -ResourceGroup "my-rg"
```

---

## Cost estimate (dev environment, light usage)

| Resource | Approx. monthly cost |
|---|---|
| Function App Consumption | ~$0 (within free grant) |
| Azure OpenAI S0 | pay-per-token (~$0.002/1K tokens) |
| Storage Standard_LRS (analysis blob) | ~$0.01 |
| Log Analytics PerGB2018 | shared — see azure-shared-infra |

> **Tip**: tear down the environment when not in use — Azure OpenAI S0 has no idle cost but be aware of the shared APIM Developer tier (~$50/month) in azure-shared-infra.

---

## Naming convention

All resources follow: `{prefix}-{service}-{env}`

Examples with defaults (`prefix=paai`, `env=dev`):
- `paai-func-analyze-dev`
- `paai-openai-dev`

Shared resources (azure-shared-infra): `paai-apim-dev`, `paai-law-dev`, `paai-appi-dev`  
Data collector resources (apim-data-collector): `paai-func-collect-dev`, `paai-logic-dev`

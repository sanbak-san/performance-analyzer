# Performance Analyzer

AI-driven Azure API Management performance monitoring. Collects data via an APIM "Data Collection API", follows distributed traces across Logic Apps, Function Apps, and external APIs, and uses Azure OpenAI (GPT-3.5-turbo) to surface actionable insights.

All Azure resources are provisioned from this repository using Bicep. No pre-existing Azure resources required.

---

## Architecture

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

Azure Function App (timer, every 5 min)
  └── analyze_apim_performance
        ├── Queries Log Analytics (APIM requests)
        ├── Follows distributed traces (operation_Id)
        └── Calls Azure OpenAI → GPT-3.5-turbo → structured analysis

Managed Identity everywhere — no secrets in code or config.
```

### Azure resources

| Resource | SKU | Purpose |
|---|---|---|
| API Management | Developer (1 unit) | API gateway, subscription key enforcement |
| Logic App Standard | WS1 | Collect + validate + transform workflow |
| Function App | Consumption (Y1) | HTTP transform endpoint + AI analyzer timer |
| Log Analytics Workspace | PerGB2018 | Centralised telemetry store (30-day retention) |
| Application Insights | — | Distributed tracing, linked to workspace |
| Azure OpenAI | S0 | GPT-3.5-turbo for trace analysis |
| Storage Account | Standard_LRS | Function runtime state + collected data blob container |

---

## Folder structure

```
.
├── infra/
│   ├── main.bicep                  ← entry point; deploy this
│   └── modules/
│       ├── logicapp.bicep          ← Logic App Standard (WS1)
│       ├── apim-api.bicep          ← APIM "Data Collection API"
│       └── role-assignments.bicep  ← all managed identity role assignments
│
├── src/
│   └── functionapp/
│       ├── transform/              ← HTTP-triggered transform function
│       ├── analyze_apim_performance/ ← timer-triggered AI analysis function
│       ├── host.json
│       └── requirements.txt
│
└── scripts/
    ├── deploy.ps1                  ← full deploy + post-deployment wiring
    └── teardown.ps1                ← delete the resource group
```

---

## Prerequisites

- [Azure CLI](https://learn.microsoft.com/cli/azure/install-azure-cli) (`az login`)
- [PowerShell 7+](https://github.com/PowerShell/PowerShell)
- An active Azure subscription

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
2. Runs `az deployment group create` with `infra/main.bicep`
3. Retrieves the Logic App Standard HTTP trigger callback URL (SAS)
4. Updates the APIM named value `logicapp-collect-trigger-url` with the real URL
5. Prints the APIM gateway URL and the subscription key retrieval command

> **Note**: after the Azure OpenAI resource is provisioned you must manually create a deployment named `gpt-35-turbo` inside it (Azure Portal → OpenAI resource → Model deployments).

---

## Teardown

```powershell
pwsh ./scripts/teardown.ps1 -ResourceGroup "my-rg"
```

---

## Cost estimate (dev environment, light usage)

| Resource | Approx. monthly cost |
|---|---|
| APIM Developer | ~$50 |
| Logic App Standard WS1 | ~$50 |
| Function App Consumption | ~$0 (within free grant) |
| Azure OpenAI S0 | pay-per-token (~$0.002/1K tokens) |
| Storage Standard_LRS | ~$0.01 |
| Log Analytics PerGB2018 | ~$2–5 depending on data volume |

> **Tip**: tear down the environment when not in use — the APIM Developer tier and Logic App WS1 plan accrue costs even when idle.

---

## Naming convention

All resources follow: `{prefix}-{service}-{env}`

Examples with defaults (`prefix=paai`, `env=dev`):
- `paai-apim-dev`
- `paai-func-dev`
- `paai-logic-dev`
- `paai-openai-dev`

# Deploy Azure Resources
# Usage: pwsh ./deploy.ps1 [-ResourceGroup <rg>] [-Location <location>] [-Env <env>]
param(
    [string]$ResourceGroup = "paai-rg-dev",
    [string]$Location = "westeurope",
    [string]$Env = "dev",
    [string]$Prefix = "paai"
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

Write-Host "==> Creating resource group '$ResourceGroup'..."
az group create --name $ResourceGroup --location $Location | Out-Null

Write-Host "==> Deploying Bicep template..."
$deployOutput = az deployment group create `
    --resource-group $ResourceGroup `
    --template-file "../infra/main.bicep" `
    --parameters "env=$Env" "prefix=$Prefix" `
    --query "properties.outputs" `
    --output json | ConvertFrom-Json

$apimName      = $deployOutput.apimName.value
$logicAppName  = $deployOutput.logicAppName.value
$funcName      = $deployOutput.functionAppName.value

Write-Host "==> Deployed: APIM=$apimName  LogicApp=$logicAppName  FuncApp=$funcName"

# --- Post-deployment: retrieve Logic App Standard HTTP trigger callback URL ---
Write-Host "==> Retrieving Logic App trigger callback URL..."
$logicAppId = az webapp show --resource-group $ResourceGroup --name $logicAppName --query id --output tsv

$callbackResponse = az rest `
    --method post `
    --url "https://management.azure.com${logicAppId}/hostruntime/runtime/webhooks/workflow/api/management/workflows/collect-and-transform/triggers/HTTP_Request/listCallbackUrl?api-version=2022-03-01" `
    --output json | ConvertFrom-Json

$triggerUrl = $callbackResponse.value
Write-Host "==> Logic App trigger URL retrieved."

# --- Post-deployment: update APIM named value with the real SAS trigger URL ---
Write-Host "==> Updating APIM named value 'logicapp-collect-trigger-url'..."
az apim nv update `
    --resource-group $ResourceGroup `
    --service-name $apimName `
    --named-value-id "logicapp-collect-trigger-url" `
    --value $triggerUrl `
    --secret true | Out-Null

Write-Host "==> APIM named value updated."

# --- Output APIM gateway URL and subscription key for testing ---
$apimGatewayUrl = "https://${apimName}.azure-api.net/datacollection"
Write-Host ""
Write-Host "=== Deployment complete ==="
Write-Host "APIM Gateway URL : $apimGatewayUrl"
Write-Host "Endpoints:"
Write-Host "  POST $apimGatewayUrl/collectlogic  -> Logic App (collect + transform)"
Write-Host "  POST $apimGatewayUrl/transform     -> Function App (transform only)"
Write-Host ""
Write-Host "Retrieve your APIM subscription key:"
Write-Host "  az apim subscription list --resource-group $ResourceGroup --service-name $apimName --query '[0].primaryKey' -o tsv"

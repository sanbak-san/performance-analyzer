# Deploy Azure Resources
# Usage: pwsh ./deploy.ps1 [-ResourceGroup <rg>] [-Location <location>] [-Env <env>]
param(
    [string]$ResourceGroup = "paai-rg-dev",
    [string]$Location = "westeurope",
    [string]$Env = "dev",
    [string]$Prefix = "paai",
    [string]$ApimPublisherEmail = "stefan.anbeek@hso.com",
    [string]$ApimPublisherName = "Stefan Anbeek"
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

Write-Host "==> Creating resource group '$ResourceGroup'..."
az group create --name $ResourceGroup --location $Location | Out-Null

Write-Host "==> Deploying Bicep template..."
$templateFile = Join-Path $PSScriptRoot "../infra/main.bicep"
$deployOutput = az deployment group create `
    --resource-group $ResourceGroup `
    --template-file $templateFile `
    --parameters "env=$Env" "prefix=$Prefix" "apimPublisherEmail=$ApimPublisherEmail" "apimPublisherName=$ApimPublisherName" `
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

# --- Post-deployment: retrieve APIM master subscription key ---
Write-Host "==> Retrieving APIM subscription key..."
$subscriptionId = az account show --query id -o tsv
$apimSecrets = az rest `
    --method post `
    --url "https://management.azure.com/subscriptions/${subscriptionId}/resourceGroups/${ResourceGroup}/providers/Microsoft.ApiManagement/service/${apimName}/subscriptions/master/listSecrets?api-version=2021-08-01" `
    --output json | ConvertFrom-Json
$subscriptionKey = $apimSecrets.primaryKey
Write-Host "==> APIM subscription key retrieved."

# --- Post-deployment: update Postman environment file with live values ---
$envFile = Join-Path $PSScriptRoot "../postman/performance-analyzer.postman_environment.json"
if (Test-Path $envFile) {
    Write-Host "==> Updating Postman environment file..."
    $apimGatewayUrl = "https://${apimName}.azure-api.net/datacollection"
    $postmanEnv = Get-Content $envFile -Raw | ConvertFrom-Json
    foreach ($var in $postmanEnv.values) {
        if ($var.key -eq "apimGatewayUrl") { $var.value = $apimGatewayUrl }
        if ($var.key -eq "subscriptionKey") { $var.value = $subscriptionKey }
    }
    $postmanEnv | ConvertTo-Json -Depth 10 | Set-Content $envFile -Encoding UTF8
    Write-Host "==> Postman environment updated: $envFile"
}

# --- Output APIM gateway URL ---
$apimGatewayUrl = "https://${apimName}.azure-api.net/datacollection"
Write-Host ""
Write-Host "=== Deployment complete ==="
Write-Host "APIM Gateway URL : $apimGatewayUrl"
Write-Host "Endpoints:"
Write-Host "  POST $apimGatewayUrl/collectlogic  -> Logic App (collect + transform)"
Write-Host "  POST $apimGatewayUrl/transform     -> Function App (transform only)"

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
$deployJson = az deployment group create `
    --resource-group $ResourceGroup `
    --template-file $templateFile `
    --parameters "env=$Env" "prefix=$Prefix" "apimPublisherEmail=$ApimPublisherEmail" "apimPublisherName=$ApimPublisherName" `
    --query "properties.outputs" `
    --output json `
    --only-show-errors
if ($LASTEXITCODE -ne 0) { throw "Bicep deployment failed (exit $LASTEXITCODE). Check the Azure Portal for deployment details." }
$deployOutput = $deployJson | ConvertFrom-Json
if (-not $deployOutput -or -not $deployOutput.PSObject.Properties['apimName']) {
    throw "Deployment returned no outputs. Raw response: $deployJson"
}

$apimName      = $deployOutput.apimName.value
$logicAppName  = $deployOutput.logicAppName.value
$funcName      = $deployOutput.functionAppName.value

Write-Host "==> Deployed: APIM=$apimName  LogicApp=$logicAppName  FuncApp=$funcName"

# --- Post-deployment: retrieve Function App host key and push to Logic App app settings ---
# The Logic App workflow calls the transform function with authLevel:function; the host key is
# stored as FUNCTION_APP_KEY and referenced in workflow.json via @appsetting('FUNCTION_APP_KEY').
Write-Host "==> Retrieving Function App host key..."
$subscriptionId = az account show --query id -o tsv
$funcKeys = az rest `
    --method post `
    --url "https://management.azure.com/subscriptions/${subscriptionId}/resourceGroups/${ResourceGroup}/providers/Microsoft.Web/sites/${funcName}/host/default/listKeys?api-version=2022-03-01" `
    --output json | ConvertFrom-Json
$funcHostKey = $funcKeys.functionKeys.default
if ($funcHostKey) {
    az webapp config appsettings set `
        --resource-group $ResourceGroup `
        --name $logicAppName `
        --settings "FUNCTION_APP_KEY=$funcHostKey" | Out-Null
    Write-Host "==> FUNCTION_APP_KEY app setting set on Logic App."
} 

# --- Post-deployment: zip-deploy Logic App workflow definition ---
# Microsoft.Web/sites/workflows does not support PUT in ARM — workflows must be
# deployed via zip deploy to the Logic App site's wwwroot file system.
Write-Host "==> Deploying Logic App workflow (zip deploy)..."
$logicAppSrcPath = (Resolve-Path (Join-Path $PSScriptRoot "../src/logicapp")).Path
$zipPath = Join-Path ([System.IO.Path]::GetTempPath()) "logicapp-workflow.zip"
if (Test-Path $zipPath) { Remove-Item $zipPath -Force }
Push-Location $logicAppSrcPath
Compress-Archive -Path ".\*" -DestinationPath $zipPath -Force
Pop-Location
az webapp deploy `
    --resource-group $ResourceGroup `
    --name $logicAppName `
    --src-path $zipPath `
    --type zip `
    --async false | Out-Null
Remove-Item $zipPath -Force
Write-Host "==> Logic App workflow deployed."

# --- Post-deployment: retrieve Logic App Standard HTTP trigger callback URL ---
# Retry up to 6 times (3 min) — the workflow registration takes a moment after zip deploy.
Write-Host "==> Retrieving Logic App trigger callback URL..."
$logicAppId = az webapp show --resource-group $ResourceGroup --name $logicAppName --query id --output tsv
$triggerUrl  = $null
$attempt     = 0
while (-not $triggerUrl -and $attempt -lt 6) {
    if ($attempt -gt 0) {
        Write-Host "  Workflow not yet available, retrying in 30s (attempt $($attempt + 1)/6)..."
        Start-Sleep -Seconds 30
    }
    try {
        $callbackResponse = az rest `
            --method post `
            --url "https://management.azure.com${logicAppId}/hostruntime/runtime/webhooks/workflow/api/management/workflows/collect-and-transform/triggers/HTTP_Request/listCallbackUrl?api-version=2022-03-01" `
            --output json 2>$null | ConvertFrom-Json
        $triggerUrl = $callbackResponse.value
    } catch { }
    $attempt++
}
if (-not $triggerUrl) { throw "Failed to retrieve Logic App trigger URL after $attempt attempts." }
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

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

$apimName            = $deployOutput.apimName.value
$logicAppName        = $deployOutput.logicAppName.value
$funcName            = $deployOutput.functionAppName.value
$storageAccountName  = $deployOutput.storageAccountName.value

Write-Host "==> Deployed: APIM=$apimName  LogicApp=$logicAppName  FuncApp=$funcName  Storage=$storageAccountName"

$subscriptionId = az account show --query id -o tsv

# --- Post-deployment: retrieve Function App host key and push to Logic App app settings ---
# The workflow calls the Function App /api/transform with authLevel:function.
# The host key is passed as the x-functions-key header, read via @appsetting('FUNCTION_APP_KEY').
Write-Host "==> Retrieving Function App host key..."
$funcKeys = az rest `
    --method post `
    --url "https://management.azure.com/subscriptions/${subscriptionId}/resourceGroups/${ResourceGroup}/providers/Microsoft.Web/sites/${funcName}/host/default/listKeys?api-version=2022-03-01" `
    --output json --only-show-errors | ConvertFrom-Json
$funcHostKey = $funcKeys.functionKeys.default
if (-not $funcHostKey) { throw "Failed to retrieve Function App host key." }
az webapp config appsettings set `
    --resource-group $ResourceGroup `
    --name $logicAppName `
    --settings "FUNCTION_APP_KEY=$funcHostKey" `
    --only-show-errors | Out-Null
Write-Host "==> FUNCTION_APP_KEY set on Logic App."

# Also push the function host key to the APIM named value so the /transform operation policy
# can inject it as the x-functions-key header.
Write-Host "==> Updating APIM named value 'function-app-host-key'..."
$nvFuncKeyFile = Join-Path ([System.IO.Path]::GetTempPath()) "apim-nv-funckey.json"
@{ properties = @{ displayName = "function-app-host-key"; value = $funcHostKey; secret = $true } } `
    | ConvertTo-Json | Set-Content $nvFuncKeyFile -Encoding UTF8
az rest --method put `
    --url "https://management.azure.com/subscriptions/${subscriptionId}/resourceGroups/${ResourceGroup}/providers/Microsoft.ApiManagement/service/${apimName}/namedValues/function-app-host-key?api-version=2021-08-01" `
    --body "@$nvFuncKeyFile" `
    --headers "Content-Type=application/json" `
    --only-show-errors | Out-Null
Remove-Item $nvFuncKeyFile -Force
Write-Host "==> APIM function-app-host-key updated."

# --- Post-deployment: deploy Logic App workflow files to Azure Files share ---
# Logic App Standard (WS1 plan) reads workflow definitions, connections.json and
# parameters.json from the Azure Files share (WEBSITE_CONTENTSHARE), NOT from
# Kudu wwwroot. 'az logicapp deployment source config-zip' / 'az webapp deploy'
# both write to Kudu — they must NOT be used here. The correct approach is
# az storage file upload-batch directly to the share at <shareName>/site/wwwroot/.
#
# Share name is always equal to the Logic App name (WEBSITE_CONTENTSHARE default).
# Files uploaded:
#   host.json                              <- Logic App host configuration
#   connections.json                       <- managed API connections (empty = no connectors)
#   parameters.json                        <- workflow parameter values (empty = none)
#   collect-and-transform/workflow.json    <- stateful workflow definition
Write-Host "==> Deploying Logic App workflow files to Azure Files share..."
$logicAppSrcPath = (Resolve-Path (Join-Path $PSScriptRoot "../src/logicapp")).Path

# The share is named after the Logic App (WEBSITE_CONTENTSHARE). The share is mounted
# at D:\home on the App Service, so D:\home\site\wwwroot maps to <share>/site/wwwroot.
# Logic App Standard reads workflow files from <share>/site/wwwroot — confirmed via
# the definition_href returned by the management API (/admin/vfs/site/wwwroot/...).
az storage file upload-batch `
    --account-name $storageAccountName `
    --destination $logicAppName `
    --destination-path "site/wwwroot" `
    --source $logicAppSrcPath `
    --connection-string (az storage account show-connection-string --name $storageAccountName --resource-group $ResourceGroup --query connectionString -o tsv --only-show-errors) `
    --only-show-errors
if ($LASTEXITCODE -ne 0) { throw "Failed to upload Logic App workflow files to Azure Files share." }

Write-Host "==> Restarting Logic App to load the new workflow..."
az logicapp restart --resource-group $ResourceGroup --name $logicAppName --only-show-errors | Out-Null
Write-Host "==> Logic App workflow files deployed."

# --- Post-deployment: publish Function App code (Python, Linux Consumption) ---
# Uses Azure Functions Core Tools remote build (Oryx) — requires func CLI on PATH.
Write-Host "==> Publishing Function App code..."
$funcAppSrcPath = (Resolve-Path (Join-Path $PSScriptRoot "../src/functionapp")).Path
Push-Location $funcAppSrcPath
func azure functionapp publish $funcName --python 2>&1 | Tee-Object -Variable funcPublishOutput | Select-String -Pattern 'Deployment successful|ERROR|error' | ForEach-Object { Write-Host $_ }
Pop-Location
if ($LASTEXITCODE -ne 0) { throw "Function App publish failed (exit $LASTEXITCODE)." }
Write-Host "==> Function App published."

# --- Post-deployment: retrieve Logic App Standard HTTP trigger callback URL ---
# Retry up to 10 times (5 min) — the workflow registration takes a moment after zip deploy + restart.
Write-Host "==> Retrieving Logic App trigger callback URL..."
$logicAppId = az webapp show --resource-group $ResourceGroup --name $logicAppName --query id --output tsv
$triggerUrl  = $null
$attempt     = 0
while (-not $triggerUrl -and $attempt -lt 10) {
    if ($attempt -gt 0) {
        Write-Host "  Workflow not yet available, retrying in 30s (attempt $($attempt + 1)/10)..."
        Start-Sleep -Seconds 30
    }
    try {
        $callbackResponse = az rest `
            --method post `
            --url "https://management.azure.com${logicAppId}/hostruntime/runtime/webhooks/workflow/api/management/workflows/collect-and-transform/triggers/HTTP_Request/listCallbackUrl?api-version=2022-03-01" `
            --output json `
            --only-show-errors 2>$null | ConvertFrom-Json
        if ($callbackResponse.value -and $callbackResponse.value -ne '') {
            # listCallbackUrl omits the explicit :443 port; Logic App Standard requires it.
            $triggerUrl = $callbackResponse.value -replace 'https://([^/:]+)/', 'https://$1:443/'
        }
    } catch { }
    $attempt++
}
if (-not $triggerUrl) { throw "Failed to retrieve Logic App trigger URL after $attempt attempts (5 min). Check Logic App logs in the Azure Portal." }
Write-Host "==> Logic App trigger URL retrieved."

# --- Post-deployment: update APIM named value with the real SAS trigger URL ---
# az apim nv update --value loses everything after the first '&' in the URL because
# PowerShell/Windows interprets '&' as a command separator when expanding into az args.
# The workaround is to write the JSON body to a temp file and pass it via '@file' so
# az rest reads the value verbatim from disk — no shell escaping involved at all.
Write-Host "==> Updating APIM named value 'logicapp-collect-trigger-url'..."
$nvBodyFile = Join-Path ([System.IO.Path]::GetTempPath()) "apim-nv-update.json"
@{ properties = @{ displayName = "logicapp-collect-trigger-url"; value = $triggerUrl; secret = $true } } `
    | ConvertTo-Json | Set-Content $nvBodyFile -Encoding UTF8
az rest --method put `
    --url "https://management.azure.com/subscriptions/${subscriptionId}/resourceGroups/${ResourceGroup}/providers/Microsoft.ApiManagement/service/${apimName}/namedValues/logicapp-collect-trigger-url?api-version=2021-08-01" `
    --body "@$nvBodyFile" `
    --headers "Content-Type=application/json" `
    --only-show-errors | Out-Null
Remove-Item $nvBodyFile -Force
if ($LASTEXITCODE -ne 0) { throw "Failed to update APIM named value with Logic App trigger URL." }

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
        if ($var.key -eq "subscriptionKey") { $var.value = $subscriptionKey; $var.type = "default" }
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

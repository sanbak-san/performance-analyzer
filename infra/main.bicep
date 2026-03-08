/*
  Performance Analyzer  Infrastructure Entry Point
  ==================================================
  Deploys the AI-driven analysis pipeline that reads API telemetry from shared observability
  resources and produces structured performance reports via Azure OpenAI.

  Prerequisite: azure-shared-infra AND apim-data-collector must be deployed first.
  This template references shared resources by name using Bicep `existing` declarations.

  Resources deployed:
    - Function App (Consumption Y1)      timer-triggered AI analyzer (paai-func-analyze-dev)
    - Azure OpenAI S0                    GPT model for trace analysis
    - blob container "analysis"          persists analysis reports written by the function
    - Role assignments                   managed identity access for the analyze pipeline

  Shared resources referenced:
    - Log Analytics Workspace  (azure-shared-infra)
    - Application Insights     (azure-shared-infra)
    - Storage Account          (azure-shared-infra)
    - Azure API Management     (azure-shared-infra  for output only; not modified here)

  Deployment:
    pwsh ./scripts/deploy.ps1 [-ResourceGroup <rg>] [-Location <location>] [-Env <env>] [-Prefix <prefix>]
*/

// ---------------------------------------------------------------------------
// Parameters
// ---------------------------------------------------------------------------

@description('Azure region for all resources. Defaults to the resource group location.')
param location string = resourceGroup().location

@description('Environment tag appended to all resource names (e.g. dev, tst, prd).')
@allowed(['dev', 'tst', 'prd'])
param env string = 'dev'

@description('Short prefix prepended to every resource name (e.g. "paai"). Must match the prefix used in azure-shared-infra.')
param prefix string = 'paai'

@description('Azure OpenAI model deployment name used by the analyzer function.')
param openaiDeploymentName string = 'gpt-4o-mini'

@description('Azure OpenAI model name to deploy.')
param openaiModelName string = 'gpt-4o-mini'

@description('Azure OpenAI model version to deploy.')
param openaiModelVersion string = '2024-07-18'

@description('Storage account name. Must match the name used in azure-shared-infra.')
@minLength(3)
@maxLength(24)
param storageAccountName string = 'paaistsdev'

// ---------------------------------------------------------------------------
// Variables  all resource names follow: <prefix>-<service>-<env>
// ---------------------------------------------------------------------------

var apimName        = '${prefix}-apim-${env}'
var appiName        = '${prefix}-appi-${env}'
var lawName         = '${prefix}-law-${env}'
var funcAnalyzeName = '${prefix}-func-analyze-${env}'
var funcAnalyzePlan = '${prefix}-func-analyze-plan-${env}'
var openaiName      = '${prefix}-openai-${env}'

// Key-based connection string required by the Functions runtime (timer trigger state, leases)
var storageConnectionString = 'DefaultEndpointsProtocol=https;AccountName=${storageAccount.name};AccountKey=${storageAccount.listKeys().keys[0].value};EndpointSuffix=core.windows.net'

// ---------------------------------------------------------------------------
// Shared resource references  deployed and managed by azure-shared-infra
// ---------------------------------------------------------------------------

resource logAnalytics 'Microsoft.OperationalInsights/workspaces@2021-06-01' existing = {
  name: lawName
}

resource appInsights 'Microsoft.Insights/components@2020-02-02' existing = {
  name: appiName
}

resource storageAccount 'Microsoft.Storage/storageAccounts@2022-09-01' existing = {
  name: storageAccountName
}

// ---------------------------------------------------------------------------
// Storage  blob container for analysis reports written by the analyzer function
// ---------------------------------------------------------------------------

resource blobService 'Microsoft.Storage/storageAccounts/blobServices@2022-09-01' existing = {
  parent: storageAccount
  name: 'default'
}

resource analysisContainer 'Microsoft.Storage/storageAccounts/blobServices/containers@2022-09-01' = {
  parent: blobService
  name: 'analysis'
  properties: { publicAccess: 'None' }
}

// ---------------------------------------------------------------------------
// Azure OpenAI  S0 (pay-per-token; suitable for light personal use)
// ---------------------------------------------------------------------------

resource openai 'Microsoft.CognitiveServices/accounts@2023-05-01' = {
  name: openaiName
  location: location
  kind: 'OpenAI'
  sku: { name: 'S0' }
  properties: {
    // customSubDomainName is required for managed identity (AAD) authentication.
    // Without it the resource only exposes the regional endpoint which does not
    // support AAD auth. With it the resource also gets <name>.openai.azure.com.
    customSubDomainName: openaiName
    networkAcls: { defaultAction: 'Allow' }
  }
}

// ---------------------------------------------------------------------------
// Azure Function App (analyze)  Consumption (Y1) plan, Python ~4
// ---------------------------------------------------------------------------

resource funcAnalyzePlanRes 'Microsoft.Web/serverfarms@2022-03-01' = {
  name: funcAnalyzePlan
  location: location
  sku: {
    name: 'Y1'
    tier: 'Dynamic'
  }
  kind: 'linux'
  properties: {
    reserved: true // Required for Linux-based plans
  }
}

resource functionApp 'Microsoft.Web/sites@2022-03-01' = {
  name: funcAnalyzeName
  location: location
  kind: 'functionapp,linux'
  identity: { type: 'SystemAssigned' }
  properties: {
    httpsOnly: true
    reserved: true
    serverFarmId: funcAnalyzePlanRes.id
    siteConfig: {
      linuxFxVersion: 'Python|3.11'
      appSettings: [
        // Observability
        { name: 'APPLICATIONINSIGHTS_CONNECTION_STRING', value: appInsights.properties.ConnectionString }

        // Log Analytics workspace ID  queried by the analyzer function
        { name: 'LOG_ANALYTICS_WORKSPACE_ID', value: logAnalytics.properties.customerId }

        // Azure OpenAI  managed identity auth; no key required
        // Use the *.openai.azure.com endpoint (requires customSubDomainName on the resource).
        { name: 'AZURE_OPENAI_ENDPOINT', value: 'https://${openaiName}.openai.azure.com/' }
        { name: 'AZURE_OPENAI_DEPLOYMENT', value: openaiDeploymentName }

        // Function runtime
        { name: 'FUNCTIONS_EXTENSION_VERSION', value: '~4' }
        { name: 'FUNCTIONS_WORKER_RUNTIME', value: 'python' }

        // Storage  key-based for Functions runtime internals (timer trigger state, leases)
        { name: 'AzureWebJobsStorage', value: storageConnectionString }

        // Storage  blob endpoint URL used by the analyzer function to write reports
        { name: 'STORAGE_ACCOUNT_URL', value: storageAccount.properties.primaryEndpoints.blob }

        // App Insights resource ID  used by query_resource() to resolve classic table names
        { name: 'APP_INSIGHTS_RESOURCE_ID', value: appInsights.id }

        // Remote build: triggers Oryx pip install on zip deploy (required for Python on Linux)
        { name: 'SCM_DO_BUILD_DURING_DEPLOYMENT', value: 'true' }
        { name: 'ENABLE_ORYX_BUILD', value: 'true' }
      ]
    }
  }
}

// ---------------------------------------------------------------------------
// Azure OpenAI  model deployment (automated; no manual portal step required)
// ---------------------------------------------------------------------------

resource openaiModelDeployment 'Microsoft.CognitiveServices/accounts/deployments@2023-05-01' = {
  parent: openai
  name: openaiDeploymentName
  sku: {
    name: 'GlobalStandard'
    capacity: 10 // TPM capacity in thousands (10K tokens/min)
  }
  properties: {
    model: {
      format: 'OpenAI'
      name: openaiModelName
      version: openaiModelVersion
    }
  }
}

// ---------------------------------------------------------------------------
// Role assignments  analyzer pipeline managed identity access
// ---------------------------------------------------------------------------

module roleAssignments 'modules/role-assignments.bicep' = {
  name: 'roleAssignments'
  params: {
    logAnalyticsName:        lawName
    storageAccountName:      storageAccountName
    functionAppPrincipalId:  functionApp.identity.principalId
    functionAppResourceId:   functionApp.id
    appInsightsName:         appInsights.name
    openaiName:              openai.name
  }
}

// ---------------------------------------------------------------------------
// Outputs  consumed by the deploy script
// ---------------------------------------------------------------------------

@description('Name of the analyze Function App.')
output functionAppName string = functionApp.name

@description('Name of the storage account.')
output storageAccountName string = storageAccount.name
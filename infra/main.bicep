/*
  Performance Analyzer — Infrastructure Entry Point
  ==================================================
  Deploys all Azure resources required for API Management performance monitoring
  and AI-driven distributed trace analysis.

  Resources deployed:
    - Log Analytics Workspace       (centralized telemetry store)
    - Application Insights          (distributed tracing & live metrics)
    - Storage Account + container   (persists collected & transformed data)
    - Azure API Management          (API gateway — Developer tier)
    - Azure Function App            (HTTP transform + timer-based AI analyzer)
    - Logic App Standard            (collect-and-transform workflow — WS1)
    - Azure OpenAI                  (GPT model for trace analysis)
    - Role assignments              (all managed identity access, via modules/role-assignments.bicep)
    - APIM "Data Collection API"    (exposes /collectlogic and /transform endpoints)

  Deployment:
    pwsh ./scripts/deploy.ps1 [-ResourceGroup <rg>] [-Location <location>] [-Env <env>] [-Prefix <prefix>]
*/

// ---------------------------------------------------------------------------
// Parameters
// ---------------------------------------------------------------------------

@description('Azure region for all resources. Defaults to the resource group location.')
param location string = resourceGroup().location

@description('Environment tag appended to all resource names. Drives name uniqueness across deployments (e.g. dev, tst, prd).')
@allowed(['dev', 'tst', 'prd'])
param env string = 'dev'

@description('Short prefix prepended to every resource name (e.g. "paai"). Keep it lowercase, alphanumeric, 4-6 chars.')
param prefix string = 'paai'

@description('E-mail address of the APIM publisher. Required by Azure API Management. Replace with a real address before deploying.')
param apimPublisherEmail string = 'replace@yourdomain.com'

@description('Display name of the APIM publisher. Shown in the developer portal.')
param apimPublisherName string = 'Replace Me'

@description('Azure OpenAI model deployment name used by the analyzer function. Automatically deployed into the OpenAI resource by this template.')
param openaiDeploymentName string = 'gpt-4o-mini'

@description('Azure OpenAI model name to deploy (must match a model available in the target region).')
param openaiModelName string = 'gpt-4o-mini'

@description('Azure OpenAI model version to deploy.')
param openaiModelVersion string = '2024-07-18'

@description('Storage account name. Must be globally unique, lowercase alphanumeric, 3-24 chars. The default "paaistsdev" matches prefix=paai / env=dev — change it when using a different prefix or environment.')
@minLength(3)
@maxLength(24)
param storageAccountName string = 'paaistsdev'

// ---------------------------------------------------------------------------
// Variables — all resource names follow the convention: <prefix>-<service>-<env>
// ---------------------------------------------------------------------------

var apimName = '${prefix}-apim-${env}'
var appiName = '${prefix}-appi-${env}'
var lawName = '${prefix}-law-${env}'
var funcName = '${prefix}-func-${env}'
var funcPlanName = '${prefix}-func-plan-${env}'
var openaiName = '${prefix}-openai-${env}'
var logicAppName = '${prefix}-logic-${env}'

// Base URL of the Function App — the /api/transform path is appended where needed
var functionAppBaseUrl = 'https://${funcName}.azurewebsites.net'

// Key-based connection string consumed by the Functions runtime (queues, leases, timers)
// and by the Logic App Standard runtime for its internal state store.
var storageConnectionString = 'DefaultEndpointsProtocol=https;AccountName=${storageAccount.name};AccountKey=${storageAccount.listKeys().keys[0].value};EndpointSuffix=core.windows.net'

// APIM named value key that holds the Logic App SAS callback URL.
// The deploy script writes the real URL into this named value post-deployment.
var logicAppTriggerNamedValue = 'logicapp-collect-trigger-url'

// ---------------------------------------------------------------------------
// Observability — Log Analytics Workspace + Application Insights
// ---------------------------------------------------------------------------

resource logAnalytics 'Microsoft.OperationalInsights/workspaces@2021-06-01' = {
  name: lawName
  location: location
  properties: {
    sku: { name: 'PerGB2018' }
    retentionInDays: 30
  }
}

resource appInsights 'Microsoft.Insights/components@2020-02-02' = {
  name: appiName
  location: location
  kind: 'web'
  properties: {
    Application_Type: 'web'
    WorkspaceResourceId: logAnalytics.id
  }
}

// ---------------------------------------------------------------------------
// Storage — account + blob container for collected & transformed data
// ---------------------------------------------------------------------------

resource storageAccount 'Microsoft.Storage/storageAccounts@2022-09-01' = {
  name: storageAccountName
  location: location
  sku: { name: 'Standard_LRS' }
  kind: 'StorageV2'
  properties: {
    minimumTlsVersion: 'TLS1_2'
    allowBlobPublicAccess: false
  }
}

resource blobService 'Microsoft.Storage/storageAccounts/blobServices@2022-09-01' = {
  parent: storageAccount
  name: 'default'
}

resource collectedDataContainer 'Microsoft.Storage/storageAccounts/blobServices/containers@2022-09-01' = {
  parent: blobService
  name: 'collected-data'
  properties: { publicAccess: 'None' }
}

// ---------------------------------------------------------------------------
// Azure API Management — Developer tier (cost-effective for personal/dev use)
// ---------------------------------------------------------------------------

resource apim 'Microsoft.ApiManagement/service@2021-08-01' = {
  name: apimName
  location: location
  sku: {
    name: 'Developer'
    capacity: 1
  }
  identity: { type: 'SystemAssigned' }
  properties: {
    publisherEmail: apimPublisherEmail
    publisherName: apimPublisherName
  }
}

// Wire APIM to Application Insights: logger (credentials) + diagnostics (sampling policy)
resource apimLogger 'Microsoft.ApiManagement/service/loggers@2021-08-01' = {
  parent: apim
  name: 'appinsights-logger'
  properties: {
    loggerType: 'applicationInsights'
    description: 'Application Insights logger for distributed tracing'
    credentials: {
      instrumentationKey: appInsights.properties.InstrumentationKey
    }
    isBuffered: true
    resourceId: appInsights.id
  }
}

resource apimDiagnostics 'Microsoft.ApiManagement/service/diagnostics@2021-08-01' = {
  parent: apim
  name: 'applicationinsights'
  properties: {
    alwaysLog: 'allErrors'
    loggerId: apimLogger.id
    sampling: {
      samplingType: 'fixed'
      percentage: 100
    }
  }
}

// ---------------------------------------------------------------------------
// Azure OpenAI — S0 (pay-per-token; suitable for light personal use)
// ---------------------------------------------------------------------------

resource openai 'Microsoft.CognitiveServices/accounts@2023-05-01' = {
  name: openaiName
  location: location
  kind: 'OpenAI'
  sku: { name: 'S0' }
  properties: {
    networkAcls: { defaultAction: 'Allow' }
  }
}

// ---------------------------------------------------------------------------
// Azure Function App — Consumption (Y1) plan, Python ~4
// ---------------------------------------------------------------------------

resource funcPlan 'Microsoft.Web/serverfarms@2022-03-01' = {
  name: funcPlanName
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
  name: funcName
  location: location
  kind: 'functionapp,linux'
  identity: { type: 'SystemAssigned' }
  properties: {
    httpsOnly: true
    reserved: true // Required for Linux
    serverFarmId: funcPlan.id
    siteConfig: {
      linuxFxVersion: 'Python|3.11'
      appSettings: [
        // Observability
        { name: 'APPLICATIONINSIGHTS_CONNECTION_STRING', value: appInsights.properties.ConnectionString }

        // Log Analytics workspace ID — queried by the analyzer function
        { name: 'LOG_ANALYTICS_WORKSPACE_ID', value: logAnalytics.properties.customerId }

        // Azure OpenAI — managed identity auth; no key required
        { name: 'AZURE_OPENAI_ENDPOINT', value: openai.properties.endpoint }
        { name: 'AZURE_OPENAI_DEPLOYMENT', value: openaiDeploymentName }

        // Function runtime
        { name: 'FUNCTIONS_EXTENSION_VERSION', value: '~4' }
        { name: 'FUNCTIONS_WORKER_RUNTIME', value: 'python' }

        // Storage — key-based for Functions runtime internals (queues, leases, timers)
        { name: 'AzureWebJobsStorage', value: storageConnectionString }

        // Storage — blob endpoint URL used by transform function (managed identity writes)
        { name: 'STORAGE_ACCOUNT_URL', value: storageAccount.properties.primaryEndpoints.blob }

        // Remote build: triggers Oryx pip install on zip deploy (required for Python on Linux)
        { name: 'SCM_DO_BUILD_DURING_DEPLOYMENT', value: 'true' }
        { name: 'ENABLE_ORYX_BUILD', value: 'true' }
      ]
    }
  }
}

// Retrieve the Function App default host key using listKeys() — ARM evaluates this after
// the Function App is created. The key is passed directly to the APIM named value and the
// Logic App app setting at deploy time, removing the need for post-deployment scripting.
var funcHostKey = listKeys(resourceId('Microsoft.Web/sites/host', funcName, 'default'), '2022-03-01').functionKeys.default

// ---------------------------------------------------------------------------
// Azure OpenAI — model deployment (automated; no manual portal step required)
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
// Logic App Standard — WS1 plan, stateful collect-and-transform workflow
// ---------------------------------------------------------------------------

module logicApp 'modules/logicapp.bicep' = {
  name: 'logicApp'
  params: {
    location: location
    logicAppName: logicAppName
    functionAppTransformUrl: '${functionAppBaseUrl}/api/transform'
    functionHostKey: funcHostKey
    storageConnectionString: storageConnectionString
    appInsightsConnectionString: appInsights.properties.ConnectionString
  }
  dependsOn: [functionApp, apim]
}

// ---------------------------------------------------------------------------
// APIM: Data Collection API (POST /collectlogic + POST /transform)
// ---------------------------------------------------------------------------

module apimApi 'modules/apim-api.bicep' = {
  name: 'apimApi'
  params: {
    apimName: apimName
    logicAppTriggerNamedValue: logicAppTriggerNamedValue
    functionHostKey: funcHostKey
    functionAppBaseUrl: functionAppBaseUrl
  }
  dependsOn: [apim, logicApp]
}

// ---------------------------------------------------------------------------
// Role assignments — all managed identity access in one module
// ---------------------------------------------------------------------------

module roleAssignments 'modules/role-assignments.bicep' = {
  name: 'roleAssignments'
  params: {
    logAnalyticsName: lawName
    storageAccountName: storageAccountName
    functionAppPrincipalId: functionApp.identity.principalId
    functionAppResourceId: functionApp.id
    functionAppName: functionApp.name
    logicAppPrincipalId: logicApp.outputs.logicAppPrincipalId
    logicAppResourceId: logicApp.outputs.logicAppResourceId
    openaiName: openai.name
  }
}

// ---------------------------------------------------------------------------
// Outputs — consumed by the deploy script for post-deployment wiring
// ---------------------------------------------------------------------------

@description('Name of the API Management service. The deploy script uses this to update the Logic App named value.')
output apimName string = apim.name

@description('Name of the Application Insights component.')
output appInsightsName string = appInsights.name

@description('Name of the Log Analytics workspace.')
output logAnalyticsName string = logAnalytics.name

@description('Name of the Azure Function App.')
output functionAppName string = functionApp.name

@description('Name of the Logic App Standard site.')
output logicAppName string = logicApp.outputs.logicAppName

@description('Name of the storage account. The deploy script uses this to upload workflow files to the Azure Files share.')
output storageAccountName string = storageAccount.name

@description('Azure OpenAI service endpoint URL.')
output openaiEndpoint string = openai.properties.endpoint

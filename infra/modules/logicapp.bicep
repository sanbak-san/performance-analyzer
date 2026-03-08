/*
  Logic App Standard Module
  ==========================
  Deploys a Logic App Standard (WS1) site with its dedicated Workflow Standard App Service Plan.
  Hosts a single stateful workflow "collect-and-transform" that:
    1. Receives an HTTP request with a validated JSON body ({ source, payload })
    2. POSTs the body to the Function App transform endpoint
    3. Parses and returns the enriched response, or surfaces a structured error
*/

@description('Azure region for the Logic App and its plan.')
param location string

@description('Name of the Logic App Standard site resource.')
param logicAppName string

@description('Full URL of the Function App transform endpoint (e.g. https://<funcName>.azurewebsites.net/api/transform).')
param functionAppTransformUrl string

@description('Storage account connection string used by the Logic App Standard runtime for state, leases, and content share.')
@secure()
param storageConnectionString string

@description('Application Insights connection string for distributed tracing of workflow executions.')
param appInsightsConnectionString string

@description('Function App default host key — resolved at deploy time via listKeys(). Used as x-functions-key in the workflow HTTP action.')
@secure()
param functionHostKey string

// Logic App Standard requires a dedicated Workflow Standard App Service Plan
var planName = '${logicAppName}-plan'

resource logicAppPlan 'Microsoft.Web/serverfarms@2022-09-01' = {
  name: planName
  location: location
  sku: {
    name: 'WS1'
    tier: 'WorkflowStandard'
  }
  kind: 'functionapp'
}

resource logicApp 'Microsoft.Web/sites@2022-09-01' = {
  name: logicAppName
  location: location
  kind: 'functionapp,workflowapp'
  identity: {
    type: 'SystemAssigned'
  }
  properties: {
    httpsOnly: true
    serverFarmId: logicAppPlan.id
    siteConfig: {
      appSettings: [
        // Logic App Standard runtime identity
        { name: 'APP_KIND',                                     value: 'workflowapp' }
        // Storage (key-based — required by Logic App Standard runtime)
        { name: 'AzureWebJobsStorage',                          value: storageConnectionString }
        { name: 'WEBSITE_CONTENTAZUREFILECONNECTIONSTRING',     value: storageConnectionString }
        { name: 'WEBSITE_CONTENTSHARE',                         value: logicAppName }
        // Runtime version
        { name: 'FUNCTIONS_EXTENSION_VERSION',                  value: '~4' }
        { name: 'FUNCTIONS_WORKER_RUNTIME',                     value: 'node' }
        { name: 'WEBSITE_NODE_DEFAULT_VERSION',                  value: '~18' }
        // Observability
        { name: 'APPLICATIONINSIGHTS_CONNECTION_STRING',         value: appInsightsConnectionString }
        // Workflow management API — needed for callback URL retrieval and portal UX
        { name: 'WORKFLOWS_SUBSCRIPTION_ID',                    value: subscription().subscriptionId }
        { name: 'WORKFLOWS_RESOURCE_GROUP_NAME',                value: resourceGroup().name }
        { name: 'WORKFLOWS_LOCATION_NAME',                      value: location }
        // Function App transform URL — referenced in workflow.json via @appsetting('FUNCTION_APP_TRANSFORM_URL')
        { name: 'FUNCTION_APP_TRANSFORM_URL',                   value: functionAppTransformUrl }
        // Function App host key — resolved at deploy time via listKeys(); used as x-functions-key header in workflow.json
        { name: 'FUNCTION_APP_KEY',                             value: functionHostKey }
      ]
    }
  }
}

@description('Name of the deployed Logic App Standard site.')
output logicAppName string = logicApp.name

@description('Principal ID of the Logic App system-assigned managed identity.')
output logicAppPrincipalId string = logicApp.identity.principalId

@description('Resource ID of the Logic App Standard site.')
output logicAppResourceId string = logicApp.id

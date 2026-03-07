# Azure OpenAI resource is now provisioned by the Bicep template.
# The Function App managed identity is granted 'Cognitive Services User' role on the OpenAI resource.
# The Function App should use managed identity for authentication to OpenAI.
# Update the function code to use DefaultAzureCredential for OpenAI authentication (no API key needed).
